---
name: pi-baseline
description: Baseline for every Raspberry Pi. Makes the systemd journal persistent and installs pi-health, which logs the 5 V supply, PMIC rails, SoC temperature and throttle flags every minute; pi-button, which logs power button presses; pi-wake, which keeps an RTC alarm armed so a Pi 5 powers itself back on after an unexpected power-off; pi-heartbeat, which pings a dead man's switch so someone is told when the Pi goes quiet; and pi-plug, which reads a Shelly smart plug powering the Pi, including what the plug recorded while the Pi was off. Use when setting up a Raspberry Pi, starting a project that runs on one, or investigating why a Pi shut down or rebooted unexpectedly.
---

# Raspberry Pi baseline

Apply this to every Pi. Raspberry Pi OS keeps the journal in RAM by default, so an unexpected power-off
leaves no logs. A Pi 5 can switch itself off (solid red LED) because of a voltage fault or heat, and
without these logs there is nothing to show which one happened.

It installs six things:

1. **A persistent journal that syncs every 30 s.** `Storage=persistent` goes in
   `/etc/systemd/journald.conf.d/80-raspi-config-journal-storage.conf`, the file that raspi-config's
   logging option uses, and `SyncIntervalSec=30s` in `81-pi-baseline-journal-sync.conf`. Without the
   second file journald syncs every 5 min, and a hard power cut loses up to that much of the journal's
   tail: the last lines before the cut are exactly the ones an investigation needs.
2. **pi-health.** `/usr/local/bin/pi-health` runs as `pi-health.service` and logs one line a minute:
   `5V=5.04V temp=54.9C throttled=0x0 core=0.864V/3.22A 3v3=3.32V/0.10A 1v8=1.81V/0.13A`.
   - A line is logged as a warning when the firmware reports undervoltage or throttling at that
     moment, or when the 5 V input drops below 4.75 V (the USB minimum).
   - The rails are the PMIC's own readings of the SoC core, 3.3 V and 1.8 V supplies. A rail that
     drifts before a power-off points at the board rather than the supply.
   - At startup it also logs the bootloader's reset reason (`rsts`, with "power-on" or "warm reboot"
     spelled out) and the power chip's `power_reset` flag, which is non-zero if the power chip cut
     power because of a voltage fault.
3. **pi-button.** `/usr/local/bin/pi-button` runs as `pi-button.service` and logs each press and
   release of the Pi 5's power button (the `pwr_button` input device).
   - Holding the button for several seconds makes the power chip cut power without telling Linux.
     The Pi is left off with a solid red LED, and nothing else records the cause.
   - The press is logged at critical priority, which journald syncs to disk at once, and appended
     with an fsync to `/var/lib/pi-baseline/button.log`, which survives the power cut even when
     journald's sync does not finish in time. At startup it logs the last line of that file, so
     `journalctl -t pi-button` after a power-off shows the last press without opening the file.
   - On models without the button it logs that once and exits.
4. **pi-wake.** `/usr/local/bin/pi-wake` runs as `pi-wake.service` and keeps the RTC wake alarm
   armed 10 minutes ahead, re-arming every 5 minutes. The Pi 5 powers on from the power chip's
   standby state when the alarm fires, so a Pi that switched itself off comes back within 10 minutes
   instead of waiting for someone to press the button. A clean stop or shutdown disarms the alarm,
   so a deliberate `halt` stays halted. At startup it reports whether the previous boot ended
   cleanly and, if not, whether the alarm is what powered the Pi back on. On a model without an RTC
   the unit's condition fails and it stays inactive.
5. **pi-heartbeat.** `pi-heartbeat.timer` fetches a URL once a minute. Point it at a dead man's
   switch such as Healthchecks.io and the service alerts you when the pings stop. The URL is a
   secret, the heartbeat's only credential: it lives in `/etc/pi-baseline/heartbeat.env` (0600,
   owned by root), never in this repository, and is never typed on a command line. The timer is
   enabled only when that file exists.
