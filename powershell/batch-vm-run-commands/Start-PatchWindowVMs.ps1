<#
.SYNOPSIS
    Starts VMs that are not running ahead of a patch/service window and tags each VM
    it starts, so a later step can stop exactly those VMs again.

.DESCRIPTION
    For each VM in the given resource groups (current Az context / subscription):

      Running                              -> left alone, not tagged
      Running + already has our tag        -> left alone, tag kept (still "ours")
      Deallocated / Stopped                -> tagged, then started (in parallel, -AsJob)
      Starting / Stopping / Deallocating   -> skipped with a warning (transitional)
      Has <TagPrefix>Skip = true           -> skipped

    The tag is written BEFORE the start. If the start then fails, the tag is kept:
    stopping a VM that never started is harmless, while a VM that did start
    but was never tagged would keep running (and costing money) after the window.

    Tags written (merged; other tags untouched):
      <TagPrefix>StartedBy     = 'pipeline'           (the stop step filters on this)
      <TagPrefix>StartedAt     = UTC timestamp, ISO 8601
      <TagPrefix>OriginalState = 'Deallocated' | 'Stopped'
      <TagPrefix>StartedRun    = Build.BuildId / pipeline name (if run in Azure Pipelines)

    Required permissions per scope: start VMs (Microsoft.Compute/virtualMachines/start/action)
    and write tags (Microsoft.Resources/tags/write), e.g. Virtual Machine Contributor + Tag Contributor.

.PARAMETER ResourceGroupName
    One or more resource groups in the current subscription.

.PARAMETER SubscriptionId
    Optional. If given, Set-AzContext is called first.

.PARAMETER OsType
    Only consider VMs with this OS type. Default 'Windows'. Use 'Any' for all.

.PARAMETER TagPrefix
    Prefix for all tag names. Default 'PatchWindow'.

.PARAMETER PollIntervalSeconds
    How often to print status while VMs are starting. Default 5.

.PARAMETER TimeoutMinutes
    Max time to wait for all start operations. Default 20.

.PARAMETER ReportPath
    Optional path for a JSON report of what was done (e.g. for a pipeline artifact).

.PARAMETER WhatIf
    Show what would be tagged/started without changing anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string[]]$ResourceGroupName,
    [string] $SubscriptionId,
    [ValidateSet('Windows', 'Linux', 'Any')][string]$OsType = 'Windows',
    [string]$TagPrefix = 'PatchWindow',
    [int]$PollIntervalSeconds = 5,
    [int]$TimeoutMinutes = 20,
    [string]$ReportPath
)

$ErrorActionPreference = 'Stop'

# One result object per VM, used for the summary and the JSON report
$results = [System.Collections.Generic.List[object]]::new()

function Add-Result {
    param (
        $vm,
        [string]$action,
        [string]$detail = ''
    )

    $results.Add([pscustomobject]@{
        SubscriptionId = $SubscriptionContext.Subscription.Id
        ResourceGroup  = $vm.ResourceGroupName
        VMName         = $vm.Name
        PowerState     = $vm.PowerState
        Action         = $action     # AlreadyRunning | AlreadyRunningTagged | Skipped | Transitional | Started | Failed | WhatIf
        Detail         = $detail
    })
}


$tagStartedBy     = "${TagPrefix}StartedBy"
$tagStartedAt     = "${TagPrefix}StartedAt"
$tagOriginalState = "${TagPrefix}OriginalState"
$tagStartedRun    = "${TagPrefix}StartedRun"
$tagSkip          = "${TagPrefix}Skip"
$startedByValue   = 'pipeline'

if ($SubscriptionId) {
    Set-AzContext -SubscriptionId $SubscriptionId | Out-Null
}
$SubscriptionContext = Get-AzContext
Write-Host "Subscription: $($SubscriptionContext.Subscription.Name) ($($SubscriptionContext.Subscription.Id))"

$runInfo = "$($env:BUILD_DEFINITIONNAME): #$($env:BUILD_BUILDNUMBER)"

# --- Discover VMs and decide what to do ---------------------------------------
$toStart = [System.Collections.Generic.List[object]]::new()

foreach ($rg in $ResourceGroupName) {
    Write-Host "Scanning resource group '$rg'..."
    try {
        $vms = Get-AzVM -ResourceGroupName $rg -Status
    }
    catch {
        Write-Host "##vso[task.logissue type=warning]Could not list VMs in '$rg': $($_.Exception.Message)"
        continue
    }

    foreach ($vm in $vms) {
        if ($OsType -ne 'Any' -and $vm.StorageProfile.OsDisk.OsType -ne $OsType) { continue }

        # Copy into a case-insensitive hashtable: safe lookups for missing keys,
        # and Azure tag names are case-insensitive
        $tags = @{}
        if ($vm.Tags) { foreach ($k in $vm.Tags.Keys) { $tags[$k] = $vm.Tags[$k] } }

        if ($tags[$tagSkip] -eq 'true') {
            Add-Result $vm 'Skipped' "$tagSkip=true"
            continue
        }

        switch ($vm.PowerState) {
            'VM running' {
                if ($tags[$tagStartedBy] -eq $startedByValue) {
                    Add-Result $vm 'AlreadyRunningTagged' 'Running with existing tag from an earlier run; tag kept'
                } else {
                    Add-Result $vm 'AlreadyRunning'
                }
            }
            { $_ -in 'VM deallocated', 'VM stopped' } {
                $toStart.Add($vm)
            }
            default {
                # VM starting / stopping / deallocating / unknown
                Write-Host "##vso[task.logissue type=warning]$($vm.Name) is in state '$($vm.PowerState)'; skipping. It may not be running during the window."
                Add-Result $vm 'Transitional' "State '$($vm.PowerState)'"
            }
        }
    }
}

