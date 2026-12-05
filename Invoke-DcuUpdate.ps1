#Requires -Version 5.1
<#
.SYNOPSIS
    Fleet entry point for Dell Command | Update on NinjaOne-managed laptops.

.DESCRIPTION
    One script, eight modes. The scheduled task does the work; NinjaOne only
    triggers and publishes (FLEET-DEPLOYMENT-PLAN.md section 8).

      Preflight     Read-only inventory as JSON. No state change.
      Worker        One update run: scan, choose one class, apply, record.
      Verify        Post-boot check of a staged firmware flash.
      Trigger       schtasks /run /tn DellFleet-Run, then waits for the run to
                    actually appear (a refusal caused by IgnoreNew is a
                    success: an instance is already doing the work).
      Publish       state.json -> four Ninja custom fields.
      NetworkApply  Operator-invoked apply of one held category (network or
                    storage) with the reconnect guard armed.
      AppSec        Operator/scheduled lane for Dell security advisories:
                    -updateType application -updateDeviceCategory security.
      Provision     Agent-launched: read the BIOS password from the Ninja
                    secure field, generate the encrypted pair and cache it for
                    the task-spawned Worker. -Clear removes the cache;
                    -ArmCampaign forces the campaign baseline and WU pause on
                    regardless of state.

    Exit codes: 0 current or deferred, 1 failed, 2 DCU missing, 3010 staged.

    The engine (dell-update.ps1) is the only BitLocker authority and is always
    invoked as a child process with -NoRestart. This wrapper never calls
    Suspend-BitLocker, Resume-BitLocker or -forcerecovery.

    PowerShell 5.1 / ISE. ASCII only. Set-StrictMode 3.0.
#>

[CmdletBinding()]
param(
    [ValidateSet('Preflight', 'Worker', 'Verify', 'Trigger', 'Publish', 'NetworkApply', 'AppSec', 'Provision')]
    [string]$Mode = 'Worker',

    [ValidateSet('network', 'storage')]
    [string]$Category = 'network',

    # Provision only: remove the stored credential instead of writing it.
    [switch]$Clear,

    # Provision only: force the campaign stay-awake baseline and WU pause on
    # regardless of state (the operator's "start a campaign now" verb).
    [switch]$ArmCampaign,

    [string]$Root = ''
)

$ErrorActionPreference = 'Stop'

if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $PSScriptRoot }

$commonPath = Join-Path $Root 'DCU-Common.ps1'
if (-not (Test-Path -Path $commonPath -PathType Leaf)) {
    Write-Host "DCU-Common.ps1 not found next to Invoke-DcuUpdate.ps1 ($commonPath)"
    exit 1
}
. $commonPath

Set-StrictMode -Version 3.0

$script:PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -Path $script:PsExe -PathType Leaf)) { $script:PsExe = 'powershell.exe' }

# Ninja custom fields (locked 2026-12-02)
$script:FieldResult  = 'DCULastRunResult'
$script:FieldReboot  = 'DCURebootRequired'
$script:FieldVersion = 'DCUInstalledVersion'
$script:FieldCard    = 'DCUStatusCard'

# ==============================================================================
# Report helpers
# ==============================================================================
function Get-DcuInstalledText {
    $dcu = Get-DcuInfo
    if (-not $dcu['CliPath']) { return 'not installed' }
    $version = [string]$dcu['Version']
    if ([string]::IsNullOrWhiteSpace($version)) { return 'installed (version unknown)' }
    return "$version ($($dcu['AppCode']))"
}

function Get-DcuRebootAgeText {
    param($State)
    if ($State['result'] -ne 'Staged') { return 'no' }
    $first = ConvertFrom-DcuUtcString ([string]$State['staged']['firstSeenUtc'])
    if ($null -eq $first) { return 'yes' }
    $age = (Get-Date).ToUniversalTime() - $first.ToUniversalTime()
    return "yes ($([int]$age.TotalHours) h)"
}

function Get-DcuDeferralText {
    param($State)
    if ($State['result'] -eq 'Deferred' -and $State['reason']) {
        return "deferred: $($State['reason'])"
    }
    if ($State['result'] -eq 'Failed') {
        $detail = [string]$State['detail']
        if ($detail -ne '') { return "FAILED: $($State['reason']) - $detail" }
        return "FAILED: $($State['reason'])"
    }
    if ($State['result'] -eq 'Staged') { return 'staged, reboot required' }
    return 'current'
}

function Invoke-DcuScan {
    param(
        [Parameter(Mandatory = $true)][string]$CliPath,
        [Parameter(Mandatory = $true)][string]$ReportDir,
        [Parameter(Mandatory = $true)][string]$LogPath
    )
    # Keep dcu-cli's own words. An exit code alone cannot say why a scan
    # refused, and a refusal is exactly the case that matters here.
    $out = @(& $CliPath /scan "-report=$ReportDir" "-outputlog=$LogPath" 2>&1)
    $code = $LASTEXITCODE
    $text = (@($out | ForEach-Object { [string]$_ }) -join ' ').Trim()
    if ($text.Length -gt 400) { $text = $text.Substring(0, 400) + '...' }
    Write-DcuLog "dcu-cli /scan exit $code (report dir $ReportDir)."
    if ($text -ne '') { Write-DcuLog "dcu-cli /scan output: $text" -Level WARN }
    return $code
}

function Test-DcuScanNetworkFailure {
    param([int]$Code)
    return (@(500, 502, 503, 1002, 301, 302) -contains $Code)
}

# ==============================================================================
# Preflight
# ==============================================================================
function Invoke-Preflight {
    $config = Get-DcuConfig
    $inv = Get-DcuInventory
    $report = @{
        collectedUtc  = ConvertTo-DcuUtcString (Get-Date)
        host          = $env:COMPUTERNAME
        runId         = $script:DcuRunId
        power         = $inv['Power']
        pendingReboot = $inv['PendingReboot']
        dcu           = $inv['Dcu']
        dcmsStatus    = $inv['DcmsStatus']
        smbiosVersion = $inv['SmbiosVersion']
        bitLocker     = $inv['BitLocker']
        networkKind   = $inv['NetworkKind']
        lidActionAc   = $inv['LidActionAc']
        lidActionDc   = $inv['LidActionDc']
        powerModes    = $inv['PowerModes']
        holdActive    = $inv['HoldActive']
        credentialSet = $inv['CredentialSet']
        credentialMode = $inv['CredentialMode']
        campaignPowerActive = (Test-DcuCampaignPowerActive)
        wuPauseActive  = (Test-DcuWuPauseActive)
        windowInside  = $inv['WindowInside']
        window        = "$($config['WindowStart'])-$($config['WindowEnd'])"
        policy        = @{
            biosMinBattery   = $config['BiosMinBattery']
            driverMinBattery = $config['DriverMinBattery']
            denyByClass      = $script:DcuDenyByClass
        }
        version       = @{
            script = $script:DcuScriptVersion
            policy = $script:DcuPolicyVersion
            schema = $script:DcuSchemaVersion
        }
    }
    $json = ConvertTo-Json -InputObject $report -Depth 8
    $path = Join-Path $script:DcuLogRoot "preflight-$($script:DcuRunStamp).json"
    Set-Content -Path $path -Value $json -Encoding ASCII
    Write-DcuLog "Preflight written to $path"
    Write-Output $json
    return 0
}

