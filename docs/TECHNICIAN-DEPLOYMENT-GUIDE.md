# Technician deployment guide - Dell Command | Update fleet worker

This guide is for the technician who installs, configures, and supports the
DCU fleet worker on NinjaOne-managed Dell laptops. It covers the shipped
behavior of the scripts in this folder, the NinjaOne wiring, the failure
reasons you will see, and the operational rules that keep a BIOS flash from
turning into a site visit.

Read `../README.md` first for the file layout and design summary. Read
`FLEET-DEPLOYMENT-PLAN.md` at the workspace root for the full design
contract and the test matrix.

## 1. Scope

- Dell laptops running Windows 10 or Windows 11.
- PowerShell 5.1 (the in-box Windows PowerShell, not pwsh 7).
- Dell Command | Update 5.7.2, installed from the bundled payload.
- .NET 10.0 Desktop Runtime 10.0.15, required by DCU.
- NinjaOne agent for triggering runs and publishing status.
- Local administrator or SYSTEM rights. The scheduled tasks run as SYSTEM.

The worker updates BIOS, non-network firmware, and most drivers. It does not
apply network or storage drivers unattended, and it does not replace Dell's
flasher. DCU remains the engine; these scripts decide when it is safe to call
it and what to do with the result.

## 2. What ships

The deploy folder is flat. Keep all of these together:

| File | Role |
|---|---|
| `Invoke-DcuUpdate.ps1` | Entry point. Eight modes. |
| `DCU-Common.ps1` | Shared helpers: logging, state, power, hold, mutex, report parser, credential cache, engine call. |
| `dell-update.ps1` | Engine. The only code that touches BitLocker or calls `dcu-cli.exe`. |
| `Install-DCU.ps1` | Bootstraps .NET 10 Desktop Runtime and DCU 5.7.2 from the local payload. |
| `Register-DcuTasks.ps1` | Creates or removes the two SYSTEM scheduled tasks. Idempotent. |
| `Dell-Command-Update-for-Win32_WYJ59_WIN64_5.7.2_A00.EXE` | DCU installer payload. |
| `windowsdesktop-runtime-10.0.15-win-x64.exe` | .NET Desktop Runtime payload. |
| `docs/` | This guide, the ELI5, and the end-user guide. |

The two installers are git-ignored and ship by file copy. Copy them into the
same folder as the scripts. The installer hashes are embedded in
`Install-DCU.ps1` and checked by default:

- DCU 5.7.2 WYJ59 A00, SHA-256:
  `5c20e1a352fdbc0a9759504db37c7b8c694f4024f5f5313c5130c0959be8d484`
- .NET 10.0.15 Desktop Runtime x64, SHA-512:
  `f838960962172f1a769c49fa600e6f60f56f8d08a28e3cb878890ffc2e3a7a2e1b65697588e23efa767b8b8e8523ec01f55e875120507dde16d9a0869102dab3`

`-SkipHashCheck` exists for development only. Do not use it in production.

Only the Desktop Runtime works. The base `dotnet-runtime-*.exe` does not
include WPF/WinForms and does not satisfy DCU. `Install-DCU.ps1` hard-fails
if the Desktop Runtime is not registered after install.

## 3. Deploy layout

```
C:\ProgramData\DellFleet\
    Invoke-DcuUpdate.ps1
    DCU-Common.ps1
    dell-update.ps1
    Install-DCU.ps1
    Register-DcuTasks.ps1
    Dell-Command-Update-for-Win32_WYJ59_WIN64_5.7.2_A00.EXE
    windowsdesktop-runtime-10.0.15-win-x64.exe
    state.json              (created at first run)
    hold.json               (created when a sleep hold is armed)
    power-campaign.json     (created while a campaign is armed)
    bios.secret             (created by -Mode Provision when a password is set)

C:\Temp\DellUpdateLogs\     run logs, engine logs, scan reports, preflight JSON
C:\Temp\BIOS-Update\        Install-DCU.log and component installer logs
```

`state.json` is the source of truth. `-Mode Publish` reads it; nothing else
parses logs to decide status. Writes are atomic, so a reader sees the old or
the new file, never a torn one.

## 4. Prerequisites

Before you start, confirm:

1. The host is Dell hardware. DCU only knows Dell update packages.
2. The NinjaOne agent is installed and checking in.
3. You can run PowerShell as Administrator or SYSTEM on the host.
4. The host can reach Dell's catalog during the update window. DCU downloads
   from Dell; a proxy or firewall that blocks `dl.dell.com` will show up as a
   network or scan failure.
5. You have the two payload installers.
6. If the BIOS has an admin password, you have it and can put it in the Ninja
   Secure Custom Field. The default field name is `dellBiosPassword`.
7. The host has a TPM protector if BitLocker is on. The firmware path refuses
   a BitLocker volume it cannot unlock with a TPM protector.

## 5. Install, step by step

Run these from an elevated PowerShell on the host, or push them through
NinjaOne. The first run on a new model should be a bench run you can watch.

### Step 1 - Stage the folder

Copy the five `.ps1` files and the two installers to
`C:\ProgramData\DellFleet`. Keep the folder flat. `-Root` defaults to the
script folder, so a different path works only if you pass `-Root` to every
mode and to the task registration.

### Step 2 - Run Preflight

Preflight is read-only. It writes a JSON inventory and changes no state.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File C:\ProgramData\DellFleet\Invoke-DcuUpdate.ps1 -Mode Preflight
```

Save the JSON. Check:

- `power.onAc` is what you expect.
- `dcu.cliPath` is empty on a fresh host; the Worker will bootstrap it.
- `dcmsStatus` is `Running` or `Absent`, not `Stopped`.
- `bitLocker` shows the protector state.
- `credentialMode` is `none` until you provision a password.
- `windowInside` matches the local time and the configured window.

### Step 3 - Set the window before registering tasks

`Register-DcuTasks.ps1` persists `dcuWindowStart` and `dcuWindowEnd` to
machine scope because the task-spawned Worker does not inherit the Ninja
script's process environment. Set them in the environment that runs
`Register-DcuTasks.ps1`:

```powershell
$env:dcuWindowStart = '19:00'
$env:dcuWindowEnd   = '05:59'
```

Then run the registration. If you skip this, the tasks use the defaults.

### Step 4 - Register the tasks

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File C:\ProgramData\DellFleet\Register-DcuTasks.ps1
```

This creates two tasks and enables the Task Scheduler operational log:

| Task | Triggers | Mode |
|---|---|---|
| `DellFleet-Run` | startup, logon, Kernel-Power 105, TaskScheduler 108, every 4 h with a 30 min random delay, daily at `dcuWindowStart` | `Worker` |
| `DellFleet-Verify` | startup + 2 min, Kernel-Power 105, TaskScheduler 108 | `Verify` |

Both run as SYSTEM, highest privilege, with battery gates disabled, a 2 hour
execution limit, and two restarts at 15 minute intervals. The battery gates
matter: Windows task defaults refuse to start on battery and stop when the
power source changes, which silently disables the whole design.

Re-running the script is safe and replaces both tasks. `-Unregister` removes
them.

### Step 5 - Provision the BIOS password

