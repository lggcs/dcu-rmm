# DCU-RMM

Dell Command | Update 5.7.2 fleet worker for NinjaOne-managed Windows laptops.
PowerShell 5.1 / ISE, ASCII only, no external modules.

The scheduled task does the work. NinjaOne only triggers a run and reads the
result, so an agent timeout or a closed session cannot abort an update.

Design contract lives in `FLEET-DEPLOYMENT-PLAN.md`. This folder is the
implementation; where the two differ, the differences are listed at the bottom.

Parsed and exercised end to end on a Windows bench host (2026-12-04, PS 5.1,
OptiPlex 3000): BIOS 1.43.0 staged, restart issued by the wrapper, flashed, and
`-Mode Verify` then read `Current`. The authoring host has no `pwsh`, so nothing
here is linted - each change is parsed and run on the bench before it ships.

## Documentation

- `FLEET-DEPLOYMENT-PLAN.md` - design contract, edge cases, and test matrix.
- `docs/ELI5.md` - plain-language explainer for non-technical readers.
- `docs/TECHNICIAN-DEPLOYMENT-GUIDE.md` - install, NinjaOne wiring,
  configuration, troubleshooting, gotchas, and best practices.
- `docs/END-USER-GUIDE.md` - what laptop users see and what they need to do.

## Files

| File | Role |
|---|---|
| `Invoke-DcuUpdate.ps1` | Entry point. Eight modes. Takes the mutex, decides one class, writes `state.json`. |
| `DCU-Common.ps1` | Dot-sourced helpers: logging, state, power, hold, mutex, report parser, allow-list, engine call. |
| `dell-update.ps1` | Engine (patched copy). The only code that touches BitLocker or calls `dcu-cli`. |
| `Install-DCU.ps1` | Bootstraps DCU from the local payload (bundle first, no download). |
| `Register-DcuTasks.ps1` | Creates or removes the two SYSTEM tasks. Idempotent. |

## Deploy layout

One folder, flat. Tasks and payload live together so `-Root` has a single meaning.

```
C:\ProgramData\DellFleet\
    Invoke-DcuUpdate.ps1
    DCU-Common.ps1
    dell-update.ps1
    Install-DCU.ps1
    Register-DcuTasks.ps1
    Dell-Command-Update-for-Win32_WYJ59_WIN64_5.7.2_A00.EXE
    windowsdesktop-runtime-10.0.15-win-x64.exe
    state.json          (created at first run)
    hold.json           (created when a hold is armed)
```

Runtime artifacts, created automatically:

```
C:\Temp\DellUpdateLogs\    run logs, scan reports (never reused), status card fallback
```

The payload installers are git-ignored and ship by file copy, not by git.

## Modes

| Mode | What it does | Admin |
|---|---|---|
| `Preflight` | Read-only inventory as JSON on stdout plus `preflight-<stamp>.json`. No state write. | no |
| `Worker` | The real run: pre-flight gates, bootstrap, scan, one class, apply, record `state.json`. | yes |
| `Verify` | Post-boot check of a staged flash. Never reboots. A miss re-seals protection, drops `hold.json`, and defers `FlashNotLanded`; the second attempt is a fresh stage by a later in-window `Worker`. | yes |
| `Trigger` | `schtasks /run /tn DellFleet-Run`, nothing else. | no |
| `Publish` | `state.json` to four Ninja custom fields and the status card. | no |
| `NetworkApply` | Assisted lane: applies one held category (`-Category network|storage`) with the reconnect guard armed. | yes |
| `AppSec` | Security-advisory lane: scan, then apply `-updateType application` at `dcuUpdateSeverity` (dcu-cli has no `security` device category, so severity is the selector). | yes |
| `Provision` | Agent-launched: read the BIOS password from the Ninja secure field, generate the encrypted pair, cache it for the task-spawned Worker. `-Clear` removes the cache; `-ArmCampaign` arms the campaign baseline and WU pause. | yes |

`Worker` and `Verify` are what the tasks call. Everything else is operator- or
Ninja-side.

## Exit codes