# ==============================================================================
# Worker
# ==============================================================================
function Invoke-Worker {
    $config = Get-DcuConfig
    $state  = Read-DcuState

    if (-not (Enter-DcuMutex)) {
        Write-DcuLog "Another run holds the mutex; deferring (Busy)." -Level WARN
        return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'Busy' -Mode 'Worker')
    }

    try {
        # Under the mutex, before any work: no other run can be writing logs, and
        # a laptop woken only by this trigger still gets its old artifacts pruned.
        Remove-DcuStaleLogFiles -Days $config['LogRetentionDays']

        # An incomplete credential pair is a configuration error, not something
        # to discover mid-flash: refuse before the scan, the BitLocker suspension
        # or any staging, and name the setting that is missing.
        $cred = Get-DcuPasswordMaterial -Config $config
        if ($cred.Mode -eq 'incomplete') {
            Write-DcuLog "BIOS credential incomplete: $($cred.Error)" -Level ERROR
            return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'CredentialIncomplete' -Detail $cred.Error -ExitCode 1 -Mode 'Worker')
        }

        # E3: a staged host never re-scans or re-stages. Refresh the hold and
        # keep reporting reboot-required.
        if ($state['result'] -eq 'Staged') {
            Write-DcuLog "Host is Staged; refreshing the sleep hold and waiting for the RMM reboot."
            $null = Set-DcuHoldExpiry -Minutes 90
            $state['holdArmed'] = $true
            $state['exitCode']  = 3010
            $state['lastRunUtc'] = ConvertTo-DcuUtcString (Get-Date)
            $state['runId'] = $script:DcuRunId
            $state['logPath'] = $script:DcuLogPath
            Save-DcuState -State $state
            return 3010
        }

        $inv = Get-DcuInventory

        # E2: a foreign pending reboot blocks only the firmware stage. The scan is
        # read-only and driver packages are safe to stage for any later boot;
        # deferring everything meant a host that never restarts got no Dell
        # updates at all, silently, every four hours.
        $pending = @($inv['PendingReboot'])
        $state['pendingReboot'] = $pending
        if ($pending.Count -gt 0) {
            Write-DcuLog "Host owes a reboot ($($pending -join ', ')); scans and drivers proceed, firmware will defer." -Level WARN
        }

        # E9: a clock that moved backwards makes the window meaningless.
        $lastRun = ConvertFrom-DcuUtcString ([string]$state['lastRunUtc'])
        if ($null -ne $lastRun -and (Get-Date).ToUniversalTime() -lt $lastRun.ToUniversalTime().AddMinutes(-5)) {
            Write-DcuLog "Clock is earlier than the last recorded run; deferring (ClockSkew)." -Level WARN
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'ClockSkew' -Mode 'Worker')
        }

        $power = $inv['Power']
        $state['power'] = $power
        $state['installed']['dcu'] = [string]$inv['Dcu']['Version']
        $state['installed']['appCode'] = [string]$inv['Dcu']['AppCode']
        $state['installed']['bios'] = [string]$inv['SmbiosVersion']
        $state['provenance']['dcuVersion'] = [string]$inv['Dcu']['Version']
        $enginePath = Join-Path $Root 'dell-update.ps1'
        if (Test-Path -Path $enginePath -PathType Leaf) {
            $state['provenance']['engineSha256'] = (Get-FileHash -Path $enginePath -Algorithm SHA256).Hash.ToLowerInvariant()
        }

        # DCU bootstrap (bundle-first; -NoDownload unless the tenant opts out).
        $dcu = $inv['Dcu']
        if (-not $dcu['CliPath']) {
            Write-DcuLog "dcu-cli.exe not found; running Install-DCU.ps1." -Level WARN
            $installer = Join-Path $Root 'Install-DCU.ps1'
            if (-not (Test-Path -Path $installer -PathType Leaf)) {
                return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'InstallerMissing' -Detail $installer -ExitCode 2 -Mode 'Worker')
            }
            $installLog = Join-Path $script:DcuLogRoot "install-$($script:DcuRunStamp).log"
            $installArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer, '-InstallSource', $Root, '-LogPath', $installLog)
            if ($config['InstallNoDownload']) { $installArgs += '-NoDownload' }
            & $script:PsExe @installArgs 2>$null | Out-Null
            Write-DcuLog "Install-DCU exit: $LASTEXITCODE (log $installLog)"
            $dcu = Get-DcuInfo
            if (-not $dcu['CliPath']) {
                return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'DcuMissing' -Detail 'Install-DCU did not produce dcu-cli.exe' -ExitCode 2 -Mode 'Worker')
            }
        }

        # E8: DCMS is required by dcu-cli. One start attempt, then defer.
        $svcBefore = Get-DcuServiceState
        if ($svcBefore -ne 'Running' -and $svcBefore -ne 'Absent') {
            Write-DcuLog "DCMS is $svcBefore; attempting one start." -Level WARN
            try { Start-Service -Name 'DellClientManagementService' -ErrorAction Stop; Start-Sleep -Seconds 10 } catch { }
            $svcBefore = Get-DcuServiceState
        }
        if ($svcBefore -ne 'Running' -and $svcBefore -ne 'Absent') {
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'DCMSDown' -Detail $svcBefore -Mode 'Worker')
        }

        if (-not (Test-DcuWindow -Start $config['WindowStart'] -End $config['WindowEnd'])) {
            # The daytime triggers still arm the campaign (locked 2026-12-05): a
            # host that owes firmware - or has never been scanned - keeps the
            # stay-awake baseline through the evening, so the window-open
            # trigger finds it on. Converged hosts stay released.
            $null = Enter-DcuCampaign -State $state -Config $config
            Write-DcuLog "Outside the local window ($($config['WindowStart'])-$($config['WindowEnd']))." -Level INFO
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'OutsideWindow' -Mode 'Worker')
        }

        # E6: never reuse a report directory.
        $reportDir = Join-Path $script:DcuLogRoot "scan-$($script:DcuRunStamp)"
        if (Test-Path -Path $reportDir) { Remove-Item -Path $reportDir -Recurse -Force -ErrorAction SilentlyContinue }
        $scanLog = Join-Path $script:DcuLogRoot "scan-$($script:DcuRunStamp).log"
        $scanExit = Invoke-DcuScan -CliPath ([string]$dcu['CliPath']) -ReportDir $reportDir -LogPath $scanLog

        $packages = @(Get-DcuPackageReport -ReportDir $reportDir)
        # Catalog as fetched by this scan: mtime of the report DCU wrote from it.
        $catalogXml = Join-Path $reportDir 'DCUApplicableUpdates.xml'
        if (Test-Path -Path $catalogXml -PathType Leaf) {
            $state['catalogDate'] = (Get-Item -Path $catalogXml).LastWriteTimeUtc.ToString('yyyy-MM-dd')
        }
        $armedFlash = $null
        if ($packages.Count -eq 0) {
            if (Test-DcuScanNetworkFailure -Code $scanExit) {
                return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'Network' -Detail "scan exit $scanExit" -Mode 'Worker')
            }
            $armedFlash = Get-DcuArmedFlash
            if ($null -ne $armedFlash) {
                # DCU refuses to scan while it owes a reboot for an armed capsule
                # (exit 5, no report). Reading that as "current" would call a
                # host healthy while a flash waits for any boot, so the armed
                # capsule is fed back in as the staged firmware package.
                Write-DcuLog "Scan refused (exit $scanExit) because a capsule is armed: $($armedFlash.Name) $($armedFlash.Target) ($($armedFlash.LogPath))." -Level WARN
                $packages = @([pscustomobject]@{
                        Name     = [string]$armedFlash.Name
                        Version  = [string]$armedFlash.Target
                        Class    = 'bios'
                        Category = 'bios'
                        Severity = 'critical'
                    })
            }
            else {
                # A scan that wrote no report proved nothing - killed, crashed,
                # or refused without an armed capsule. Publishing Current here,
                # and releasing the campaign on it, would send a host that still
                # owes firmware to sleep for the night as "healthy".
                if (-not (Test-Path -Path $catalogXml -PathType Leaf)) {
                    Write-DcuLog "Scan produced no report (exit $scanExit); deferring (ScanFailed) with the campaign still armed." -Level WARN
                    return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'ScanFailed' -Detail "dcu-cli /scan exit $scanExit; no report written" -Mode 'Worker')
                }
                Write-DcuLog "Scan produced no packages and no network signature (exit $scanExit); treating as current." -Level WARN
                $null = Exit-DcuCampaign
                return (Save-DcuOutcome -State $state -Result 'Current' -ExitCode 0 -Mode 'Worker')
            }
        }

        $plan = Get-DcuPlan -Packages $packages
        $firmware = @($plan['Firmware'])
        $drivers  = @($plan['Drivers'])
        $held     = @($plan['Held'])
        $state['held'] = Get-DcuHeldSummary -Packages $held

        # Campaign controls (locked 2026-12-05): firmware owed keeps the AC
        # stay-awake baseline and the WU pause in force; the first scan that
        # owes no firmware releases both. Drivers-only and held-only scans
        # belong to the second case.
        # The scan that found this firmware is the proof of debt, so it
        # overrides the state heuristic: a stale or false Current must not
        # keep the baseline and the WU pause released while a flash chain
        # runs without them.
        if ($firmware.Count -gt 0) {
            $null = Enter-DcuCampaign -State $state -Config $config -Force
        }
        else {
            $null = Exit-DcuCampaign
        }

        $onAc      = [bool]$power['OnAc']
        $hasBattery = [bool]$power['HasBattery']
        $batteryPct = $power['BatteryPercent']

        $biosReady = $true
        $biosReason = 'NoAC'
        if ($firmware.Count -gt 0) {
            if (-not $onAc) {
                $biosReady = $false
                $biosReason = 'NoAC'
            }
            elseif ($pending.Count -gt 0) {
                # E2, amended 2026-12-05: with the WU pause in force the run
                # takes the servicing reboot itself instead of deferring it
                # forever; the next boot's Worker continues the chain.
                $takeover = Invoke-DcuServicingReboot -State $state -Config $config
                if ($takeover -eq 'Issued') { return 0 }
                if ($takeover -eq 'Fail') {
                    return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'ServicingRebootLoop' -Detail 'servicing reboot budget for tonight exhausted and the host still owes one' -ExitCode 1 -Mode 'Worker')
                }
                $biosReady = $false
                $biosReason = 'RebootPending'
            }
            elseif ($hasBattery -and $null -ne $batteryPct -and [int]$batteryPct -lt [int]$config['BiosMinBattery']) {
                $biosReady = $false
                $biosReason = 'LowBattery'
            }
        }

        $severity = @($config['UpdateSeverity'] -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -ne '' })
        if ($severity.Count -eq 0) { $severity = @('critical', 'security') }
        $driverSeverity = @($config['DriverSeverity'] -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -ne '' })
        if ($driverSeverity.Count -eq 0) { $driverSeverity = @('critical', 'security') }

        if ($firmware.Count -gt 0 -and $biosReady) {
            return (Invoke-DcuFirmwareRun -State $state -Packages $firmware -Severity $severity -Config $config -Held $held -ArmedFlash $armedFlash)
        }
        if ($drivers.Count -gt 0) {
            return (Invoke-DcuDriverRun -State $state -Packages $drivers -Severity $driverSeverity -Config $config -BatteryPercent $batteryPct -HasBattery $hasBattery)
        }
        if ($firmware.Count -gt 0) {
            Write-DcuLog "Firmware is owed but not eligible ($biosReason)." -Level WARN
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason $biosReason -Mode 'Worker')
        }
        if ($held.Count -gt 0) {
            Write-DcuLog "Every outstanding package is in a held category; deferring (HeldByPolicy)." -Level WARN
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'HeldByPolicy' -Mode 'Worker')
        }
        return (Save-DcuOutcome -State $state -Result 'Current' -ExitCode 0 -Mode 'Worker')
    }
    finally {
        Exit-DcuMutex
    }
}