Skip this if the fleet has no BIOS admin password. If it does, run Provision
from the Ninja agent session that can read the Secure Custom Field:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File C:\ProgramData\DellFleet\Invoke-DcuUpdate.ps1 -Mode Provision
```

On a bench host without Ninja, set `dcuBiosPassword` for that one process
first. Provision reads the field, generates the encrypted pair with
`dcu-cli.exe /generateencryptedpassword`, and writes
`C:\ProgramData\DellFleet\bios.secret` as DPAPI `LocalMachine` ciphertext
with an ACL of exactly SYSTEM and Administrators and inheritance cut.

Verify:

```powershell
Get-Content C:\ProgramData\DellFleet\state.json
icacls C:\ProgramData\DellFleet\bios.secret
```

`state.biosPassword` should be `provisioned`. The ACL should list only
SYSTEM and Administrators. A local administrator can still decrypt the file;
the ACL is the on-box boundary, and a copy taken off the box decrypts to
nothing.

To arm the campaign at the same time, add `-ArmCampaign`:

```powershell
... -Mode Provision -ArmCampaign
```

### Step 6 - Trigger a run

From NinjaOne, use `-Mode Trigger`. It runs `schtasks /run /tn DellFleet-Run`
and waits for the run to appear. A refusal caused by `IgnoreNew` is treated
as success because an instance is already doing the work.

```powershell
... -Mode Trigger
```

For a watched bench run, you can run the Worker directly:

```powershell
... -Mode Worker
```

Run the Worker twice back to back before you trust the task. The second run
must apply nothing, exit 0, and move only `lastRunUtc`, `runId`, and
`logPath`.

### Step 7 - Publish and verify

```powershell
... -Mode Publish
Get-Content C:\ProgramData\DellFleet\state.json
```

Publish writes four Ninja custom fields: `DCUStatusCard`,
`DCULastRunResult`, `DCUInstalledVersion`, `DCURebootRequired`. On a bare
host without the Ninja cmdlets, it logs the values and writes the status card
fallback under `C:\Temp\DellUpdateLogs`.

## 6. NinjaOne wiring

### Custom fields

Create these four text custom fields:

- `DCUStatusCard` - human-readable status card.
- `DCULastRunResult` - `result` / `reason` summary.
- `DCUInstalledVersion` - DCU version and app code.
- `DCURebootRequired` - `yes (N h)` while a flash is staged.

### Secure Custom Field

Create a Secure Custom Field named `dellBiosPassword`, or set
`dcuBiosPasswordField` to the name you use. Provision reads it. The field is
the source of truth; `bios.secret` is a cache for the task-spawned Worker,
which has no agent session and cannot call `Ninja-Property-Get`.

### Automations

| Automation | Mode | Notes |
|---|---|---|
| Dell DCU - Run now | `-Mode Trigger` | Thin trigger; no work in the agent. |
| Dell DCU - Publish | `-Mode Publish` | Reads `state.json`; no work. |
| Dell DCU - Provision | `-Mode Provision` | Agent-launched on contact. Add `-ArmCampaign` to arm the campaign. |
| Dell DCU - Apply held class | `-Mode NetworkApply -Category network` or `storage` | Operator-invoked only. AC, window, reconnect guard. |
| Dell DCU - AppSec | `-Mode AppSec` | Operator or scheduled lane for Dell security advisories. |

Do not schedule `-Mode Worker` directly in NinjaOne. The scheduled task does
the work, so an agent timeout or a closed session cannot abort a run. Use
Trigger.

## 7. Modes

| Mode | What it does | Admin |
|---|---|---|
| `Preflight` | Read-only inventory as JSON on stdout and `preflight-<stamp>.json`. No state write. | no |
| `Worker` | The real run: gates, bootstrap, scan, one class, apply, record `state.json`. | yes |
| `Verify` | Post-boot check of a staged flash. Never reboots. | yes |
| `Trigger` | `schtasks /run /tn DellFleet-Run`, then waits for the run to appear. | no |
| `Publish` | `state.json` to the four Ninja fields and the status card. | no |
| `NetworkApply` | Assisted lane: applies one held category (`network` or `storage`) with the reconnect guard armed. | yes |
| `AppSec` | Security-advisory lane: scan, then apply `-updateType application` at `dcuUpdateSeverity`. | yes |
| `Provision` | Read the BIOS password from the secure field, generate the encrypted pair, cache it. `-Clear` removes the cache; `-ArmCampaign` arms the campaign. | yes |

`Worker` and `Verify` are what the tasks call. Everything else is operator
or Ninja side.

## 8. Exit codes

| Code | Meaning | Ninja action |
|---|---|---|
| 0 | Current, or Deferred (the design working: outside the window, on battery, nothing eligible, busy, activity interrupt, DCMS down, scan failed, held by policy, clock skew, password missing) | none |
| 1 | Failed. `state.reason` says why | ticket |
| 2 | DCU missing and bootstrap failed | ticket |
| 3010 | Staged, restart issued by this run | expect a boot; ticket if `Staged` persists past the next check-in |

A deferral exits 0 deliberately. Task Scheduler records any non-zero exit as
a failed task, so a deferral reported as 6 made every healthy laptop look
broken every afternoon. The alert would have been muted within a week, and
the one real failure would have gone unnoticed with it. Read `state.result`
and `state.reason`, not `LastTaskResult`.

`3010` stays non-zero because a staged capsule is rare and does want an
operator's eye.

## 9. Configuration reference

Ninja script variables arrive as environment variables. All are optional.

| Variable | Default | Meaning |
|---|---|---|
| `dcuWindowStart` | `19:00` | Local-time window open. Overnight windows are supported. |
| `dcuWindowEnd` | `05:59` | Window close. |
| `dcuBiosMinBattery` | `30` | Firmware floor when a battery exists. Applies even on AC. |
| `dcuDriverMinBattery` | `20` | Driver floor on battery. |
| `dcuUpdateSeverity` | `critical,security` | Firmware and AppSec lane: passed to dcu-cli `-updateSeverity`. |
| `dcuDriverSeverity` | `critical,security,recommended` | Driver lane and NetworkApply. Drivers get Recommended fixes; firmware does not. |
| `dcuBiosPassword` | empty | Optional plaintext. Never logged, never written to state, never passed empty. |
| `dcuBiosPasswordField` | `dellBiosPassword` | Secure Custom Field Provision reads. Falls back to `dcuBiosPassword` when the cmdlet or field is absent. |
| `dcuEncryptionKey` | empty | Key for the encrypted pair. Used only when no plaintext password is set. |
| `dcuEncryptedPassword` | empty | Blob from `/generateencryptedpassword`, paired with `dcuEncryptionKey`. |
| `dcuEncryptedPasswordFile` | empty | File holding the blob, used when no inline blob is set. |
| `dcuWifiProfile` | empty | WLAN profile for the reconnect guard. Discovered if empty. |
| `dcuProbeHost` | empty | Post-apply reachability probe target. |
| `dcuProbePort` | `443` | Probe port. |
| `dcuInstallNoDownload` | `yes` | Bundle-first bootstrap from `-Root`. |
| `dcuAllowReboot` | `no` | Accepted and ignored. The firmware path restarts the host itself. |
| `dcuLogRetentionDays` | `14` | Run artifacts older than this are pruned on the Worker path. |
| `dcuCampaignPower` | `yes` | Arm the AC stay-awake baseline while firmware is owed. |
| `dcuWuPauseHours` | `72` | Windows Update UX pause while the campaign is armed. Self-expiring. |
| `dcuServicingRebootMax` | `2` | Servicing reboots the run may take per night before escalating. |

### Critical configuration gotcha

A task-spawned Worker inherits the machine environment, not the Ninja
script's process environment. `Register-DcuTasks.ps1` persists only
`dcuWindowStart` and `dcuWindowEnd` to machine scope. If you need a
non-default value for any other setting on the scheduled path, write it at
machine scope yourself, for example:

```powershell
[Environment]::SetEnvironmentVariable('dcuBiosMinBattery', '40', 'Machine')
```

New processes see the change; no reboot is needed. The alternative is to
accept the defaults. The `dcuBiosPassword` secure field is the exception:
Provision carries it into `bios.secret`, so the Worker does not need the
variable.

## 10. Update policy

### One class per run

A run applies either `bios,firmware` or `driver`, never both. A mixed
invocation can stage drivers and then die on the BIOS refusal.

### Severity

- Firmware and AppSec: `dcuUpdateSeverity`, default `critical,security`.
- Drivers and NetworkApply: `dcuDriverSeverity`, default
  `critical,security,recommended`.

DCU maps catalog `urgency=Urgent` onto `-updateSeverity=critical`. A catalog
that uses only `Urgent` and `Recommended` selects no drivers at
`critical,security`; the driver lane adds `recommended` so those fixes are
picked up without widening the firmware filter.

### Held categories

dcu-cli has no per-package select or exclude. Exclusion is a category
allow-list built from the scan report and handed to
`-updateDeviceCategory`:

| Class | Denied categories | Reason |
|---|---|---|
| `firmware` (`bios,firmware`) | `network` | A NIC driver update can kill remote access. |
| `driver` | `network`, `storage` | Same, plus a boot-critical RST/RAID/AHCI swap has no remote repair. |

Everything else is allowed, so BIOS and non-network firmware coverage stays
intact. A package whose category the report does not state falls to `others`
and stays eligible. If every eligible package is denied, the run defers
`HeldByPolicy`.

Held packages are listed in the status card and in `state.held`. They are
not failures. A critical or security held package is applied through
`-Mode NetworkApply`, by a person, on AC, inside the window, with the
reconnect guard armed.

### AppSec

Dell security advisories are type `application`, so the Worker's
firmware/driver filter never sees them. `-Mode AppSec` scans, keeps only
`class=application, category=security` to decide whether to run, and applies
`-updateType application` at `dcuUpdateSeverity`. It is not in the two
SYSTEM tasks.

## 11. BIOS password

The password does not have to reach the task's environment.

- `-Mode Provision` reads the Secure Custom Field, generates the encrypted
  pair, and writes `bios.secret`.
- The Worker resolves credentials in this order: environment plaintext
  (`dcuBiosPassword`), environment pair (`dcuEncryptionKey` plus
  `dcuEncryptedPassword` or `dcuEncryptedPasswordFile`), then the stored
  pair.
- A partial environment pair is `CredentialIncomplete`, not a prompt to fall
  back to the cache.
- Rotation: edit the field. The next Provision regenerates the blob, reusing
  the key already on disk.
- Decommission: `-Mode Provision -Clear`, or empty the field and let the
  next Provision remove the cache.

The two wire forms use different dcu-cli verbs. The wrapper picks the right
one; do not mix them:

| Form | Verb sequence |
|---|---|
| Plaintext `-biosPassword` | `/configure -biosPassword` then `/applyUpdates` |
| Encrypted pair | `/applyUpdates` only |

`-biosPassword` on `/applyUpdates` returns exit 106. The encrypted pair on
`/configure` also returns 106. A corrupt or foreign blob fails before the
scan with exit 2501.

To generate a pair by hand on a Dell host:

```powershell
& 'C:\Program Files\Dell\CommandUpdate\dcu-cli.exe' /generateencryptedpassword `
  -encryptionkey="<key>" -password="<bios-password>"
```

