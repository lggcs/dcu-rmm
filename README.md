# DCU-RMM

Dell Command | Update 5.7.2 fleet worker for NinjaOne-managed Windows laptops.
PowerShell 5.1 / ISE, ASCII only, no external modules.

The scheduled task does the work. NinjaOne only triggers a run and reads the
result, so an agent timeout or a closed session cannot abort an update.

Design contract lives in `../FLEET-DEPLOYMENT-PLAN.md`. This folder is the
implementation; where the two differ, the differences are listed at the bottom.

**Nothing here has been parsed by PowerShell yet.** The authoring host has no
`pwsh`; the first syntax check is T-P1 on the Windows bench host.

## Files

| File | Role |
|---|---|
| `Invoke-DcuUpdate.ps1` | Entry point. Seven modes. Takes the mutex, decides one class, writes `state.json`. |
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
| `Verify` | Post-boot check of a staged flash. Never reboots, never re-stages. | yes |
| `Trigger` | `schtasks /run /tn DellFleet-Run`, nothing else. | no |
| `Publish` | `state.json` to four Ninja custom fields and the status card. | no |
| `NetworkApply` | Assisted lane: applies one held category (`-Category network|storage`) with the reconnect guard armed. | yes |
| `AppSec` | Security-advisory lane: scan, then apply `-updateType application` at `dcuUpdateSeverity` (dcu-cli has no `security` device category, so severity is the selector). | yes |

`Worker` and `Verify` are what the tasks call. Everything else is operator- or
Ninja-side.

## Exit codes

| Code | Meaning | Ninja action |
|---|---|---|
| 0 | Current, or work finished without a reboot | none |
| 1 | Failed. `state.reason` says why | ticket, unless `Deferred` is also set |
| 2 | DCU missing and bootstrap failed | ticket |
| 6 | Deferred. Not an error; retried by the next trigger | none |
| 3010 | Staged, reboot required | reboot policy |

`3010` is reported by the wrapper, not by dcu-cli: the engine maps dcu-cli exit 1
under `-NoRestart`. The RMM owns the reboot.

## Configuration

NinjaOne script variables arrive as environment variables. All are optional.

| Variable | Default | Meaning |
|---|---|---|
| `dcuWindowStart` | `20:00` | Local-time window open (overnight windows supported) |
| `dcuWindowEnd` | `05:59` | Window close |
| `dcuBiosMinBattery` | `30` | Firmware floor when a battery exists |
| `dcuDriverMinBattery` | `20` | Driver floor |
| `dcuUpdateSeverity` | `critical,security` | Firmware and `AppSec` lane: passed to dcu-cli `-updateSeverity` |
| `dcuDriverSeverity` | `critical,security,recommended` | Driver lane (and `NetworkApply`): drivers get Recommended fixes, firmware does not |
| `dcuBiosPassword` | empty | Optional. Never logged, never written to state, never passed empty |
| `dcuWifiProfile` | empty | WLAN profile for the reconnect guard; discovered if empty |
| `dcuProbeHost` | empty | Post-apply reachability probe target |
| `dcuProbePort` | `443` | Probe port |
| `dcuInstallNoDownload` | `yes` | Bundle-first bootstrap from `-Root` |
| `dcuAllowReboot` | `no` | Reserved; v1 never reboots, the RMM does |

## Apply policy

dcu-cli has no per-package select or exclude. Exclusion is therefore a category
allow-list, built from the scan report and handed to `-updateDeviceCategory`:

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

## State

`C:\ProgramData\DellFleet\state.json`, written atomically (temp + move).

| Field | Meaning |
|---|---|
| `result` | `Current`, `Deferred`, `Staged`, `Failed` |
| `reason` | Machine-readable cause (`NoAC`, `OutsideWindow`, `RebootPending`, `Busy`, `DCMSDown`, `NeedsBiosPassword`, `HeldByPolicy`, `FlashNotLanded`, `NetworkUnreachable`, ...) |
| `staged` | `target`, `attempts`, `firstSeenUtc`. The only latch in the design |
| `held` | Packages removed by policy, with category and severity |
| `power`, `installed`, `pendingReboot` | Last observed facts, for publishing |
| `holdArmed` | Whether a sleep hold is believed active |
| `biosPassword` | `absent`, `provisioned`, `rejected` - never the value |
| `catalogDate` | UTC date of the scan report DCU wrote (catalog as fetched) |
| `provenance` | `scriptVersion`, `engineSha256`, `dcuVersion`, `policyVersion`, `runId` |