# ==============================================================================
# Campaign controls (locked 2026-12-05)
# ==============================================================================
# While firmware is owed the host keeps two temporary states: the AC stay-awake
# baseline (so the window-open trigger finds it on across nights) and the WU
# pause (so no WU activity can interrupt the install and no WU reboot can race
# ours). Both are idempotent. The first scan that owes no firmware releases
# both; the pause also lifts itself by expiry if that scan never runs. A host
# whose state still says Current stays released until its state changes or the
# operator passes -ArmCampaign.
function Enter-DcuCampaign {
    param($State, $Config, [switch]$Force)
    $owed = $false
    if ($Force) { $owed = $true }
    elseif ([string]::IsNullOrWhiteSpace([string]$State['lastRunUtc'])) { $owed = $true }
    elseif ([string]$State['result'] -ne 'Current') { $owed = $true }
    if (-not $owed) {
        Write-DcuLog 'Campaign: host is Current and scanned; baseline and WU pause stay released.'
        return $false
    }
    if ($Config['CampaignPower']) { $null = Save-DcuCampaignPower }
    $null = Set-DcuWuPause -Hours ([int]$Config['WuPauseHours'])
    Write-DcuLog 'Campaign: stay-awake baseline and WU pause ensured.'
    return $true
}

function Exit-DcuCampaign {
    if (-not ((Test-DcuCampaignPowerActive) -or (Test-DcuWuPauseActive))) { return $false }
    $null = Restore-DcuCampaignPower
    $null = Clear-DcuWuPause
    Write-DcuLog 'Campaign complete on this host: stay-awake baseline restored, WU pause cleared.' -Level SUCCESS
    return $true
}

# ==============================================================================
# Servicing reboot takeover (E2 amendment, locked 2026-12-05)
# ==============================================================================
# A genuine pending reboot used to defer the firmware lane forever on a laptop
# its user never restarts. With the WU pause in force the run can take that
# reboot itself, inside the window, on AC, and let the next boot's Worker
# continue the chain - bounded per night so a servicing loop escalates instead
# of cycling.
function Invoke-DcuServicingReboot {
    param($State, $Config)

    if (-not (Test-DcuWuPauseActive)) {
        $paused = Set-DcuWuPause -Hours ([int]$Config['WuPauseHours'])
        if (-not $paused) {
            Write-DcuLog 'Servicing reboot: WU pause could not be proven; deferring (RebootPending).' -Level ERROR
            return 'Defer'
        }
    }

    $max = [int]$Config['ServicingRebootMax']
    if ($max -lt 1) { $max = 1 }
    $tonight = (Get-Date).ToString('yyyy-MM-dd')
    $count = 0
    if ($null -ne $State['servicingReboot'] -and [string]$State['servicingReboot']['night'] -eq $tonight) {
        $count = [int]$State['servicingReboot']['count']
    }
    if ($count -ge $max) {
        Write-DcuLog "Servicing reboot: $count taken tonight and the host still owes one; escalating (ServicingRebootLoop)." -Level ERROR
        return 'Fail'
    }

    $State['servicingReboot'] = @{ night = $tonight; count = ($count + 1) }
    # State first, then the shutdown: /t 0 can kill this process before any
    # later write. A phantom count only escalates earlier; it never flashes.
    $null = Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'ServicingReboot' -Detail "servicing reboot taken by the fleet run (count $($count + 1)/$max tonight)" -Mode 'Worker'
    if (-not (Request-DcuRestart -Comment 'DellFleet: restarting to complete pending servicing before a firmware update')) {
        $State['servicingReboot']['count'] = $count
        Save-DcuState -State $State
        return 'Defer'
    }
    return 'Issued'
}

