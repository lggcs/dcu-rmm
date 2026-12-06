# Fleet Deployment Plan - Dell DCU on NinjaOne-managed laptops

**Status:** design contract. The scripts in this folder implement it and are
bench-verified where section 14 says so; the fleet rollout (section 13) has not
started.
**Target:** Windows 10/11 laptops, PowerShell 5.1 + ISE, Dell Command | Update 5.7.2.
**Constraints:** PowerShell and DCU only. No custom flasher. No NinjaOne access yet;
everything is tested on the bench through the door with scheduled-task workers.

Design rules: one entry point, one state file, one log stream, no service, no
database, no config file per device. If a piece can be deleted without breaking a
gate, delete it.

---

## 1. Rules

1. **DCU is the engine.** `dell-update.ps1` keeps its contract (T3 settled it). Three
   additive parameters, nothing else moves: `-UpdateDeviceCategory` (hand DCU an
   explicit category list), `-SuspendOnly` (suspend and exit 3010 without invoking
   dcu-cli; kept for engine-side use, no longer called after a miss) and `-ResumeOnly`
   (re-seal protection without invoking dcu-cli, used by Verify when the flash landed
   but protection is still off, and after a miss before the run defers).
2. **One class per run.** A run applies either `bios,firmware` or `driver`, never both.
   A mixed invocation can stage drivers and then die on the BIOS refusal.
3. **BIOS is AC-gated before invocation.** No AC, no call. The DUP refuses off AC
   anyway (exit 10, measured at 64%); attempting only wastes a run and returns a
   misleading exit.
4. **Sleep is held, not recovered.** Wake timers never resumed this hardware; a task
   being registered holds nothing.
5. **BitLocker has one authority:** `dell-update.ps1`. The wrapper never suspends or
   resumes protection itself and never calls `-forcerecovery`.
6. **One reboot authority: the run that stages the capsule.** DCU always runs
   `-NoRestart`; the wrapper that receives 3010 writes `Staged` and issues the restart
   itself, inside the window. A capsule left waiting is a flash at an unknown boot,
   which is the outcome the window exists to prevent. The RMM's job is to read the
   outcome, not to schedule the boot.
7. **Deferral is not failure.** A deferred package keeps a reason, a `first_seen`,
   and an age; it is visible, not retried on a timer.
8. **NinjaOne reads state; the device does work.** Script execution is a thin trigger
   and a publisher. The scheduled task does the actual run, immune to agent timeouts.
9. **BIOS password is optional and never assumed.** No credential, no `/configure`
   step; a protected device is refused by the DUP and recorded as
   `NeedsBiosPassword`, not a failure. The value is never logged, never written to
   state, never passed empty.
   The fleet form is the encrypted pair, cached for the task-spawned Worker by
   `-Mode Provision` (section 6.2); plaintext remains supported for tenants already on
   the two-step path.
10. **Exclusion is a filter, never an abort.** Held categories are removed by handing
    DCU a `-updateDeviceCategory` list that omits them; the rest of the class still
    applies in the same run. dcu-cli has no per-package select or exclude, so a
    name-matching rule cannot express this - it can only suppress the whole class.
11. **The flash chain is bounded, not resumed.** One stage gets the restart of the run
    that staged it; a version mismatch at Verify re-seals protection and defers, and
    the second attempt is a fresh stage in a later window, never a re-suspend and a
    queued boot. A second mismatch is a site visit, never a retry loop.
12. **Every mode is idempotent and every retry is bounded.** Running a mode twice
    converges to the same state; retries carry a counter in `state.json`, never an
    unbounded loop. Convergence is decided from the scan report, never from memory of
    what a previous run did.

---

## 2. Files

| File | Lines (est.) | Job |
|---|---:|---|
| `DCU-Common.ps1` | ~1300 | Dot-sourced helpers: log, state read/write, power probe, pending-reboot probe, local window, in-process + persistent hold, mutex, category allow-list from the scan report, stored BIOS credential (DPAPI cache). |
| `Install-DCU.ps1` | existing | Pinned .NET 10.0.15 + DCU 5.7.2 bootstrap, hash-verified, `-NoDownload`. Already patched per plan section 4.3. |
| `dell-update.ps1` | existing | Engine: BitLocker + `dcu-cli`, exit map, `-NoRestart` -> 3010. Three additive params: `-UpdateDeviceCategory`, `-SuspendOnly`, `-ResumeOnly`. |
| `Invoke-DcuUpdate.ps1` | ~1100 | Entry point. Modes: `Preflight`, `Worker`, `Verify`, `Trigger`, `Publish`, `NetworkApply`, `AppSec`, `Provision`. |
| `Register-DcuTasks.ps1` | ~120 | One-time: register the two tasks, enable the TaskScheduler operational log. Idempotent. |

No module manifest, no classes, no external modules.

---

## 3. State and logs

```
C:\ProgramData\DellFleet\
    state.json      # last run, class, result, deferrals, held packages, versions,
                    # BIOS-password state, staged target, flash attempts
    hold.json       # persistent sleep hold: scheme, original indices, expiry, owner
    bios.secret     # DPAPI LocalMachine cache of the encrypted BIOS pair (6.2);
                    # ACL SYSTEM + Administrators, inheritance cut - not state
%SystemDrive%\Temp\DellUpdateLogs\
    dell-update-<stamp>.log
```

- Writes are atomic: temp file then `Move-Item -Force`.
- `state.json` is the single source of truth. `-Mode Publish` reads it; nothing else
  parses logs.
- State schema version in every file; unknown version = rewrite, never guess.
- `bios.secret` is the one persisted secret. It is ciphertext and is never a decision
  input: the decision reads "credential present, which form", never the value.

---

## 4. One run (Worker)