| Code | Meaning | Ninja action |
|---|---|---|
| 0 | Current, or Deferred (the design working: outside the window, on battery, nothing eligible, busy, activity interrupt, DCMS down, scan failed, held by policy, password missing, servicing reboot) | none |
| 1 | Failed. `state.reason` says why (`EngineError`, `FlashNotLanded`, `RebootFailed`, `BiosPasswordRejected`, `ServicingRebootLoop`, ...) | ticket |
| 2 | DCU missing and bootstrap failed | ticket |
| 3010 | Staged, reboot required | reboot policy |

A deferral exits 0 deliberately. Task Scheduler records any non-zero exit as a
failed task, so reporting `Deferred` as 6 made every healthy laptop look broken
every afternoon; the alert would be muted within a week and the one real failure
would go unnoticed with it. `state.json` keeps `result` and `reason` as the
taxonomy - that is where a deferral is read, not from `LastTaskResult`.

`3010` stays non-zero because a staged capsule is rare and does want an
operator's eye. It is reported by the wrapper, not by dcu-cli: the engine maps
dcu-cli exit 1 under `-NoRestart`. The firmware run that stages the capsule then
restarts the host itself, inside the window; a restart refused twice records
`Failed(RebootFailed)` rather than leaving the capsule to an arbitrary boot.

## Configuration

NinjaOne script variables arrive as environment variables. All are optional.
`dcuWindowStart` and `dcuWindowEnd` are additionally written to machine scope by
`Register-DcuTasks.ps1`, because the scheduled worker starts without the
installing process's environment.

| Variable | Default | Meaning |
|---|---|---|
| `dcuWindowStart` | `19:00` | Local-time window open (overnight windows supported) |
| `dcuWindowEnd` | `05:59` | Window close |
| `dcuBiosMinBattery` | `30` | Firmware floor when a battery exists |
| `dcuDriverMinBattery` | `20` | Driver floor |
| `dcuUpdateSeverity` | `critical,security` | Firmware and `AppSec` lane: passed to dcu-cli `-updateSeverity` |
| `dcuDriverSeverity` | `critical,security,recommended` | Driver lane (and `NetworkApply`): drivers get Recommended fixes, firmware does not |
| `dcuBiosPassword` | empty | Optional. Never logged, never written to state, never passed empty |
| `dcuBiosPasswordField` | `dellBiosPassword` | Secure Custom Field `-Mode Provision` reads (falls back to `dcuBiosPassword` when the cmdlet or the field is absent) |
| `dcuEncryptionKey` | empty | Optional. Key for the encrypted pair; used only when no plaintext password is set |
| `dcuEncryptedPassword` | empty | Optional. Blob from `/generateencryptedpassword`, paired with `dcuEncryptionKey` |
| `dcuEncryptedPasswordFile` | empty | Optional. File holding the blob; used when no inline blob is set |
| `dcuWifiProfile` | empty | WLAN profile for the reconnect guard; discovered if empty |
| `dcuProbeHost` | empty | Post-apply reachability probe target |
| `dcuProbePort` | `443` | Probe port |
| `dcuInstallNoDownload` | `yes` | Bundle-first bootstrap from `-Root` |
| `dcuAllowReboot` | `no` | Reserved and not consulted: the firmware path restarts the host itself when it stages inside the window |
| `dcuLogRetentionDays` | `14` | Run artifacts older than this are pruned on the Worker path |
| `dcuCampaignPower` | `yes` | Arm the AC stay-awake baseline while firmware is owed |
| `dcuWuPauseHours` | `72` | Windows Update UX pause while the campaign is armed; self-expiring |
| `dcuServicingRebootMax` | `2` | Servicing reboots the run may take per night before escalating |

## BIOS credential

The password does not need to reach the task's environment. `-Mode Provision`
runs from a NinjaOne agent session, reads the Secure Custom Field
(`dcuBiosPasswordField`, default `dellBiosPassword`, falling back to the plain
`dcuBiosPassword` variable), asks dcu-cli to generate the encrypted pair and
writes it to `C:\ProgramData\DellFleet\bios.secret`.

- The field is the source of truth; the file is a cache. The task-spawned Worker
  has no agent session and no `Ninja-Property-Get`, so the cache is what it reads.