function Invoke-DcuFirmwareRun {
    param($State, [object[]]$Packages, [string[]]$Severity, $Config, [object[]]$Held = @(), $ArmedFlash = $null)

    # One channel per run. The pair rides on /applyUpdates and needs no
    # /configure step; plaintext goes through /configure. Resolving it here
    # also lets the exit-7 classifier tell "no credential" from "refused".
    $cred = Get-DcuPasswordMaterial -Config $Config
    $credArgs = $cred.Args
    # Record what this run supplied. Leaving an earlier 'provisioned' in place
    # made a run that carried no credential publish as credentialed, which is
    # the same false-current problem as a stale `applied` list.
    if ($cred.Mode -eq 'none' -or $cred.Mode -eq 'incomplete') {
        $State['biosPassword'] = 'absent'
    }
    else {
        $State['biosPassword'] = 'provisioned'
    }

    $allow = @(Get-DcuAllowList -Packages $Packages)
    if ($allow.Count -eq 0) {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'HeldByPolicy' -Class 'firmware' -Mode 'Worker')
    }

    # dcu-cli's -updateDeviceCategory vocabulary is (audio,video,network,storage,
    # input,chipset,others). Report categories such as BIOS and Firmware are not
    # valid there (exit 107), so those runs are selected by -updateType alone and
    # the category flag is omitted. Omission also removes the ability to exclude
    # a denied firmware category, so a held firmware package defers the class
    # rather than being swept in by the type filter.
    $heldFirmware = @($Held | Where-Object {
            $null -ne $_ -and (([string]$_.Class -eq 'bios') -or ([string]$_.Class -eq 'firmware'))
        })
    if ($heldFirmware.Count -gt 0) {
        $names = (@($heldFirmware | ForEach-Object { [string]$_.Name }) -join '; ')
        Write-DcuLog "Held firmware cannot be excluded by dcu-cli; deferring the firmware class: $names" -Level WARN
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'HeldByPolicy' -Detail $names -Class 'firmware' -Mode 'Worker')
    }
    $cliCategories = @('audio', 'video', 'network', 'storage', 'input', 'chipset', 'others')
    $passCategory = $true
    foreach ($c in $allow) {
        if ($cliCategories -notcontains $c) { $passCategory = $false }
    }

    # The flash chain is bounded at two attempts. A third stage is a ticket, not
    # another flash.
    $prior = 0
    if ([string]$State['staged']['target'] -ne '') { $prior = [int]$State['staged']['attempts'] }
    if ($prior -ge 2) {
        return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'FlashNotLanded' -Detail 'two flash attempts did not change SMBIOS' -ExitCode 1 -Class 'firmware' -Mode 'Worker')
    }

    # Staging is the irreversible act: once the DUP has run, any boot flashes
    # the capsule. So every precondition for the restart we are about to issue
    # is proven first, and a host is never left staged-but-unflashed.
    $powerNow = Get-DcuPowerState
    if (-not $powerNow['OnAc']) {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'NoAC' -Class 'firmware' -Mode 'Worker')
    }
    $pendingNow = @(Get-DcuPendingReboot)
    if ($pendingNow.Count -gt 0) {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'RebootPending' -Detail ($pendingNow -join ',') -Class 'firmware' -Mode 'Worker')
    }
    $blBlock = Get-DcuBitLockerFlashBlock -BitLockerState (Get-DcuBitLockerState)
    if ($blBlock -ne '') {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason $blBlock -Class 'firmware' -Mode 'Worker')
    }
    $remaining = Get-DcuWindowRemainingMinutes -Start $Config['WindowStart'] -End $Config['WindowEnd']
    if ($remaining -lt 10) {
        Write-DcuLog "Only $remaining min left in the window; a stage now would flash past the close." -Level WARN
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'WindowHeadroom' -Detail "$remaining min left" -Class 'firmware' -Mode 'Worker')
    }

    # Hold gate: prove the persistent hold BEFORE the flash is staged. A hold
    # that cannot be proven is not a hold, and a staged flash without one can
    # sleep before the reboot and never land.
    if (-not (Save-DcuHold -Minutes 90)) {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'HoldUnprovable' -Class 'firmware' -Mode 'Worker')
    }
    $State['holdArmed'] = $true

    Enter-DcuProcessHold
    $engineLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-firmware.log"
    try {
        $powerAfterHold = Get-DcuPowerState
        if (-not $powerAfterHold['OnAc']) {
            Write-DcuLog "AC vanished between the gate and the engine call; aborting before invoke." -Level ERROR
            $null = Restore-DcuHold
            $State['holdArmed'] = $false
            return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'NoAC' -Detail 'AC lost after gate' -Class 'firmware' -Mode 'Worker')
        }
        if ($null -ne $ArmedFlash) {
            # The capsule is already staged, so re-running the engine would only
            # download and stage it a second time. Every gate above has passed;
            # go straight to the restart that makes it flash now.
            Write-DcuLog "Capsule already armed by DCU ($($ArmedFlash.Name) $($ArmedFlash.Target)); not re-invoking the engine." -Level WARN
            $code = 3010
        }
        elseif ($passCategory) {
            $code = Invoke-DcuEngine -UpdateType @('bios', 'firmware') -UpdateSeverity $Severity -DeviceCategory $allow @credArgs -LogPath $engineLog
        }
        else {
            Write-DcuLog "Category filter omitted: ($($allow -join ',')) is not a dcu-cli -updateDeviceCategory value." -Level WARN
            $code = Invoke-DcuEngine -UpdateType @('bios', 'firmware') -UpdateSeverity $Severity @credArgs -LogPath $engineLog
        }
    }
    finally {
        Exit-DcuProcessHold
    }

    # A staged flash must never be recorded as a failure: state=Failed hides a
    # live capsule that the next boot would flash unobserved. The engine's own
    # log is the second proof of what happened.
    $stagedMarker = Find-DcuEngineMarker -LogPath $engineLog -Patterns @('Updates staged', 'Exit 3010')
    if ($code -eq 3010 -or $stagedMarker -ne '') {
        if ($code -ne 3010) {
            Write-DcuLog "Engine returned $code but its log proves the update was staged; recording Staged." -Level WARN
        }
        $target = ''
        foreach ($p in $Packages) {
            if ([string]$p.Class -eq 'bios') { $target = [string]$p.Version; break }
        }
        if ($target -eq '') { $target = Get-DcuSmbiosVersion }
        $firstSeen = [string]$State['staged']['firstSeenUtc']
        if ($firstSeen -eq '') { $firstSeen = ConvertTo-DcuUtcString (Get-Date) }
        $State['staged'] = @{
            target            = $target
            attempts          = $prior + 1
            firstSeenUtc      = $firstSeen
            rebootRequestedUtc = ConvertTo-DcuUtcString (Get-Date)
        }
        $State['applied'] = @($Packages | ForEach-Object { [string]$_.Name })
        # Persist Staged BEFORE the restart: shutdown /t 0 can kill this process
        # immediately, and Verify at the next boot only acts on result=Staged.
        $null = Save-DcuOutcome -State $State -Result 'Staged' -Detail ("attempt {0}" -f ($prior + 1)) -ExitCode 3010 -Class 'firmware' -Mode 'Worker'
        Write-DcuLog "Firmware staged (target $target, attempt $($prior + 1)); restarting now to flash inside the window." -Level SUCCESS
        if (Request-DcuRestart) {
            # Reboot authority for the staged flash belongs to this run: a
            # capsule that waits for a human is a flash at an arbitrary boot.
            return 3010
        }
        Write-DcuLog "CAPSULE STAGED BUT RESTART REFUSED: any boot now flashes. Retrying once." -Level ERROR
        Start-Sleep -Seconds 5
        if (Request-DcuRestart) {
            return (Save-DcuOutcome -State $State -Result 'Staged' -Detail 'restart issued on retry' -ExitCode 3010 -Class 'firmware' -Mode 'Worker')
        }
        return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'RebootFailed' -Detail 'capsule staged; both restart attempts refused' -ExitCode 1 -Class 'firmware' -Mode 'Worker')
    }

    # dcu-cli's UserActivityMonitor launches the DUP and aborts it when the
    # console or Windows Update is busy, then exits 0 with the install queued.
    # dell-update.ps1 turns that into exit 1, but the marker is checked before
    # the success branch so an older engine cannot report it as Current. Nothing
    # installed and nothing staged, so protection is resumed and the run defers.
    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('interrupted by DCU user-activity monitoring')) -ne '') {
        $null = Restore-DcuHold
        $State['holdArmed'] = $false
        Write-DcuLog "DCU aborted the install while the machine was in use; nothing was installed." -Level WARN
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'ActivityInterrupt' -Class 'firmware' -Mode 'Worker')
    }

    if ($code -eq 0) {
        $null = Restore-DcuHold
        $State['holdArmed'] = $false
        if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('No updates found')) -ne '') {
            $State['applied'] = @()
            return (Save-DcuOutcome -State $State -Result 'Current' -Detail 'no package matched the severity filter' -ExitCode 0 -Class 'firmware' -Mode 'Worker')
        }
        $State['applied'] = @($Packages | ForEach-Object { [string]$_.Name })
        return (Save-DcuOutcome -State $State -Result 'Current' -ExitCode 0 -Class 'firmware' -Mode 'Worker')
    }

    # Failure path. Restore the hold; the engine already resumed protection.
    $null = Restore-DcuHold
    $State['holdArmed'] = $false

    $powerAfter = Get-DcuPowerState
    if (-not $powerAfter['OnAc']) {
        Write-DcuLog "Firmware failed and AC is now absent; recording Deferred(NoAC) with an anomaly flag." -Level WARN
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'NoAC' -Detail "engine exit $code, AC lost" -Class 'firmware' -Mode 'Worker')
    }

    # dell-update.ps1 marks a refused BIOS apply explicitly, because dcu-cli
    # reports it as exit 1 "failed to install", not 7 (measured 2026-12-05 on
    # 5.7.2, BIOS 1.0.15, admin password set, no credential). The marker is
    # what carries the no-credential / rejected distinction.
    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('BIOS password missing')) -ne '') {
        $State['biosPassword'] = 'absent'
        Write-DcuLog "The update did not install: BIOS password required but no credential provisioned." -Level WARN
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'NeedsBiosPassword' -Class 'firmware' -Mode 'Worker')
    }
    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('BIOS password rejected')) -ne '') {
        $State['biosPassword'] = 'rejected'
        Write-DcuLog "The update did not install with the provisioned credential ($($cred.Mode))." -Level ERROR
        return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'BiosPasswordRejected' -ExitCode 1 -Class 'firmware' -Mode 'Worker')
    }

    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('exit 7')) -ne '') {
        if ($cred.Mode -eq 'none') {
            $State['biosPassword'] = 'absent'
            Write-DcuLog "BIOS refused the run: password required but no credential provisioned." -Level WARN
            return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'NeedsBiosPassword' -Class 'firmware' -Mode 'Worker')
        }
        $State['biosPassword'] = 'rejected'
        Write-DcuLog "BIOS rejected the provisioned credential ($($cred.Mode))." -Level ERROR
        return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'BiosPasswordRejected' -ExitCode 1 -Class 'firmware' -Mode 'Worker')
    }

    # The encrypted pair is decoded before the scan, so this is vault material
    # that is corrupt, stale or built from another key - not a wrong password.
    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('cannot be decoded')) -ne '') {
        $State['biosPassword'] = 'rejected'
        Write-DcuLog "The encrypted BIOS credential could not be decoded; regenerate the pair from the same key and password (engine exit $code)." -Level ERROR
        return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'CredentialUndecodable' -Detail 'dcu-cli exit 2501' -ExitCode 1 -Class 'firmware' -Mode 'Worker')
    }

    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('Unhandled exit code 5')) -ne '') {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'RebootPending' -Detail 'dcu-cli exit 5' -Class 'firmware' -Mode 'Worker')
    }

    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('Dell Client Management Service issue')) -ne '') {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'DCMSDown' -Detail "engine exit $code" -Class 'firmware' -Mode 'Worker')
    }

    return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'EngineError' -Detail "engine exit $code" -ExitCode 1 -Class 'firmware' -Mode 'Worker')
}

