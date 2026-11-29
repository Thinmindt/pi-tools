#!/bin/bash
# SessionStart hook: on a Raspberry Pi that lacks the baseline, tell Claude to offer installing it; on
# one that has it from another version of the plugin, tell Claude to offer rerunning the installer.
#
#   check-baseline.sh                                       the hook
#   check-baseline.sh version <recorded-file> <plugin.json>  the version compare alone

# Prints the notice when the version install.sh recorded is not the plugin's. Reads only that file.
version_notice() {
    local recorded plugin
    recorded=$(cat "$1")
    plugin=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$2")
    # A plugin version that cannot be read says nothing about the install: no notice a rerun can't clear.
    [ -z "$plugin" ] || [ "$recorded" = "$plugin" ] ||
        echo "The pi-baseline installed on this Raspberry Pi records version ${recorded:-none}, but the plugin is version $plugin; offer to rerun the installer from the pi-baseline skill."
}

if [ "$1" = version ]; then
    version_notice "$2" "$3"
    exit 0
fi

grep -qs 'Raspberry Pi' /proc/device-tree/model || exit 0

missing=()
[ -e "/var/log/journal/$(cat /etc/machine-id)/system.journal" ] || missing+=("persistent journal")
[ -e /etc/systemd/journald.conf.d/81-pi-baseline-journal-sync.conf ] || missing+=("journal sync interval")
systemctl is-active --quiet pi-health.service || missing+=("pi-health logger")
systemctl is-enabled --quiet pi-button.service 2>/dev/null || missing+=("pi-button logger")
systemctl is-enabled --quiet pi-wake.service 2>/dev/null || missing+=("pi-wake alarm")
if [ ${#missing[@]} -eq 0 ]; then
    version_notice /etc/pi-baseline/version "$CLAUDE_PLUGIN_ROOT/.claude-plugin/plugin.json"
    exit 0
fi

echo "This Raspberry Pi is missing the pi-baseline: ${missing[*]}. Before other setup work, offer to install it using the pi-baseline skill."
