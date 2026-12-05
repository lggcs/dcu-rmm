#Requires -Version 5.1
<#
.SYNOPSIS
    Shared helpers for the DCU-RMM fleet scripts. Dot-source only.

.DESCRIPTION
    One place for: logging, state read/write, the power and pending-reboot
    probes, the evening window, the sleep hold (in-process + persistent), the
    single-runner mutex, the DCU report parser, the category allow-list, the
    stored BIOS credential (DPAPI cache) and the engine invocation.

    PowerShell 5.1 / ISE. ASCII only. Set-StrictMode 3.0.

    Design rules this file implements (FLEET-DEPLOYMENT-PLAN.md):
      - state.json is the single source of truth, written atomically;
      - side effect first, then state, so a crash leaves an orphan the next run
        repairs rather than a phantom lock-out;
      - no epoch arithmetic (PS 5.1 %s is timezone-broken);
      - the mutex is taken before any hold or state mutation.
#>

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# --- Identity / versions -------------------------------------------------------
$script:DcuScriptVersion = '1.1.0'
$script:DcuPolicyVersion = '2026-12-04.3'
$script:DcuSchemaVersion = 1

if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:DcuScriptRoot = $PSScriptRoot

# --- Paths ---------------------------------------------------------------------
$script:DcuRoot      = Join-Path $env:ProgramData 'DellFleet'
$script:DcuStatePath = Join-Path $script:DcuRoot 'state.json'
$script:DcuHoldPath  = Join-Path $script:DcuRoot 'hold.json'
$script:DcuCampaignPowerPath = Join-Path $script:DcuRoot 'power-campaign.json'
$script:DcuLogRoot   = Join-Path $env:SystemDrive 'Temp\DellUpdateLogs'
$script:DcuRunStamp  = (Get-Date).ToString('yyyyMMdd-HHmmss')
$script:DcuRunId     = ([guid]::NewGuid().ToString('n')).Substring(0, 12)
$script:DcuLogPath   = Join-Path $script:DcuLogRoot "dcu-rmm-$($script:DcuRunStamp)-$($script:DcuRunId).log"
$script:DcuMutexName = 'Global\DellFleet-Apply'
$script:DcuMutex     = $null

foreach ($dir in @($script:DcuRoot, $script:DcuLogRoot)) {
    if (-not (Test-Path -Path $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

# --- Policy constants ----------------------------------------------------------
# Held categories per apply class. dcu-cli has no per-package exclude, so this
# map is the whole exclusion policy: a category listed here never enters an
# unattended allow-list. network: the Intel 8260 field incident. storage
# (driver class only): a boot-critical RST/RAID/AHCI swap has no remote repair.
$script:DcuDenyByClass = @{
    'firmware' = @('network')
    'driver'   = @('network', 'storage')
}

# Power scheme GUIDs (documented Windows settings, stable since Vista).
$script:DcuSubSleep   = '238c9fa8-0aad-41ed-83f4-97be242c8f20'
$script:DcuStandby    = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'
$script:DcuHibernate  = '9d7815a6-7ee4-497e-8888-515a05f02364'
$script:DcuSubDisk    = '0012ee47-9041-4b5d-9b77-535fba8b1442'
$script:DcuDiskIdle   = '6738e2c4-e8a5-4a42-b16a-e040e769756e'
$script:DcuSubButtons = '4f971e89-eebd-4455-a8de-9e59040e7347'
$script:DcuLidAction  = '5ca83367-6e45-459f-a27b-476b1d01c936'

# ==============================================================================
# Logging
# ==============================================================================
function Write-DcuLog {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS')][string]$Level = 'INFO'
    )
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$stamp] [$Level] $Message"
    try {
        Add-Content -Path $script:DcuLogPath -Value $line -Encoding ASCII -ErrorAction SilentlyContinue
    }
    catch { }
    switch ($Level) {
        'ERROR'   { Write-Host $line -ForegroundColor Red }
        'WARN'    { Write-Host $line -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $line -ForegroundColor Green }
        default   { Write-Host $line }
    }
}

function Remove-DcuStaleLogFiles {
    param([int]$Days = 14)
    # A run every four hours plus a scan report per run adds up over a year on a
    # laptop nobody visits. Prune on the Worker path (once per run, under the
    # mutex), never inside Ninja's Publish/Trigger calls.
    if ($Days -le 0) { return }
    $cutoff = (Get-Date).AddDays(-$Days)
    $keep = @($script:DcuLogPath)
    $state = Read-DcuJsonFile -Path $script:DcuStatePath
    if ($null -ne $state -and $state.ContainsKey('logPath')) {
        # The log an alert is pointing at outlives the retention window: an
        # operator following state.json must not find the file already gone.
        $stateLog = [string]$state['logPath']
        if (-not [string]::IsNullOrWhiteSpace($stateLog)) { $keep += $stateLog }
    }
    $removed = 0
    foreach ($pattern in @('dcu-rmm-*.log', 'engine-*.log', 'DCU-CLI-*.log', 'preflight-*.json')) {
        foreach ($file in @(Get-ChildItem -LiteralPath $script:DcuLogRoot -Filter $pattern -File -ErrorAction SilentlyContinue)) {
            if ($file.LastWriteTime -ge $cutoff) { continue }
            if ($keep -contains $file.FullName) { continue }
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
            $removed++
        }
    }
    foreach ($dir in @(Get-ChildItem -LiteralPath $script:DcuLogRoot -Filter 'scan-*' -Directory -ErrorAction SilentlyContinue)) {
        if ($dir.LastWriteTime -ge $cutoff) { continue }
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue
        $removed++
    }
    if ($removed -gt 0) {
        Write-DcuLog "Pruned $removed log artifact(s) older than $Days day(s) from $($script:DcuLogRoot)."
    }
}

function Get-PropertySafe {
    param(
        [Parameter(Mandatory = $true, Position = 0)]$Object,
        [Parameter(Mandatory = $true, Position = 1)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    if ($prop) { return $prop.Value }
    return $null
}

function Test-DcuAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
}

# ==============================================================================
# Config (Ninja script variables arrive as environment variables)
# ==============================================================================
function Get-DcuSetting {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Default = ''
    )
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) { return $Default }
    return $value.Trim()
}

function Get-DcuConfig {
    return @{
        WindowStart       = Get-DcuSetting -Name 'dcuWindowStart'       -Default '19:00'
        WindowEnd         = Get-DcuSetting -Name 'dcuWindowEnd'         -Default '05:59'
        BiosMinBattery    = [int](Get-DcuSetting -Name 'dcuBiosMinBattery'   -Default '30')
        DriverMinBattery  = [int](Get-DcuSetting -Name 'dcuDriverMinBattery' -Default '20')
        BiosPassword      = Get-DcuSetting -Name 'dcuBiosPassword'      -Default ''
        BiosPasswordField = Get-DcuSetting -Name 'dcuBiosPasswordField' -Default 'dellBiosPassword'
        EncryptionKey     = Get-DcuSetting -Name 'dcuEncryptionKey'     -Default ''
        EncryptedPassword = Get-DcuSetting -Name 'dcuEncryptedPassword' -Default ''
        EncryptedPasswordFile = Get-DcuSetting -Name 'dcuEncryptedPasswordFile' -Default ''
        UpdateSeverity    = Get-DcuSetting -Name 'dcuUpdateSeverity'    -Default 'critical,security'
        DriverSeverity    = Get-DcuSetting -Name 'dcuDriverSeverity'    -Default 'critical,security,recommended'
        AllowReboot       = ((Get-DcuSetting -Name 'dcuAllowReboot' -Default 'no') -in @('yes', 'true', '1'))
        WifiProfile       = Get-DcuSetting -Name 'dcuWifiProfile'       -Default ''
        ProbeHost         = Get-DcuSetting -Name 'dcuProbeHost'         -Default ''
        ProbePort         = [int](Get-DcuSetting -Name 'dcuProbePort'   -Default '443')
        InstallNoDownload = ((Get-DcuSetting -Name 'dcuInstallNoDownload' -Default 'yes') -in @('yes', 'true', '1'))
        LogRetentionDays  = [int](Get-DcuSetting -Name 'dcuLogRetentionDays' -Default '14')
        # Campaign controls (locked 2026-12-05). The defaults are the locked
        # decisions; tenants change them through the same env-var surface.
        CampaignPower      = ((Get-DcuSetting -Name 'dcuCampaignPower'      -Default 'yes') -in @('yes', 'true', '1'))
        WuPauseHours       = [int](Get-DcuSetting -Name 'dcuWuPauseHours'       -Default '72')
        ServicingRebootMax = [int](Get-DcuSetting -Name 'dcuServicingRebootMax' -Default '2')
    }
}