function Invoke-DcuDriverRun {
    param($State, [object[]]$Packages, [string[]]$Severity, $Config, $BatteryPercent, [bool]$HasBattery)

    $floor = [int]$Config['DriverMinBattery']
    if ($HasBattery -and $null -ne $BatteryPercent -and [int]$BatteryPercent -lt $floor) {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'LowBattery' -Detail "battery $BatteryPercent% < $floor%" -Class 'driver' -Mode 'Worker')
    }

    $allow = @(Get-DcuAllowList -Packages $Packages)
    if ($allow.Count -eq 0) {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'HeldByPolicy' -Class 'driver' -Mode 'Worker')
    }

    Enter-DcuProcessHold
    $engineLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-driver.log"
    try {
        $code = Invoke-DcuEngine -UpdateType @('driver') -UpdateSeverity $Severity -DeviceCategory $allow -LogPath $engineLog
    }
    finally {
        Exit-DcuProcessHold
    }

    # Checked before the success branch: dcu-cli exits 0 when UserActivityMonitor
    # aborts the install, and dell-update.ps1 turns that into exit 1 with this
    # marker. Either way nothing was installed, so the run defers.
    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('interrupted by DCU user-activity monitoring')) -ne '') {
        Write-DcuLog "DCU aborted the install while the machine was in use; nothing was installed." -Level WARN
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'ActivityInterrupt' -Class 'driver' -Mode 'Worker')
    }

    if ($code -eq 0 -or $code -eq 3010) {
        if ($code -eq 0 -and (Find-DcuEngineMarker -LogPath $engineLog -Patterns @('No updates found')) -ne '') {
            # dcu-cli exit 500 mapped to success: the severity filter selected
            # nothing, so the plan was never applied.
            $State['applied'] = @()
            return (Save-DcuOutcome -State $State -Result 'Current' -Detail 'no package matched the severity filter' -ExitCode 0 -Class 'driver' -Mode 'Worker')
        }
        $State['applied'] = @($Packages | ForEach-Object { [string]$_.Name })
        return (Save-DcuOutcome -State $State -Result 'Current' -ExitCode $code -Class 'driver' -Mode 'Worker')
    }

    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('exit 6')) -ne '') {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'Busy' -Detail 'dcu-cli exit 6' -Class 'driver' -Mode 'Worker')
    }
    if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('Dell Client Management Service issue')) -ne '') {
        return (Save-DcuOutcome -State $State -Result 'Deferred' -Reason 'DCMSDown' -Detail "engine exit $code" -Class 'driver' -Mode 'Worker')
    }
    return (Save-DcuOutcome -State $State -Result 'Failed' -Reason 'EngineError' -Detail "engine exit $code" -ExitCode 1 -Class 'driver' -Mode 'Worker')
}

