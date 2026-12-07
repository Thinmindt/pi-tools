#!/bin/bash
# Pings the heartbeat URL that pi-heartbeat.service reads from /etc/pi-baseline/heartbeat.env.
#
# The URL is the heartbeat's only credential. A word on curl's command line is shown to every user by
# ps, top and systemctl status, so the URL goes to curl on stdin as a config line (-K -) and never
# becomes an argument. Do not fold this back into the unit's ExecStart: systemd expands
# ${HEARTBEAT_URL} there into one of curl's arguments.
curl -fsS -m 10 --retry 2 -o /dev/null -K - <<EOF
url = "$HEARTBEAT_URL"
EOF