```
1  mutex Global\DellFleet-Apply, wait 0       busy -> Deferred(Busy), exit 0
2  inventory: power (AC/DC/none), battery %, lid, network type,
   BitLocker state, DCU version, DCMS status, BIOS-password credential
   (mode: none / plaintext / pair / stored cache, never the value)
   pending reboot? (RebootPending, RebootRequired, PendingFileRenameOperations)
     -> firmware owed, on AC: the run takes the servicing reboot itself, in-window
        (Deferred(ServicingReboot), exit 0, restart issued, bounded per night - E2);
        no firmware owed: scan and drivers proceed
   clock earlier than state.lastRun -> Deferred(ClockSkew), exit 0
3  DCU missing -> Install-DCU -NoDownload     still missing -> exit 2
4  local window (default 19:00-05:59, overnight ok)
   outside -> Deferred(OutsideWindow), exit 0
5  delete the report directory, then
   dcu-cli /scan -report=<dir> -outputlog=<file>
   parse <dir>\DCUApplicableUpdates.xml
6  classify by report class and category (section 6); build the allow-list:
   every category present in the chosen class except the denied set for that class
7  choose one class:
     firmware eligible (AC + battery >= 30)   -> firmware run
     else an applying driver package          -> driver run
     else firmware present                    -> Deferred(NoAC|LowBattery), exit 0
     else only held packages                  -> Deferred(HeldByPolicy), exit 0
     else                                     -> Current, exit 0
8  firmware: gates (AC, no foreign reboot, BitLocker unlockable, >= 10 min of
     window left, < 2 prior attempts, held firmware absent)
   in-process hold -> re-check AC
   engine -NoRestart -UpdateType bios,firmware <credential>
          -UpdateDeviceCategory=<allow-list> only when every allowed category is
          in dcu-cli's vocabulary; a BIOS/Firmware category means the flag is
          omitted (passing it is exit 107)
     <credential> is -BiosPassword (plaintext; the engine does /configure then
          /applyUpdates) or -EncryptionKey/-EncryptedPassword (one step on
          /applyUpdates); omitted when nothing is provisioned
     exit 3010 -> arm persistent hold, write Staged, issue shutdown /r /t 0 /f,
                  exit 3010 (retry once if refused, else Failed(RebootFailed))
     armed capsule from a previous boot -> skip the engine, go straight to the
                  restart that flashes it
     exit 0    -> release hold, Current, exit 0
     exit 1 with AC now absent -> Deferred(NoAC) + anomaly flag, exit 0
     exit 1 with engine log "BIOS password missing" -> Deferred(NeedsBiosPassword), exit 0
     exit 1 with engine log "BIOS password rejected" -> Failed(BiosPasswordRejected), exit 1
     (dcu-cli's own "exit 7" marker keeps the same mapping, by credential presence)
     exit 1 with engine log "Unhandled exit code 5" -> Deferred(RebootPending), exit 0
     else      -> Failed(code), exit 1
9  drivers:  in-process hold -> engine -NoRestart -UpdateType driver
            -UpdateDeviceCategory=<allow-list>
     exit 3010 -> exit 3010; 0 -> exit 0
     exit 1 with engine log "exit 6" -> Deferred(Busy), exit 0
     exit 1 with engine log 3000-3005 -> DCMS path (section 11, E8)
     else       -> exit 1
10 verify: installed version, reboot pending, BitLocker On, network reachable
    version matches target -> Current, clear Staged, release hold, exit 0
    version differs, attempt 1 -> resume protection, release hold,
    Deferred(FlashNotLanded), exit 0; attempt 2 -> Failed(FlashNotLanded), exit 1
11 save state (including the held package list), release in-process hold
```

The deny set never appears in an unattended allow-list. That single rule replaces the
earlier name-matching scheme; see section 6 for why.

The engine owns BitLocker suspension and resumes it on every failure path. On a
successful stage with `-NoRestart` it exits 3010 and deliberately leaves protection
suspended (`-RebootCount 1`); the reboot is what auto-resumes it. The wrapper must not
touch that state.

Note: the engine maps an unexpected dcu-cli exit 10 (vendor AC refusal) to its own
exit 1. The wrapper therefore re-checks AC on any firmware failure: if AC vanished,
the run is `Deferred(NoAC)` with an anomaly flag; otherwise it is a real failure.

**Persistent hold** is taken only when a firmware package is staged. It covers
stage -> restart -> flash, arms the timeout/lid overrides, and carries a 90-minute
expiry. `-Mode Verify` restores it at the flash boot; an expired token is restored by
the next Worker, which is also where a capsule still armed is picked up again
(`Get-DcuArmedFlash`) instead of being reported as `Current`.

**Post-boot verify** checks the SMBIOS version against the target recorded at staging.
If it matches, the staged state is cleared and protection must read On. If it does not
match, the flash did not land; section 11 E1 governs what happens, and it is never a
blind retry.

---

## 5. Power contract

| Operation | AC | Battery floor | Hold | Reboot |
|---|---|---:|---|---|
| Bootstrap | preferred | none | in-process | 3010 possible |
| Scan | any | none | in-process | no |
| Driver (applying categories) | any | 20% on DC | in-process | `-NoRestart` |
| Network/storage apply (assisted) | **required** | 20% | in-process + reconnect guard | `-NoRestart` |
| BIOS/firmware | **required** | **30% even on AC** | in-process + persistent | `-NoRestart`, restart issued by this run |
| Stage -> reboot | required at stage, with >= 10 min of window left | - | persistent | `shutdown /r /t 0 /f` in the same run |
| Verify after boot | any | none | restore | - |

AC is a pre-flight gate, re-checked immediately before the engine call. If AC is lost
before staging, nothing is staged and the run defers `NoAC` at exit 0. After staging the restart is
already owed to the capsule, so the run restarts; the hold and the window headroom
exist to make sure that boot happens on mains power, inside the window.

Sleep hold mechanics:

- In-process: `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)` for the
  duration of the engine call; released when the process exits.
- Persistent: snapshot `STANDBYIDLE`, `HIBERNATEIDLE`, `DISKIDLE`, `LIDACTION`
  (AC and DC), zero the timeouts, set lid to "do nothing", verify by registry readback
  under `HKLM\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes`, then
  `powercfg /setactive SCHEME_CURRENT`. Restore the exact indices from `hold.json`.

Critical-battery hibernate is never disabled; the floor and AC gate keep the machine
away from it.

Campaign stay-awake baseline (locked and proven 2026-12-05, DESKTOP-IOFP4SS):

- `-Mode Provision -ArmCampaign` (business hours) arms a campaign-scoped baseline:
  `Save-DcuCampaignPower` snapshots the AC index of `STANDBYIDLE`, `HIBERNATEIDLE`,
  `DISKIDLE` and `LIDACTION` under the active scheme, sets each AC index to 0 / lid to
  "do nothing", verifies by registry readback, and records the snapshot plus owner in
  `power-campaign.json`. DC indices are never touched and critical-battery hibernate
  stays on: the campaign narrows sleep, it does not defeat the battery protections.
- The same call sets the Windows Update UX registry pause (`PauseUpdatesStartTime` plus
  a computed `PauseUpdatesExpiryTime`, default +72 h, feature/quality variants best
  effort), so no new servicing begins mid-campaign. The pause is self-expiring: if the
  restore never runs, Windows resumes on its own at the computed expiry.
- `Enter-DcuCampaign` runs at Provision when `-ArmCampaign` is set, and again **after
  every scan that proves firmware is owed - with `-Force`**, so a stale or false
  `Current` in `state.json` can never keep the baseline and the pause released while a
  flash chain runs without them (defect found by the 2026-12-05 E2E, fixed at the
  post-plan call site).