# ==============================================================================
# Verify (post-boot)
# ==============================================================================
function Invoke-Verify {
    $state = Read-DcuState
    if ($state['result'] -ne 'Staged') {
        Write-DcuLog "Verify: nothing staged; no action."
        return 0
    }

    if (-not (Enter-DcuMutex)) {
        Write-DcuLog "Verify: another run holds the mutex; skipping this boot." -Level WARN
        return 0
    }

    try {
        $target  = [string]$state['staged']['target']
        $current = Get-DcuSmbiosVersion
        $matches = ($target -ne '' -and $current -ne '' -and $current.Trim() -ieq $target.Trim())

        if ($matches) {
            Write-DcuLog "Verify: SMBIOS $current matches staged target $target; flash landed." -Level SUCCESS
            $null = Restore-DcuHold
            $state['holdArmed'] = $false
            $state['result'] = 'Current'
            $state['reason'] = $null
            $state['detail'] = $null
            $state['exitCode'] = 0
            $state['staged'] = @{ target = ''; attempts = 0; firstSeenUtc = $null }
            $state['installed']['bios'] = $current

            if ((Get-DcuBitLockerState) -ne 'On') {
                Write-DcuLog "Verify: protection is not On after the flash boot; asking the engine to resume." -Level WARN
                $resumeLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-resume.log"
                $null = Invoke-DcuEngine -ResumeOnly -LogPath $resumeLog
            }
            return (Save-DcuOutcome -State $state -Result 'Current' -ExitCode 0 -Mode 'Verify')
        }

        $attempts = [int]$state['staged']['attempts']
        Write-DcuLog "Verify: SMBIOS $current does not match target $target (attempts $attempts)." -Level ERROR

        if ($attempts -lt 2) {
            # The boot consumed the capsule, so attempt 2 is a fresh stage - and
            # a stage only happens inside the window with this script owning the
            # restart. Re-seal protection now instead of leaving it suspended
            # across a business day, and let the next in-window run re-stage.
            $resumeLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-resume.log"
            $null = Invoke-DcuEngine -ResumeOnly -LogPath $resumeLog
            $null = Restore-DcuHold
            $state['holdArmed'] = $false
            Write-DcuLog "Verify: attempt 1 did not land; protection re-sealed, second stage deferred to the next in-window run." -Level WARN
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'FlashNotLanded' -Detail 'attempt 1 did not change SMBIOS; second stage pending' -Mode 'Verify')
        }

        # Chain exhausted. Resume protection, never retry the flash.
        $resumeLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-resume.log"
        $null = Invoke-DcuEngine -ResumeOnly -LogPath $resumeLog
        $null = Restore-DcuHold
        $state['holdArmed'] = $false
        $state['staged'] = @{ target = ''; attempts = 0; firstSeenUtc = $null }
        return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'FlashNotLanded' -Detail "SMBIOS $current, target $target, 2 attempts" -ExitCode 1 -Mode 'Verify')
    }
    finally {
        Exit-DcuMutex
    }
}

# ==============================================================================
# Trigger (Ninja-side: do nothing but hand the work to the task)
# ==============================================================================
function Invoke-Trigger {
    $taskName = 'DellFleet-Run'
    try { $before = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction Stop }
    catch {
        Write-DcuLog "Task $taskName is not registered; run Register-DcuTasks.ps1. ($($_.Exception.Message))" -Level ERROR
        return 1
    }
    $beforeRun = $before.LastRunTime
    $beforeTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($null -ne $beforeTask -and ([string]$beforeTask.State) -in @('Running', 'Queued')) {
        $state = Read-DcuJsonFile -Path $script:DcuStatePath
        $runId = ''
        if ($null -ne $state -and $state.ContainsKey('runId')) { $runId = [string]$state['runId'] }
        Write-DcuLog "DellFleet-Run is already running (runId $runId); nothing to trigger."
        return 0
    }

    & schtasks /run /tn $taskName 2>$null | Out-Null
    $code = $LASTEXITCODE

    # IgnoreNew refuses a second instance while one runs. That is the designed
    # answer, not a trigger failure: the running instance is doing this work.
    if ($code -ne 0) {
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($null -ne $task -and ([string]$task.State) -in @('Running', 'Queued')) {
            Write-DcuLog "DellFleet-Run is already running; the trigger was refused ($code) and the running instance keeps the work."
            return 0
        }
        Write-DcuLog "schtasks /run $taskName failed with exit $code." -Level ERROR
        return 1
    }

    # schtasks returns as soon as the scheduler accepts the request. Wait until the
    # run actually appears, so the RMM reports "started" instead of "probably".
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
        $running = ($null -ne $task -and ([string]$task.State) -in @('Running', 'Queued'))
        $advanced = ($null -ne $info -and $info.LastRunTime -ne $beforeRun)
        if ($running -or $advanced) {
            $state = Read-DcuJsonFile -Path $script:DcuStatePath
            $runId = ''
            if ($null -ne $state -and $state.ContainsKey('runId')) { $runId = [string]$state['runId'] }
            Write-DcuLog "DellFleet-Run started (runId $runId)."
            return 0
        }
    }
    Write-DcuLog "DellFleet-Run accepted the trigger but no run started within 20 s." -Level ERROR
    return 1
}

# ==============================================================================
# Publish (state.json -> Ninja custom fields)
# ==============================================================================
function Invoke-NinjaPropertySet {
    param([string]$Name, [string]$Value)
    if (-not (Get-Command 'Ninja-Property-Set' -ErrorAction SilentlyContinue)) {
        Write-DcuLog "Ninja-Property-Set absent; field '$Name' not updated. Value: $Value" -Level WARN
        return
    }
    $oldInfo = $InformationPreference
    $oldVerbose = $VerbosePreference
    try {
        $InformationPreference = 'SilentlyContinue'
        $VerbosePreference = 'SilentlyContinue'
        try { Ninja-Property-Set -Name $Name -Value $Value | Out-Null }
        catch { Ninja-Property-Set $Name $Value | Out-Null }
    }
    finally {
        $InformationPreference = $oldInfo
        $VerbosePreference = $oldVerbose
    }
}

function Invoke-NinjaPropertySetPiped {
    param([string]$Name, [string]$Html)
    $localCard = Join-Path $script:DcuLogRoot "status-card-$($script:DcuRunStamp).html"
    try { Set-Content -Path $localCard -Value $Html -Encoding ASCII } catch { }
    if (-not (Get-Command 'Ninja-Property-Set-Piped' -ErrorAction SilentlyContinue)) {
        Write-DcuLog "Ninja-Property-Set-Piped absent; card written to $localCard" -Level WARN
        return
    }
    $oldInfo = $InformationPreference
    $oldVerbose = $VerbosePreference
    try {
        $InformationPreference = 'SilentlyContinue'
        $VerbosePreference = 'SilentlyContinue'
        $Html | Ninja-Property-Set-Piped -Name $Name
    }
    finally {
        $InformationPreference = $oldInfo
        $VerbosePreference = $oldVerbose
    }
}

