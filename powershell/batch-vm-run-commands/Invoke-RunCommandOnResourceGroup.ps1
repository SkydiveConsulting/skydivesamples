<#
.SYNOPSIS
    Runs the same PowerShell script on all running Windows VMs in a resource group
    using Invoke-AzVMRunCommand -AsJob, and reports progress every N seconds.

.PARAMETER ResourceGroupName
    Resource group containing the VMs.

.PARAMETER ScriptPath
    Path (on the agent) to the PowerShell script to execute on each VM.

.PARAMETER PollIntervalSeconds
    How often to print the status of running jobs. Default 5.

.PARAMETER TimeoutMinutes
    Max time to wait for all jobs before failing. Default 95
    (Run Command itself times out after 90 minutes).

.PARAMETER FailOnStdErr
    Treat any output on the VM's StdErr stream as a failure.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $ResourceGroupName,

    [Parameter(Mandatory)]
    [string] $ScriptPath,

    [int] $PollIntervalSeconds = 5,

    [int] $TimeoutMinutes = 95,

    [switch] $FailOnStdErr
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ScriptPath)) {
    throw "Script not found: $ScriptPath"
}
$ScriptPath = (Resolve-Path -LiteralPath $ScriptPath).Path

# --- Discover VMs -----------------------------------------------------------
# -Status is needed to get PowerState; RunPowerShellScript only works on Windows.
$allVms = Get-AzVM -ResourceGroupName $ResourceGroupName -Status

$targetVms = $allVms | Where-Object {
    $_.StorageProfile.OsDisk.OsType -eq 'Windows' -and
    $_.PowerState -eq 'VM running'
}

$skipped = $allVms | Where-Object { $_.Name -notin $targetVms.Name }
foreach ($vm in $skipped) {
    Write-Host "##vso[task.logissue type=warning]Skipping $($vm.Name) (OS: $($vm.StorageProfile.OsDisk.OsType), state: $($vm.PowerState))"
}

if (-not $targetVms) {
    Write-Host "No running Windows VMs found in resource group '$ResourceGroupName'. Nothing to do."
    return
}

# --- Start jobs -------------------------------------------------------------
$jobs = @{}   # job Id -> VM name

foreach ($vm in $targetVms) {
    Write-Host "Starting Run Command on $($vm.Name)..."
    $job = Invoke-AzVMRunCommand `
        -ResourceGroupName $ResourceGroupName `
        -VMName $vm.Name `
        -CommandId 'RunPowerShellScript' `
        -ScriptPath $ScriptPath `
        -AsJob
    $jobs[$job.Id] = $vm.Name
}

# --- Poll -------------------------------------------------------------------
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$jobList  = Get-Job -Id @($jobs.Keys)

while ($true) {
    $running = $jobList | Where-Object { $_.State -in 'NotStarted', 'Running' }
    if (-not $running) { break }

    if ((Get-Date) -gt $deadline) {
        $names = ($running | ForEach-Object { $jobs[$_.Id] }) -join ', '
        Write-Host "##vso[task.logissue type=error]Timeout after $TimeoutMinutes minutes. Still running on: $names"
        $running | Stop-Job
        break
    }

    $names = ($running | ForEach-Object { $jobs[$_.Id] } | Sort-Object) -join ', '
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Run Command still running on the following VMs ($($running.Count)/$($jobList.Count)): $names"
    Start-Sleep -Seconds $PollIntervalSeconds
}

Write-Host "All Run Commands finished."

# --- Collect results --------------------------------------------------------
$failed = [System.Collections.Generic.List[string]]::new()

foreach ($job in ($jobList | Sort-Object { $jobs[$_.Id] })) {
    $vmName = $jobs[$job.Id]
    Write-Host "##[group]$vmName ($($job.State))"
    try {
        if ($job.State -ne 'Completed') {
            # Surface the job's error records
            $job.ChildJobs | ForEach-Object { $_.Error } | ForEach-Object { Write-Host $_ }
            Receive-Job -Job $job -ErrorAction Continue | Out-Null
            $failed.Add($vmName)
            continue
        }

        $result = Receive-Job -Job $job
        # For RunPowerShellScript, Value contains StdOut and StdErr entries
        $stdOut = ($result.Value | Where-Object Code -like '*StdOut*').Message
        $stdErr = ($result.Value | Where-Object Code -like '*StdErr*').Message

        Write-Host "--- StdOut ---"
        Write-Host $stdOut
        if ($stdErr) {
            Write-Host "--- StdErr ---"
            Write-Host $stdErr
            if ($FailOnStdErr) { $failed.Add($vmName) }
        }
    }
    finally {
        Write-Host "##[endgroup]"
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
}

if ($failed.Count -gt 0) {
    Write-Host "##vso[task.logissue type=error]Run Command failed on: $($failed -join ', ')"
    exit 1
}

Write-Host "Run Command succeeded on all $($jobList.Count) VMs."