Do not add `-outputPath`; 5.7.2 rejects every folder as a reserved folder
with exit 107. With no output path, the command prints one line,
`Encrypted password: <blob>`, and exits 0. The key must be at least six
non-whitespace characters and include an uppercase letter, a lowercase
letter, and a digit.

Never hardcode the password or key in a `.ps1` file or a committed config.

## 12. Campaign mode

The campaign is for a fleet that owes firmware and needs the laptops awake
and Windows Update quiet until the flash lands.

- `-Mode Provision -ArmCampaign` arms it now.
- The Worker also enters the campaign on any scan that proves firmware is
  owed, and on a daytime trigger when `state.result` is not `Current`.
- It snapshots the AC index of `STANDBYIDLE`, `HIBERNATEIDLE`, `DISKIDLE`,
  and `LIDACTION` under the active scheme, sets them to stay awake, verifies
  by registry readback, and writes `power-campaign.json`. DC indices are
  untouched and critical-battery hibernate stays on.
- It sets the Windows Update UX pause (`PauseUpdatesStartTime` plus a
  computed `PauseUpdatesExpiryTime`, default +72 h). The pause expires on
  its own if the restore never runs.
- The first scan that proves no firmware is owed restores the baseline,
  clears the pause, deletes `power-campaign.json`, and logs
  `Campaign complete on this host`.
