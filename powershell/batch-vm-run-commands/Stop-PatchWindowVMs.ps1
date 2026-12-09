<#
.SYNOPSIS
    Stops the VMs that Start-PatchWindowVMs.ps1 started before a patch/service window,
    returns them to their original power state, and removes the tracking tags.

.DESCRIPTION
    Only VMs tagged <TagPrefix>StartedBy = 'pipeline' are considered. For each:

      Running                              -> stopped, then untagged
                                              OriginalState 'Stopped'     -> Stop-AzVM -StayProvisioned
                                              OriginalState 'Deallocated' -> Stop-AzVM (deallocate)
                                              (missing/unknown value      -> deallocate)
      Already deallocated / stopped        -> untagged only (someone stopped it, or the start failed)
      Starting / Stopping / Deallocating   -> skipped with a warning; tags kept so the next run retries
      Has <TagPrefix>Skip = true           -> NOT stopped; tracking tags removed (someone opted it
                                              out during the window and wants it left running)

    The VM is stopped BEFORE the tags are removed. If the stop fails, the tags are kept so a
    re-run picks it up. If untagging fails after a successful stop, a re-run finds the VM
    already stopped and only removes the tags. The script can therefore always just be re-run.

    Tags removed: <TagPrefix>StartedBy, StartedAt, OriginalState, StartedRun.
    Other tags (including <TagPrefix>Skip) are not touched.

    Required permissions per scope: stop/deallocate VMs (Microsoft.Compute/virtualMachines/
    powerOff/action and deallocate/action) and write tags (Microsoft.Resources/tags/write),
    e.g. Virtual Machine Contributor + Tag Contributor.

.PARAMETER ResourceGroupName
    One or more resource groups in the current subscription.

.PARAMETER SubscriptionId
    Optional. If given, Set-AzContext is called first.

.PARAMETER TagPrefix
    Prefix for all tag names. Must match the one used by Start-PatchWindowVMs.ps1. Default 'PatchWindow'.

.PARAMETER PollIntervalSeconds
    How often to print status while VMs are stopping. Default 5.

.PARAMETER TimeoutMinutes
    Max time to wait for all stop operations. Default 30.

.PARAMETER ReportPath
    Optional path for a JSON report of what was done (e.g. for a pipeline artifact).

.PARAMETER WhatIf
    Show what would be stopped/untagged without changing anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string[]] $ResourceGroupName,
    [string] $SubscriptionId,
    [string] $TagPrefix = 'PatchWindow',
    [int] $PollIntervalSeconds = 5,
    [int] $TimeoutMinutes = 30,
    [string] $ReportPath
)

$ErrorActionPreference = 'Stop'

if (-not $env:BUILD_BUILDNUMBER) { throw 'This script must run in Azure Pipelines.' }

$tagStartedBy     = "${TagPrefix}StartedBy"
$tagStartedAt     = "${TagPrefix}StartedAt"
$tagOriginalState = "${TagPrefix}OriginalState"
$tagStartedRun    = "${TagPrefix}StartedRun"
$tagSkip          = "${TagPrefix}Skip"
$startedByValue   = 'pipeline'
$trackingTagNames = @($tagStartedBy, $tagStartedAt, $tagOriginalState, $tagStartedRun)

if ($SubscriptionId) {
    Set-AzContext -SubscriptionId $SubscriptionId | Out-Null
}
$ctx = Get-AzContext
Write-Host "Subscription: $($ctx.Subscription.Name) ($($ctx.Subscription.Id))"
Write-Host "Run: $($env:BUILD_DEFINITIONNAME) #$($env:BUILD_BUILDNUMBER)"

# One result object per VM, used for the summary and the JSON report
$results = [System.Collections.Generic.List[object]]::new()
function Add-Result($vm, [string]$action, [string]$detail = '') {
    $results.Add([pscustomobject]@{
        SubscriptionId = $ctx.Subscription.Id
        ResourceGroup  = $vm.ResourceGroupName
        VMName         = $vm.Name
        PowerState     = $vm.PowerState
        Action         = $action     # Stopped | AlreadyStopped | KeptRunning | Transitional | Failed | WhatIf
        Detail         = $detail
    })
}