# ==============================================================================
# Time helpers (local time only; no epoch conversion)
# ==============================================================================
function ConvertTo-DcuUtcString {
    param([datetime]$Value)
    return $Value.ToUniversalTime().ToString('o')
}

function ConvertFrom-DcuUtcString {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    try {
        return [datetime]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
    }
    catch { return $null }
}

function Test-DcuWindow {
    param([string]$Start = '19:00', [string]$End = '05:59')
    try {
        $from = [TimeSpan]::Parse($Start, [Globalization.CultureInfo]::InvariantCulture)
        $to   = [TimeSpan]::Parse($End,   [Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        # Fail closed. An unparseable tenant value used to read as "inside",
        # which would let a BIOS flash run at noon; refusing the run surfaces
        # the bad value in state.json (Deferred/OutsideWindow) instead.
        Write-DcuLog "Window '$Start-$End' is not parseable; refusing to run (OutsideWindow)." -Level ERROR
        return $false
    }
    $now = (Get-Date).TimeOfDay
    if ($from -eq $to) { return $true }
    if ($from -lt $to) { return ($now -ge $from -and $now -le $to) }
    return ($now -ge $from -or $now -le $to)
}

function Get-DcuWindowRemainingMinutes {
    param([string]$Start = '19:00', [string]$End = '05:59')
    try {
        $to = [datetime]::ParseExact($End.Trim(), 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        # Defence in depth: the gate fails closed on the same value, so this is
        # only reachable if a future caller skips it. Never grant headroom for
        # a window that could not be read.
        return 0
    }
    $now = Get-Date
    $close = $now.Date.AddHours($to.Hour).AddMinutes($to.Minute)
    if ($close -le $now) { $close = $close.AddDays(1) }
    return [int][math]::Floor(($close - $now).TotalMinutes)
}

# ==============================================================================
# Probes
# ==============================================================================
function Get-DcuPowerState {
    $result = @{ OnAc = $false; BatteryPercent = $null; HasBattery = $false }
    $batteries = @()
    try { $batteries = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue) } catch { $batteries = @() }
    $first = $null
    if ($batteries.Count -gt 0) { $first = $batteries[0] }
    if ($null -ne $first) {
        $result.HasBattery = $true
        $status = Get-PropertySafe $first 'BatteryStatus'
        $pct    = Get-PropertySafe $first 'EstimatedChargeRemaining'
        if ($null -ne $status) { $result.OnAc = ([int]$status -eq 2) }
        if ($null -ne $pct)    { $result.BatteryPercent = [int]$pct }
    }
    else {
        # No battery means a desktop or VM: mains power by definition. Without
        # this the firmware gate sees OnAc=false and defers NoAC forever.
        $result.OnAc = $true
    }
    return $result
}

function Get-DcuPendingReboot {
    $reasons = @()
    try {
        if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
            $reasons += 'CBS'
        }
    }
    catch { }
    try {
        if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
            $reasons += 'WindowsUpdate'
        }
    }
    catch { }
    try {
        $sm = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
        $pfro = Get-PropertySafe $sm 'PendingFileRenameOperations'
        if ($null -ne $pfro -and @($pfro).Count -gt 0) { $reasons += 'PendingFileRename' }
    }
    catch { }
    return $reasons
}

function Get-DcuSmbiosVersion {
    try {
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue
        $v = Get-PropertySafe $bios 'SMBIOSBIOSVersion'
        if ($null -ne $v) { return ([string]$v).Trim() }
    }
    catch { }
    return ''
}

function Get-DcuInfo {
    $result = @{ CliPath = $null; AppCode = $null; Version = $null }
    $reg = 'HKLM:\SOFTWARE\DELL\UpdateService\Clients\CommandUpdate\Preferences\Settings'
    if (Test-Path -Path $reg) {
        $keyObj = $null
        try { $keyObj = Get-ItemProperty -Path $reg -ErrorAction SilentlyContinue } catch { $keyObj = $null }
        if ($null -ne $keyObj) {
            $appCode = Get-PropertySafe $keyObj 'AppCode'
            $version = Get-PropertySafe $keyObj 'ProductVersion'
            if ($null -ne $appCode)  { $result.AppCode = [string]$appCode }
            if ($null -ne $version)  { $result.Version = [string]$version }
        }
    }
    $candidates = @()
    if ($result.AppCode -eq 'Classic') {
        $candidates += 'C:\Program Files (x86)\Dell\CommandUpdate\dcu-cli.exe'
    }
    $candidates += 'C:\Program Files\Dell\CommandUpdate\dcu-cli.exe'
    $candidates += 'C:\Program Files (x86)\Dell\CommandUpdate\dcu-cli.exe'
    foreach ($c in $candidates) {
        if (Test-Path -Path $c -PathType Leaf) { $result.CliPath = $c; break }
    }
    return $result
}

function Get-DcuServiceState {
    try {
        $svc = Get-Service -Name 'DellClientManagementService' -ErrorAction SilentlyContinue
        if ($null -ne $svc) { return [string]$svc.Status }
    }
    catch { }
    return 'Absent'
}

function Get-DcuBitLockerState {
    try {
        $vol = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction SilentlyContinue
        if ($null -ne $vol) {
            $prot = Get-PropertySafe $vol 'ProtectionStatus'
            if ($null -ne $prot) { return [string]$prot }
        }
    }
    catch { }
    return 'Unknown'
}

# A flash reboot is only safe when the volume can unlock itself. BitLocker On
# with no TPM protector means the next boot asks for the recovery key, which on
# a remote host is a site visit.
function Get-DcuBitLockerFlashBlock {
    param([string]$BitLockerState)
    if ($BitLockerState -ne 'On') { return '' }
    try {
        $vol = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        foreach ($kp in @(Get-PropertySafe $vol 'KeyProtector')) {
            $type = [string](Get-PropertySafe $kp 'KeyProtectorType')
            if ($type -like 'Tpm*') { return '' }
        }
        return 'BitLockerNoTpm'
    }
    catch { return 'BitLockerUnknown' }
}

function Request-DcuRestart {
    param([string]$Comment = 'DellFleet: restarting to flash a staged BIOS update')
    $exe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
    & $exe /r /t 0 /f /d p:2:4 /c $Comment 2>$null | Out-Null
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        Write-DcuLog "Restart issued (shutdown /r /t 0 /f): $Comment" -Level SUCCESS
    }
    else {
        Write-DcuLog "Restart request failed: shutdown exit $code." -Level ERROR
    }
    return ($code -eq 0)
}

function Get-DcuNetworkKind {
    try {
        $up = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
        foreach ($a in $up) {
            $name = [string](Get-PropertySafe $a 'Name')
            $desc = [string](Get-PropertySafe $a 'InterfaceDescription')
            if (($name -match 'Wi-?Fi|Wireless|WLAN') -or ($desc -match 'Wi-?Fi|Wireless|WLAN')) { return 'wifi' }
        }
        foreach ($a in $up) {
            $desc = [string](Get-PropertySafe $a 'InterfaceDescription')
            if ($desc -match 'Ethernet|GbE|I219|I225') { return 'wired' }
        }
        if ($up.Count -gt 0) { return 'other' }
    }
    catch { }
    return 'none'
}