`hold.json` holds the original power indices plus a 90 minute expiry, so a crashed
run is repaired on the next start rather than left holding sleep forever.

## Tasks

Both run as SYSTEM, battery gates disabled, no execution time limit.

| Task | Triggers | Mode |
|---|---|---|
| `DellFleet-Run` | startup, logon, Kernel-Power 105, TaskScheduler 108, every 4 h with 30 min random delay | `Worker` |
| `DellFleet-Verify` | startup, Kernel-Power 105, TaskScheduler 108 | `Verify` |

`Register-DcuTasks.ps1` also enables `Microsoft-Windows-TaskScheduler/Operational`;
without it the 108 resume trigger never fires.

## Bench run (through the door)

1. Copy this folder to `C:\ProgramData\DellFleet`, payload installers included.
2. `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-DcuUpdate.ps1 -Mode Preflight`
   Save the JSON. This is T-P1 and the first real parse of every file.
3. `.\Register-DcuTasks.ps1` - creates both tasks and enables the log.
4. `schtasks /run /tn DellFleet-Run`, or `-Mode Worker` directly while watching.
5. `.\Invoke-DcuUpdate.ps1 -Mode Publish` - on a bare host the four fields are
   logged instead of set; the card lands in `C:\Temp\DellUpdateLogs`.
6. `Get-Content C:\ProgramData\DellFleet\state.json`.

Run `-Mode Worker` twice back to back for T-P17 before trusting the task:
the second run must apply nothing and move only `lastRunUtc`/`runId`/`logPath`.

Full matrix, T-P1 to T-P19, is section 10 of the plan. The three that gate
shipping this build:

- **T-P8** category filter: argv carries the allow-list, dcu-cli does not answer
  106, and a pending BIOS still appears in the filtered firmware run.
- **T-P14** flash chain: one mismatch re-suspends once; a second mismatch ends in
  `Failed(FlashNotLanded)` with no third attempt.
- **T-P19** crash ordering: kill after arming before `Staged`; next run restores
  the hold, logs the orphan, and does not flash.

## Bench findings (2026-12-04, DESKTOP-JCV2S6D / Latitude E7470)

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

## Known limits

- Parsed on the bench host, PS 5.1.26100.9818 (2026-12-04). The authoring
  harness has no PowerShell engine, so nothing here is linted, only parsed.
- The report parser accepts category as element or attribute and falls back to
  `others`; it has never seen a real `DCUApplicableUpdates.xml` (T-P8 confirms).
- `netsh wlan connect` is blocked for SYSTEM (Location consent). The guard uses
  all-user profile autoconnect plus one `WlanSvc` restart, and an optional TCP
  probe. A profile that is not all-user cannot be repaired remotely.
- No idle gate: a SYSTEM task in session 0 cannot read the interactive user's
  last input time. v1 runs inside the window regardless.
- `dcuAllowReboot` is accepted and unused; reboot authority stays with the RMM.
- The 12 h staged escalation is a Ninja-side condition on published fields, not
  timer logic in the script.

## Deviations from the plan

1. The engine gained a third additive parameter, `-ResumeOnly`, so Verify can
   re-seal protection after a flash that never landed without the wrapper
   touching BitLocker. Rule 5 stays true: one authority, three verbs.
2. `Invoke-DcuFirmwareRun` arms and proves the persistent hold before the engine
   call, not after a 3010. A staged flash with an unprovable hold is the failure
   this ordering removes.
3. `catalogDate` is the mtime date of the report DCU wrote, not a vendor
   publication date; no verified catalog attribute exists yet.
