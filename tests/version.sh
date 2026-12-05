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
# Runs the installer with what it prints, stdout and stderr, kept in $tmp/out.
install_sh() { (umask 077; PATH="$tmp/bin:$PATH" PI_BASELINE_ROOT=$root bash skills/pi-baseline/install.sh "$@" >"$tmp/out" 2>&1); }
printed() { [[ $(<"$tmp/out") == *"$1"* ]]; }
recorded() {
    [ "$(stat -c %a "$root/etc/pi-baseline")" = 755 ] || fail "$1: /etc/pi-baseline is not 0755"
    [ "$(stat -c %a "$root/etc/pi-baseline/version")" = 644 ] || fail "$1: the version file is not 0644"
    [ "$(cat "$root/etc/pi-baseline/version")" = "$plugin_version" ] || fail "$1: the version file does not match plugin.json"
}

# For install.sh: id says root, chown notes what it was asked, and systemd does nothing, except that
# the heartbeat's ping fails.
stub id 'echo 0'
stub chown "echo \"\$*\" >$tmp/chown"
stub journalctl 'exit 0'
stub systemctl '[ "$*" != "start pi-heartbeat.service" ]'
root=$tmp/root
mkdir -p "$root/usr/local/bin" "$root/etc/systemd/system"
url=https://example.invalid/made-up-heartbeat-url

# The installer takes no URL: each way of passing one, and any other unknown argument, exits 1 before
# anything is written, and none prints the URL. The old flag, either way, points at the file instead.
refused() {
    local status=0
    install_sh "${@:2}" || status=$?
    [ "$status" = 1 ] || fail "$1: the installer exited $status, not 1"
    ! printed "$url" || fail "$1: the installer printed the URL"
    [ ! -e "$root/etc/pi-baseline" ] || fail "$1: something was written under /etc/pi-baseline"
}
refused "--heartbeat-url URL" --heartbeat-url "$url"
printed "sudoedit /etc/pi-baseline/heartbeat.env" || fail "--heartbeat-url URL: no pointer to the file"
refused "--heartbeat-url=URL" --heartbeat-url="$url"
printed "sudoedit /etc/pi-baseline/heartbeat.env" || fail "--heartbeat-url=URL: no pointer to the file"
refused "a bare URL" "$url"
refused "an unknown option with the URL" --heartbeat="$url"
[ "$(<"$tmp/out")" = "unknown option: --heartbeat" ] || fail "an unknown option: not named up to its =: $(<"$tmp/out")"

# A fresh install with no heartbeat file records the plugin's version, readable by the user, and says
# how to write the file. It exits 0: the timer, whose ping would fail, is not started.
install_sh
recorded "without a heartbeat file"
[[ $(<"$tmp/out") == *"HEARTBEAT_URL="*"sudoedit /etc/pi-baseline/heartbeat.env"*"rerun"* ]] ||
    fail "without a heartbeat file: the steps to write it are not printed"

# A rerun with --plug-host keeps the plug's address under the same root, and a plug that cannot be set
# up (here, nothing listens at PLUG_HOST) leaves the version recorded and the installer exiting 0.
rm "$root/etc/pi-baseline/version"
PLUG_HOST=127.0.0.1:9 install_sh --plug-host 192.0.2.10 || fail "with --plug-host: the installer failed"
[ "$(cat "$root/etc/pi-baseline/plug.env")" = "PLUG_HOST=192.0.2.10" ] || fail "with --plug-host: no plug.env"
[ -x "$root/usr/local/bin/pi-plug" ] || fail "with --plug-host: pi-plug not installed under the root"
recorded "with --plug-host"
rm "$root/etc/pi-baseline/plug.env"

# A rerun on a Pi from before the version file, with a heartbeat file left loose (0644, as sudoedit may
# leave a new one): the installer makes it 0600 and root's, prints none of it, and still exits non-zero
# over the failing ping, as it always has, with the version recorded before that.
rm "$root/etc/pi-baseline/version"
echo "HEARTBEAT_URL=$url" >"$root/etc/pi-baseline/heartbeat.env"
chmod 644 "$root/etc/pi-baseline/heartbeat.env"
if install_sh; then fail "with a heartbeat file: the failing ping did not fail the installer"; fi
[ "$(stat -c %a "$root/etc/pi-baseline/heartbeat.env")" = 600 ] || fail "with a heartbeat file: it is not 0600"
[ "$(cat "$tmp/chown" 2>/dev/null)" = "root:root $root/etc/pi-baseline/heartbeat.env" ] || fail "with a heartbeat file: not given to root"
! printed "$url" || fail "with a heartbeat file: the installer printed the URL"
recorded "with a heartbeat file"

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
