#Requires -Version 5.1
<#
.SYNOPSIS
    Registers the two DellFleet scheduled tasks. Idempotent; safe to re-run.

.DESCRIPTION
    Creates (or replaces) exactly two tasks, both as SYSTEM:

      DellFleet-Run     startup, logon, resume (TaskScheduler 108), power-source
                        change (Kernel-Power 105), and every 4 h with a 30 min
                        random delay -> Invoke-DcuUpdate.ps1 -Mode Worker
      DellFleet-Verify  startup + 2 min, and resume -> -Mode Verify

    Battery gates are explicitly disabled on both tasks: Windows task defaults
    refuse to start on battery and stop when the source changes, which silently
    disables the whole design (measured 2026-12-02).

    Also enables Microsoft-Windows-TaskScheduler/Operational, without which the
    resume trigger does not exist on the image.

    PowerShell 5.1 / ISE. ASCII only. Must run as Administrator.

.PARAMETER Root
    Folder containing Invoke-DcuUpdate.ps1. Defaults to this script's folder.

.PARAMETER Unregister
    Remove both tasks and exit. Used by bench cleanup.

.EXAMPLE
    .\Register-DcuTasks.ps1
    .\Register-DcuTasks.ps1 -Unregister
#>

[CmdletBinding()]
param(
    [string]$Root = '',
    [switch]$Unregister
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $PSScriptRoot }

$runTaskName    = 'DellFleet-Run'
$verifyTaskName = 'DellFleet-Verify'
$invokePath     = Join-Path $Root 'Invoke-DcuUpdate.ps1'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principalCheck = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principalCheck.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Host 'Register-DcuTasks.ps1 must run as Administrator.'
    exit 1
}

if ($Unregister) {
    foreach ($name in @($runTaskName, $verifyTaskName)) {
        try {
            Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
            Write-Host "Removed task $name"
        }
        catch {
            Write-Host "Task $name not present"
        }
    }
    exit 0
}

if (-not (Test-Path -Path $invokePath -PathType Leaf)) {
    Write-Host "Invoke-DcuUpdate.ps1 not found at $invokePath"
    exit 1
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -Path $psExe -PathType Leaf)) { $psExe = 'powershell.exe' }

# The tasks start under Task Scheduler, not under the process running this
# installer, so a Ninja script variable is gone by the time the worker reads it.
# Persist the scheduling knobs machine-wide or every device runs on the default.
foreach ($name in @('dcuWindowStart', 'dcuWindowEnd')) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if (-not [string]::IsNullOrWhiteSpace($value)) {
        $value = $value.Trim()
        [Environment]::SetEnvironmentVariable($name, $value, 'Machine')
        Write-Host "Persisted $name=$value (machine scope)"
    }
}

# --- Settings shared by both tasks --------------------------------------------
# A wedged dcu-cli must not silence the agent. With IgnoreNew, a run that never
# ends refuses every later trigger ("already running") and nothing reports it.
# Two hours is far above a normal run (minutes) and still bounded; two restarts
# recover a transient crash without waiting for the next 4-hourly fire.
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) `
    -RestartCount 2 `
    -RestartInterval (New-TimeSpan -Minutes 15)

$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

function New-DcuEventTrigger {
    param([string]$Subscription)
    $cimClass = Get-CimClass -ClassName 'MSFT_TaskEventTrigger' -Namespace 'Root/Microsoft/Windows/TaskScheduler'
    $trigger = New-CimInstance -CimClass $cimClass -ClientOnly
    $trigger.Enabled = $true
    $trigger.Subscription = $Subscription
    return $trigger
}

$resumeSubscription = '<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[Provider[@Name=''Microsoft-Windows-Kernel-Power''] and EventID=105]]</Select></Query></QueryList>'
$taskResumeSubscription = '<QueryList><Query Id="0" Path="Microsoft-Windows-TaskScheduler/Operational"><Select Path="Microsoft-Windows-TaskScheduler/Operational">*[System[EventID=108]]</Select></Query></QueryList>'