- The file holds DPAPI `LocalMachine` ciphertext: copied off the box, or restored
  from a backup, it decrypts to nothing. `LocalMachine` is **not** per-user - any
  local process can decrypt it - so the ACL is the boundary on the box
  (`SYSTEM` + `Administrators`, inheritance cut; `C:\ProgramData` otherwise grants
  `Users` read). A local administrator is out of scope for every option here.
- Environment settings still win over the cache: `dcuBiosPassword` (plaintext,
  two-step `/configure`) first, then `dcuEncryptionKey` +
  `dcuEncryptedPassword`/`dcuEncryptedPasswordFile`. A *partial* pair reports
  `CredentialIncomplete` rather than being patched over by a stored blob.
- Rotation: edit the field; the next Provision regenerates the blob, reusing the
  key already on disk. Decommission: `-Mode Provision -Clear`, or empty the
  field and let the next Provision remove the cache.
- A successful provision changes only `state.biosPassword`. `result`, `reason`
  and `exitCode` keep describing the last update run; the next Worker re-evaluates
  any credential failure that is still published.
- `/generateencryptedpassword` only accepts `-password=`, and `-securePassword`
  prompts, so the generator's command line carries the plaintext. That is the
  agent-launched Provision process only - the Worker and the flash path never
  see it.

## Apply policy

dcu-cli has no per-package select or exclude. Exclusion is therefore a category
allow-list, built from the scan report and handed to `-updateDeviceCategory`.
That flag has a fixed vocabulary (`audio,video,network,storage,input,chipset,
others`) with no `BIOS` or `Firmware` value; passing one returns exit 107 before
anything is downloaded. Firmware runs are therefore selected by `-updateType`
alone, with the flag omitted - and because omission also drops the only means of
exclusion, one held BIOS/firmware package defers the whole firmware class.

Drivers keep the filter:

| Class | Denied categories | Reason |
|---|---|---|
| `firmware` (`bios,firmware`) | `network` | Intel 8260 field incident: NIC driver killed remote access |
| `driver` | `network`, `storage` | Same, plus a boot-critical RST/RAID/AHCI swap has no remote repair |

Everything else is allowed, so BIOS and non-network firmware coverage is intact.
A package whose category the report does not state falls to `others` and stays
eligible; if every eligible package is denied, the run defers `HeldByPolicy`.

Denied packages are applied only through `-Mode NetworkApply`, invoked by a
person, on AC, inside the window, with the reconnect guard armed.

Severity is per class: firmware and the `AppSec` lane use `dcuUpdateSeverity`
(`critical,security`), drivers and `NetworkApply` use `dcuDriverSeverity`
(`critical,security,recommended`). Recommended driver fixes are therefore
picked up without widening the firmware filter.

Security applications (DSA advisories) are not in `Worker`'s type filter. They
are applied by `-Mode AppSec`, which scans, skips the run when the report has no
`class=application, category=security` package, and otherwise calls
`-updateType application -updateSeverity <dcuUpdateSeverity>`. The report
category `security` is **not** a valid `-updateDeviceCategory` value (dcu-cli
5.7.2 accepts only `audio,video,network,storage,input,chipset,others`; passing
`security` returns exit 107), so severity is the selector and the scan-side
filter only decides whether to run. Trigger it from NinjaOne or by hand; it is
not in the two SYSTEM tasks.

## Campaign

While firmware is owed, the run can keep the host awake on AC and pause
Windows Update until the flash lands.

- `-Mode Provision -ArmCampaign` arms it now. The Worker also enters it on a
  scan that proves firmware is owed, and on a daytime trigger when
  `state.result` is not `Current`.
- The baseline snapshots the AC index of `STANDBYIDLE`, `HIBERNATEIDLE`,
  `DISKIDLE` and `LIDACTION`, sets them to stay awake, verifies by registry
  readback and writes `power-campaign.json`. DC indices and critical-battery
  hibernate are untouched.
- The Windows Update UX pause is set for `dcuWuPauseHours` (default 72 h) and
  expires on its own if the restore never runs.