Write-Host "VMs to start: $($toStart.Count)"

# --- Tag, then start -----------------------------------------------------------
$jobs = @{}   # job Id -> vm object

foreach ($vm in $toStart) {
    $originalState = if ($vm.PowerState -eq 'VM stopped') { 'Stopped' } else { 'Deallocated' }

    if (-not $PSCmdlet.ShouldProcess($vm.Name, "Tag ($tagStartedBy=$startedByValue, $tagOriginalState=$originalState) and start")) {
        Add-Result $vm 'WhatIf' "Would tag and start (original state: $originalState)"
        continue
    }

    try {
        $newTags = @{
            $tagStartedBy     = $startedByValue
            $tagStartedAt     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            $tagOriginalState = $originalState
            $tagStartedRun    = $runInfo
        }
        Update-AzTag -ResourceId $vm.Id -Tag $newTags -Operation Merge | Out-Null
    }
    catch {
        # No tag -> do not start, otherwise the stop step would never find it
        Write-Host "##vso[task.logissue type=error]Failed to tag $($vm.Name); not starting it: $($_.Exception.Message)"
        Add-Result $vm 'Failed' "Tagging failed: $($_.Exception.Message)"
        continue
    }

    Write-Host "Starting $($vm.Name) (was $originalState)..."
    $job = Start-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -AsJob
    $jobs[$job.Id] = $vm
}

# --- Wait for start jobs ----------------------------------------------------------
if ($jobs.Count -gt 0) {
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $jobList  = Get-Job -Id @($jobs.Keys)

    while ($true) {
        $running = $jobList | Where-Object { $_.State -in 'NotStarted', 'Running' }
        if (-not $running) { break }

        if ((Get-Date) -gt $deadline) {
            $names = ($running | ForEach-Object { $jobs[$_.Id].Name }) -join ', '
            Write-Host "##vso[task.logissue type=warning]Timeout after $TimeoutMinutes minutes waiting for: $names (they may still finish starting)"
            break
        }

        $names = ($running | ForEach-Object { $jobs[$_.Id].Name } | Sort-Object) -join ', '
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Still starting ($($running.Count)/$($jobList.Count)): $names"
        Start-Sleep -Seconds $PollIntervalSeconds
    }

    foreach ($job in $jobList) {
        $vm = $jobs[$job.Id]
        if ($job.State -eq 'Completed') {
            $r = Receive-Job -Job $job -ErrorAction SilentlyContinue
            if ($r -and $r.Status -and $r.Status -ne 'Succeeded') {
                Add-Result $vm 'Failed' "Start returned status '$($r.Status)'. Tag kept."
            } else {
                Add-Result $vm 'Started'
            }
        }
        elseif ($job.State -in 'NotStarted', 'Running') {
            Add-Result $vm 'Failed' 'Start did not finish before timeout. Tag kept.'
        }
        else {
            $err = ($job.ChildJobs | ForEach-Object { $_.Error } | Select-Object -First 1)
            Add-Result $vm 'Failed' "Start failed: $err. Tag kept."
        }
        if ($job.State -notin 'NotStarted', 'Running') {
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }
}

# --- Summary ------------------------------------------------------------------
Write-Host ''
Write-Host '===== Summary ====='
$results | Sort-Object Action, ResourceGroup, VMName |
    Format-Table ResourceGroup, VMName, PowerState, Action, Detail -AutoSize | Out-String -Width 300 | Write-Host

$byAction = $results | Group-Object Action | ForEach-Object { "$($_.Name)=$($_.Count)" }
Write-Host "Totals: $($byAction -join ', ')"

if ($ReportPath) {
    $dir = Split-Path -Parent $ReportPath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false | Out-Null }
    $results | ConvertTo-Json -Depth 3 | Set-Content -Path $ReportPath -Encoding utf8 -WhatIf:$false
    Write-Host "Report written to $ReportPath"
}

# Failed starts will flag the step as 'succeeded with issues' as a warning:
$failed = @($results | Where-Object Action -in 'Failed', 'Transitional')
if ($failed.Count -gt 0) {
    Write-Host "##vso[task.logissue type=warning]$($failed.Count) VM(s) could not be started: $(($failed | ForEach-Object VMName) -join ', ')"
    Write-Host '##vso[task.complete result=SucceededWithIssues;]'
}