function Escape-DcuHtml {
    param([string]$Text)
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Build-DcuStatusCard {
    param([string]$Installed, [string]$Result, [string]$Reboot, [string]$Password, [object[]]$Held, [string]$LogPath)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('<div class="card flex-grow-1" style="background: #ffffff; border-radius: 10px; margin: 0 8px;">')
    $lines.Add('<div class="card-title-box"><div class="card-title">Dell DCU Update</div></div>')
    $lines.Add('<div class="card-body"><p class="card-text">')
    $lines.Add('<b>Installed version:</b> ' + (Escape-DcuHtml $Installed) + '<br />')
    $lines.Add('<b>Last run:</b> ' + (Escape-DcuHtml $Result) + '<br />')
    $lines.Add('<b>Reboot required:</b> ' + (Escape-DcuHtml $Reboot) + '<br />')
    $lines.Add('<b>BIOS password:</b> ' + (Escape-DcuHtml $Password) + '<br />')
    if ($null -ne $Held -and @($Held).Count -gt 0) {
        foreach ($h in @($Held)) {
            $line = "Held: $($h['name']) ($($h['category']), $($h['severity']))"
            $lines.Add('<b>Held package:</b> ' + (Escape-DcuHtml $line) + '<br />')
        }
    }
    $lines.Add('<b>Run log:</b> ' + (Escape-DcuHtml $LogPath))
    $lines.Add('</p></div></div>')
    return ($lines -join '')
}

function Invoke-Publish {
    $state = Read-DcuState
    $installed = Get-DcuInstalledText
    $result = Get-DcuDeferralText -State $state
    $reboot = Get-DcuRebootAgeText -State $state
    $password = [string]$state['biosPassword']
    if ($password -eq '') { $password = 'absent' }

    Invoke-NinjaPropertySet -Name $script:FieldResult  -Value $result
    Invoke-NinjaPropertySet -Name $script:FieldReboot  -Value $(if ($state['exitCode'] -eq 3010) { 'yes' } else { 'no' })
    Invoke-NinjaPropertySet -Name $script:FieldVersion -Value $installed

    $card = Build-DcuStatusCard -Installed $installed -Result $result -Reboot $reboot -Password $password -Held @($state['held']) -LogPath ([string]$state['logPath'])
    Invoke-NinjaPropertySetPiped -Name $script:FieldCard -Html $card

    Write-DcuLog "Publish: version='$installed' result='$result' reboot='$reboot' password='$password'"
    return 0
}

# ==============================================================================
# NetworkApply (assisted lane: one held category, operator-invoked)
# ==============================================================================
function Invoke-NetworkApply {
    if (-not (Test-DcuAdmin)) {
        Write-DcuLog "NetworkApply must run as Administrator." -Level ERROR
        return 1
    }
    $config = Get-DcuConfig
    $state  = Read-DcuState

    if (-not (Enter-DcuMutex)) {
        return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'Busy' -Mode 'NetworkApply')
    }

    try {
        $inv = Get-DcuInventory
        if (-not [bool]$inv['Power']['OnAc']) {
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'NoAC' -Mode 'NetworkApply')
        }
        if (-not (Test-DcuWindow -Start $config['WindowStart'] -End $config['WindowEnd'])) {
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'OutsideWindow' -Mode 'NetworkApply')
        }

        $dcu = $inv['Dcu']
        if (-not $dcu['CliPath']) {
            return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'DcuMissing' -ExitCode 2 -Mode 'NetworkApply')
        }

        $wifi = ($inv['NetworkKind'] -eq 'wifi')
        $profile = $null
        if ($wifi) {
            $profile = Get-DcuWlanProfileName -Configured $config['WifiProfile']
            if ($profile) {
                $null = Set-DcuWlanAutoConnect -Profile $profile
            }
            else {
                Write-DcuLog "No WLAN profile discovered; the guard can only restart WlanSvc." -Level WARN
            }
        }

        $severity = @($config['DriverSeverity'] -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -ne '' })
        if ($severity.Count -eq 0) { $severity = @('critical', 'security') }

        Enter-DcuProcessHold
        $engineLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-$Category.log"
        try {
            $code = Invoke-DcuEngine -UpdateType @('driver') -UpdateSeverity $severity -DeviceCategory @($Category) -LogPath $engineLog
        }
        finally {
            Exit-DcuProcessHold
        }

        if ($wifi) {
            $null = Restart-DcuWlanService
            if ($config['ProbeHost'] -ne '') {
                Start-Sleep -Seconds 15
                if (Test-DcuTcp -Target $config['ProbeHost'] -Port ([int]$config['ProbePort'])) {
                    Write-DcuLog "Post-apply probe reached $($config['ProbeHost']):$($config['ProbePort'])." -Level SUCCESS
                }
                else {
                    Write-DcuLog "Post-apply probe FAILED for $($config['ProbeHost']):$($config['ProbePort'])." -Level ERROR
                    return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'NetworkUnreachable' -Detail "engine exit $code" -ExitCode 1 -Class $Category -Mode 'NetworkApply')
                }
            }
        }

        if ($code -eq 0 -or $code -eq 3010) {
            return (Save-DcuOutcome -State $state -Result 'Current' -ExitCode $code -Class $Category -Mode 'NetworkApply')
        }
        return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'EngineError' -Detail "engine exit $code" -ExitCode 1 -Class $Category -Mode 'NetworkApply')
    }
    finally {
        Exit-DcuMutex
    }
}

# ==============================================================================
# AppSec (security advisory lane: type=application, category=security)
# ==============================================================================
function Invoke-AppSec {
    $state = Read-DcuState
    $config = Get-DcuConfig

    if (-not (Enter-DcuMutex)) {
        return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'Busy' -Mode 'AppSec')
    }

    try {
        $inv = Get-DcuInventory
        if (-not (Test-DcuWindow -Start $config['WindowStart'] -End $config['WindowEnd'])) {
            Write-DcuLog "Outside the local window ($($config['WindowStart'])-$($config['WindowEnd']))." -Level INFO
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'OutsideWindow' -Mode 'AppSec')
        }

        $dcu = $inv['Dcu']
        if (-not $dcu['CliPath']) {
            return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'DcuMissing' -ExitCode 2 -Mode 'AppSec')
        }

        # Never reuse a report directory (same rule as Worker).
        $reportDir = Join-Path $script:DcuLogRoot "scan-appsec-$($script:DcuRunStamp)"
        if (Test-Path -Path $reportDir) { Remove-Item -Path $reportDir -Recurse -Force -ErrorAction SilentlyContinue }
        $scanLog = Join-Path $script:DcuLogRoot "scan-appsec-$($script:DcuRunStamp).log"
        $scanExit = Invoke-DcuScan -CliPath ([string]$dcu['CliPath']) -ReportDir $reportDir -LogPath $scanLog

        $packages = @(Get-DcuPackageReport -ReportDir $reportDir)
        if ($packages.Count -eq 0) {
            if (Test-DcuScanNetworkFailure -Code $scanExit) {
                return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'Network' -Detail "scan exit $scanExit" -Mode 'AppSec')
            }
            return (Save-DcuOutcome -State $state -Result 'Current' -Detail 'scan produced no packages' -ExitCode 0 -Class 'application' -Mode 'AppSec')
        }

        $apps = @($packages | Where-Object { [string]$_.Class -eq 'application' -and [string]$_.Category -eq 'security' })
        if ($apps.Count -eq 0) {
            return (Save-DcuOutcome -State $state -Result 'Current' -Detail 'no security applications' -ExitCode 0 -Class 'application' -Mode 'AppSec')
        }

        $severity = @($config['UpdateSeverity'] -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -ne '' })
        if ($severity.Count -eq 0) { $severity = @('critical', 'security') }

        Enter-DcuProcessHold
        $engineLog = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp)-appsec.log"
        try {
            # dcu-cli has no "security" device category (accepted values are
            # audio,video,network,storage,input,chipset,others), so the lane
            # selects with -updateType application and severity. The scan-side
            # filter above only decides whether there is anything to apply.
            $code = Invoke-DcuEngine -UpdateType @('application') -UpdateSeverity $severity -LogPath $engineLog
        }
        finally {
            Exit-DcuProcessHold
        }

        # Same guard as the driver class: UserActivityMonitor can abort an
        # application install and still leave dcu-cli at exit 0.
        if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('interrupted by DCU user-activity monitoring')) -ne '') {
            Write-DcuLog "DCU aborted the install while the machine was in use; nothing was installed." -Level WARN
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'ActivityInterrupt' -Class 'application' -Mode 'AppSec')
        }

        if ($code -eq 0 -or $code -eq 3010) {
            if ($code -eq 0 -and (Find-DcuEngineMarker -LogPath $engineLog -Patterns @('No updates found')) -ne '') {
                # exit 500 mapped to success: the severity filter selected nothing.
                $state['applied'] = @()
                return (Save-DcuOutcome -State $state -Result 'Current' -Detail 'no package matched the severity filter' -ExitCode 0 -Class 'application' -Mode 'AppSec')
            }
            $state['applied'] = @($apps | ForEach-Object { [string]$_.Name })
            return (Save-DcuOutcome -State $state -Result 'Current' -ExitCode $code -Class 'application' -Mode 'AppSec')
        }

        if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('exit 6')) -ne '') {
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'Busy' -Detail 'dcu-cli exit 6' -Class 'application' -Mode 'AppSec')
        }
        if ((Find-DcuEngineMarker -LogPath $engineLog -Patterns @('Dell Client Management Service issue')) -ne '') {
            return (Save-DcuOutcome -State $state -Result 'Deferred' -Reason 'DCMSDown' -Detail "engine exit $code" -Class 'application' -Mode 'AppSec')
        }
        return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'EngineError' -Detail "engine exit $code" -ExitCode 1 -Class 'application' -Mode 'AppSec')
    }
    finally {
        Exit-DcuMutex
    }
}