- The first scan that proves no firmware is owed restores the baseline, clears
  the pause and deletes `power-campaign.json`. A deferral, including
  `ScanFailed`, leaves the campaign armed.
- If a servicing reboot is also owed, the run takes it in-window on AC, at most
  `dcuServicingRebootMax` per night, then `Failed(ServicingRebootLoop)`.

## Flash transaction

Staging is the irreversible act: once the DUP runs, any boot flashes the
capsule. So the stage and the restart are one transaction, bounded at two
attempts, and the restart belongs to the run that staged it.

Gates, checked before the DUP is invoked:

| Gate | Refusal |
|---|---|
| Mains power | `Deferred/NoAC` |
| No foreign reboot owed | `Deferred/RebootPending` |
| BitLocker not On, or On with a TPM protector | `Deferred/BitLockerNoTpm`, `Deferred/BitLockerUnknown` |
| At least 10 min of window left | `Deferred/WindowHeadroom` |
| Persistent hold armed and provable | `Deferred/HoldUnprovable` |
| Fewer than two prior attempts | `Failed/FlashNotLanded` |

The 10 minutes are measured against the same `HH:mm` pair as the window gate: a
stage takes time, and the flash it triggers needs the window it was measured in.

On 3010 the run writes `Staged` to `state.json` first, then calls
`shutdown /r /t 0 /f` with a coded reason. The write comes first because `/t 0`
can end the process before it returns, and `Verify` at the next boot only acts
on `result=Staged`. A refused restart is retried once, then recorded as
`Failed/RebootFailed`: a live capsule with no owner is worse than a ticket.

An armed capsule found at scan time (`Get-DcuArmedFlash`) is treated as the
staged firmware package rather than skipped, and the engine is not invoked
again for it - re-running would download and stage the same capsule twice.

## State

`C:\ProgramData\DellFleet\state.json`, replaced atomically (`File.Replace`, so a
reader sees the old or the new file and never a torn one).

| Field | Meaning |
|---|---|
| `result` | `Current`, `Deferred`, `Staged`, `Failed` |
| `reason` | Machine-readable cause (`NoAC`, `OutsideWindow`, `RebootPending`, `Busy`, `DCMSDown`, `NeedsBiosPassword`, `BiosPasswordRejected`, `CredentialIncomplete`, `CredentialUndecodable`, `CredentialSourceUnavailable`, `CredentialGenerate`, `HeldByPolicy`, `FlashNotLanded`, `NetworkUnreachable`, ...) |
| `staged` | `target`, `attempts`, `firstSeenUtc`, `rebootRequestedUtc`. The only latch in the design |
| `held` | Packages removed by policy, with category and severity |
| `power`, `installed`, `pendingReboot` | Last observed facts, for publishing |
| `holdArmed` | Whether a sleep hold is believed active |
| `biosPassword` | `absent`, `provisioned`, `rejected` - never the value |
| `catalogDate` | UTC date of the scan report DCU wrote (catalog as fetched) |
| `provenance` | `scriptVersion`, `engineSha256`, `dcuVersion`, `policyVersion`, `runId` |

`hold.json` holds the original power indices plus a 90 minute expiry, so a crashed
run is repaired on the next start rather than left holding sleep forever.

## Tasks

Both run as SYSTEM, battery gates disabled, 2 h execution limit, 2 restarts at
15 min (a non-zero exit does not trigger a restart - measured - so a deferral is
not retried three times).

| Task | Triggers | Mode |
|---|---|---|
| `DellFleet-Run` | startup, logon, Kernel-Power 105, TaskScheduler 108, every 4 h with 30 min random delay, daily at `dcuWindowStart` | `Worker` |
| `DellFleet-Verify` | startup + 2 min, Kernel-Power 105, TaskScheduler 108 | `Verify` |

`Register-DcuTasks.ps1` also enables `Microsoft-Windows-TaskScheduler/Operational`;
without it the 108 resume trigger never fires.

## Bench run (through the door)

1. Copy this folder to `C:\ProgramData\DellFleet`, payload installers included.
2. `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-DcuUpdate.ps1 -Mode Preflight`
   Save the JSON. This is T-P1 and the first real parse of every file.
