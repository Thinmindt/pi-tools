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

# For install.sh: id says root and systemd does nothing.
stub id 'echo 0'
stub systemctl 'exit 0'
stub journalctl 'exit 0'

# install.sh without --heartbeat-url records the plugin's version, readable by the user.
root=$tmp/root
mkdir -p "$root/usr/local/bin" "$root/etc/systemd/system"
(umask 077; PATH="$tmp/bin:$PATH" PI_BASELINE_ROOT=$root bash skills/pi-baseline/install.sh >/dev/null)
[ "$(stat -c %a "$root/etc/pi-baseline")" = 755 ] || fail "/etc/pi-baseline is not 0755"
[ "$(stat -c %a "$root/etc/pi-baseline/version")" = 644 ] || fail "the version file is not 0644"
[ "$(cat "$root/etc/pi-baseline/version")" = "$plugin_version" ] || fail "the version file does not match plugin.json"

# check-baseline.sh version: absent, different and equal. Under set -e a non-zero exit fails the test.
printf '{"version": "2.0.0"}\n' >"$tmp/plugin.json"
notice() { bash scripts/check-baseline.sh version "$1" "$tmp/plugin.json"; }

out=$(notice "$tmp/absent" 2>/dev/null) # cat reports the missing file on stderr
[[ $out == *"records version none, but the plugin is version 2.0.0;"* ]] || fail "absent: $out"

echo 1.9.0 >"$tmp/recorded"
out=$(notice "$tmp/recorded")
[[ $out == *"records version 1.9.0, but the plugin is version 2.0.0;"* ]] || fail "differs: $out"

echo 2.0.0 >"$tmp/recorded"
out=$(notice "$tmp/recorded")
[ -z "$out" ] || fail "equal printed: $out"

# The hook on a Pi missing pieces gives only the install offer, even when no version is recorded.
# grep says this is a Raspberry Pi and no service is active or enabled.
stub grep 'exit 0'
stub systemctl 'exit 1'
mkdir -p "$tmp/plugin/.claude-plugin"
cp "$tmp/plugin.json" "$tmp/plugin/.claude-plugin/"
out=$(PATH="$tmp/bin:$PATH" CLAUDE_PLUGIN_ROOT=$tmp/plugin bash scripts/check-baseline.sh)
[[ $out == "This Raspberry Pi is missing the pi-baseline: "* && $out != *version* ]] || fail "missing pieces: $out"

echo "version tests passed"
