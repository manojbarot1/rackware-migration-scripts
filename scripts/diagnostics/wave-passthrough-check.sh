#!/bin/bash
# Find which commands give a wave item its own passthrough value. Run on the RMM server as root:
#   bash scripts/diagnostics/wave-passthrough-check.sh <server1> <server2>
# Both servers must be in RackWare (<server>-src) with the sync profile. Useful after a RackWare upgrade.
# Uses temporary waves (tmp-check-a, tmp-check-b) and deletes them. NEVER starts a wave or a sync.
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../../config.env}; [ -f "$CONF" ] && . "$CONF"
[ $# = 2 ] || { sed -n '2,5p' "$0"; exit 2; }
A=$1-src; B=$2-src; P=${SYNC_PROFILE:-migration-sync}
pt() {
  echo "   $1"
  rw -j wave show "$1" </dev/null | python3 -c '
import json, sys
def w(o):
    if isinstance(o, dict):
        for v in o.values():
            if isinstance(v, dict) and "origin_friendlyname" in v:
                print("      %-28s own passthrough: %-8s profile: %s" % (v["origin_friendlyname"], o.get("passthrough", "MISSING"), v.get("profile_name", "-")))
        for v in o.values(): w(v)
    elif isinstance(o, list):
        for v in o: w(v)
w(json.load(sys.stdin))'
}
run() { echo "+ $*"; "$@" </dev/null 2>&1 | sed 's/^/   /' | tail -2; }
echo "=== 0. the real wave as it is now (only read)"; pt "${WAVE:-migration-w1}"
echo; echo "=== 1. wave add with --passthrough"
run rw wave add tmp-check-a --host $A --passthrough; pt tmp-check-a
run rw wave add-host tmp-check-a --host $B; pt tmp-check-a
run rw wave edit-item tmp-check-a --seq 0 --sync-profile $P; pt tmp-check-a
run rw wave edit tmp-check-a --passthrough yes; pt tmp-check-a
run rw wave edit tmp-check-a --passthrough no; pt tmp-check-a
run rw wave edit tmp-check-a --passthrough yes; pt tmp-check-a
run rw wave delete tmp-check-a
echo; echo "=== 2. wave add without --passthrough, switched on afterwards"
run rw wave add tmp-check-b --host $A; pt tmp-check-b
run rw wave edit tmp-check-b --passthrough yes; pt tmp-check-b
run rw wave edit-item tmp-check-b --seq 0 --sync-profile $P; pt tmp-check-b
run rw wave delete tmp-check-b
echo; echo "=== done, temporary waves left:"; rw wave show </dev/null 2>&1 | grep tmp-check || echo "none"