- Deferrals, including `ScanFailed` and `NeedsBiosPassword`, leave the
  campaign exactly as it was. Only proof of no debt releases it.

If a host owes a reboot while firmware is also owed, the run takes the
servicing reboot itself, in-window, on AC, after ensuring the WU pause. It
writes `Deferred(ServicingReboot)` and `state.servicingReboot{night,count}`
before the restart, and is bounded at `dcuServicingRebootMax` per night. A
host that exhausts the budget records `Failed(ServicingRebootLoop)` and gets
a ticket.

## 13. State and logs

### state.json

`C:\ProgramData\DellFleet\state.json` is replaced atomically. Important
fields:

| Field | Meaning |
|---|---|
| `result` | `Current`, `Deferred`, `Staged`, `Failed` |
| `reason` | Machine-readable cause, for example `OutsideWindow`, `NoAC`, `RebootPending`, `Busy`, `DCMSDown`, `NeedsBiosPassword`, `BiosPasswordRejected`, `HeldByPolicy`, `FlashNotLanded`, `ScanFailed`, `ActivityInterrupt` |
| `detail` | Extra text for the reason |
| `staged` | `target`, `attempts`, `firstSeenUtc`, `rebootRequestedUtc` |
| `held` | Packages removed by policy, with category and severity |
| `power`, `installed`, `pendingReboot` | Last observed facts |
| `holdArmed` | Whether a sleep hold is believed active |
| `biosPassword` | `absent`, `provisioned`, or `rejected` - never the value |
| `catalogDate` | UTC date of the scan report DCU wrote |
| `provenance` | `scriptVersion`, `engineSha256`, `dcuVersion`, `policyVersion`, `runId` |
| `applied` | Packages from the last run that applied or staged something |
| `lastRunUtc`, `runId`, `logPath` | Last run identity |
| `servicingReboot` | `night`, `count` for the per-night servicing budget |