function Get-DcuInventory {
    $power   = Get-DcuPowerState
    $pending = Get-DcuPendingReboot
    $dcu     = Get-DcuInfo
    $config  = Get-DcuConfig
    $credMode = (Get-DcuPasswordMaterial -Config $config).Mode
    $lidAc   = $null
    $lidDc   = $null
    $scheme  = Get-DcuActiveScheme
    if ($scheme) {
        $lidAc = Get-DcuPowerSettingValue -Scheme $scheme -Sub $script:DcuSubButtons -Setting $script:DcuLidAction -Kind 'ACSettingIndex'
        $lidDc = Get-DcuPowerSettingValue -Scheme $scheme -Sub $script:DcuSubButtons -Setting $script:DcuLidAction -Kind 'DCSettingIndex'
    }
    $powerModes = ''
    try { $powerModes = ((& powercfg /a 2>$null) -join ' ').Trim() } catch { }
    return @{
        Power          = $power
        PendingReboot  = $pending
        Dcu            = $dcu
        SmbiosVersion  = Get-DcuSmbiosVersion
        DcmsStatus     = Get-DcuServiceState
        BitLocker      = Get-DcuBitLockerState
        NetworkKind    = Get-DcuNetworkKind
        LidActionAc    = $lidAc
        LidActionDc    = $lidDc
        PowerModes     = $powerModes
        HoldActive     = Test-DcuHoldActive
        CredentialSet  = ($credMode -notin @('none', 'incomplete'))
        CredentialMode = $credMode
        WindowInside   = (Test-DcuWindow -Start $config['WindowStart'] -End $config['WindowEnd'])
        Scheme         = $scheme
    }
}

# ==============================================================================
# Sleep hold
# ==============================================================================
function Enter-DcuProcessHold {
    if (-not ('Dcu.Native' -as [type])) {
        Add-Type -Namespace Dcu -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
    }
    # ES_CONTINUOUS (0x80000000) | ES_SYSTEM_REQUIRED (0x00000001)
    $null = [Dcu.Native]::SetThreadExecutionState([uint32]2147483649)
    Write-DcuLog "In-process sleep hold taken (ES_CONTINUOUS|ES_SYSTEM_REQUIRED)."
}

function Exit-DcuProcessHold {
    if (-not ('Dcu.Native' -as [type])) { return }
    $null = [Dcu.Native]::SetThreadExecutionState([uint32]2147483648)
    Write-DcuLog "In-process sleep hold released."
}

function Get-DcuActiveScheme {
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes'
    if (-not (Test-Path -Path $path)) { return $null }
    try {
        $keyObj = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
        $guid = Get-PropertySafe $keyObj 'ActivePowerScheme'
        if ($null -ne $guid -and "$guid" -ne '') { return [string]$guid }
    }
    catch { }
    return $null
}

function Get-DcuPowerSettingValue {
    param(
        [Parameter(Mandatory = $true)][string]$Scheme,
        [Parameter(Mandatory = $true)][string]$Sub,
        [Parameter(Mandatory = $true)][string]$Setting,
        [Parameter(Mandatory = $true)][ValidateSet('ACSettingIndex', 'DCSettingIndex')][string]$Kind
    )
    $path = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$Scheme\$Sub\$Setting"
    if (-not (Test-Path -Path $path)) { return $null }
    try {
        $keyObj = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
        $value = Get-PropertySafe $keyObj $Kind
        if ($null -eq $value) { return $null }
        return [int]$value
    }
    catch { return $null }
}

function Get-DcuHoldTargets {
    return @(
        @{ Sub = $script:DcuSubSleep;   Setting = $script:DcuStandby;   Name = 'STANDBYIDLE' },
        @{ Sub = $script:DcuSubSleep;   Setting = $script:DcuHibernate; Name = 'HIBERNATEIDLE' },
        @{ Sub = $script:DcuSubDisk;    Setting = $script:DcuDiskIdle;  Name = 'DISKIDLE' },
        @{ Sub = $script:DcuSubButtons; Setting = $script:DcuLidAction; Name = 'LIDACTION' }
    )
}

function Save-DcuHold {
    param([int]$Minutes = 90)

    $scheme = Get-DcuActiveScheme
    if (-not $scheme) {
        Write-DcuLog "Sleep hold: no active power scheme resolved; cannot arm." -Level ERROR
        return $false
    }

    $targets = Get-DcuHoldTargets
    $entries = @()
    foreach ($t in $targets) {
        $ac = Get-DcuPowerSettingValue -Scheme $scheme -Sub $t['Sub'] -Setting $t['Setting'] -Kind 'ACSettingIndex'
        $dc = Get-DcuPowerSettingValue -Scheme $scheme -Sub $t['Sub'] -Setting $t['Setting'] -Kind 'DCSettingIndex'
        $entries += @{ sub = $t['Sub']; setting = $t['Setting']; name = $t['Name']; ac = $ac; dc = $dc }
    }

    # LIDACTION is hidden by default; unhide before writing its index.
    $null = & powercfg -attributes $script:DcuSubButtons $script:DcuLidAction -ATTRIB_HIDE 2>$null

    $writes = 0
    foreach ($t in $targets) {
        & powercfg /setacvalueindex SCHEME_CURRENT $t['Sub'] $t['Setting'] 0 2>$null
        if ($LASTEXITCODE -eq 0) { $writes++ }
        & powercfg /setdcvalueindex SCHEME_CURRENT $t['Sub'] $t['Setting'] 0 2>$null
        if ($LASTEXITCODE -eq 0) { $writes++ }
    }
    $null = & powercfg /setactive SCHEME_CURRENT 2>$null

    # Readback is the proof; a hold that cannot be proven is not a hold.
    foreach ($t in $targets) {
        $ac = Get-DcuPowerSettingValue -Scheme $scheme -Sub $t['Sub'] -Setting $t['Setting'] -Kind 'ACSettingIndex'
        $dc = Get-DcuPowerSettingValue -Scheme $scheme -Sub $t['Sub'] -Setting $t['Setting'] -Kind 'DCSettingIndex'
        if ($null -eq $ac -or [int]$ac -ne 0) {
            Write-DcuLog "Sleep hold readback failed for $($t['Name']) AC (value $ac)." -Level ERROR
            return $false
        }
        if ($null -ne $dc -and [int]$dc -ne 0) {
            Write-DcuLog "Sleep hold readback failed for $($t['Name']) DC (value $dc)." -Level ERROR
            return $false
        }
    }

    $hold = @{
        schemaVersion = $script:DcuSchemaVersion
        scheme        = $scheme
        entries       = $entries
        armedUtc      = ConvertTo-DcuUtcString (Get-Date)
        expiresUtc    = ConvertTo-DcuUtcString ((Get-Date).AddMinutes($Minutes))
        owner         = 'Invoke-DcuUpdate'
        runId         = $script:DcuRunId
    }
    Write-DcuJsonFile -Path $script:DcuHoldPath -Object $hold -Depth 8
    Write-DcuLog "Sleep hold armed: scheme $scheme, expires in $Minutes min, $writes/8 writes accepted."
    return $true
}

function Restore-DcuHold {
    if (-not (Test-Path -Path $script:DcuHoldPath -PathType Leaf)) { return $true }
    $hold = Read-DcuJsonFile -Path $script:DcuHoldPath
    if ($null -eq $hold) {
        Write-DcuLog "hold.json unreadable; deleting it and continuing." -Level WARN
        Remove-Item -Path $script:DcuHoldPath -Force -ErrorAction SilentlyContinue
        return $false
    }
    $scheme = [string]$hold['scheme']
    $entries = @($hold['entries'])
    foreach ($e in $entries) {
        if ($null -eq $e) { continue }
        $sub = [string]$e['sub']
        $setting = [string]$e['setting']
        $path = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$scheme\$sub\$setting"
        if ($null -ne $e['ac']) { & powercfg /setacvalueindex $scheme $sub $setting ([int]$e['ac']) 2>$null }
        elseif (Test-Path -Path $path) { Remove-ItemProperty -Path $path -Name 'ACSettingIndex' -ErrorAction SilentlyContinue }
        if ($null -ne $e['dc']) { & powercfg /setdcvalueindex $scheme $sub $setting ([int]$e['dc']) 2>$null }
        elseif (Test-Path -Path $path) { Remove-ItemProperty -Path $path -Name 'DCSettingIndex' -ErrorAction SilentlyContinue }
    }
    $null = & powercfg /setactive $scheme 2>$null
    Remove-Item -Path $script:DcuHoldPath -Force -ErrorAction SilentlyContinue
    Write-DcuLog "Sleep hold restored from hold.json (scheme $scheme, $($entries.Count) entries)."
    return $true
}

