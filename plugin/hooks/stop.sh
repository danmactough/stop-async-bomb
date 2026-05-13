#!/usr/bin/env bash
# No-op. Registration as async:true is what matters; the script body is irrelevant.
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) Stop async hook fired (pid=$$ ppid=$PPID)" >> /tmp/stop-async-bomb.log
echo '{}'
exit 0
