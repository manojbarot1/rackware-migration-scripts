#!/bin/bash
# Second test: which command-line settings reach the wave item. Run on the RMM server as root:
#   bash scripts/diagnostics/wave-profile-check.sh <server> [<vg/lv=size>]
# CHANGES the sync settings of <server>-src in RackWare (to the values that rmm-sync.sh uses).
# Uses one temporary wave (tmp-check-c) and deletes it. NEVER starts a wave or a sync.
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../../config.env}; [ -f "$CONF" ] && . "$CONF"
[ $# -ge 1 ] || { sed -n '2,5p' "$0"; exit 2; }
H=$1-src; RS=${2:-rootvg/varlv=20GiB}; P=${SYNC_PROFILE:-migration-sync}; W=tmp-check-c
OPT="--passthrough yes --xfer-compress no --target-dns SOURCE --snapalloc 5% --allow-direct-fscopy no"
pt() {
  rw -j wave show $W </dev/null | python3 -c '
import json, sys
def find(o, k):
    if isinstance(o, dict):
        if k in o: return o[k]
        for v in o.values():
            r = find(v, k)
            if r is not None: return r
    elif isinstance(o, list):
        for v in o:
            r = find(v, k)
            if r is not None: return r
def w(o):
    if isinstance(o, dict):
        for v in o.values():
            if isinstance(v, dict) and "origin_friendlyname" in v:
                print("   => %s  passthrough=%s  profile=%s  right_size=%s  snapalloc=%s  compress=%s" % (v["origin_friendlyname"], o.get("passthrough", "MISSING"), v.get("profile_name", "-"), "yes" if find(v, "partition_map_spec") else "no", find(v, "snapalloc"), find(v, "xfer_compress")))
        for v in o.values(): w(v)
    elif isinstance(o, list):
        for v in o: w(v)
w(json.load(sys.stdin))'
}
hj() { echo "   host settings (indent = where it is stored):"; rw -j host show $H </dev/null | python3 -m json.tool | grep -E '"(passthrough|snapalloc|xfer_compress|target_dns|allow_direct_fscopy)"'; }
run() { echo "+ $*"; "$@" </dev/null 2>&1 | sed 's/^/   /' | tail -2; }
echo "=== A. no profile: host default settings"
run rw host modify-syncprofile $H --profile-name default $OPT; hj
run rw wave add $W --host $H --passthrough; pt
run rw wave edit-item $W --seq 0 --right-size "$RS"; pt
run rw wave edit-item $W --seq 0 --snapalloc 5% --xfer-compress no; pt
run rw wave delete $W
echo; echo "=== B. named profile, modified with --sync-type direct"
run rw host modify-syncprofile $H --profile-name $P --sync-type direct $OPT; hj
run rw wave add $W --host $H --passthrough; pt
run rw wave edit-item $W --seq 0 --sync-profile $P; pt
run rw wave delete $W
echo; echo "=== done, temporary waves left:"; rw wave show </dev/null 2>&1 | grep tmp-check || echo "none"