function Test-DcuHoldActive {
    if (-not (Test-Path -Path $script:DcuHoldPath -PathType Leaf)) { return $false }
    $hold = Read-DcuJsonFile -Path $script:DcuHoldPath
    if ($null -eq $hold) { return $false }
    $expires = ConvertFrom-DcuUtcString ([string]$hold['expiresUtc'])
    if ($null -eq $expires) { return $false }
    return ((Get-Date).ToUniversalTime() -lt $expires.ToUniversalTime())
}

function Set-DcuHoldExpiry {
    param([int]$Minutes = 90)
    if (-not (Test-Path -Path $script:DcuHoldPath -PathType Leaf)) {
        return (Save-DcuHold -Minutes $Minutes)
    }
    $hold = Read-DcuJsonFile -Path $script:DcuHoldPath
    if ($null -eq $hold) { return (Save-DcuHold -Minutes $Minutes) }
    $hold['expiresUtc'] = ConvertTo-DcuUtcString ((Get-Date).AddMinutes($Minutes))
    $hold['runId'] = $script:DcuRunId
    Write-DcuJsonFile -Path $script:DcuHoldPath -Object $hold -Depth 8
    Write-DcuLog "Sleep hold expiry refreshed to $Minutes min (staged host)."
    return $true
}

# ==============================================================================
# Campaign stay-awake baseline (AC only)
# ==============================================================================
# The run-scoped hold above keeps one run awake. The campaign baseline keeps the
# host awake across nights so the window-open trigger actually finds it on: a
# sleeping laptop never starts the Worker, and wake timers are deliberately not
# built. AC indices only - a stay-awake laptop in a backpack on battery is a
# thermal hazard and burns the battery the firmware AC gate depends on. Unlike
# the WU pause it has no expiry, so the release path (the first scan that owes
# no firmware) owns it.
function Save-DcuCampaignPower {
    if (Test-DcuCampaignPowerActive) { return $true }
    $scheme = Get-DcuActiveScheme
    if (-not $scheme) {
        Write-DcuLog "Campaign power: no active power scheme resolved; cannot arm." -Level ERROR
        return $false
    }
    $targets = Get-DcuHoldTargets
    $entries = @()
    foreach ($t in $targets) {
        $ac = Get-DcuPowerSettingValue -Scheme $scheme -Sub $t['Sub'] -Setting $t['Setting'] -Kind 'ACSettingIndex'
        $entries += @{ sub = $t['Sub']; setting = $t['Setting']; name = $t['Name']; ac = $ac }
    }

    $null = & powercfg -attributes $script:DcuSubButtons $script:DcuLidAction -ATTRIB_HIDE 2>$null

    $writes = 0
    foreach ($t in $targets) {
        & powercfg /setacvalueindex SCHEME_CURRENT $t['Sub'] $t['Setting'] 0 2>$null
        if ($LASTEXITCODE -eq 0) { $writes++ }
    }
    $null = & powercfg /setactive SCHEME_CURRENT 2>$null

    # Readback is the proof. On failure the snapshot goes straight back so the
    # baseline never half-applies.
    $ok = $true
    foreach ($t in $targets) {
        $ac = Get-DcuPowerSettingValue -Scheme $scheme -Sub $t['Sub'] -Setting $t['Setting'] -Kind 'ACSettingIndex'
        if ($null -eq $ac -or [int]$ac -ne 0) {
            Write-DcuLog "Campaign power readback failed for $($t['Name']) AC (value $ac)." -Level ERROR
            $ok = $false
        }
    }
    if (-not $ok) {
        foreach ($e in $entries) {
            $path = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$scheme\$($e['sub'])\$($e['setting'])"
            if ($null -ne $e['ac']) { & powercfg /setacvalueindex $scheme $e['sub'] $e['setting'] ([int]$e['ac']) 2>$null }
            elseif (Test-Path -Path $path) { Remove-ItemProperty -Path $path -Name 'ACSettingIndex' -ErrorAction SilentlyContinue }
        }
        $null = & powercfg /setactive $scheme 2>$null
        return $false
    }

    $campaign = @{
        schemaVersion = $script:DcuSchemaVersion
        scheme        = $scheme
        entries       = $entries
        appliedUtc    = ConvertTo-DcuUtcString (Get-Date)
        owner         = 'Invoke-DcuUpdate'
    }
    Write-DcuJsonFile -Path $script:DcuCampaignPowerPath -Object $campaign -Depth 8
    Write-DcuLog "Campaign stay-awake baseline armed on AC (scheme $scheme, $writes/4 writes accepted)."
    return $true
}

function Restore-DcuCampaignPower {
    if (-not (Test-DcuCampaignPowerActive)) { return $true }
    $campaign = Read-DcuJsonFile -Path $script:DcuCampaignPowerPath
    if ($null -eq $campaign) {
        Write-DcuLog "power-campaign.json unreadable; deleting it and leaving the AC settings as they are." -Level WARN
        Remove-Item -Path $script:DcuCampaignPowerPath -Force -ErrorAction SilentlyContinue
        return $false
    }
    $scheme = [string]$campaign['scheme']
    $entries = @($campaign['entries'])
    foreach ($e in $entries) {
        if ($null -eq $e) { continue }
        $path = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$scheme\$($e['sub'])\$($e['setting'])"
        if ($null -ne $e['ac']) { & powercfg /setacvalueindex $scheme $e['sub'] $e['setting'] ([int]$e['ac']) 2>$null }
        elseif (Test-Path -Path $path) { Remove-ItemProperty -Path $path -Name 'ACSettingIndex' -ErrorAction SilentlyContinue }
    }
    $null = & powercfg /setactive $scheme 2>$null
    Remove-Item -Path $script:DcuCampaignPowerPath -Force -ErrorAction SilentlyContinue
    Write-DcuLog "Campaign stay-awake baseline restored (scheme $scheme, $($entries.Count) entries)."
    return $true
}

function Test-DcuCampaignPowerActive {
    return (Test-Path -Path $script:DcuCampaignPowerPath -PathType Leaf)
}

# ==============================================================================
# Windows Update pause (campaign-scoped, self-expiring)
# ==============================================================================
# Both measured Windows Update hazards are removed by one state: DCU aborts a
# BIOS install while WU activity runs (ActivityInterrupt), and a WU reboot owed
# at flash time cannot be raced (RebootPending). The expiry timestamp is the
# backstop: a pause whose clearing never runs still lifts itself, the same way
# the BitLocker reboot count does. Applied while firmware is owed, cleared when
# a scan proves none is.
$script:DcuWuSettingsKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
$script:DcuWuPauseNames = @(
    'PauseUpdatesStartTime', 'PauseUpdatesExpiryTime',
    'PauseFeatureUpdatesStartTime', 'PauseFeatureUpdatesEndTime',
    'PauseQualityUpdatesStartTime', 'PauseQualityUpdatesEndTime'
)