- `Exit-DcuCampaign` runs on the first scan that proves **no** firmware owed: it
  restores the four saved AC indices (a saved `null` means "was absent - remove the
  override", not "write zero"), re-verifies by readback, clears the pause, deletes
  `power-campaign.json`, and logs `Campaign complete on this host`. Deferrals -
  including `ScanFailed` and `NeedsBiosPassword` - leave the campaign exactly as it
  was; only proof of no debt releases it.

**No idle gate in v1.** Ninja and the tasks run as SYSTEM in session 0, and
`GetLastInputInfo` returns that session's input, not the logged-on user's. The evening
window plus lid neutralisation is the v1 answer; a user-session probe is a later
addition, not a silent half-measure.

---

## 6. Class policy

| Report class / category | Action |
|---|---|
| `bios`, `firmware`, category not `network` | AC-gated, one run, persistent hold, `-NoRestart` |
| `driver`, category not in `{network, storage}` | allowed, in-process hold |
| `network`, any class | never applied unattended; published, assisted lane |
| `storage`, `driver` class | never applied unattended; published, assisted lane |
| `storage`, `firmware` class (SSD firmware) | allowed, AC-gated with the rest |
| `application`, `others` class | excluded |

Per-class deny set, and nothing else: **driver** denies `network` + `storage`;
**firmware** denies `network` only. Both allow-lists are derived from the scan report,
so a category the report does not carry is never silently dropped.

### Exclusion is a filter, not a deferral of the class

dcu-cli 5.7.2 has **no per-package select or exclude**. The whole `/applyUpdates`
option set is `-catalogLocation -defaultSourceLocation -updateSeverity -updateType
-updateDeviceCategory -reboot -silent -outputLog -autoSuspendBitLocker -encryptionKey
-encryptedPassword -encryptedPasswordFile -forceUpdate`. There is no `-updateName` and
no exclusion switch, so the only two implementable outcomes are "everything in the
class" or "nothing in the class".

That makes a name-matching rule dangerous in both directions: run the class plainly and
the Wi-Fi DUP comes along anyway; abort the class on a name match and every laptop that
is offered a Wi-Fi driver loses chipset, storage and input drivers too - which is most
laptops, permanently.

Exclusion therefore happens the way DCU supports it: `-updateDeviceCategory`. Both
apply invocations pass an allow-list built from the scan report - every category present
in the chosen class except that class's deny set. Deriving the list from the report
means the filter cannot drop a package it was built from: the BIOS's own category is in
the list by construction, whatever string DCU reports for it.

`dell-update.ps1` gains the `-UpdateDeviceCategory` additive parameter, appended to the
argument list it already builds. Existing callers bind unchanged.

Why `network`: the measured Intel 8260 DUP took the adapter down and Windows never
re-associated, while DCU still returned 3010 - a site visit. `netsh wlan connect` cannot
repair it from SYSTEM (Location consent), but reconnection is not impossible: the
measured primitive is `netsh wlan set profileparameter connectionmode=auto` followed by
one `WlanSvc` restart. That primitive repairs a lost association, not a driver that
fails to bind, which is why a blind unattended NIC apply is still out.

Why `storage` too: a boot-critical storage driver swap (Intel RST / RAID / AHCI) is the
other known brick path - fail it to load and the machine stops at INACCESSIBLE_BOOT_DEVICE
with no remote repair. SSD firmware stays in the firmware class and is allowed, because
it does not swap the boot driver stack.

Residue: a package can sit in a category the filter cannot separate from the ones we
want - a dock or Thunderbolt firmware reported as `others`, say. For those the run is
**not** deferred, because deferring firmware over a dock package would cost BIOS
coverage, which is the SLA. The Worker arms the reconnect primitive inline instead
(assert `connectionmode=auto`, at most one `WlanSvc` restart after the apply, wired
hosts skipped) and records `networkPathFirmware` in state so Ring 0 measures it.

`video` (GPU) drivers are allowed but pilot-monitored: two failures of one video
signature in a ring is a stop rule, not a silent tolerance.

### Assisted lane for held categories

A critical/security NIC or storage driver is the one place where "we owe critical
updates" and "we will not blind-flash the boot path" collide. It is routed, not dropped:

- `-Mode Publish` lists held packages by name, category, severity and first-seen age, so
  the gap is visible in the device card instead of silently absent.
- `-Mode NetworkApply` is the same driver/firmware path with
  `-updateDeviceCategory=<held category>`, invoked by an operator automation, never
  scheduled. It requires AC, the evening window, and the Appendix A guard armed.
- Ring 0 counts held-category critical/security packages per tenant. If the count is
  zero the lane rarely runs; if it is not, the exposure is known and scheduled.

Severity: `critical,security` for firmware and the `AppSec` lane; drivers use a
separate variable `dcuDriverSeverity`, default `critical,security,recommended`, so
Recommended driver fixes are picked up without widening the firmware filter. Both
are overridable by script variable and validated against the engine's ValidateSet.
Measured 2026-12-04 on the bench catalog: DCU publishes `urgency` as
`Urgent`/`Recommended`, and `-updateSeverity=critical` selects exactly the Urgent
packages while `security` alone selects nothing (exit 500, no report written). On
such a catalog `critical,security` behaves as critical-only.

### Security-application lane

DSA advisories are type `application`, so the Worker's firmware/driver filter can
never see them. `-Mode AppSec` is a third lane, its own run: scan, keep only
`class=application, category=security` to decide whether to run, then
`-updateType application` at the firmware severity list. The report category
`security` cannot be used as a filter: dcu-cli 5.7.2 accepts only
`audio,video,network,storage,input,chipset,others` for `-updateDeviceCategory`
and returns 107 for `security` (measured 2026-12-04), so severity is the
selector. It is not in the two SYSTEM tasks; NinjaOne or an operator triggers
it. The same truthfulness guard applies: an engine 500 that says `No updates
found` records `applied: []`, never a false list. On the bench the only such
package is DSA-2021-088.

### BIOS password (mixed fleet)

Some tenants have a BIOS supervisor password, some do not, and there is **no reliable
pre-flight detector on a stock machine**: Dell's SysMan WMI classes are absent unless
Dell Command | Monitor is deployed, and raw SMBIOS token tables carry no attribute
names. Detection is by two explicit signals, never by guessing:

1. **Credential provisioned** - the secure Ninja custom field named by
   `dcuBiosPasswordField` (default `dellBiosPassword`) is non-empty after trim, with no
   CR/LF. That is the only trigger for a password-carrying call.
2. **Observed refusal** - a BIOS/firmware run on a protected device without a
   credential is refused by the DUP before anything is flashed. The exit code is not
   a usable signal: the same refusal returned 1 at 10:03 and 0 at 10:10 on
   2026-12-05 (5.7.2, BIOS 1.0.15, admin password set), and a *rejected* credential
   also returned 0 at 10:16 (an encrypted pair generated for a wrong password,
   104-byte blob). That run's log said `1 of 1 update(s) failed to install` and then
   `The program exited with return code: 0`, so dcu-cli's own summary contradicts its
   exit status too. dcu-cli's own output-log
   line `BIOS Update failed due to incorrect BIOS Password` is dependable, and the
   DUP status file under `UpdatePackage` says "Invalid Password(s)". The wrapper
   checks that log line before its exit-code table and writes `BIOS password
   missing` (no credential) or `BIOS password rejected` (credential supplied); the
   engine maps those markers to `NeedsBiosPassword` and `BiosPasswordRejected`.
   dcu-cli's own `exit 7` is still honored when it does appear.

#### 6.1 Two wire forms, two verbs

Measured 2026-12-04 on dcu-cli 5.7.2.7. dcu-cli validates the option against the
command and returns 106 naming the offender, so the two forms cannot be mixed up at
run time:

| Form | Verb sequence | Note |
|---|---|---|
| plaintext `-biosPassword` | `/configure -biosPassword` then `/applyUpdates` | two step; `-biosPassword` on apply is 106 |
| pair `-encryptionKey` + `-encryptedPassword` | `/applyUpdates` only | one step; the pair on configure is 106 |

The wrapper resolves one credential in one place and splats it into the engine, which
picks the matching verb sequence. It never passes both.

| Credential | Behavior |
|---|---|
| plaintext present, valid | engine runs `/configure -biosPassword` then `/applyUpdates` |
| pair present, valid | engine runs `/applyUpdates` with the pair; no configure step |
| absent | engine runs without it; a protected device is refused by the DUP, dcu-cli logs `incorrect BIOS Password` -> `Deferred(NeedsBiosPassword)`, exit 0, no retry timer |
| present, wrong | same refusal, marked `BIOS password rejected` -> `Failed(BiosPasswordRejected)`, exit 1, manual; never retried automatically |
| pair present, corrupt or foreign key | dcu-cli decodes before the scan and exits 2501 -> `Failed(CredentialUndecodable)`, exit 1; regenerate, do not retry |
| partial pair (key without blob or blob without key) | `Failed(CredentialIncomplete)`, exit 1; never completed from a stored cache |
| whitespace / CR-LF | treated as absent plus a warning; an empty value is never passed (`-biosPassword=""` clears DCU's stored password) |

#### 6.2 Provisioning for the task-spawned Worker

The wrapper reads the **process** environment, and a task started by Task Scheduler
inherits none of the agent session's environment. `Register-DcuTasks` deliberately
persists only the two window names, not the secret. Without a cache, a protected
device would defer `NeedsBiosPassword` on every scheduled run and never flash.

`-Mode Provision` closes that gap. It is agent-launched, never a task:

- reads the field with `Ninja-Property-Get <dcuBiosPasswordField>`, falling back to the
  plain `dcuBiosPassword` variable, so a tenant without the field still works;
- generates the pair with dcu-cli's `/generateencryptedpassword`, without
  `-outputPath` (no folder is writable for output, exit 107); the key is reused from
  the existing cache, so a rotation changes only the blob;
- writes `C:\ProgramData\DellFleet\bios.secret` as DPAPI `LocalMachine` ciphertext with
  inheritance cut and an ACL of exactly `SYSTEM` + `Administrators` (`C:\ProgramData`
  otherwise grants `Users` read);
- empty field -> removes the cache and records `biosPassword: absent`; **a failed field
  read never removes it** - a transient agent error must not delete a working pair.

Resolution order at run time: environment plaintext, environment pair, stored pair.
The stored pair is a courier for the same two arguments, so nothing downstream changes.

Rotation: edit the field; the next Provision rewrites the blob. Decommission:
`-Mode Provision -Clear`, or empty the field. Provision writes only
`state.biosPassword`; `result`, `reason` and `exitCode` keep describing the last update
run, so a decommission cannot erase a verdict.

What DPAPI buys and does not: `LocalMachine` is not per-user, so any local process can
decrypt the file; the ACL is the on-box boundary and a local administrator is outside
every option here. What it does buy is that a copy is useless off the box - a backup,
a support bundle or a stolen disk decrypts to nothing.

Security: the value is masked in every log, never written to `state.json`, and passed
only to the engine process. Residual: the plaintext form is visible on the
`/configure` command line for the duration of that call; and the generator itself takes
the password on its own command line (`-password`, because `-securePassword` prompts
and cannot run unattended), for the lifetime of the agent-launched Provision process.

Discovery: the first BIOS run on a protected device without a credential is the
detector, and it is safe because DCU refuses before touching the flash. Ring 0 should
therefore include one protected model per tenant so the credential map is built before
Ring 1.

Open question: whether DCU retains the configured password beyond the apply, and for
how long. If it does, a later `/configure -biosPassword=""` could clear it, but that is
a deliberate write we do not make in v1.

#### 6.3 DCU's own install gate: UserActivityMonitor

dcu-cli keeps a second gate that the wrapper cannot see until it fires. Measured
2026-12-05 on 5.7.2.7, twice (10:23 and 10:34), with console session 1 logged on:
`/applyUpdates` started the DUP, DCU aborted it inside the call, the CLI log said
`Finished installing the updates.` and `Installation for these updates were interrupted,
will get installed after UserActivity Completes.`, and dcu-cli exited **0**. The engine
logged `[SUCCESS] DCU CLI: Success (no reboot required, or no update available).` and the
wrapper recorded `Current` with `applied=<BIOS>`, while SMBIOS stayed 1.0.15 and the boot
time did not change. Nothing was staged.

DCU's service log named the trigger as
`UserActivityMonitor.WindowsUpdate.WindowsUpdateMonitor` (`Windows Update has Started`,
`IsRunning=True`). It cannot be told to ignore one caller.

Which caller fires it is now partly isolated, by measurement. A logged-on console alone
does not: between 11:12 and 11:15 the same box had `console user 1 Active`, the console
was idle, and DCU ran the DUP all the way to its password refusal. Windows Update
activity does: on 2026-12-05 11:41-11:42, a `Microsoft.Update.Session` search found 7
applicable updates and its downloader was driven for the duration of two Worker runs,
and the monitor logged `IsRunning=True, ActiveDownloads=0, ActiveInstalls=1` at 11:41:20
and 11:42:04. Note the field: the monitor reports the Windows Update job as an *install*
even though the caller only downloaded, so `ActiveDownloads=1` in the 10:23/10:34 runs
and `ActiveInstalls=1` here are two faces of the same gate - any Windows Update job.

That pair also settles what the wrapper mapping is worth, as an A/B on one boot
(11:04:48) with identical pre-flight (no pending reboot, no credential, driver class
held):

| lane | engine log | wrapper `result` | `applied` | SMBIOS |
|---|---|---|---|---|
| pre-fix (`78b6306` parent) | 11:41:27 `Success (no reboot required)` | `Current` | `[Dell OptiPlex 3060 System BIOS]` | 1.0.15 |
| fixed | 11:42:08 `interrupted by DCU user-activity monitoring` | `Deferred(ActivityInterrupt)` | `[]` | 1.0.15 |

Both lanes carried the `will get installed after UserActivity Completes` line in the
dcu-cli log (11:41:22, 11:42:05) and in neither did anything install. The pre-fix run
therefore reported a BIOS update as applied that never touched the machine - the defect
this change exists to prevent - and the fixed run deferred it with a clean `applied`.

The reason is `ActivityInterrupt`, not `UserActive` (`1c3acb6`): the measured trigger is
a Windows Update job, and the old name asserted something the evidence contradicted.

The two gates race. A third run at 11:47, same induction, deferred `RebootPending` with
the engine never invoked: by then the Windows Update install had armed pending file
renames, so the firmware pre-flight caught the host first. Both deferrals are correct;
which one an operator sees depends on where the WU job is when the Worker starts, so a
`RebootPending` reason during a WU window is not evidence that the DCU gate went
unhandled.

No supported knob disables it. `-installationDeferral` is a different feature (deferral
of installs to a schedule): it is rejected standalone with exit 109, and its accepted
form - `/configure -scheduleAction=DownloadInstallAndNotify -scheduleManual
-installationDeferral=disable`, exit 0 - changed nothing; the next `/applyUpdates` was
interrupted 96 s later. `/configure` and `/applyUpdates` help contain no user, idle or
activity option.

The settings store is the Group Policy tree
`HKLM\SOFTWARE\Policies\Dell\UpdateService\Clients\CommandUpdate\Preferences\Settings`
(`General`, `Schedule`, `AdvancedDriverRestore`). It is empty by default, and `/configure`
never writes it: no `installationDeferral` or `scheduleAction` value exists anywhere under
`HKLM\SOFTWARE\Dell` or in a file under `ProgramData\Dell` after a configure. The ADMX
vocabulary covers notifications, mandatory restart, `AutomationMode`, install and restart
deferral, retry count, schedule values, catalog/proxy/ADR and per-severity filters - no
activity or idle policy. `Dell Unified User Consent.ADMX` is telemetry consent only.

What v1 does about it: the engine treats that log line as a failed apply (exit 1, after
resuming protection; nothing is staged on that path), and the wrapper maps the marker to
`Deferred(ActivityInterrupt)` in the firmware, driver and application lanes, checked before each
success branch so an engine that still exits 0 cannot report it as `Current`. The run is
honest about what happened; the window, hold and protection gates in section 4 are
unchanged.

Residual, and why this is not closed: the aborted install is queued by DCU's service
("will get installed after UserActivity Completes"). Whether that queue re-fires on its
own - and whether it would do so outside our window, hold and protection gates - is not
verified. Until it is, a host that defers `ActivityInterrupt` carries an install DCU may still
run, and the only two ways to close that are a pre-call session/idle gate (so DCU never
starts the DUP) or owning the flash ourselves (section 14).

---

## 7. Tasks

| Task | Triggers | Action |
|---|---|---|
| `DellFleet-Run` | startup, logon, resume (TaskScheduler event 108), power-source change (Kernel-Power 105, verify on host), every 4 h with 30 min random delay, **daily at window open (`dcuWindowStart`, 19:00 local default)** | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File Invoke-DcuUpdate.ps1 -Mode Worker` |
| `DellFleet-Verify` | startup + 2 min, **and resume (event 108)** | `... -Mode Verify` |

Both: SYSTEM, highest, hidden, `-AllowStartIfOnBatteries`,
`-DontStopIfGoingOnBatteries`, `-ExecutionTimeLimit 0`, `StartWhenAvailable`,
`MultipleInstances IgnoreNew`.

Verify carries the resume trigger because Fast Startup skips the startup trigger; a
boot that bypasses AtStartup would otherwise leave a staged flash unverified.

`Register-DcuTasks.ps1` also enables
`Microsoft-Windows-TaskScheduler/Operational`; without it the resume trigger does not
exist on the image.

`-Mode NetworkApply` is deliberately **not** a task. It is operator-invoked, so it
cannot fire while nobody is watching the adapter.

`-Mode Provision` is also not a task. It is agent-launched on each contact so the DPAPI
cache follows the field; a task would need the field's value in its own environment,
which is the problem it exists to solve. Decommission is `-Mode Provision -Clear`.

---

## 8. NinjaOne integration

| Automation | Mode | Job |
|---|---|---|
| Dell DCU - Run now | `-Mode Trigger` | `schtasks /run /tn DellFleet-Run`, exit 0. Three lines; no work in the agent. |
| Dell DCU - Publish | `-Mode Publish` | Read `state.json`, set the four fields, exit 0. |
| Dell DCU - Apply held class | `-Mode NetworkApply` | AC-gated, window-bound, guard armed. Operator-invoked only. |
| Dell DCU - Provision | `-Mode Provision` (with `-ArmCampaign` to arm the stay-awake baseline) | Read the secure field, refresh the DPAPI cache, write `state.biosPassword`; exit 0. Agent-launched on contact. With `-ArmCampaign` it also applies the campaign power baseline (section 5). |

Fields: `DCUStatusCard` (WYSIWYG), `DCULastRunResult`, `DCUInstalledVersion`,
`DCURebootRequired`. `-Mode Publish` logs the values when `Ninja-Property-Set` is
absent, so the same script is testable on a bare host. The card shows
`BIOS password: provisioned / absent / rejected` from `state.biosPassword`, one line
per held package: `Held: <name> (<category>, <severity>, <age>)`, and
`Reboot required: <age>` while a flash is staged.

Script variables with defaults in `DCU-Common.ps1`: `dcuWindowStart` (19:00),
`dcuWindowEnd` (05:59), `dcuBiosMinBattery` (30), `dcuDriverMinBattery` (20),
`dcuBiosPasswordField` (`dellBiosPassword`, the Secure Custom Field Provision reads),
`dcuBiosPassword` (plain fallback; empty = absent), `dcuUpdateSeverity`,
`dcuAllowReboot` (no).

Resolution order for the credential: `dcuBiosPassword` (environment plaintext),
`dcuEncryptionKey` + `dcuEncryptedPassword` (environment pair), then the DPAPI cache
written by Provision. A partial environment pair is `CredentialIncomplete`, not a
prompt to fall back.

The worker never calls a Ninja cmdlet. That keeps it runnable as a plain scheduled
task, which is how it is tested now and how it survives an agent restart.

---

## 9. Exit codes

| Code | Meaning | RMM |
|---:|---|---|
| 0 | Current, or Deferred (window, AC, battery, hold, reboot pending, busy, activity interrupt, DCMS down, network, held category, clock skew, password missing) | no ticket; age is monitored from `state.lastRunUtc` |
| 1 | Failed (engine code captured in state) | ticket |
| 2 | DCU missing after bootstrap | ticket |
| 3010 | Staged, restart issued by this run (expect a boot) | no ticket if the version lands; ticket if `Staged` persists past the next check-in |

Amended 2026-12-04: a deferral exits 0, not 6. Task Scheduler records any non-zero
exit as a failed task, so a 6 made every healthy laptop look broken every afternoon
and the alert would have been muted within a week. The deferral reason stays in
`state.json` and in the log; `3010` keeps its non-zero code because a staged capsule
is rare and does want an operator's eye.

Deferral reasons are enumerated strings, never free text: `OutsideWindow`, `NoAC`,
`LowBattery`, `HoldUnprovable`, `RebootPending`, `Busy`, `ActivityInterrupt`, `DCMSDown`, `Network`,
`HeldByPolicy`, `ClockSkew`, `NeedsBiosPassword`, `ScanFailed`, `ServicingReboot`,
`WindowHeadroom`. A held package that sits alongside packages that did apply is not a
deferral - it goes to the held list in state. A scan that wrote no parseable report
proved nothing: it must never publish `Current` or release the campaign.

Credential reasons are failures, not deferrals, because each needs the field fixed
rather than the next window: `BiosPasswordRejected` (exit 7 with a credential
present), `CredentialUndecodable` (dcu-cli 2501 - corrupt blob or a foreign key),
`CredentialIncomplete` (half an environment pair), `CredentialSourceUnavailable`
(Provision could not read the field), `CredentialGenerate` (the generator produced no
parseable blob). `FlashNotLanded` is likewise a failure.

`-Mode Provision` exits 0 when it wrote, refreshed, cleared or found the field empty;
non-zero only for the four credential failures above, so the agent's automation alert
means a person must look, not "try again later".

---

## 10. Test through the door

Stage files with `put`; run real work as a scheduled-task worker (in-session chunks
hang on this host); sentinels `.start` / `.exit`; pull the log after.

| Test | Pass criteria |
|---|---|
| T-P1 `-Mode Preflight` | JSON inventory correct: AC/DC, %, lid, `powercfg /a`, NIC type, BitLocker, DCU version, DCMS, credential present, pending-reboot flags |
| T-P2 window | inside/outside/overnight boundaries; no epoch math |
| T-P3 hold arm/verify/restore | readback matches; restore returns original AC/DC and lid indices |
| T-P4 driver run on battery | engine invoked, exit 0/3010, no BIOS call |
| T-P5 firmware defer on battery | `Deferred(NoAC)`, exit 0, **dcu-cli apply never invoked** (assert in log) |
| T-P6 firmware on AC | hold held at engine start, persistent hold armed, exit 3010; needs a model with a pending BIOS |
| T-P7 `-Mode Verify` | hold restored, BitLocker On, SMBIOS target matched, state cleared |
| T-P8 category filter | a scan with Wi-Fi + storage + chipset: argv carries `-updateDeviceCategory` without `network`/`storage`, chipset applies, adapter and RST untouched, dcu-cli exit is not 106; **and** a pending BIOS still appears in the apply selection under the filtered firmware run - this gates shipping the firmware filter |
| T-P9 `-Mode Publish` | four fields set, held list and reboot age rendered, or logged on a bare host |
| T-P10 orphan hold | kill worker after arming; next run restores and reports the anomaly |
| T-P11 BIOS password | absent + protected device -> DUP refuses, dcu-cli logs `incorrect BIOS Password` -> `Deferred(NeedsBiosPassword)`, no flash; present + valid -> configure then apply; wrong -> `Failed(BiosPasswordRejected)`, no retry. **Proven 2026-12-05 on DESKTOP-IOFP4SS (BIOS-password protected): absent -> `Deferred(NeedsBiosPassword)`, no flash; provisioned -> stored pair accepted, flash 1.0.15 -> 1.32.0. The wrong-password branch (`BiosPasswordRejected`) is still unobserved on a protected model** |
| T-P12 NIC guard | pull the adapter mid-run on a Wi-Fi-only bench host; association returns within one 10-minute cycle and Ninja check-in resumes |
| T-P13 assisted lane | `-Mode NetworkApply` refuses on battery; on AC applies only the held category, guard armed, host checks back in |
| T-P14 flash chain | stage a firmware update and let the run restart: `Staged` + `attempts=1` + `rebootRequestedUtc` land before the `shutdown` call returns. Force a version mismatch: Verify does not reboot, resumes protection, releases the hold, `Deferred(FlashNotLanded)`; a fresh in-window stage may then run, and a second mismatch -> `Failed(FlashNotLanded)` and no third attempt |
| T-P15 pre-flight deferrals | fixture each key: `RebootPending`, `RebootRequired`, `PendingFileRenameOperations`, and a clock earlier than `state.lastRun`; each is detected at pre-flight with no dcu-cli call. With firmware owed, on AC and the budget open, a pending reboot yields `Deferred(ServicingReboot)`, exit 0, a restart and `state.servicingReboot` +1; with the budget spent -> `Failed(ServicingRebootLoop)`; with no firmware owed the scan and drivers proceed |
| T-P16 staged re-arm | leave a host Staged with the restart refused twice: the run records `Failed(RebootFailed)`, the capsule is still armed, and the next Worker finds it via `Get-DcuArmedFlash` and restarts rather than reporting `Current`; no second download occurs |
| T-P17 idempotent rerun | run Worker twice back to back: the second applies nothing, exits 0, and changes only `lastRun`; `diff` of the two state files shows no other field moved |
| T-P18 reproducible decision | two Preflight + scan pairs against the same catalog produce the same class decision and the same allow-list; `run_id`/timestamps aside, the decision block is byte-identical |
| T-P19 crash ordering | kill the worker between arming the hold and writing `Staged`; the next run restores and logs `orphan hold`, no flash attempted. Repeat with Verify and Worker started together: one takes the mutex, the other exits `Deferred(Busy)` |
| T-P20 Provision | as SYSTEM with the field set: exit 0, `bios.secret` exists, DACL is exactly SYSTEM + Administrators with inheritance off, `state.biosPassword = provisioned`; a non-admin token reads `state.json` and is denied the blob (assert both, so the deny is not a blanket gate); a child task with no DCU environment resolves `encrypted-stored` and the pair reaches dcu-cli (500, exit 0); rotate the field -> blob hash changes and the new pair decodes; `-Clear` -> blob gone, `biosPassword = absent`, `result`/`reason`/`lastRunUtc` unchanged; unreadable field -> `Failed(CredentialSourceUnavailable)` and the blob is still there |
| T-P21 campaign cycle | **Proven end to end 2026-12-05 on DESKTOP-IOFP4SS** (OptiPlex 3060, BitLocker XTS-AES 256 On, Secure Boot, TPM, BIOS-password protected): `Provision -ArmCampaign` -> baseline applied + WU pause (+72 h) -> task-fired Worker scans, stages the BIOS with the stored credential and takes the restart (exit 3010) -> POST flash -> `DellFleet-Verify` -> `Current`, `installedBios = 1.32.0` -> a later run scans, proves no firmware is owed, restores the baseline (4 entries), clears the pause, deletes `power-campaign.json`; BitLocker auto-resumed with no recovery prompt |
| T-P22 scan wrote no report | force dcu-cli to produce no parseable report (kill the scan, or wedge it under Windows servicing): `Deferred(ScanFailed)`, exit 0, **no** `Current` published and the campaign is **not** released; the next run rescans |

---

## 11. Edge cases and how each is closed

### Must close - each can recreate a site visit

| # | Condition | Detection | Action |
|---|---|---|---|
| E1 | Second boot in a firmware chain | `-Mode Verify` reads SMBIOS version != staged target | Never reboot, never re-flash. Resume protection, release the hold, `Deferred(FlashNotLanded)`, exit 0; the second attempt is a fresh stage by a later in-window Worker. Second mismatch -> `Failed(FlashNotLanded)` + site visit |
| E2 | Host already owes a reboot (CBS, Windows Update, file rename) | `Component Based Servicing\RebootPending`, `WindowsUpdate\Auto Update\RebootRequired`, non-empty `PendingFileRenameOperations` | The scan is read-only and drivers are inert until a boot, so they proceed. The firmware class takes the servicing reboot itself, in-window: it records `Deferred(ServicingReboot)` and `state.servicingReboot{night, count}` **before** issuing the restart, then re-runs the flash after the boot; at most 2 per night, then `Failed(ServicingRebootLoop)` and a ticket |
| E3 | Flash staged, protection off for hours | `state.json` says Staged | Cannot happen on the normal path: the run that stages issues the restart immediately, and `Staged` is written first so the restart survives a kill. If the restart is refused twice -> `Failed(RebootFailed)` and a ticket, because any boot now flashes |
| E4 | Brick path outside NIC | per-class deny set | `network` denied in every class; `storage` denied in `driver`; both to the assisted lane |
| E5 | dcu-cli exit 5 / 6 collapse to engine exit 1 | engine log markers `Unhandled exit code 5` (not in its switch) and `exit 6` | 5 -> `Deferred(RebootPending)`; 6 -> `Deferred(Busy)`; retried by the next trigger, never a ticket |
| E11 | An armed capsule published as `Current` | `/scan` exits 5 and writes no report while DCU owes a reboot for a staged capsule; the service log says `State = RebootRequired` | `Get-DcuArmedFlash` reads the DUP's boot-scoped log (`Exit Code = 2 (Reboot Required)`, target != SMBIOS) and feeds the capsule back in as the staged package; the engine is not re-invoked |
| E12 | A transient agent error looks like "no password" | `Ninja-Property-Get` throws or times out during Provision | `Failed(CredentialSourceUnavailable)`; the blob is **not** deleted. Only a successful read returning empty clears the cache, because deleting a working pair on a network blip would strand every protected device |
| E13 | The cache is corrupt, or from another machine's DPAPI scope | `Unprotect` fails, JSON is unparseable, or dcu-cli exits 2501 | Treat the cache as absent (`biosPassword = absent`), report `CredentialUndecodable`, exit 1; the next Provision rewrites it. Never loop the pair - a stale key cannot be repaired by retrying |
| E14 | DCU aborts the install because the console or Windows Update is busy | dcu-cli log `will get installed after UserActivity Completes`; dcu-cli itself still exits 0 | Engine exits 1 with nothing staged and protection resumed; wrapper records `Deferred(ActivityInterrupt)`, exit 0, and the next window retries. The install DCU queued is the open question in 6.3 |
| E15 | The scan wrote no report (dcu-cli killed, or wedged under Windows servicing) | no `DCUApplicableUpdates.xml` / nothing parseable after the scan call | `Deferred(ScanFailed)`, exit 0. It never publishes `Current` and never releases the campaign - a run that proved nothing must not end one. The next run rescans |
| E16 | `state.result` says `Current` while the host still owes firmware (stale or false `Current`) | the post-plan scan shows `firmware.Count > 0` while the campaign baseline is not applied | the run re-enters the campaign (`Enter-DcuCampaign -Force`) after the plan is built, overriding the stale `Current`. The campaign is released only by a scan that proves no firmware is owed |
| E17 | Windows servicing (TiWorker) starts at boot + ~3.5 min even with the WU UX pause set | TiWorker.exe present; `dcu-cli /scan` crawls under it (~3 min at ~0.1 s CPU, zero sockets) but completes | Let the scan finish - it is slow, not stuck. A kernel-stuck scan process holds the OS shutdown transition past `shutdown /f`: kill the process first, then restart. Follow-up: bound `Invoke-DcuScan` with a watchdog (today the 2 h task limit is the only bound) |

E1 is why the engine owns the protection verbs instead of the wrapper calling
`Suspend-BitLocker`/`Resume-BitLocker` itself: rule 5 stays true, and there is still
exactly one code path that touches protection. After a miss the wrapper calls
`-ResumeOnly`, not `-SuspendOnly` - the boot consumed the capsule, so attempt 2 is a
fresh stage and a fresh restart, not a queued boot with protection left off. The bound
still matters more than the mechanism: `-RebootCount 1` means a *second* boot
auto-resumes protection while PCR 0 has changed, and that is a recovery prompt with no
remote key entry. Two attempts, then a person.

### Should close - cheap, same run

| # | Condition | Action |
|---|---|---|
| E6 | Stale `DCUApplicableUpdates.xml` from a reused report directory | Worker deletes the directory before `/scan`; a report is never reused |
| E7 | Fast Startup skips the AtStartup verify | `DellFleet-Verify` also triggers on resume (event 108) |
| E8 | DCMS stopped | one `Start-Service`, 10 s wait, one retry; still down -> `Deferred(DCMSDown)`. The engine's 3000-3005 marker counts as the same condition, not a generic failure |
| E9 | Device clock skew makes the local window meaningless | `now` earlier than `state.lastRun` -> `Deferred(ClockSkew)`; window maths assumes a monotonic clock and nothing else |
| E10 | DCU / SupportAssist self-update packages | `application` class excluded; installed version accepted at `>= 5.7.2`, not `=` |

---

## 12. Idempotency, reproducibility, and the no-site-visit ladder

### Idempotency contract

Every mode is safe to run any number of times, in any order the mutex allows:

| Mode | Run twice | Why it converges |
|---|---|---|
| `Preflight` | identical JSON except timestamps | read-only |
| `Worker` | second run applies nothing, exit 0; state changes only `lastRun` | the decision comes from the scan report, not from memory; DCU is idempotent and reports nothing applicable |
| `Verify` | no state change after the first | a target match clears `Staged`; clearing a cleared latch is a no-op |
| `Register-DcuTasks` | same two tasks, same settings | `-Force` registration, never a duplicate |
| `Publish` | same four fields | reads state only |
| `NetworkApply` | second run re-scans first | same path as Worker |
| `Provision` | same field -> same `provisioned` state | key is reused, so the pair stays valid; the blob may differ byte-for-byte if the generator is not deterministic, which nothing depends on |

Convergence comes from the scan, never from a local "already tried" list. `state.json`
records what happened - evidence, ages, counters - it does not decide what to skip.

**The one latch: `Staged`.** Set only when a firmware stage returns 3010; cleared only
when Verify matches the staged target, or when `flash_attempts` reaches 2 and the run is
`Failed(FlashNotLanded)`. Never cleared by a timeout, a re-scan, a newer catalog, or a
reboot. Everything else in the plan is stateless with respect to "did we already".

### Crash safety comes from ordering, not from transactions

Side effect first, then state. A crash between the two leaves something the next run
repairs; it can never leave a phantom lock-out.

1. delete the report directory, then scan
2. arm the persistent hold, then write `Staged`, then issue the restart
3. take the mutex before any hold or state mutation
4. restore any existing `hold.json` before arming a new one

| Crash leaves | Next run |
|---|---|
| hold armed, no `Staged` | restores from `hold.json`, logs `orphan hold` (T-P10) |
| `Staged` set, no hold | re-arms the hold; a capsule still armed is restarted, never republished as `Current` |
| partial `state.json` | atomic write means the previous file survives |
| two modes at once | one holds the mutex, the other exits `Deferred(Busy)` |

### Reproducibility

Same four inputs -> same class decision, and the record proves it. `state.json` carries
`script_version`, `engine_sha256`, `dcu_version`, `policy_version`, `catalog_date`,
`run_id`, and the materialized decision inputs: report counts by class/category, power
state, hold state, credential presence, pending-reboot flags.

- No randomness in any decision. The only random value is the task's 30-minute start
  delay, which is scheduling, not an input.
- Logs are evidence, not inputs. The only log reads are the fixed markers the
  engine writes verbatim (`exit 7`, `BIOS password missing`, `BIOS password
  rejected`, `Unhandled exit code 5`, `exit 6`).
- Window arithmetic is local `Get-Date`; no epoch conversion (PS 5.1 `%s` is
  timezone-broken).
- A disputed device is explainable from its state file alone: report summary + inputs +
  decision, no log archaeology.

### No-site-visit ladder

Every failure gets a remote action before a site visit:

| Failure | Rung 1 (remote) | Rung 2 (remote) | Site visit only when |
|---|---|---|---|
| capsule armed, restart refused | retry the restart once in the same run | next Worker restarts it (`Get-DcuArmedFlash`) | two refused restarts, or the capsule survives a boot |
| flash did not land | resume protection, release the hold, defer `FlashNotLanded` | a fresh in-window stage (attempt 2) | second version mismatch |
| BitLocker recovery prompt | none - key entry is console-only | - | immediately |
| NIC applied via assisted lane | inline reconnect, then probe | operator re-runs `NetworkApply` | adapter absent from Device Manager |
| storage driver | assisted lane only, never unattended | - | driver fails to load |
| DCMS stopped | `Start-Service`, one retry | `Deferred(DCMSDown)` | down 24 h |
| DCU missing | `Install-DCU -NoDownload` | reinstall from the pinned bundle | hash mismatch twice |
| state/hold inconsistent | repair from `hold.json` | schema rewrite of `state.json` | repair fails twice |

The hard rule: **the BIOS flash is the only irreversible action.** A driver swap is one
reboot from another try; a flash that lands wrong is a console. So the whole flash
safety case lives in pre-flight - AC, battery floor, proven hold, pending-reboot clear,
credential presence, the two-attempt latch - because there is no post-flash undo.
That is also why `-forcerecovery`, unbounded retries and "flash it again to see" are
absent from the design.

---

## 13. Rollout

- **Ring 0:** bench + one IT laptop per model x connectivity class, 5 business days;
  include one BIOS-password-protected model per tenant to build the credential map.
  Provision that model first and leave it a day, then confirm a scheduled Worker on a
  protected host reaches the flash without an environment secret (T-P20). Also:
  confirm the report's `category` strings are accepted by `-updateDeviceCategory`
  (no exit 106) and that a pending BIOS survives the filter (T-P8); count held-category
  and network-path firmware packages per tenant; run T-P14 on a model that stages a
  BIOS.
- **Ring 1:** 5-10% per tenant, 72 hours.
- **Ring 2:** remaining fleet.

Stop rules, any ring: any BitLocker prompt, any brick, more than 2% failures of one
signature, any unattended network-class loss, or two failures of one `video`/`storage`
signature. Success is "converged within one AC cycle >= 95%", not "script exited 0".

---

## 14. Not proven / deliberately not built

Proven on hardware (2026-12-04, OptiPlex 3000): stage -> restart issued by the run ->
flash -> `Verify` returning `Current`, BIOS 1.43.0 -> 1.44.0, with `Staged`,
`attempts=1` and `rebootRequestedUtc` on disk before the `shutdown` call returned; the
desktop AC reading; the 107 refusal for a firmware category; and `dcu-cli /scan`
exiting 5 with no report while a capsule is armed.

Also proven (2026-12-04, same bench): `-Mode Provision` as SYSTEM wrote
`bios.secret`, DACL exactly SYSTEM + Administrators with `IsInherited=False`; a
`LOCAL SERVICE` token read `state.json` and was denied the blob; a child process with
no DCU environment resolved `encrypted-stored`, the wrapper masked the pair in its log,
and the pair reached `/applyUpdates` where dcu-cli decoded it (500, exit 0); changing
the password changed the blob hash and the new pair decoded; `-Clear` removed the blob
and left `result`/`reason`/`lastRunUtc` untouched.

Proven 2026-12-05 on DESKTOP-IOFP4SS (192.168.2.244, OptiPlex 3060, BIOS-password
protected, BitLocker XTS-AES 256 On with a TPM protector, Secure Boot on): the full
after-hours campaign cycle, end to end, with no operator on the box. `Provision
-ArmCampaign` applied the stay-awake baseline (4 AC settings, snapshot + readback) and the
Windows Update UX pause (+72 h, self-expiring); a task-fired Worker scanned (30 s, exit 0),
re-armed the campaign after a stale `Current` (`Enter-DcuCampaign -Force`, firmware
owed), suspended BitLocker (`-RebootCount 1`), staged the BIOS with the DPAPI-stored
pair and issued the restart (exit 3010); the POST flash took 1.0.15 -> 1.32.0 (309 s
door-down); `DellFleet-Verify` at boot + 2 min confirmed `SMBIOS 1.32.0`, wrote
`Current` / `installedBios = 1.32.0` and restored the sleep hold; the release run then
scanned (4 packages, no BIOS owed), restored the baseline (4 entries), cleared the pause
and deleted `power-campaign.json`. BitLocker came back On with no recovery prompt. Two
defects were found and closed by this run: a scan that wrote no report must not publish
`Current` or release the campaign (`ScanFailed`), and a stale `Current` must not stop
the campaign from re-arming (post-plan `-Force`).

Not proven yet: the two-attempt bound and the E11 recovery path under a real
interruption (only reachable by killing the run at the right moment); the
window-headroom refusal (`WindowHeadroom` has not fired in anger); the
servicing-reboot takeover firing live (`ServicingReboot` - the E2E host owed no reboot
when it flashed, so only the code path and its per-night budget have been reviewed); the
same chain on a battery-bearing laptop with the 30% floor; `-updateDeviceCategory`
semantics - comma-list acceptance, what the report actually reports as `category` per
class, and whether filtering drops packages whose category is missing from the list
(T-P8 gates both invocations); the `-SuspendOnly` verb after a flash that did not land
(the wrapper no longer calls it, T-P14); S0ix / Modern Standby behaviour; the armed
reconnect guard (assert-auto + `WlanSvc` is measured, the arming is not); offline
payload staging via `-defaultSourceLocation`; whether DCU retains a configured BIOS
password beyond the apply; whether DCU's own queue for an install it interrupted for
user activity ever re-fires, and whether it respects anything but its own schedule (6.3); whether console *input* - as
opposed to an idle logged-on console, which measured as insufficient - is enough to trigger that interruption on its own; the wrong-password branch (`BiosPasswordRejected`) on a protected model - the correct pair flashed 1.0.15 -> 1.32.0 on 2026-12-05, but the rejected branch has not been driven live; the natural fire of the daily window-open trigger (registered and read back, but every run in the proof was fired by `schtasks /run`); whether `/generateencryptedpassword` is deterministic
(nothing depends on it: idempotency is stated on the state and on decodability, not on
blob bytes); and DPAPI `LocalMachine` as a boundary against a local administrator - it
is not one, the ACL is.

Deliberately not built: wake timers, a service, a local database, a custom flasher,
per-device config files, DCU's native BitLocker suspension, `-forceUpdate`, an idle
gate that cannot see the user's session, a SysMan/DCM dependency for password
detection, any per-package selection logic (dcu-cli has none), a reboot-retry loop for
a firmware chain.

---

## Appendix A - reconnect guard

Required by the assisted lane (`-Mode NetworkApply`) and by the firmware inline
primitive; the standalone scheduled task is Phase 2, only if unattended NIC coverage is
wanted later.

- Inline use (v1): the Worker asserts `connectionmode=auto` before a run whose
  allow-list could still carry a network-path package, then performs at most one
  `WlanSvc` restart after the apply, then probes. Wired and dock hosts skip it.
- `DellFleet-NicGuard` task (Phase 2), SYSTEM, triggers: boot + 20 s, resume
  (Kernel-Power 107), every 10 min while armed.
- Armed by the Worker immediately before a held-category apply: window (120 min),
  off-host probe (gateway or Ninja endpoint, host:port), incident budget (4), profile
  name.
- Action: assert `connectionmode=auto` on the profile, restart `WlanSvc` at most once
  per run, wait 15 s, probe. Spend one incident only on an unreachable run, so the
  10-minute timer cannot burn the budget while healthy.
- Disarm when reachable inside the window or on expiry. Leave `connectionmode=auto` in
  place (the fleet default); restoring a previous manual mode is a tenant decision.
- Limits: fixes a lost association, not a driver that fails to bind, and does nothing
  for a storage driver that fails to load. `netsh wlan connect` and `show interfaces`
  are unavailable to SYSTEM; discover the profile from
  `%ProgramData%\Microsoft\Wlansvc\Profiles\Interfaces` or pass `dcuWifiProfile`.
- Requirement: the WLAN profile must be all-user so SYSTEM can use it before logon; a
  per-user profile reconnects only when that user logs on. Verify on Ring 0.
- Tests: T-P12 (adapter pulled mid-run, association returns within one cycle) and T-P13
  (assisted lane on AC).