6. **pi-plug.** For a Pi powered through a Shelly Gen2 or later smart plug. The Pi cannot log
   while it is off, so the plug does it:
   - `--setup` installs a script named `pi-power` on the plug, started on the plug's boot. It
     samples the plug once a second and records events in the plug's key-value store (the last
     32): the Pi's load falling below or rising above 2.5 W (`ON_WATTS` in `pi-plug.js`), mains
     voltage sagging 10 % below its 10-minute average, the relay switching, and the script
     starting. It also serves the last minute's average, minimum and maximum power and voltage.
   - `--setup` also sets the plug to switch on when its own power returns. A plug that stays off
     after a mains cut would keep the Pi off, where pi-wake cannot reach it.
   - `/usr/local/bin/pi-plug` runs as `pi-plug.service`. It logs the events it has not logged
     before, and one reading a minute: `7.1W (5.9-9.2) 121.7V (121.5-121.9) 60.1Hz relay=on`.
     After a power-off, the new boot's first lines are the events from while the Pi was off.
   - The plug's address lives in `/etc/pi-baseline/plug.env`. The service is enabled only when
     that file exists.

pi-health adds the trend. Undervoltage events themselves are already covered, because the kernel's
`rpi_volt` driver logs "Undervoltage detected!" at critical priority as soon as the firmware reports
one.

## Install

The installer is `install.sh` in this skill's directory (the plugin root's `skills/pi-baseline/`, or
the same path in a clone of the repo). It needs root and is safe to re-run. If sudo asks for a
password, the user has to run it themselves, either with the `!` prefix or in a terminal:

    sudo bash <skill directory>/install.sh

To enable the heartbeat, once the installer has run, the user writes the ping URL into
`/etc/pi-baseline/heartbeat.env` in their own terminal, as the one line `HEARTBEAT_URL=<the ping URL>`,
and then reruns the installer:

    sudoedit /etc/pi-baseline/heartbeat.env
    sudo bash <skill directory>/install.sh

The installer takes no URL argument and never prints the file. Each time it runs it sets the file to
0600, owned by root, so the rerun also tightens a file sudoedit left readable.

Whatever passes through a session stays in its transcript, so Claude never asks for the URL, never
takes it from chat, and never writes, reads or prints the file. To see why pings fail, read
`journalctl -t pi-heartbeat`; if the URL itself may be wrong, the user checks the file with sudoedit.
If the user pastes the URL into the chat anyway, don't use it: tell them it is now in the transcript
and should be rotated on the heartbeat service before the new one goes into the file.

To log a Shelly plug, pass its address once; it is kept in `/etc/pi-baseline/plug.env`. Give the
plug a fixed address (a DHCP reservation) first:

    sudo bash <skill directory>/install.sh --plug-host 192.0.2.10

On Healthchecks.io set the check's period to 1 minute and its grace time to a few minutes; the alert
arrives when period plus grace have passed with no ping.

Near the end it prints `systemctl status`. Check that pi-health, pi-button and pi-wake are `active (running)`,
that pi-health shows a `boot:` line followed by one sample line, that pi-button shows
`watching /dev/input/…`, and that pi-wake shows `arming the RTC wake alarm`. On a model without the
power button pi-button is `inactive (dead)` instead, and on one without an RTC so is pi-wake.

Once those are running it records the plugin's version in `/etc/pi-baseline/version` (0644), read
from the `plugin.json` beside the copy of the installer that ran. At each session start the plugin
compares that file with its own `version` and, if they differ, the session-start notice offers to
rerun the installer. Rerun the copy under the plugin root: a clone's installer records the clone's
version, and the notice stays. This works only if `version` is bumped with every change to the kit.

From then on, however the run ends, its last line says what it deployed:

    repo=pi-tools commit=<sha|unknown> dirty=<yes|no|unknown> version=<x.y.z> host=<the Pi's name> time=<UTC> result=<result>

`version` is what this run recorded. `commit` is the plugin root's git commit, and `dirty` says whether
tracked files differ from it, when the plugin root is a git work tree of its own; a plain copy, or a
folder inside another repository, gives `unknown` for both, and the version says what was installed.
`result` is one of:

- `installed`: every step ran.
- `plug-setup-failed`: every step ran except `pi-plug --setup`, and the installer still exits 0. The
  message above the status says how to retry it.
- `heartbeat-failed`: the heartbeat's ping failed and the installer stopped there, with a non-zero
  exit. That is before the plug step, so pi-plug, if configured, was not restarted on the new code.
  Read `journalctl -t pi-heartbeat`, then rerun the installer.
