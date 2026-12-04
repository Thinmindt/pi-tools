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
install_sh() { (umask 077; PATH="$tmp/bin:$PATH" PI_BASELINE_ROOT=$root bash skills/pi-baseline/install.sh "$@" >/dev/null 2>&1); }
recorded() {
    [ "$(stat -c %a "$root/etc/pi-baseline")" = 755 ] || fail "$1: /etc/pi-baseline is not 0755"
    [ "$(stat -c %a "$root/etc/pi-baseline/version")" = 644 ] || fail "$1: the version file is not 0644"
    [ "$(cat "$root/etc/pi-baseline/version")" = "$plugin_version" ] || fail "$1: the version file does not match plugin.json"
}

# For install.sh: id says root and systemd does nothing, except that the heartbeat's ping fails.
stub id 'echo 0'
stub journalctl 'exit 0'
stub systemctl '[ "$*" != "start pi-heartbeat.service" ]'
root=$tmp/root
mkdir -p "$root/usr/local/bin" "$root/etc/systemd/system"

# A fresh install without --heartbeat-url records the plugin's version, readable by the user.
install_sh
recorded "without --heartbeat-url"

# A rerun with --plug-host keeps the plug's address under the same root, and a plug that cannot be set
# up (here, nothing listens at PLUG_HOST) leaves the version recorded and the installer exiting 0.
rm "$root/etc/pi-baseline/version"
PLUG_HOST=127.0.0.1:9 install_sh --plug-host 192.0.2.10 || fail "with --plug-host: the installer failed"
[ "$(cat "$root/etc/pi-baseline/plug.env")" = "PLUG_HOST=192.0.2.10" ] || fail "with --plug-host: no plug.env"
[ -x "$root/usr/local/bin/pi-plug" ] || fail "with --plug-host: pi-plug not installed under the root"
recorded "with --plug-host"
rm "$root/etc/pi-baseline/plug.env"

# A rerun on a Pi from before the version file, with a heartbeat whose ping fails: the installer still
# exits non-zero over the ping, as it always has, but the version is recorded before that.
rm "$root/etc/pi-baseline/version"
install_sh --heartbeat-url https://example.invalid/ping || true
recorded "with --heartbeat-url"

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