function Set-DcuWuPause {
    param([int]$Hours = 72)
    if ($Hours -lt 1) { $Hours = 1 }
    $start  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $expiry = (Get-Date).AddHours($Hours).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    try {
        if (-not (Test-Path -Path $script:DcuWuSettingsKey)) {
            $null = New-Item -Path $script:DcuWuSettingsKey -Force -ErrorAction Stop
        }
        Set-ItemProperty -Path $script:DcuWuSettingsKey -Name 'PauseUpdatesStartTime'  -Value $start  -ErrorAction Stop
        Set-ItemProperty -Path $script:DcuWuSettingsKey -Name 'PauseUpdatesExpiryTime' -Value $expiry -ErrorAction Stop
        foreach ($name in @('PauseFeatureUpdatesStartTime', 'PauseQualityUpdatesStartTime')) {
            Set-ItemProperty -Path $script:DcuWuSettingsKey -Name $name -Value $start -ErrorAction SilentlyContinue
        }
        foreach ($name in @('PauseFeatureUpdatesEndTime', 'PauseQualityUpdatesEndTime')) {
            Set-ItemProperty -Path $script:DcuWuSettingsKey -Name $name -Value $expiry -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-DcuLog "WU pause write failed: $($_.Exception.Message)" -Level ERROR
        return $false
    }
    if (-not (Test-DcuWuPauseActive)) {
        Write-DcuLog "WU pause readback failed; the pause is not in force." -Level ERROR
        return $false
    }
    Write-DcuLog "Windows Update paused until $expiry (UX registry pause, self-expiring)."
    return $true
}

function Clear-DcuWuPause {
    if (-not (Test-Path -Path $script:DcuWuSettingsKey)) { return $true }
    try {
        foreach ($name in $script:DcuWuPauseNames) {
            Remove-ItemProperty -Path $script:DcuWuSettingsKey -Name $name -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-DcuLog "WU pause clear failed: $($_.Exception.Message)" -Level ERROR
        return $false
    }
    if (Test-DcuWuPauseActive) {
        Write-DcuLog "WU pause still reads active after the clear; not lifted." -Level ERROR
        return $false
    }
    Write-DcuLog 'Windows Update pause cleared.'
    return $true
}

function Test-DcuWuPauseActive {
    try {
        if (-not (Test-Path -Path $script:DcuWuSettingsKey)) { return $false }
        $keyObj = Get-ItemProperty -Path $script:DcuWuSettingsKey -ErrorAction SilentlyContinue
        $expiryText = [string](Get-PropertySafe $keyObj 'PauseUpdatesExpiryTime')
        if ([string]::IsNullOrWhiteSpace($expiryText)) { return $false }
        $expiry = ConvertFrom-DcuUtcString $expiryText
        if ($null -eq $expiry) { return $false }
        return ((Get-Date).ToUniversalTime() -lt $expiry.ToUniversalTime())
    }
    catch { return $false }
}

# ==============================================================================
# Single runner
# ==============================================================================
function Enter-DcuMutex {
    try {
        $mutex = New-Object System.Threading.Mutex($false, $script:DcuMutexName)
        $acquired = $false
        try {
            $acquired = $mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            Write-DcuLog "Mutex was abandoned by a dead run; taking ownership." -Level WARN
            $acquired = $true
        }
        if ($acquired) {
            $script:DcuMutex = $mutex
            return $true
        }
        $mutex.Dispose()
        return $false
    }
    catch {
        Write-DcuLog "Mutex error: $($_.Exception.Message)" -Level ERROR
        return $false
    }
}

function Exit-DcuMutex {
    if ($null -eq $script:DcuMutex) { return }
    try {
        $script:DcuMutex.ReleaseMutex()
        $script:DcuMutex.Dispose()
    }
    catch { }
    $script:DcuMutex = $null
}

# ==============================================================================
# State (single source of truth)
# ==============================================================================
function Read-DcuJsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    # No File.Exists gate: a name in delete-pending (the instant File.Replace is
    # swapping it) can report false although the file is there, and that would read
    # as "no state" - which drops the Staged latch. Open and let the retry decide.
    # Share delete so the writer can swap under this read; on NTFS our handle then
    # keeps the old file alive and ReadToEnd still returns one complete snapshot.
    # Get-Content opens with FileShare.Read, which blocks the replace outright.
    $stream = $null
    for ($i = 0; $i -lt 10; $i++) {
        try {
            # 7 = Read | Write | Delete
            $stream = [System.IO.File]::Open($Path, 'Open', 'Read', [System.IO.FileShare]7)
            break
        }
        catch {
            $inner = $_.Exception
            if ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            if ($inner -is [System.IO.FileNotFoundException] -or $inner -is [System.IO.DirectoryNotFoundException]) { return $null }
            Start-Sleep -Milliseconds 50
        }
    }
    if ($null -eq $stream) { return $null }
    try {
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $true)
        try { $raw = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try {
        $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
    }
    catch { return $null }
    return (ConvertTo-DcuHashtable $obj)
}

function ConvertTo-DcuHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($key in $InputObject.Keys) { $out[$key] = ConvertTo-DcuHashtable $InputObject[$key] }
        return $out
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $out = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $out[$p.Name] = ConvertTo-DcuHashtable $p.Value }
        return $out
    }
    if (($InputObject -is [System.Collections.IEnumerable]) -and ($InputObject -isnot [string])) {
        $arr = @()
        foreach ($item in $InputObject) { $arr += ConvertTo-DcuHashtable $item }
        return $arr
    }
    return $InputObject
}

function New-DcuState {
    return @{
        schemaVersion  = $script:DcuSchemaVersion
        lastRunUtc     = $null
        runId          = ''
        mode           = ''
        result         = 'Current'
        reason         = $null
        detail         = $null
        exitCode       = 0
        class          = $null
        holdArmed      = $false
        held           = @()
        applied        = @()
        staged         = @{ target = ''; attempts = 0; firstSeenUtc = $null }
        installed      = @{ dcu = ''; appCode = ''; bios = '' }
        power          = @{ onAc = $false; batteryPercent = $null; hasBattery = $false }
        pendingReboot  = @()
        servicingReboot = @{ night = ''; count = 0 }
        biosPassword   = 'absent'
        catalogDate    = ''
        provenance     = @{
            scriptVersion = $script:DcuScriptVersion
            engineSha256  = ''
            dcuVersion    = ''
            policyVersion = $script:DcuPolicyVersion
            runId         = ''
        }
        logPath        = ''
    }
}

function Read-DcuState {
    $raw = Read-DcuJsonFile -Path $script:DcuStatePath
    if ($null -eq $raw) { return (New-DcuState) }
    $found = $null
    if ($raw.ContainsKey('schemaVersion')) { $found = $raw['schemaVersion'] }
    if ($null -eq $found -or [int]$found -ne $script:DcuSchemaVersion) {
        Write-DcuLog "state.json schema mismatch (found '$found', expected $($script:DcuSchemaVersion)); rewriting from defaults." -Level WARN
        return (New-DcuState)
    }
    $state = New-DcuState
    foreach ($key in $raw.Keys) { $state[$key] = $raw[$key] }
    return $state
}

function Write-DcuJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Object,
        [int]$Depth = 10
    )
    $tmp = "$Path.tmp"
    $json = ConvertTo-Json -InputObject $Object -Depth $Depth
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.Encoding]::ASCII)
    if (-not [System.IO.File]::Exists($Path)) {
        [System.IO.File]::Move($tmp, $Path)
        return
    }
    # ReplaceFile is one atomic NTFS operation, so a reader - Ninja Publish, or the
    # Worker taking over after a crash - sees the old file or the new one, never a
    # torn one. Move-Item -Force is delete-then-move and leaves that window open.
    $lastError = $null
    for ($i = 0; $i -lt 5; $i++) {
        try {
            # [NullString]::Value, not $null: PowerShell binds $null to a string
            # parameter as "", and File.Replace rejects an empty backup path with
            # "The path is not of a legal form" - which sends every write down the
            # non-atomic fallback while looking like a sharing violation.
            [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
            return
        }
        catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Milliseconds 100
        }
    }
    # An AV scanner or an open reader can hold the target. Losing the write is
    # worse than a brief non-atomic copy, so fall back - and say so, because the
    # atomicity guarantee is gone for this one write.
    Write-DcuLog "Atomic replace of $Path failed ($lastError); fell back to a direct copy." -Level WARN
    Copy-Item -LiteralPath $tmp -Destination $Path -Force
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}