Read `result` and `reason` together. A `Deferred` run did not apply
anything; do not treat an old `applied` list as this run's result.

### Logs

| Path | Contents |
|---|---|
| `C:\Temp\DellUpdateLogs\dcu-rmm-<stamp>-<id>.log` | Wrapper log for one run |
| `C:\Temp\DellUpdateLogs\engine-<stamp>-firmware.log` | Engine log for a firmware run |
| `C:\Temp\DellUpdateLogs\engine-<stamp>-driver.log` | Engine log for a driver run |
| `C:\Temp\DellUpdateLogs\DCU-CLI-<stamp>-ApplyUpdates.log` | dcu-cli apply log |
| `C:\Temp\DellUpdateLogs\DCU-CLI-<stamp>-Configure.log` | dcu-cli configure log, only when a plaintext password was used |
| `C:\Temp\DellUpdateLogs\scan-<stamp>\DCUApplicableUpdates.xml` | Scan report |
| `C:\Temp\DellUpdateLogs\preflight-<stamp>.json` | Preflight inventory |
| `C:\Temp\BIOS-Update\Install-DCU.log` | Installer chain log |

Logs are pruned after 14 days on the Worker path. The log named by
`state.logPath` is kept even if it is older, so an alert that points at it
does not find a missing file.

## 14. Troubleshooting by reason

| Reason | Meaning | Action |
|---|---|---|
| `OutsideWindow` | Local time is outside `dcuWindowStart`-`dcuWindowEnd` | Normal. Check the window if it never runs. |
| `NoAC` | Firmware requires mains power | Plug the laptop in. A desktop with no battery reads as AC. |
| `LowBattery` | Battery below the class floor | Charge it. BIOS needs 30 percent even on AC; drivers need 20 percent on battery. |
| `RebootPending` | Host owes a reboot | With firmware owed and AC, the run takes the servicing reboot itself. If it stays stuck, check `servicingReboot` and the WU state. |
| `Busy` | Another run or DCU instance holds the lock | Next trigger retries. |
| `ActivityInterrupt` | DCU aborted because Windows Update or the console was busy | Nothing installed. Next window retries. The campaign pauses WU to reduce this. |
| `DCMSDown` | Dell Client Management Service is not running | The run tries one start, then defers. Check the service if it stays down. |
| `Network` | Scan network/catalog failure | Check internet, proxy, and `dl.dell.com` access. |
| `ScanFailed` | Scan wrote no parseable report | Next run rescans. It is not `Current`, and it does not release the campaign. |
| `HeldByPolicy` | Every outstanding package is in a held category | Use `-Mode NetworkApply` for a critical/security held package. |
| `NeedsBiosPassword` | The BIOS refused the run and no credential was supplied | Provision the secure field. |
| `BiosPasswordRejected` | A credential was supplied and the BIOS refused it | Fix the field. Not retried automatically. |
| `CredentialIncomplete` | Half an environment pair is set | Supply both key and blob, or neither. |
| `CredentialUndecodable` | The encrypted blob is corrupt or from another key | Re-provision. Do not retry the same pair. |
| `CredentialSourceUnavailable` | Provision could not read the field | The cache is kept. Retry when the agent can read the field. |
| `CredentialGenerate` | The generator produced no parseable blob | Check `dcu-cli.exe` and the key rules. |
| `FlashNotLanded` | SMBIOS did not change after a flash | Attempt 1 re-seals and defers; attempt 2 is a fresh stage. A second miss is a site visit. |
| `RebootFailed` | Capsule staged, restart refused twice | Any boot now flashes. Ticket the host. |
| `ServicingRebootLoop` | The per-night servicing budget is exhausted and the host still owes a reboot | Ticket. |
| `EngineError` | dcu-cli returned an unhandled code | Read the engine and `DCU-CLI-*-ApplyUpdates.log`. |
| `DcuMissing` / `InstallerMissing` | DCU is absent and the bootstrap failed | Copy the payload installers, then re-run. |
| `NetworkUnreachable` | The NetworkApply probe could not reach its target | Check the adapter and the probe host. |
| `ClockSkew` | The clock moved backwards | Fix the time. |
| `WindowHeadroom` | Less than 10 minutes of window left | Next window. |
| `HoldUnprovable` | The sleep hold could not be proven | Check the power scheme and permissions. |

