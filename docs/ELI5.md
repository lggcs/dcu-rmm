# Dell laptop updates, explained simply

This project contains a small set of PowerShell scripts that keep Dell laptops up to date without a technician logging into each one.

## What it does

Dell publishes three kinds of updates for its laptops:

- **BIOS** - the small program that starts the machine before Windows loads.
- **Firmware** - software built into hardware such as the network card, the dock, or the SSD.
- **Drivers** - software that lets Windows talk to the hardware.

Dell's own program, Dell Command | Update (DCU), downloads and installs them. It works, but it expects someone to click through it. This project wraps DCU so it can run on a schedule, across many laptops, without a person at each one.

The short version:

1. NinjaOne, the management tool, says "run" and later reads the result.
2. A Windows scheduled task does the real work in the background.
3. The task checks that it is safe to update.
4. It asks Dell's tool to apply the update.
5. If a BIOS update was staged, it restarts the laptop so the update finishes that night.
6. It writes down what happened so a technician can read it later.

NinjaOne never does the update itself. It only pulls the trigger and reads the outcome. That means an agent timeout or a closed remote session cannot stop an update halfway through.

## What happens on an update night

The default window is 19:00 to 05:59 local time. Inside that window the task:

1. Takes a lock so two runs cannot fight over the same laptop.
2. Checks the power source and battery.
3. Checks whether the laptop already owes a reboot.
4. Checks that BitLocker is in a state the update can handle.
5. Asks DCU to scan for applicable updates.
6. Picks one class of update: BIOS/firmware, or drivers. Never both in one run.
7. Applies that class through DCU.
8. For a BIOS or firmware update, writes "staged" to a state file, then restarts the laptop.
9. At the next boot, checks whether the BIOS version actually changed.

If the laptop is on battery, or the battery is low, or the window has almost closed, or another reboot is already pending, the run does nothing and records why. It tries again on a later trigger.

## The safety checks

A BIOS update is the one update that can leave a laptop unusable if it is interrupted. The machine writes the new BIOS during the restart, before Windows loads. If the power dies halfway through, the laptop may not start.

So the scripts only start a BIOS update when all of these are true:

- The laptop is on mains power.
- The battery has at least 30 percent, even on mains.
- There is enough time left in the window for the stage and the flash.
- The laptop does not already owe a reboot.
- BitLocker is either off, or on with a TPM protector the update can use.
- The script can prove the laptop will not go to sleep during the stage.

If any check fails, nothing is staged. A staged update that waits for a human is a flash at an unknown boot, so the run that stages the update also issues the restart, inside the same window.

## What it deliberately leaves alone

Two driver categories are not applied automatically:

- **Network drivers.** A Wi-Fi driver update can drop the adapter and leave a remote laptop unreachable. A technician can apply it on purpose with `-Mode NetworkApply`, on mains power, with a reconnect guard armed.
- **Storage drivers.** A boot-critical storage driver swap can stop Windows from booting. It also goes through the assisted lane.

Everything else - BIOS, non-network firmware, and most drivers - is allowed in the unattended run.

Dell security advisories are a separate lane, `-Mode AppSec`, because they are application packages and the normal run does not select them.

## BitLocker

BitLocker is the disk encryption Windows uses. A BIOS update changes the measurements BitLocker checks at boot, so protection has to be suspended for exactly one reboot.

The scripts suspend every BitLocker-protected volume with `-RebootCount 1`. The reboot that flashes the BIOS is the one that turns protection back on automatically. If anything fails before that reboot, the script turns protection back on before it exits.

A BitLocker recovery prompt is treated as a failed run, not a normal event. It means a person has to type a key at the console.

## What can go wrong

- **The laptop was on battery.** The run defers and tries again. A BIOS update needs mains power.
- **Windows Update was busy.** DCU can abort an install while a Windows Update job is running, even if the console is idle. The run records an activity interrupt and tries again in the next window. The campaign mode pauses Windows Update for up to 72 hours to reduce this.
- **The scan wrote no report.** The run records a scan failure and does not claim the laptop is current. The next run scans again.
- **The BIOS password was missing or wrong.** The update does not install. The state file says `NeedsBiosPassword` or `BiosPasswordRejected`; a technician fixes the secure field.
- **The flash did not land.** The post-boot check sees the old BIOS version. The script re-seals BitLocker, releases the sleep hold, and defers. A second attempt is a fresh stage in a later window. A second miss is a site visit, not an endless retry.
- **The restart was refused twice.** The update is staged, so any boot now flashes it. The run records `RebootFailed` and raises a ticket.

## What you need to do

If you use one of these laptops:

- Save your work before you leave for the day. A BIOS update can restart the laptop without a countdown.
- Leave the laptop plugged in and powered on overnight during the update window. Do not shut it down.
- You can keep working during the day. Updates only start inside the evening window.
- If the laptop shows a Dell logo with a progress bar, let it finish. Do not unplug it or hold the power button.
- If you see a BitLocker recovery screen asking for a key, call IT. Do not guess.

## Words you will see

- **DCU** - Dell Command | Update, Dell's own updater.
- **DUP** - Dell Update Package, the installer Dell ships for one component.
- **DCMS** - Dell Client Management Service, the Windows service DCU needs.
- **BitLocker** - Windows disk encryption.
- **Window** - the evening time range when updates are allowed to run.
- **Staged** - the update is written and waiting for the restart that applies it.
- **Deferred** - the run chose not to apply anything this time, and recorded why.