function Save-DcuState {
    param([Parameter(Mandatory = $true)]$State)
    Write-DcuJsonFile -Path $script:DcuStatePath -Object $State -Depth 10
}

function Save-DcuOutcome {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Result,
        [string]$Reason = $null,
        [string]$Detail = $null,
        [int]$ExitCode = 0,
        [string]$Class = $null,
        [string]$Mode = ''
    )
    $State['runId']     = $script:DcuRunId
    $State['mode']      = $Mode
    $State['result']    = $Result
    $State['reason']    = $Reason
    $State['detail']    = $Detail
    # `applied` describes what this run installed. A deferral or a failure
    # installed nothing, so a list left behind by an earlier run would read in
    # the published state as a claim that those packages are current.
    if ($Result -eq 'Deferred' -or $Result -eq 'Failed') { $State['applied'] = @() }
    # A deferral is the design working - outside the window, on battery, nothing
    # eligible - not a task failure. Task Scheduler records any non-zero exit as
    # a failed task, so an RMM alert keyed on LastTaskResult would fire on every
    # healthy laptop every afternoon until someone muted it and stopped reading.
    # state.json keeps result/reason as the taxonomy; the process exits 0.
    # 3010 stays: a staged capsule is rare and genuinely wants an operator's eye.
    if ($Result -eq 'Deferred') { $ExitCode = 0 }
    $State['exitCode']  = $ExitCode
    $State['class']     = $Class
    $State['logPath']   = $script:DcuLogPath
    $State['lastRunUtc'] = ConvertTo-DcuUtcString (Get-Date)
    $State['provenance']['runId'] = $script:DcuRunId
    Save-DcuState -State $State
    return $ExitCode
}

# ==============================================================================
# DCU report parsing / classification
# ==============================================================================
function Get-DcuXmlValue {
    param($Node, [string]$Name)
    if ($null -eq $Node) { return '' }
    foreach ($attr in @($Node.Attributes)) {
        if ($null -ne $attr -and $attr.Name -ieq $Name) { return [string]$attr.Value }
    }
    foreach ($child in @($Node.ChildNodes)) {
        if ($null -ne $child -and $child.NodeType -eq 'Element' -and $child.Name -ieq $Name) {
            return ([string]$child.InnerText).Trim()
        }
    }
    return ''
}

function Get-DcuPackageReport {
    param([Parameter(Mandatory = $true)][string]$ReportDir)

    $xmlPath = Join-Path $ReportDir 'DCUApplicableUpdates.xml'
    if (-not (Test-Path -Path $xmlPath -PathType Leaf)) {
        Write-DcuLog "Scan report XML not found: $xmlPath" -Level WARN
        return @()
    }
    try {
        $doc = New-Object System.Xml.XmlDocument
        $doc.Load($xmlPath)
    }
    catch {
        Write-DcuLog "Scan report unreadable: $($_.Exception.Message)" -Level ERROR
        return @()
    }

    $nodes = @($doc.SelectNodes('//update'))
    if ($nodes.Count -eq 0 -and $null -ne $doc.DocumentElement) {
        $nodes = @($doc.DocumentElement.ChildNodes | Where-Object { $null -ne $_ -and $_.NodeType -eq 'Element' })
    }

    $packages = @()
    foreach ($node in $nodes) {
        $name = Get-DcuXmlValue $node 'name'
        $type = Get-DcuXmlValue $node 'type'
        if ($name -eq '' -and $type -eq '') { continue }
        $type = $type.ToLowerInvariant()
        $category = (Get-DcuXmlValue $node 'category').ToLowerInvariant()
        if ($category -eq '') {
            # DCU's catch-all. Treated as 'others' so a report without a
            # category cannot silently escape the deny list; Ring 0 confirms
            # the real attribute names (T-P8).
            $category = 'others'
        }
        $packages += [pscustomobject]@{
            Name     = $name
            Version  = Get-DcuXmlValue $node 'version'
            Class    = $type
            Category = $category
            Severity = (Get-DcuXmlValue $node 'urgency').ToLowerInvariant()
            NodeName = [string]$node.Name
        }
    }
    Write-DcuLog "Scan report: $($packages.Count) package(s) parsed."
    return $packages
}

function Get-DcuPlan {
    param([object[]]$Packages)
    $firmware = @()
    $drivers  = @()
    $held     = @()
    foreach ($p in $Packages) {
        if ($null -eq $p) { continue }
        $class = [string]$p.Class
        $category = [string]$p.Category
        if ($class -eq 'bios' -or $class -eq 'firmware') {
            if (@($script:DcuDenyByClass['firmware']) -contains $category) { $held += $p } else { $firmware += $p }
        }
        elseif ($class -eq 'driver') {
            if (@($script:DcuDenyByClass['driver']) -contains $category) { $held += $p } else { $drivers += $p }
        }
    }
    return @{ Firmware = $firmware; Drivers = $drivers; Held = $held }
}

function Get-DcuAllowList {
    param([object[]]$Packages)
    $categories = @()
    foreach ($p in $Packages) {
        if ($null -eq $p) { continue }
        $category = [string]$p.Category
        if ($category -eq '') { $category = 'others' }
        if ($categories -notcontains $category) { $categories += $category }
    }
    return $categories
}

function Get-DcuHeldSummary {
    param([object[]]$Packages)
    $out = @()
    foreach ($p in $Packages) {
        if ($null -eq $p) { continue }
        $out += @{
            name     = [string]$p.Name
            category = [string]$p.Category
            severity = [string]$p.Severity
            version  = [string]$p.Version
            firstSeenUtc = $null
        }
    }
    return ,$out
}

# ==============================================================================
# BIOS credential resolution
# ==============================================================================
# The NinjaOne Secure Custom Field is the source of truth. A scheduled task
# spawns the Worker with no environment from the agent session that saw the
# field, so the encrypted pair is cached in a file the task can read. DPAPI
# LocalMachine is not a per-user secret - any local process can decrypt it - so
# the ACL is the boundary; what DPAPI buys is that a blob copied off the box
# decrypts to nothing.

function Get-DcuSecretPath {
    return (Join-Path $script:DcuRoot 'bios.secret')
}

function Set-DcuSecretAcl {
    param([Parameter(Mandatory = $true)][string]$Path)
    # C:\ProgramData grants BUILTIN\Users read through inheritance, and an
    # inherited ACE cannot be overridden by adding a deny rule - the inheritance
    # has to be cut. Well-known SIDs, not localized names: this fleet is not
    # guaranteed to be English.
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $identity = New-Object System.Security.Principal.SecurityIdentifier($sid)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -Path $Path -AclObject $acl
}

function Save-DcuBiosSecret {
    param(
        [Parameter(Mandatory = $true)][string]$EncryptionKey,
        [Parameter(Mandatory = $true)][string]$EncryptedPassword
    )
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $path = Get-DcuSecretPath
    $payload = @{
        schemaVersion = $script:DcuSchemaVersion
        key           = $EncryptionKey
        blob          = $EncryptedPassword
        updatedUtc    = ConvertTo-DcuUtcString (Get-Date)
        host          = $env:COMPUTERNAME
    }
    $json   = ConvertTo-Json -InputObject $payload -Depth 5
    $plain  = [System.Text.Encoding]::UTF8.GetBytes($json)
    $cipher = [System.Security.Cryptography.ProtectedData]::Protect($plain, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)

    # Write and seal a temp file, then swap it in: a Worker started mid-write
    # must never read a half blob and report a credential it cannot decode.
    $tmp = "$path.tmp"
    [System.IO.File]::WriteAllBytes($tmp, $cipher)
    Set-DcuSecretAcl -Path $tmp
    if ([System.IO.File]::Exists($path)) {
        # File.Replace keeps the destination's ACL, so the ACL on $tmp only
        # matters on the first write; seal the result either way.
        [System.IO.File]::Replace($tmp, $path, [NullString]::Value)
    }
    else {
        [System.IO.File]::Move($tmp, $path)
    }
    Set-DcuSecretAcl -Path $path
    Write-DcuLog "Stored BIOS credential written to $path (DPAPI LocalMachine; ACL SYSTEM + Administrators, inheritance cut)."
}

