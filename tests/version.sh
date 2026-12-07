#!/bin/bash
# The installed-version record (install.sh) and the version notice (check-baseline.sh), run against a
# temporary root and stubbed system commands. Nothing outside the temporary folder is touched.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
plugin_version=$(python3 -c 'import json; print(json.load(open(".claude-plugin/plugin.json"))["version"])')

stub() { mkdir -p "$tmp/bin"; printf '#!/bin/sh\n%s\n' "$2" >"$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
# Runs the installer from a copy of the plugin, never from this checkout, so the commit it reads is the
# test's own. Its stdout goes to $tmp/out, its stderr to $tmp/err, and the stubs' calls to $tmp/calls.
kit=$tmp/kit
mkdir "$kit"
cp -r .claude-plugin skills "$kit/"
install_sh() {
    : >"$tmp/calls"
    (umask 077; PATH="$tmp/bin:$PATH" STUB_LOG=$tmp/calls PI_BASELINE_ROOT=$root bash "$kit/skills/pi-baseline/install.sh" "$@" >"$tmp/out" 2>"$tmp/err")
}
printed() { [[ $(cat "$tmp/out" "$tmp/err") == *"$1"* ]]; }
called() { [[ $(<"$tmp/calls") == *"$1"* ]]; }
recorded() {
    [ "$(stat -c %a "$root/etc/pi-baseline")" = 755 ] || fail "$1: /etc/pi-baseline is not 0755"
    [ "$(stat -c %a "$root/etc/pi-baseline/version")" = 644 ] || fail "$1: the version file is not 0644"
    [ "$(cat "$root/etc/pi-baseline/version")" = "$plugin_version" ] || fail "$1: the version file does not match plugin.json"
}

# NTFS (Git Bash on Windows) keeps no Unix modes, so there the heartbeat file's mode goes unchecked;
# CI and WSL check it.
touch "$tmp/probe"
chmod 600 "$tmp/probe"
if [ "$(stat -c %a "$tmp/probe")" = 600 ]; then
    modes_kept=yes
else
    modes_kept=no
    echo "file modes are not kept here: the heartbeat file's mode is not checked" >&2
fi

# For install.sh: id says root, chown and systemctl note their calls, and systemd does nothing, except
# that the heartbeat's ping fails.
stub id 'echo 0'
# shellcheck disable=SC2016 # the stub expands $STUB_LOG when it runs
stub chown 'echo "chown $*" >>"$STUB_LOG"'
stub journalctl 'exit 0'
# shellcheck disable=SC2016
stub systemctl 'echo "systemctl $*" >>"$STUB_LOG"; [ "$*" != "start pi-heartbeat.service" ]'
root=$tmp/root
mkdir -p "$root/usr/local/bin" "$root/etc/systemd/system"
url=https://example.invalid/made-up-heartbeat-url

# The installer takes no URL: each way of passing one, and any other unknown argument, exits 1 before
# anything is written, and none prints the URL.
refused() {
    local status=0
    install_sh "${@:2}" || status=$?
    [ "$status" = 1 ] || fail "$1: the installer exited $status, not 1"
    ! printed "$url" || fail "$1: the installer printed the URL"
    [ ! -e "$root/etc/pi-baseline" ] || fail "$1: something was written under /etc/pi-baseline"
}
# The old flag, either way, points at the file and says the URL typed with it needs rotating.
old_flag() { printed "sudoedit /etc/pi-baseline/heartbeat.env" && printed "rotate"; }
refused "--heartbeat-url URL" --heartbeat-url "$url"
old_flag || fail "--heartbeat-url URL: no pointer to the file and to rotating"
refused "--heartbeat-url=URL" --heartbeat-url="$url"
old_flag || fail "--heartbeat-url=URL: no pointer to the file and to rotating"
refused "a bare URL" "$url"
refused "an unknown option with the URL" --heartbeat="$url"
[ "$(<"$tmp/err")" = "unknown option: --heartbeat" ] || fail "an unknown option: not named up to its =: $(<"$tmp/err")"

# A fresh install with no heartbeat file records the plugin's version, readable by the user, and says
# how to write the file. It exits 0 without enabling the timer.
install_sh
recorded "without a heartbeat file"
[[ $(<"$tmp/out") == *"HEARTBEAT_URL="*"sudoedit /etc/pi-baseline/heartbeat.env"*"rerun"* ]] ||
    fail "without a heartbeat file: the steps to write it are not printed"
! called "systemctl enable --now pi-heartbeat.timer" || fail "without a heartbeat file: the timer was enabled"

# A rerun with --plug-host keeps the plug's address under the same root, and a plug that cannot be set
# up (here, nothing listens at PLUG_HOST) leaves the version recorded and the installer exiting 0.
rm "$root/etc/pi-baseline/version"
PLUG_HOST=127.0.0.1:9 install_sh --plug-host 192.0.2.10 || fail "with --plug-host: the installer failed"
[ "$(cat "$root/etc/pi-baseline/plug.env")" = "PLUG_HOST=192.0.2.10" ] || fail "with --plug-host: no plug.env"
[ -x "$root/usr/local/bin/pi-plug" ] || fail "with --plug-host: pi-plug not installed under the root"
recorded "with --plug-host"
rm "$root/etc/pi-baseline/plug.env"

# A heartbeat file left loose (0644, as sudoedit may leave a new one) is made 0600 and root's before any
# step that can fail: here journald's flush fails, and the installer stops there.
echo "HEARTBEAT_URL=$url" >"$root/etc/pi-baseline/heartbeat.env"
chmod 644 "$root/etc/pi-baseline/heartbeat.env"
stub journalctl 'exit 1'
if install_sh; then fail "with a failing journald: the installer did not fail"; fi
[ "$modes_kept" = no ] || [ "$(stat -c %a "$root/etc/pi-baseline/heartbeat.env")" = 600 ] ||
    fail "with a failing journald: the heartbeat file is not 0600"
called "chown root:root $root/etc/pi-baseline/heartbeat.env" || fail "with a failing journald: the heartbeat file not given to root"
stub journalctl 'exit 0'

# A rerun on a Pi from before the version file, with a heartbeat file: the installer prints none of it,
# enables the timer and still exits non-zero over the failing ping, as it always has, with the version
# recorded before that.
rm "$root/etc/pi-baseline/version"
if install_sh; then fail "with a heartbeat file: the failing ping did not fail the installer"; fi
called "systemctl enable --now pi-heartbeat.timer" || fail "with a heartbeat file: the timer was not enabled"
! printed "$url" || fail "with a heartbeat file: the installer printed the URL"
recorded "with a heartbeat file"

# The installed ping hands curl the URL on stdin, never as an argument, so no process listing shows it,
# and the installed unit runs that script rather than naming the URL's variable.
# shellcheck disable=SC2016
stub curl 'echo "$*" >"$STUB_LOG.argv"; cat >"$STUB_LOG.stdin"'
PATH="$tmp/bin:$PATH" STUB_LOG=$tmp/curl HEARTBEAT_URL=$url "$root/usr/local/bin/pi-heartbeat" ||
    fail "the ping: pi-heartbeat failed"
[ "$(<"$tmp/curl.argv")" = "-fsS -m 10 --retry 2 -o /dev/null -K -" ] || fail "the ping: curl's arguments: $(<"$tmp/curl.argv")"
[ "$(<"$tmp/curl.stdin")" = "url = \"$url\"" ] || fail "the ping: the URL is not on curl's stdin"
[[ $(<"$root/etc/systemd/system/pi-heartbeat.service") == *$'\nExecStart=/usr/local/bin/pi-heartbeat\n'* ]] ||
    fail "the installed unit does not run pi-heartbeat"

# From here on, the stubs say this is a Raspberry Pi with nothing installed.
stub grep 'exit 0'
stub systemctl 'exit 1'

# check-baseline.sh version: absent, different, equal, and a plugin version that cannot be read.
# Under set -e a non-zero exit fails the test.
printf '{"version": "2.0.0"}\n' >"$tmp/plugin.json"
notice() { PATH="$tmp/bin:$PATH" bash scripts/check-baseline.sh version "$1" "${2:-$tmp/plugin.json}"; }

out=$(notice "$tmp/absent" 2>/dev/null) # cat reports the missing file on stderr
[[ $out == *"records version none, but the plugin is version 2.0.0;"* ]] || fail "absent: $out"

echo 1.9.0 >"$tmp/recorded"
out=$(notice "$tmp/recorded")
[ "$out" = "The pi-baseline installed on this Raspberry Pi records version 1.9.0, but the plugin is version 2.0.0; offer to rerun the installer from the pi-baseline skill." ] ||
    fail "differs: $out"

echo 2.0.0 >"$tmp/recorded"
out=$(notice "$tmp/recorded")
[ -z "$out" ] || fail "equal printed: $out"

out=$(notice "$tmp/recorded" "$tmp/no-plugin.json" 2>/dev/null) # python3 reports the missing file
[ -z "$out" ] || fail "unreadable plugin.json printed: $out"

# The hook on a Pi missing pieces gives only the install offer, even when no version is recorded.
mkdir -p "$tmp/plugin/.claude-plugin"
cp "$tmp/plugin.json" "$tmp/plugin/.claude-plugin/"
out=$(PATH="$tmp/bin:$PATH" CLAUDE_PLUGIN_ROOT=$tmp/plugin bash scripts/check-baseline.sh)
[[ $out == "This Raspberry Pi is missing the pi-baseline: "* && $out != *version* ]] || fail "missing pieces: $out"

echo "version tests passed"