# Removes our tracking tags from a VM. Passes the exact existing name/value pairs,
# so the Delete operation matches regardless of tag-name casing.
function Remove-TrackingTags($vm) {
    $toDelete = @{}
    foreach ($k in $vm.Tags.Keys) {
        if ($k -in $trackingTagNames) { $toDelete[$k] = $vm.Tags[$k] }   # -in is case-insensitive
    }
    if ($toDelete.Count -gt 0) {
        Update-AzTag -ResourceId $vm.Id -Tag $toDelete -Operation Delete | Out-Null
    }
}

# --- Discover tagged VMs and decide what to do --------------------------------
$toStop    = [System.Collections.Generic.List[object]]::new()
$toUntag   = [System.Collections.Generic.List[object]]::new()   # @{ VM; Action; Detail }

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
        # Case-insensitive copy for safe lookups
        $tags = @{}
        if ($vm.Tags) { foreach ($k in $vm.Tags.Keys) { $tags[$k] = $vm.Tags[$k] } }

        if ($tags[$tagStartedBy] -ne $startedByValue) { continue }   # not started by us

        if ($tags[$tagSkip] -eq 'true') {
            $toUntag.Add(@{ VM = $vm; Action = 'KeptRunning'; Detail = "$tagSkip=true set; left as-is, tracking tags removed" })
            continue
        }

        switch ($vm.PowerState) {
            'VM running' {
                $toStop.Add($vm)
            }
            { $_ -in 'VM deallocated', 'VM stopped' } {
                $toUntag.Add(@{ VM = $vm; Action = 'AlreadyStopped'; Detail = 'Already stopped; tracking tags removed' })
            }
            default {
                Write-Host "##vso[task.logissue type=warning]$($vm.Name) is in state '$($vm.PowerState)'; skipping. Tags kept so a re-run will retry."
                Add-Result $vm 'Transitional' "State '$($vm.PowerState)'; tags kept"
            }
        }
    }
}

Write-Host "VMs to stop: $($toStop.Count); VMs to untag only: $($toUntag.Count)"

# --- Untag-only VMs --------------------------------------------------------------
foreach ($item in $toUntag) {
    $vm = $item.VM
    if (-not $PSCmdlet.ShouldProcess($vm.Name, 'Remove tracking tags')) {
        Add-Result $vm 'WhatIf' "Would remove tracking tags ($($item.Action))"
        continue
    }
    try {
        Remove-TrackingTags $vm
        Add-Result $vm $item.Action $item.Detail
    }
    catch {
        Write-Host "##vso[task.logissue type=warning]Failed to remove tags from $($vm.Name): $($_.Exception.Message)"
        Add-Result $vm 'Failed' "Untagging failed: $($_.Exception.Message)"
    }
}

# --- Stop -------------------------------------------------------------------------
$jobs = @{}   # job Id -> @{ VM; Mode }

foreach ($vm in $toStop) {
    $originalState = $null
    foreach ($k in $vm.Tags.Keys) { if ($k -eq $tagOriginalState) { $originalState = $vm.Tags[$k] } }
    $stayProvisioned = ($originalState -eq 'Stopped')
    $mode = if ($stayProvisioned) { 'stop (stay provisioned)' } else { 'deallocate' }

    if (-not $PSCmdlet.ShouldProcess($vm.Name, "Stop VM ($mode), then remove tracking tags")) {
        Add-Result $vm 'WhatIf' "Would $mode (original state: $(if ($originalState) { $originalState } else { 'unknown' }))"
        continue
    }

    Write-Host "Stopping $($vm.Name) ($mode)..."
    $stopParams = @{
        ResourceGroupName = $vm.ResourceGroupName
        Name              = $vm.Name
        Force             = $true
        AsJob             = $true
    }
    if ($stayProvisioned) { $stopParams.StayProvisioned = $true }

    $job = Stop-AzVM @stopParams
    $jobs[$job.Id] = @{ VM = $vm; Mode = $mode }
}