function Get-DcuStoredBiosSecret {
    $path = Get-DcuSecretPath
    if (-not [System.IO.File]::Exists($path)) { return $null }
    try {
        Add-Type -AssemblyName System.Security -ErrorAction Stop
        $cipher = [System.IO.File]::ReadAllBytes($path)
        $plain  = [System.Security.Cryptography.ProtectedData]::Unprotect($cipher, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        $json   = [System.Text.Encoding]::UTF8.GetString($plain)
        $obj    = ConvertFrom-Json -InputObject $json -ErrorAction Stop
        $key    = [string](Get-PropertySafe $obj 'key')
        $blob   = [string](Get-PropertySafe $obj 'blob')
        if ([string]::IsNullOrWhiteSpace($key) -or [string]::IsNullOrWhiteSpace($blob)) {
            Write-DcuLog "Stored BIOS credential at $path carries no usable key/blob pair." -Level WARN
            return $null
        }
        return @{ EncryptionKey = $key; EncryptedPassword = $blob; Path = $path }
    }
    catch {
        # Copied from another machine, written under another scope, or truncated:
        # report no credential, never a partial one. dcu-cli decodes eagerly, so
        # a bad blob would otherwise surface as exit 2501 mid-run.
        Write-DcuLog "Stored BIOS credential unreadable ($path): $($_.Exception.Message)" -Level WARN
        return $null
    }
}

function Remove-DcuBiosSecret {
    $path = Get-DcuSecretPath
    if (-not [System.IO.File]::Exists($path)) { return $false }
    try {
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        Write-DcuLog "Stored BIOS credential removed: $path"
        return $true
    }
    catch {
        Write-DcuLog "Could not remove stored BIOS credential ($path): $($_.Exception.Message)" -Level ERROR
        return $false
    }
}

function New-DcuEncryptionKey {
    # dcu-cli's key policy: at least 6 non-whitespace characters including an
    # upper, a lower and a digit. Force one of each, fill, then shuffle.
    $upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ'
    $lower = 'abcdefghijkmnopqrstuvwxyz'
    $digit = '23456789'
    $all   = $upper + $lower + $digit
    $rng   = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 32
        $rng.GetBytes($bytes)
    }
    finally { $rng.Dispose() }
    $chars = New-Object System.Collections.Generic.List[char]
    $chars.Add($upper[$bytes[0] % $upper.Length])
    $chars.Add($lower[$bytes[1] % $lower.Length])
    $chars.Add($digit[$bytes[2] % $digit.Length])
    for ($i = 3; $i -lt 24; $i++) { $chars.Add($all[$bytes[$i] % $all.Length]) }
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = [int]($bytes[$i] % ($i + 1))
        $swap = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $swap
    }
    return (-join $chars)
}

function New-DcuEncryptedPasswordBlob {
    param(
        [Parameter(Mandatory = $true)][string]$CliPath,
        [Parameter(Mandatory = $true)][string]$EncryptionKey,
        [Parameter(Mandatory = $true)][string]$PlainPassword
    )
    # No -outputPath: every folder tried returns 107 "reserved folder", while
    # omitting it prints "Encrypted password: <blob>" on stdout at exit 0
    # (measured 2026-12-04). -securePassword prompts and cannot be answered
    # unattended, so the plaintext rides this one command line - in the
    # agent-launched Provision process only, never in the Worker or a flash.
    if ($PlainPassword.Contains('"')) {
        Write-DcuLog 'The BIOS password contains a double quote; dcu-cli cannot receive it on an unattended command line. Rotate to a password without " or provision the pair by hand.' -Level ERROR
        return $null
    }
    $arguments = '/generateencryptedpassword -encryptionKey="' + $EncryptionKey + '" -password="' + $PlainPassword + '"'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $CliPath
    $psi.Arguments = $arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        Write-DcuLog "dcu-cli /generateencryptedpassword exit $($proc.ExitCode): $((("$stderr $stdout").Trim()))" -Level ERROR
        return $null
    }
    if ($stdout -match 'Encrypted password:\s*(\S+)') {
        return $matches[1].Trim()
    }
    Write-DcuLog "dcu-cli /generateencryptedpassword produced no blob: $($stdout.Trim())" -Level ERROR
    return $null
}

function Get-DcuPasswordMaterial {
    # Three sources, and dcu-cli 5.7.2 keeps the two wire forms on different
    # verbs: plaintext -biosPassword belongs to /configure (the engine registers
    # it, then runs /applyUpdates), while the encrypted pair is an /applyUpdates
    # option and needs no /configure step. Measured 2026-12-04; see the engine
    # header.
    #
    # Returns Mode = none | plaintext | encrypted-string | encrypted-file |
    # encrypted-stored | incomplete, plus Args, a hashtable ready to splat onto
    # Invoke-DcuEngine. Precedence: environment plaintext, then environment
    # pair, then the stored pair - a task-spawned Worker has no environment, so
    # the stored cache is what it normally resolves. Plaintext wins over the
    # pair because that is what tenants already run and the engine prefers it;
    # never send both.
    param([hashtable]$Config)

    $bios = [string]$Config['BiosPassword']
    $key  = [string]$Config['EncryptionKey']
    $blob = [string]$Config['EncryptedPassword']
    $file = [string]$Config['EncryptedPasswordFile']

    # Whitespace-only material is absent, never empty: dcu-cli clears a stored
    # password when handed -biosPassword="".
    if (-not [string]::IsNullOrWhiteSpace($bios)) {
        return @{ Mode = 'plaintext'; Args = @{ BiosPassword = $bios.Trim() } }
    }
    if ([string]::IsNullOrWhiteSpace($key) -and [string]::IsNullOrWhiteSpace($blob) -and [string]::IsNullOrWhiteSpace($file)) {
        # Nothing configured in this process: fall back to the cache that
        # -Mode Provision wrote. A partial environment configuration is NOT
        # masked this way - the operator touched the settings, so the error is
        # reported instead of being silently patched over by a stale blob.
        $stored = Get-DcuStoredBiosSecret
        if ($null -ne $stored) {
            return @{ Mode = 'encrypted-stored'; Args = @{ EncryptionKey = [string]$stored['EncryptionKey']; EncryptedPassword = [string]$stored['EncryptedPassword'] }; Source = [string]$stored['Path'] }
        }
        return @{ Mode = 'none'; Args = @{} }
    }
    if ([string]::IsNullOrWhiteSpace($key)) {
        return @{ Mode = 'incomplete'; Args = @{}; Error = 'Encrypted password supplied without dcuEncryptionKey.' }
    }
    if (-not [string]::IsNullOrWhiteSpace($blob)) {
        return @{ Mode = 'encrypted-string'; Args = @{ EncryptionKey = $key.Trim(); EncryptedPassword = $blob.Trim() } }
    }
    if ([string]::IsNullOrWhiteSpace($file)) {
        return @{ Mode = 'incomplete'; Args = @{}; Error = 'dcuEncryptionKey supplied without dcuEncryptedPassword or dcuEncryptedPasswordFile.' }
    }
    if (-not (Test-Path -Path $file -PathType Leaf)) {
        return @{ Mode = 'incomplete'; Args = @{}; Error = "dcuEncryptedPasswordFile not found: $file" }
    }
    return @{ Mode = 'encrypted-file'; Args = @{ EncryptionKey = $key.Trim(); EncryptedPasswordFile = $file.Trim() } }
}

