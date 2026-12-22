#!/bin/bash
# Show what each server in a wave will really use. Read-only. Run on the RMM server: bash scripts/wave-check.sh <wave>
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
W=${1:-${WAVE:-migration-w1}}
rw wave show "$W" </dev/null | grep -E "src \(Linux\)|src \(Windows\)"
rw -j wave show "$W" </dev/null | python3 -c '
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
                rs = find(v, "partition_map_spec") or []
                print("%-28s passthrough=%-7s profile=%s target=%s snapalloc=%s live_copy=%s compress=%s right_size=%s" % (v["origin_friendlyname"], o.get("passthrough", "MISSING"), v.get("profile_name", "-"), v.get("target_id", "new"), find(v, "snapalloc"), find(v, "allow_direct_fscopy"), find(v, "xfer_compress"), ",".join("%s=%dGiB" % (x.get("device"), x.get("size", 0) / 2**30) for x in rs) or "-"))
        for v in o.values(): w(v)
    elif isinstance(o, list):
        for v in o: w(v)
w(json.load(sys.stdin))'