# ==============================================================================
# Provision (agent-launched: cache the encrypted BIOS credential for the task)
# ==============================================================================
function Get-DcuFieldPassword {
    param([string]$FieldName = 'dellBiosPassword')
    # A Secure Custom Field is the source of truth, and Ninja-Property-Get only
    # exists inside an agent-launched session - which is where this mode runs.
    # The plain dcuBiosPassword variable is the fallback, so a tenant that has
    # not created the field yet (and the bench, which has no agent) can drive
    # the same path.
    if (Get-Command 'Ninja-Property-Get' -ErrorAction SilentlyContinue) {
        try {
            $value = Ninja-Property-Get -Name $FieldName
            if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value)) {
                return @{ Mode = 'value'; Value = ([string]$value).Trim(); Source = "field:$FieldName" }
            }
        }
        catch {
            # A read failure must never be read as "the tenant removed the
            # password", or a transient agent error would delete a working
            # credential and block every later firmware run.
            return @{ Mode = 'unavailable'; Error = "Ninja-Property-Get '$FieldName' failed: $($_.Exception.Message)" }
        }
    }
    $fromEnv = Get-DcuSetting -Name 'dcuBiosPassword' -Default ''
    if ($fromEnv -ne '') {
        return @{ Mode = 'value'; Value = $fromEnv; Source = 'env:dcuBiosPassword' }
    }
    return @{ Mode = 'empty'; Source = 'none' }
}

function Invoke-Provision {
    param([switch]$Clear, [switch]$ArmCampaign)

    $config = Get-DcuConfig
    $state  = Read-DcuState

    if (-not (Enter-DcuMutex)) {
        Write-DcuLog "Provision: another run holds the mutex; the stored credential stays as it is until the next agent contact." -Level WARN
        return 0
    }

    try {
        if ($Clear) {
            $removed = Remove-DcuBiosSecret
            $state['biosPassword'] = 'absent'
            $state['provenance']['runId'] = $script:DcuRunId
            Save-DcuState -State $state
            if (-not $removed) {
                Write-DcuLog "Provision -Clear: no stored BIOS credential was present." -Level WARN
            }
            return 0
        }

        # Campaign controls ride on every agent contact (locked 2026-12-05):
        # Provision runs during business hours, so this is where the stay-awake
        # baseline and the WU pause are ensured for the coming night. Idempotent;
        # -ArmCampaign forces them on regardless of state.
        $null = Enter-DcuCampaign -State $state -Config $config -Force:$ArmCampaign

        $source = Get-DcuFieldPassword -FieldName ([string]$config['BiosPasswordField'])
        if ($source.Mode -eq 'unavailable') {
            Write-DcuLog "Provision: credential source unavailable: $($source.Error)" -Level ERROR
            return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'CredentialSourceUnavailable' -Detail $source.Error -ExitCode 1 -Mode 'Provision')
        }
        if ($source.Mode -eq 'empty') {
            # Nothing configured anywhere: the operator removed the password,
            # so a cached pair would authorize a flash with it after the fact.
            $removed = Remove-DcuBiosSecret
            $state['biosPassword'] = 'absent'
            $state['provenance']['runId'] = $script:DcuRunId
            Save-DcuState -State $state
            Write-DcuLog "Provision: no BIOS password configured; stored credential $(if ($removed) { 'removed' } else { 'already absent' })." -Level SUCCESS
            return 0
        }

        $dcu = Get-DcuInfo
        if (-not $dcu['CliPath']) {
            return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'DcuMissing' -Detail 'dcu-cli.exe not found; cannot generate the encrypted pair' -ExitCode 2 -Mode 'Provision')
        }

        # Reuse the key already on disk so a password rotation changes only the
        # blob; the pair is regenerated from the current password either way.
        $key = ''
        $existing = Get-DcuStoredBiosSecret
        if ($null -ne $existing) { $key = [string]$existing['EncryptionKey'] }
        if ([string]::IsNullOrWhiteSpace($key)) { $key = New-DcuEncryptionKey }

        $blob = New-DcuEncryptedPasswordBlob -CliPath ([string]$dcu['CliPath']) -EncryptionKey $key -PlainPassword $source.Value
        if ([string]::IsNullOrWhiteSpace($blob)) {
            # The old blob, if any, is still in place and still valid for the
            # previous password; replacing it with nothing would only lose the
            # working credential.
            return (Save-DcuOutcome -State $state -Result 'Failed' -Reason 'CredentialGenerate' -Detail "dcu-cli /generateencryptedpassword from $($source.Source)" -ExitCode 1 -Mode 'Provision')
        }
        Save-DcuBiosSecret -EncryptionKey $key -EncryptedPassword $blob

        # Only the credential fact changes: result/reason/exitCode describe the
        # last update run, and a provision is not one. The next Worker run
        # re-evaluates any credential failure that is still published.
        $state['biosPassword'] = 'provisioned'
        $state['provenance']['runId'] = $script:DcuRunId
        Save-DcuState -State $state
        Write-DcuLog "Provision: encrypted BIOS credential refreshed from $($source.Source) (blob length $($blob.Length))." -Level SUCCESS
        return 0
    }
    finally {
        Exit-DcuMutex
    }
}

# ==============================================================================
# Main
# ==============================================================================
Write-DcuLog "=== Invoke-DcuUpdate mode=$Mode runId=$script:DcuRunId ==="
Write-DcuLog "Root=$Root Log=$script:DcuLogPath"

if ($Mode -ne 'Preflight' -and $Mode -ne 'Publish' -and $Mode -ne 'Trigger') {
    if (-not (Test-DcuAdmin)) {
        Write-DcuLog "Mode $Mode requires Administrator." -Level ERROR
        exit 1
    }
}

switch ($Mode) {
    'Preflight'    { exit (Invoke-Preflight) }
    'Worker'       { exit (Invoke-Worker) }
    'Verify'       { exit (Invoke-Verify) }
    'Trigger'      { exit (Invoke-Trigger) }
    'Publish'      { exit (Invoke-Publish) }
    'NetworkApply' { exit (Invoke-NetworkApply) }
    'AppSec'       { exit (Invoke-AppSec) }
    'Provision'    { exit (Invoke-Provision -Clear:$Clear -ArmCampaign:$ArmCampaign) }
}