## 15. Gotchas

These are measured behavior, not guesses.

- **DCU rejects a reserved `-outputlog` folder.** A path inside a folder
  named `DCU` returns exit 107. The scripts log under
  `C:\Temp\DellUpdateLogs`, which is safe. Keep it that way.
- **`-updateDeviceCategory` has a fixed vocabulary.** It accepts only
  `audio`, `video`, `network`, `storage`, `input`, `chipset`, `others`.
  `BIOS`, `firmware`, and `security` are not valid values and return exit
  107 before any download.
- **dcu-cli has no per-package select or exclude.** The only implementable
  outcomes are "everything in the class" or "nothing in the class". The
  category allow-list is the exclusion mechanism.
- **Plaintext and encrypted passwords live on different verbs.** See
  section 11.
- **A refused BIOS apply is not reliably an exit code.** The same refusal
  returned 1 and 0 on different runs. The engine checks dcu-cli's log line
  (`BIOS Update failed due to incorrect BIOS Password`) and records
  `NeedsBiosPassword` or `BiosPasswordRejected`. Do not build a wrapper
  that trusts exit 7 alone.
- **DCU's UserActivityMonitor can abort an install while Windows Update
  runs, and dcu-cli exits 0.** The wrapper detects the log line
  `will get installed after UserActivity Completes` and records
  `ActivityInterrupt`. DCU queues the install; whether that queue re-fires
  on its own is not verified. The campaign's WU pause is the mitigation.
- **`/scan` can exit 5 with no report while a capsule is armed.** The
  wrapper reads Dell's per-package log, detects the armed capsule, and
  treats the host as `Staged` instead of publishing `Current`.
- **Task Scheduler treats a non-zero exit as a failed task.** Deferrals exit
  0 by design. Alert on `state.result` age, not the task code.
- **A task-spawned Worker does not inherit Ninja script variables.** Only
  the two window settings are persisted by `Register-DcuTasks.ps1`. Set
  other overrides at machine scope.
- **The Task Scheduler operational log must be enabled** or the resume
  trigger (event 108) never fires. `Register-DcuTasks.ps1` enables it.
- **Fast Startup can skip the AtStartup trigger.** `DellFleet-Verify` also
  triggers on resume, which is why the resume trigger exists.
- **Windows task defaults gate on battery.** Both tasks explicitly disable
  `DisallowStartIfOnBatteries` and `StopIfGoingOnBatteries`. Do not remove
  those settings.
- **There is no idle gate.** A SYSTEM task in session 0 cannot read the
  logged-on user's last input. A user working inside the window can be
  restarted. The restart is `shutdown /r /t 0 /f`, with no countdown and
  no app-saving prompt. Tell users to save their work before the window.
- **BitLocker is suspended for exactly one reboot.** `-RebootCount 1`
  auto-resumes protection on the flash boot. If the flash does not land,
  Verify re-seals before deferring. A second boot with the old PCR profile
  and protection still off is a recovery prompt.
- **A second flash miss is a site visit.** The chain is bounded at two
  attempts. Do not build a retry loop.
- **SYSTEM cannot run `netsh wlan connect`.** The reconnect guard uses
  profile autoconnect plus one `WlanSvc` restart. The WLAN profile must be
  all-user; a per-user profile reconnects only when that user logs on.
- **Dell's CDN rejects the default PowerShell User-Agent with HTTP 403.**
  The installer download path sends a browser User-Agent. Prefer the
  bundled payload.
- **Payload installers are git-ignored.** They ship by file copy. A fresh
  clone has the scripts but not the `.exe` files.
- **Only the .NET Desktop Runtime works.** The base runtime does not
  satisfy DCU.
- **The installer matches the DCU version exactly.** `Install-DCU.ps1`
  compares the registry `ProductVersion` to `5.7.2`; a build-suffixed
  string is treated as different and triggers a reinstall. Check the
  registry value if a host reinstalls on every run.