- `incomplete`: enabling the heartbeat timer, or enabling or restarting pi-plug, failed and the
  installer stopped there with a non-zero exit. Rerun it once the cause is fixed.

A run that stops before the version is recorded prints no such line: the record still names the old
version. After a run, Claude puts the line verbatim in its reply to the user and in any note or report
it writes about the run. When the user ran the installer in their own terminal, Claude asks them for
that last line; if they don't have it, Claude says no line was seen. Claude never writes the line
itself.

## Reading the logs

- `journalctl -t pi-health -p warning`: problems only
- `journalctl -t pi-health --since today`: the full trend
- `journalctl -k -g 'Undervoltage|Voltage normalised'`: the kernel's real-time undervoltage events
- `journalctl -t pi-button`: power button presses, and at each start the last press on record
- `cat /var/lib/pi-baseline/button.log`: every press and release, fsynced as it happened
- `journalctl -t pi-wake`: whether each boot followed a clean shutdown, and what powered the Pi on
- `journalctl -t pi-heartbeat`: failed pings (a successful one logs nothing)
- `journalctl -t pi-plug -p notice`: the plug's events and any trouble reaching it
- `pi-plug --once`: the plug's current reading and every event it has on record
- `journalctl -b -1 -e`: the end of the previous boot, after a crash
- `pi-health --once`: the current reading, printed to the terminal
- `pi-wake --status`: when the wake alarm is set for

## After an unexpected power-off

If the Pi was found off with a solid red LED, or came back on by itself, read:

- `journalctl -b -t pi-wake | head -1`: says whether the previous boot ended cleanly and whether the
  alarm powered the Pi on.
- `journalctl -b -1 -t pi-button`, the end of it:
  - `power button pressed` as the last line, with no `released` after it: the button was held until
    the power chip cut power.
  - A press and release followed by a normal shutdown sequence: a short press asked Linux to shut
    down. systemd-logind logs "Power key pressed short" as well.
  - Nothing near the end: the button was not involved. Check the `boot:` line of the next boot and
    the last pi-health samples, then suspect the power chip or the board.
- `journalctl -b -t pi-plug`, its first lines, if a plug is configured:
  - `Pi load fell from 7.0 W to 1.3 W`: the supply kept going and the Pi stopped drawing. A
    watt or so is a Pi 5 in the power chip's standby; nearly 0 W is a dead supply or cable.
  - `plug powered up`: the plug lost power too, so the mains was cut.
  - `mains sagged` just before: a brownout at the wall.
  - `plug relay switched off`: someone switched the plug, and the source says how.
- `journalctl -b -t pi-health | head -1`, the `boot:` line: `power_reset` non-zero means the power
  chip recorded a voltage fault; `rsts` says power-on or warm reboot. A warm reboot exactly 60 s after
  the journal's last line is the hardware watchdog (`RuntimeWatchdogSec=1min`) resetting a hung PID 1.

The journal's last timestamp is a lower bound: even at a 30 s sync interval the final lines before a
hard cut are lost. Anything the Pi writes more often, such as an application's per-frame log, dates
the cut more precisely.

## Testing pi-wake

Hold the power button until the LED turns solid red, then wait. The Pi should boot within 10 minutes
and pi-wake's first line should say the alarm powered it on. That is an unclean shutdown, like any
crash; do it when a few minutes of downtime are acceptable.

## Notes

- The 5 V reading comes from the Pi 5's power chip. Older models log `5V=n/a` and no rails, and rely
  on the throttle flags.
- Set `PI_HEALTH_INTERVAL` (seconds) or `PI_HEALTH_MIN_VOLTS` in a unit drop-in to change the
  sampling interval or the warning threshold; `PI_WAKE_INTERVAL` and `PI_WAKE_HORIZON` likewise.
- Critical messages are synced to disk immediately; everything else within the 30 s sync interval.
- If fake-hwclock is installed, it rewinds the clock at boot and journald logs "clock jumped
  backwards … rotating" once per boot. This is harmless, but it means early-boot timestamps are wrong
  until NTP syncs; pi-wake reads the RTC directly for that reason.