# --- Wait for stop jobs, then untag the stopped VMs -------------------------------
if ($jobs.Count -gt 0) {
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $jobList  = Get-Job -Id @($jobs.Keys)

    while ($true) {
        $running = $jobList | Where-Object { $_.State -in 'NotStarted', 'Running' }
        if (-not $running) { break }

        if ((Get-Date) -gt $deadline) {
            $names = ($running | ForEach-Object { $jobs[$_.Id].VM.Name }) -join ', '
            Write-Host "##vso[task.logissue type=warning]Timeout after $TimeoutMinutes minutes waiting for: $names (they may still finish stopping; tags kept)"
            break
        }

        $names = ($running | ForEach-Object { $jobs[$_.Id].VM.Name } | Sort-Object) -join ', '
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Still stopping ($($running.Count)/$($jobList.Count)): $names"
        Start-Sleep -Seconds $PollIntervalSeconds
    }

    foreach ($job in $jobList) {
        $vm   = $jobs[$job.Id].VM
        $mode = $jobs[$job.Id].Mode

        if ($job.State -eq 'Completed') {
            $r = Receive-Job -Job $job -ErrorAction SilentlyContinue
            if ($r -and $r.Status -and $r.Status -ne 'Succeeded') {
                Add-Result $vm 'Failed' "Stop returned status '$($r.Status)'. Tags kept."
            }
            else {
                try {
                    Remove-TrackingTags $vm
                    Add-Result $vm 'Stopped' $mode
                }
                catch {
                    Write-Host "##vso[task.logissue type=warning]$($vm.Name) stopped, but removing tags failed: $($_.Exception.Message). A re-run will clean up."
                    Add-Result $vm 'Failed' "Stopped ($mode), but untagging failed: $($_.Exception.Message)"
                }
            }
        }
        elseif ($job.State -in 'NotStarted', 'Running') {
            Add-Result $vm 'Failed' 'Stop did not finish before timeout. Tags kept.'
        }
        else {
            $err = ($job.ChildJobs | ForEach-Object { $_.Error } | Select-Object -First 1)
            Add-Result $vm 'Failed' "Stop failed: $err. Tags kept."
        }

        if ($job.State -notin 'NotStarted', 'Running') {
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }
}

# --- Summary ------------------------------------------------------------------
Write-Host ''
Write-Host '===== Summary ====='
if ($results.Count -eq 0) {
    Write-Host "No VMs tagged $tagStartedBy=$startedByValue found. Nothing to do."
}
else {
    $results | Sort-Object Action, ResourceGroup, VMName |
        Format-Table ResourceGroup, VMName, PowerState, Action, Detail -AutoSize | Out-String -Width 300 | Write-Host

    $byAction = $results | Group-Object Action | ForEach-Object { "$($_.Name)=$($_.Count)" }
    Write-Host "Totals: $($byAction -join ', ')"
}

if ($ReportPath) {
    $dir = Split-Path -Parent $ReportPath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false | Out-Null }
    @($results) | ConvertTo-Json -Depth 3 | Set-Content -Path $ReportPath -Encoding utf8 -WhatIf:$false
    Write-Host "Report written to $ReportPath"
}

# Unlike the start step, a VM left running here only costs money; it doesn't block anything.
# Flag as 'succeeded with issues' so it's visible, and a re-run will retry (tags are kept).
$problems = @($results | Where-Object Action -in 'Failed', 'Transitional')
if ($problems.Count -gt 0) {
    Write-Host "##vso[task.logissue type=warning]$($problems.Count) VM(s) need attention: $(($problems | ForEach-Object VMName) -join ', ')"
    Write-Host '##vso[task.complete result=SucceededWithIssues;]'
}