3. `.\Register-DcuTasks.ps1` - creates both tasks and enables the log.
4. `.\Invoke-DcuUpdate.ps1 -Mode Provision` - on a tenant, from the agent session
   that can read the field; on the bench, with `dcuBiosPassword` set for that one
   process. Confirm `state.json` says `biosPassword: provisioned` and that
   `icacls C:\ProgramData\DellFleet\bios.secret` lists only SYSTEM and
   Administrators.
5. `schtasks /run /tn DellFleet-Run`, or `-Mode Worker` directly while watching.
   The task starts with no environment, so the credential it uses is the cache.
6. `.\Invoke-DcuUpdate.ps1 -Mode Publish` - on a bare host the four fields are
   logged instead of set; the card lands in `C:\Temp\DellUpdateLogs`.
7. `Get-Content C:\ProgramData\DellFleet\state.json`.

Run `-Mode Worker` twice back to back for T-P17 before trusting the task:
the second run must apply nothing and move only `lastRunUtc`/`runId`/`logPath`.

Full matrix, T-P1 to T-P19, is section 10 of the plan. The three that gate
shipping this build:

- **T-P8** category filter: argv carries the allow-list, dcu-cli does not answer
  106, and a pending BIOS still appears in the filtered firmware run.
- **T-P14** flash chain: one mismatch re-seals and defers `FlashNotLanded`; the
  second attempt is a fresh in-window stage, and a second mismatch ends in
  `Failed(FlashNotLanded)` with no third attempt.
- **T-P19** crash ordering: kill after arming before `Staged`; next run restores
  the hold, logs the orphan, and does not flash. Also kill after `Staged` but
  before the restart call; the next run must find the capsule armed and restart
  again rather than report `Current`.

## Bench findings (2026-12-04, Latitude E7470)

Measured on the host, not assumed:

- dcu-cli maps catalog `urgency=Urgent` onto `-updateSeverity=critical`. A scan
  filtered with `critical` returned exactly the one Urgent package; the same
  scan with `security` matched nothing and returned 500 with no report file.
- With `critical,security`, this catalog selects no drivers at all (touchpad,
  DPTF and ME are all Recommended). The run ends `Current` with `applied: []`
  and `detail: no package matched the severity filter`. The driver lane now
  defaults to `dcuDriverSeverity=critical,security,recommended`; verified by
  argv with `optional` (no download) and left unexercised at the full
  Recommended download.
- `-updateDeviceCategory` accepts only
  `audio,video,network,storage,input,chipset,others` (dcu-cli `/applyUpdates
  -help`). The report category `Security` is not a filter value: passing
  `-updateDeviceCategory=security` returns exit 107. The `AppSec` lane therefore
  uses `-updateType application` plus severity, and the scan-side
  `category=security` filter only decides whether to run.
- `AppSec` applied DSA-2021-088 on the bench: exit 0, state `Current`,
  `class: application`, `applied: {Dell Security Advisory Update -
  DSA-2021-088}`. BitLocker was suspended and resumed by the engine around it.
- The error-path marker checks compared a *command* with `-ne`, which
  PowerShell parses as a parameter named `ne`. Every failure branch
  (firmware/driver/AppSec) threw a binding error and exited 0 without writing
  state. Fixed by parenthesizing the call; the AppSec run then recorded
  `Failed/EngineError` honestly instead of vanishing.
- A severity-filtered scan that matches nothing writes no report file, so 500
  there is indistinguishable from a network failure. The Worker scans
  unfiltered; only the engine's log-sniffed 500 path depends on the marker.

## Bench findings (2026-12-04, OptiPlex 3000)

The firmware chain, end to end on hardware rather than in pieces:

- `-updateDeviceCategory=bios` returns **exit 107** before any download, with no
  error text on stdout. Firmware runs now omit the flag entirely; a category
  filter that cannot express `BIOS` is not a filter.
- dcu-cli `/scan` returns **exit 5 with no report** while DCU owes a reboot for an
  armed capsule - the service log says `Reboot required [True]`, `State =
  RebootRequired`, and no worker is spawned. The empty report was being published
  as `Current`; `Get-DcuArmedFlash` now reads Dell's per-package log instead
  (`Capsule Update from memory`, `Update Status: 0x00000005`, `Exit Code = 2
  (Reboot Required)`), and the host is reported as `Staged`.