- **`dcuAllowReboot` is accepted and ignored.** The firmware path restarts
  the host itself because a staged capsule flashes at the next boot
  regardless.
- **`state.applied` can be stale on a deferred run.** Read `result` and
  `reason` together.

## 16. Best practices

### Rollout

1. **Ring 0:** bench plus one IT laptop per model and connectivity class,
   for 5 business days. Include one BIOS-password-protected model per
   tenant so the credential map is built before Ring 1.
2. Provision the protected model first, leave it a day, then confirm a
   scheduled Worker reaches the flash with no environment secret.
3. Confirm the scan report's `category` strings are accepted by
   `-updateDeviceCategory` (no exit 106) and that a pending BIOS survives
   the filter.
4. Run the flash chain once on a model that stages a BIOS, and run the
   post-boot Verify.
5. **Ring 1:** 5-10 percent per tenant, 72 hours.
6. **Ring 2:** the remaining fleet.

Stop rules for any ring: any BitLocker prompt, any brick, more than 2
percent failures of one signature, any unattended network-class loss, or two
failures of one `video` or `storage` signature. Success is "converged within
one AC cycle at 95 percent or better", not "the script exited 0".

### Monitoring

- Alert on `state.result = Failed`, on `Staged` older than 12 hours, on
  `biosPassword = rejected`, and on a host with no successful run in N days.
- Do not alert on a deferral. Deferrals are the design working.
- Publish after runs so the status card carries `Held:` lines and the
  reboot age.
- Keep the `state.logPath` log until the ticket closes.

### Security

- Use the Secure Custom Field, not plaintext, for BIOS passwords.
- Never commit a password or key.
- Keep `C:\ProgramData\DellFleet` restricted. `bios.secret` is DPAPI
  `LocalMachine` ciphertext with an ACL of SYSTEM and Administrators, but a
  local administrator can still decrypt it.
- Rotate by editing the field; the next Provision rewrites the blob.
- Decommission with `-Mode Provision -Clear`, and remove the Ninja fields
  and automations.

### Operations

- Use `-Mode Trigger` from NinjaOne; let the scheduled task do the work.
- Keep the window outside working hours for the site. The default is 19:00
  to 05:59 local time; a fleet across time zones needs a per-site window.
- Tell users to save work before the window and leave the laptop plugged in
  and powered on.
- Use `-Mode NetworkApply` only on AC, inside the window, with the guard
  armed. Never schedule it unattended.
- Run Preflight after any change to the folder, the payload, or the window.
- Re-run `Register-DcuTasks.ps1` after changing the window; it persists the
  new values.
- Let a Worker run with no firmware owed finish the campaign before you
  decommission a host, so the power baseline and WU pause are restored.

## 17. Verification checklist

Run these before trusting a new build at fleet scale:

1. `-Mode Preflight` returns valid JSON with the expected power, DCU, DCMS,
   BitLocker, credential, and window values.
2. `Register-DcuTasks.ps1` creates both tasks; `Get-ScheduledTask` shows
   the triggers and the SYSTEM principal.
3. `-Mode Provision` writes `bios.secret`; the ACL is exactly SYSTEM and
   Administrators; `state.biosPassword` is `provisioned`.
4. `-Mode Worker` run twice back to back: the second applies nothing, exits
   0, and changes only `lastRunUtc`, `runId`, and `logPath`.
5. A firmware stage writes `Staged` with `attempts` and
   `rebootRequestedUtc` before the restart call returns.
6. `-Mode Verify` after the boot reads the new SMBIOS version, clears
   `staged`, restores the hold, and reports `Current`.
7. `-Mode Publish` sets the four fields, or logs them on a bare host.
8. A forced `ScanFailed` does not publish `Current` and does not release the
   campaign.
9. The campaign baseline restores all four AC settings, clears the WU
   pause, and deletes `power-campaign.json` on a no-debt scan.

## 18. Decommission

1. Run `-Mode Provision -Clear` to remove `bios.secret`.
2. Let a no-debt Worker run release the campaign, or restore the saved
   indices from `power-campaign.json` before removing the folder.
3. Run `Register-DcuTasks.ps1 -Unregister`.
4. Remove the Ninja automations and the four custom fields.
5. Remove `C:\ProgramData\DellFleet` and, if desired, the logs under
   `C:\Temp\DellUpdateLogs`.