# --- DellFleet-Run -------------------------------------------------------------
$runAction = New-ScheduledTaskAction -Execute $psExe `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$invokePath`" -Mode Worker -Root `"$Root`""

$runTriggers = @()
$runTriggers += New-ScheduledTaskTrigger -AtStartup
$runTriggers += New-ScheduledTaskTrigger -AtLogOn
$runTriggers += (New-DcuEventTrigger -Subscription $resumeSubscription)
$runTriggers += (New-DcuEventTrigger -Subscription $taskResumeSubscription)

$repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 4)
try { $repeat.RandomDelay = 'PT30M' } catch { Write-Host 'Could not set RandomDelay; repeating trigger stays exact.' }
$runTriggers += $repeat

# A daily trigger at the window start (locked 2026-12-05): the 4-hourly tick
# alone can start up to ~4.5 h after the window opens, and on a host kept awake
# by the campaign baseline that is the difference between flashing tonight and
# tomorrow night. Reads the same dcuWindowStart the persistence block above
# wrote to Machine scope, so a tenant window set at install time lands here too.
$windowStartValue = [Environment]::GetEnvironmentVariable('dcuWindowStart')
if ([string]::IsNullOrWhiteSpace($windowStartValue)) { $windowStartValue = '19:00' }
try {
    $startSpan = [TimeSpan]::Parse($windowStartValue.Trim(), [Globalization.CultureInfo]::InvariantCulture)
    $runTriggers += New-ScheduledTaskTrigger -Daily -At ((Get-Date).Date.Add($startSpan))
    Write-Host "DellFleet-Run also fires daily at $windowStartValue (window open)."
}
catch {
    Write-Host "Could not parse dcuWindowStart '$windowStartValue'; no daily window-open trigger added."
}

Register-ScheduledTask -TaskName $runTaskName -Action $runAction -Trigger $runTriggers `
    -Settings $settings -Principal $principal -Force | Out-Null
Write-Host "Registered $runTaskName"

# --- DellFleet-Verify ----------------------------------------------------------
$verifyAction = New-ScheduledTaskAction -Execute $psExe `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$invokePath`" -Mode Verify -Root `"$Root`""

$verifyTriggers = @()
# The Worker fires on the same boot, and whoever takes the mutex first does the
# work. If the Worker wins, Verify logs "skipping this boot" and never retries,
# so a flash that did land stays unreconciled until the next reboot while every
# later run keeps reporting 3010. Two minutes lets the Worker's Staged branch
# return (it scans nothing) before Verify asks for the mutex.
$verifyBoot = New-ScheduledTaskTrigger -AtStartup
try { $verifyBoot.Delay = 'PT2M' }
catch { Write-Host 'Could not set Delay on DellFleet-Verify; it will race the Worker at boot.' }
$verifyTriggers += $verifyBoot
$verifyTriggers += (New-DcuEventTrigger -Subscription $resumeSubscription)
$verifyTriggers += (New-DcuEventTrigger -Subscription $taskResumeSubscription)

Register-ScheduledTask -TaskName $verifyTaskName -Action $verifyAction -Trigger $verifyTriggers `
    -Settings $settings -Principal $principal -Force | Out-Null
Write-Host "Registered $verifyTaskName"

# --- TaskScheduler operational log --------------------------------------------
try {
    & wevtutil sl 'Microsoft-Windows-TaskScheduler/Operational' /e:true | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Host 'Enabled TaskScheduler/Operational log' }
    else { Write-Host "wevtutil returned $LASTEXITCODE; enable the log manually if resume triggers do not fire" }
}
catch {
    Write-Host "Could not enable TaskScheduler/Operational: $($_.Exception.Message)"
}

Write-Host 'Done. Both tasks run as SYSTEM, battery gates off, 2 h execution limit, 2 restarts at 15 min.'
exit 0