- `powershell.exe -Command "& script.ps1"` does not carry the script's `exit
  3010` out: the process exits 1. Appending `; exit $LASTEXITCODE` made the engine
  code observable, which is what made the staged path reachable at all.
- `Win32_Battery` is absent on desktops, so `OnAc` was false and the firmware gate
  deferred `NoAC` forever. No battery on a running host means mains power.
- The wrapper's restart is recorded: Event 1074, `NT AUTHORITY\SYSTEM`,
  `Reconfiguration (Planned) 0x80020004`, comment `DellFleet: restarting to flash
  a staged BIOS update`. `state.json` was `Staged`, `attempts=1`,
  `rebootRequestedUtc` set, *before* the shutdown call returned - the ordering
  holds under a real `/t 0`.
- After the boot, SMBIOS read 1.44.0 (from 1.43.0), `-Mode Verify` set
  `result=Current`, cleared `staged`, released the hold, and the four sleep
  settings came back to their recorded originals.
- That unit is not a stable platform: three Kernel-Power 41 records and one
  hibernation while the hold was provably armed (all four idle timeouts and
  LIDACTION zeroed on AC and DC). The hold stops idle sleep; it cannot stop a
  power button, a thermal trip, or mains loss. Do not flash it again until the
  power path is explained.

## Known limits

- Parsed and run on the bench hosts, PS 5.1.26100.9818 (2026-12-04). The authoring
  harness has no PowerShell engine, so nothing here is linted, only parsed.
- The report parser accepts category as element or attribute and falls back to
  `others`; it has never seen a real `DCUApplicableUpdates.xml` (T-P8 confirms).
- `netsh wlan connect` is blocked for SYSTEM (Location consent). The guard uses
  all-user profile autoconnect plus one `WlanSvc` restart, and an optional TCP
  probe. A profile that is not all-user cannot be repaired remotely.
- No idle gate: a SYSTEM task in session 0 cannot read the interactive user's
  last input time. v1 runs inside the window regardless.
- The hold covers the four idle timeouts and LIDACTION on AC and DC. It does not
  cover the power button, a thermal trip, or mains loss, and a capsule that is
  interrupted mid-flash is lost - the next boot does not retry it.
- `dcuAllowReboot` is accepted and ignored; the firmware path restarts on its own
  schedule because a staged capsule flashes at the next boot regardless.
- The 12 h staged escalation is a Ninja-side condition on published fields, not
  timer logic in the script.
- DCU's UserActivityMonitor can abort an install while Windows Update runs and
  still exit 0. The wrapper records `Deferred(ActivityInterrupt)`; DCU queues
  the install, and whether that queue re-fires on its own is not verified.
- A scan that writes no parseable report is `Deferred(ScanFailed)`, never
  `Current`, and it does not release the campaign. The next run rescans.
- The servicing-reboot takeover is code-reviewed and bounded per night, but it
  has not been observed firing live; the end-to-end campaign host owed no
  reboot when it flashed.
- `state.applied` describes the last run that applied or staged something, so a
  deferred run can carry a stale list. Read `result` and `reason` together.

## Deviations from the plan

1. The engine gained a third additive parameter, `-ResumeOnly`, so Verify can
   re-seal protection after a flash that never landed without the wrapper
   touching BitLocker. Rule 5 stays true: one authority, three verbs.
2. `Invoke-DcuFirmwareRun` arms and proves the persistent hold before the engine
   call, not after a 3010. A staged flash with an unprovable hold is the failure
   this ordering removes.
3. `catalogDate` is the mtime date of the report DCU wrote, not a vendor
   publication date; no verified catalog attribute exists yet.
4. The campaign baseline, the Windows Update pause and the servicing-reboot
   takeover were added after the first plan revision. They are described in
   section 5 of the plan and in `## Campaign` above.
5. `-ArmCampaign` is a Provision-only switch, so an operator can start a
   campaign without waiting for a scan to prove firmware is owed.
