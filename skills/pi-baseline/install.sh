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
# Once the version is recorded, every exit ends with one line saying what this run deployed:
#
#   repo=pi-tools commit=<sha|unknown> dirty=<yes|no|unknown> version=<x.y.z> host=<name> time=<UTC> result=<result>
#
# result is installed, plug-setup-failed (the run still exits 0), heartbeat-failed or incomplete.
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
version=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' ../../.claude-plugin/plugin.json)
(umask 022; echo "$version" >"$root/etc/pi-baseline/version")

# From here the Pi runs this version, so every exit says so, failed or not.
commit=unknown dirty=unknown result=incomplete
deploy_line() {
    echo "repo=pi-tools commit=$commit dirty=$dirty version=$version host=$(uname -n)" \
        "time=$(date -u +%Y-%m-%dT%H:%M:%SZ) result=$result"
}
trap deploy_line EXIT

# git runs as the plugin root's owner, never as root, so git's ownership check never applies and
# nothing under .git becomes root's. A commit is named only when the plugin root is the top of its own
# work tree, never for an enclosing repository such as a home folder kept in git.
plugin_root=$(cd ../.. && pwd -P)
owner=$(stat -c %U "$plugin_root")
git_() { runuser -u "$owner" -- git -C "$plugin_root" "$@" 2>/dev/null; }
# Outside a work tree, with no commit, or when runuser itself fails (an owner with no name, which exits 1
# like a dirty diff), rev-parse HEAD fails and names nothing. In a repo with a commit, the diff's 0 or 1
# sets dirty, and any other status names nothing.
read_commit() {
    local head status=0
    [ -z "$(git_ rev-parse --show-prefix)" ] || return
    head=$(git_ rev-parse HEAD) || return
    git_ diff --quiet HEAD || status=$?
    case $status in
        0) dirty=no ;;
        1) dirty=yes ;;
        *) return ;;
    esac
    commit=$head
}
read_commit || true

if [ -e "$heartbeat_env" ]; then
    systemctl enable --now pi-heartbeat.timer
    result=heartbeat-failed
    systemctl start pi-heartbeat.service
    result=incomplete
else
    echo "no heartbeat configured. To enable it, in your own terminal write the one line"
    echo "HEARTBEAT_URL=<the ping URL> with: sudoedit /etc/pi-baseline/heartbeat.env"
    echo "then rerun this installer."
fi
finished=installed
if [ -e "$root/etc/pi-baseline/plug.env" ]; then
    if ! "$root/usr/local/bin/pi-plug" --setup; then
        echo "could not set up the plug; fix that and run: pi-plug --setup"
        finished=plug-setup-failed
    fi
    systemctl enable pi-plug.service
    systemctl restart pi-plug.service
else
    echo "no plug configured; re-run with --plug-host HOST to log a Shelly plug powering this Pi"
fi
result=$finished

systemctl --no-pager --lines=3 status pi-health.service pi-button.service pi-wake.service pi-heartbeat.timer \
    pi-plug.service || true
