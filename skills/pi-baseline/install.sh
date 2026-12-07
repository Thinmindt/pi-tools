#!/bin/bash
# Installs the Raspberry Pi baseline: a persistent journal, the pi-health and pi-button loggers, the
# pi-wake alarm, the pi-heartbeat ping once its URL is in /etc/pi-baseline/heartbeat.env, and given a
# Shelly plug's address the pi-plug logger. Records the plugin's version once the pieces the
# SessionStart hook checks are in place, so the hook can tell when the installed baseline is older
# than the plugin. Safe to re-run.
#
#   sudo bash install.sh [--plug-host HOST]
#
# The heartbeat URL is never an argument: on a command line it would stay in the shell history and
# in any transcript. The owner writes it into heartbeat.env with sudoedit, and nothing here prints it.
#
# PI_BASELINE_ROOT puts every file under another root; the tests use it.
set -euo pipefail
cd "$(dirname "$0")"
root=${PI_BASELINE_ROOT:-}

if [ "$(id -u)" -ne 0 ]; then
    echo "run with sudo" >&2
    exit 1
fi

heartbeat_env=$root/etc/pi-baseline/heartbeat.env
plug_host=""
# A refusal names an option only up to its first "=", and never echoes a bare argument, so a value
# passed by mistake is not printed.
while [ $# -gt 0 ]; do
    case "$1" in
        --plug-host) plug_host=$2; shift 2 ;;
        --heartbeat-url | --heartbeat-url=*)
            echo "--heartbeat-url is no longer taken. A URL typed with it is now in your shell history" \
                "and sudo's log: rotate it on the heartbeat service. Then run the installer without the" \
                "flag, write the one line HEARTBEAT_URL=<the new ping URL> in your own terminal with" \
                "sudoedit /etc/pi-baseline/heartbeat.env, and run the installer again." >&2
            exit 1 ;;
        -*) echo "unknown option: ${1%%=*}" >&2; exit 1 ;;
        *) echo "unexpected argument (not shown); the only option is --plug-host HOST" >&2; exit 1 ;;
    esac
done

# Before any step that can fail, so a file sudoedit left readable is tightened even when the run stops.
if [ -e "$heartbeat_env" ]; then
    chown root:root "$heartbeat_env"
    chmod 600 "$heartbeat_env"
fi

install -d "$root/etc/systemd/journald.conf.d"
printf '[Journal]\nStorage=persistent\n' >"$root/etc/systemd/journald.conf.d/80-raspi-config-journal-storage.conf"
printf '[Journal]\nSyncIntervalSec=30s\n' >"$root/etc/systemd/journald.conf.d/81-pi-baseline-journal-sync.conf"
systemctl restart systemd-journald
journalctl --flush

install -m 0755 pi-health.sh "$root/usr/local/bin/pi-health"
install -m 0644 pi-health.service "$root/etc/systemd/system/pi-health.service"
install -m 0755 pi-button.py "$root/usr/local/bin/pi-button"
install -m 0644 pi-button.service "$root/etc/systemd/system/pi-button.service"
install -m 0755 pi-wake.sh "$root/usr/local/bin/pi-wake"
install -m 0644 pi-wake.service "$root/etc/systemd/system/pi-wake.service"
install -m 0755 pi-heartbeat.sh "$root/usr/local/bin/pi-heartbeat"
install -m 0644 pi-heartbeat.service "$root/etc/systemd/system/pi-heartbeat.service"
install -m 0644 pi-heartbeat.timer "$root/etc/systemd/system/pi-heartbeat.timer"
install -m 0755 pi-plug.py "$root/usr/local/bin/pi-plug"
install -D -m 0644 pi-plug.js "$root/usr/local/share/pi-baseline/pi-plug.js"
install -m 0644 pi-plug.service "$root/etc/systemd/system/pi-plug.service"

# 0755: the hook runs as the user and reads the version file here; heartbeat.env stays root-only.
install -d -m 0755 "$root/etc/pi-baseline"
if [ -n "$plug_host" ]; then
    printf 'PLUG_HOST=%s\n' "$plug_host" >"$root/etc/pi-baseline/plug.env"
fi

systemctl daemon-reload
systemctl enable pi-health.service pi-button.service pi-wake.service
systemctl restart pi-health.service pi-button.service pi-wake.service
# Recorded once the five pieces the hook checks are in place, before the heartbeat's ping can fail.
(umask 022; python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' \
    ../../.claude-plugin/plugin.json >"$root/etc/pi-baseline/version")
if [ -e "$heartbeat_env" ]; then
    systemctl enable --now pi-heartbeat.timer
    systemctl start pi-heartbeat.service
else
    echo "no heartbeat configured. To enable it, in your own terminal write the one line"
    echo "HEARTBEAT_URL=<the ping URL> with: sudoedit /etc/pi-baseline/heartbeat.env"
    echo "then rerun this installer."
fi
if [ -e "$root/etc/pi-baseline/plug.env" ]; then
    "$root/usr/local/bin/pi-plug" --setup || echo "could not set up the plug; fix that and run: pi-plug --setup"
    systemctl enable pi-plug.service
    systemctl restart pi-plug.service
else
    echo "no plug configured; re-run with --plug-host HOST to log a Shelly plug powering this Pi"
fi

systemctl --no-pager --lines=3 status pi-health.service pi-button.service pi-wake.service pi-heartbeat.timer \
    pi-plug.service || true