# ==============================================================================
# Engine invocation (child process; the engine stays the only BitLocker authority)
# ==============================================================================
function Invoke-DcuEngine {
    param(
        [string[]]$UpdateType = @(),
        [string[]]$UpdateSeverity = @('critical', 'security'),
        [string[]]$DeviceCategory = @(),
        [string]$BiosPassword = '',
        [string]$EncryptionKey = '',
        [string]$EncryptedPassword = '',
        [string]$EncryptedPasswordFile = '',
        [switch]$SuspendOnly,
        [switch]$ResumeOnly,
        [string]$LogPath = ''
    )

    $engine = Join-Path $script:DcuScriptRoot 'dell-update.ps1'
    if (-not (Test-Path -Path $engine -PathType Leaf)) {
        Write-DcuLog "Engine missing next to wrapper: $engine" -Level ERROR
        return 2
    }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -Path $psExe -PathType Leaf)) { $psExe = 'powershell.exe' }
    if ([string]::IsNullOrWhiteSpace($LogPath)) {
        $LogPath = Join-Path $script:DcuLogRoot "engine-$($script:DcuRunStamp).log"
    }

    # -File cannot bind a CSV token to a [string[]] ValidateSet, so the engine
    # is invoked through -Command with explicit array literals.
    $parts = @("& '$engine'")
    $display = @("& '$engine'")
    if (-not $SuspendOnly -and -not $ResumeOnly) {
        $parts   += '-NoRestart'
        $display += '-NoRestart'
        if (@($UpdateType).Count -gt 0) {
            $token = "-UpdateType @('" + (@($UpdateType) -join "','") + "')"
            $parts += $token; $display += $token
        }
        if (@($UpdateSeverity).Count -gt 0) {
            $token = "-UpdateSeverity @('" + (@($UpdateSeverity) -join "','") + "')"
            $parts += $token; $display += $token
        }
        if (@($DeviceCategory).Count -gt 0) {
            $token = "-UpdateDeviceCategory @('" + (@($DeviceCategory) -join "','") + "')"
            $parts += $token; $display += $token
        }
        if (-not [string]::IsNullOrEmpty($BiosPassword)) {
            $escaped = $BiosPassword.Replace("'", "''")
            $parts += "-BiosPassword '$escaped'"
            $display += "-BiosPassword '<masked>'"
        }
        elseif (-not [string]::IsNullOrEmpty($EncryptionKey)) {
            $escapedKey = $EncryptionKey.Replace("'", "''")
            $parts += "-EncryptionKey '$escapedKey'"
            $display += "-EncryptionKey '<masked>'"
            if (-not [string]::IsNullOrEmpty($EncryptedPassword)) {
                $escapedBlob = $EncryptedPassword.Replace("'", "''")
                $parts += "-EncryptedPassword '$escapedBlob'"
                $display += "-EncryptedPassword '<masked>'"
            }
            if (-not [string]::IsNullOrEmpty($EncryptedPasswordFile)) {
                $escapedFile = $EncryptedPasswordFile.Replace("'", "''")
                $parts += "-EncryptedPasswordFile '$escapedFile'"
                $display += "-EncryptedPasswordFile '$EncryptedPasswordFile'"
            }
        }
    }
    if ($SuspendOnly) { $parts += '-SuspendOnly'; $display += '-SuspendOnly' }
    if ($ResumeOnly)  { $parts += '-ResumeOnly';  $display += '-ResumeOnly' }
    $logToken = "-LogPath '$LogPath'"
    $parts += $logToken
    $display += $logToken

    # -Command does not carry a script's exit code out: a script that calls
    # `exit 3010` makes the powershell.exe process exit 1, so the wrapper read
    # a staged flash as an engine error. Re-raise the code at the top level.
    $command = ($parts -join ' ') + '; exit $LASTEXITCODE'
    Write-DcuLog "Engine call: $psExe -NoProfile -ExecutionPolicy Bypass -Command $($display -join ' ')"
    & $psExe -NoProfile -ExecutionPolicy Bypass -Command $command 2>$null | Out-Null
    $code = $LASTEXITCODE
    Write-DcuLog "Engine exit code: $code (engine log: $LogPath)"
    return $code
}

function Get-DcuArmedFlash {
    # A host that owes a reboot for a staged capsule refuses to scan: dcu-cli
    # exits 5 and writes no report, so an empty scan must not be read as
    # "current" here. Dell's package log is boot-scoped proof — the DUP writes
    # "Exit Code = 2 (Reboot Required)" when it stages, and the next boot
    # retires that evidence by changing the SMBIOS version.
    $dir = Join-Path $env:ProgramData 'Dell\UpdateService\UpdatePackage\log'
    if (-not (Test-Path -Path $dir -PathType Container)) { return $null }
    $boot = $null
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $boot = Get-PropertySafe $os 'LastBootUpTime'
    }
    catch { return $null }
    if ($null -eq $boot) { return $null }
    $newest = Get-ChildItem -Path $dir -Filter '*.txt' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -gt $boot } |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if ($null -eq $newest) { return $null }
    try { $text = Get-Content -Path $newest.FullName -Raw -ErrorAction SilentlyContinue } catch { return $null }
    if ($null -eq $text) { return $null }
    if ($text -notmatch 'Exit Code = 2 \(Reboot Required\)') { return $null }
    $target = ''
    if ($text -match 'System BIOS.*New Version:BCD:([0-9][0-9.]*)') { $target = $matches[1] }
    $installed = Get-DcuSmbiosVersion
    if ($target -ne '' -and $target -eq $installed) { return $null }
    $name = [System.IO.Path]::GetFileNameWithoutExtension($newest.Name)
    if ($text -match 'System Product Name = ([^,\r\n]+)') { $name = 'Dell ' + $matches[1].Trim() + ' System BIOS' }
    return @{ Armed = $true; Name = $name; Target = $target; LogPath = $newest.FullName }
}

function Find-DcuEngineMarker {
    param(
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string[]]$Patterns
    )
    if (-not (Test-Path -Path $LogPath -PathType Leaf)) { return '' }
    try { $text = Get-Content -Path $LogPath -Raw -ErrorAction SilentlyContinue } catch { return '' }
    if ($null -eq $text) { return '' }
    foreach ($p in $Patterns) {
        if ($text -match $p) { return $p }
    }
    return ''
}

# ==============================================================================
# Network helpers (inline reconnect primitive, Appendix A)
# ==============================================================================
function Test-DcuTcp {
    param(
        [Parameter(Mandatory = $true)][string]$Target,
        [int]$Port = 443,
        [int]$TimeoutMs = 3000
    )
    if ([string]::IsNullOrWhiteSpace($Target)) { return $false }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($Target, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($async)
        return $true
    }
    catch { return $false }
    finally { try { $client.Close() } catch { } }
}

function Get-DcuWlanProfileName {
    param([string]$Configured = '')
    if (-not [string]::IsNullOrWhiteSpace($Configured)) { return $Configured }
    $base = Join-Path $env:ProgramData 'Microsoft\Wlansvc\Profiles\Interfaces'
    if (-not (Test-Path -Path $base -PathType Container)) { return $null }
    $files = @(Get-ChildItem -Path $base -Recurse -Filter '*.xml' -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { return $null }
    return [System.IO.Path]::GetFileNameWithoutExtension($files[0].Name)
}

function Set-DcuWlanAutoConnect {
    param([string]$Profile)
    if ([string]::IsNullOrWhiteSpace($Profile)) { return $false }
    & netsh wlan set profileparameter "name=$Profile" connectionmode=auto 2>$null | Out-Null
    $ok = ($LASTEXITCODE -eq 0)
    if ($ok) { Write-DcuLog "WLAN profile '$Profile' set to connectionmode=auto." }
    else { Write-DcuLog "netsh could not set connectionmode=auto on '$Profile' (exit $LASTEXITCODE)." -Level WARN }
    return $ok
}

function Restart-DcuWlanService {
    try {
        Restart-Service -Name 'WlanSvc' -Force -ErrorAction Stop
        Write-DcuLog "WlanSvc restarted (one restart per run)."
        return $true
    }
    catch {
        Write-DcuLog "WlanSvc restart failed: $($_.Exception.Message)" -Level WARN
        return $false
    }
}
