#!/bin/bash
# nightly-sync.sh - nightly repeat sync of every server in the wave, then status and comparison.
# Runs on the RMM server as root, from cron (see cron/) or by hand: bash scripts/nightly-sync.sh
#
#   Pause (no sync until the file is removed):  touch <folder>/nightly/PAUSE
#   Logs: nightly/nightly-<date>.log (one per run, kept 30 days), one line per server in summary.log
#
# Only servers that are already in the wave are synced (after their first copy and comparison: rmm-sync.sh wave --run).
# rmm-sync.sh repeat skips a server whose sync is still running or whose last sync failed after the microkernel.
# Servers with full volume groups (LIVE in config.env) are synced directly, after the wave has started.
# Each repeat sync restarts the target and overwrites everything changed on it.
export LC_ALL=C PATH=/opt/rackware/bin:$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
export CONF; RMM=${RMM:-$(cd "$HERE/.." && pwd)}; CSV=${CSV:-$RMM/servers.csv}; WAVE=${WAVE:-migration-w1}; LOGS=${LOGS:-/var/log/rackware/by-jobid}
export CSV WAVE LOGS; D=${D:-$RMM/nightly}; MAXH=${MAXH:-8}; POLL=${POLL:-300}; KEEP=${KEEP:-30}
mkdir -p "$D" || exit 1
exec 9>"$D/.lock"; flock -n 9 || { echo "$(date -u '+%F %T') not started: the previous run is still active" >> "$D/summary.log"; exit 1; }
L="$D/nightly-$(date -u +%Y%m%d-%H%M).log"; exec >>"$L" 2>&1
echo "===== nightly sync, wave $WAVE, started $(date -u '+%F %T UTC')"
if [ -f "$D/PAUSE" ]; then echo "PAUSED: $D/PAUSE exists, nothing started"; echo "$(date -u '+%F %T') paused" >> "$D/summary.log"; exit 0; fi
cd "$RMM" || exit 1

jobof() { rw wave show "$WAVE" </dev/null 2>/dev/null | awk -v h="$1-src" '$1 ~ /-src$/ {f = ($1 == h)} f && /Job ID/ {print $NF; exit}'; }
ended() { [ -n "$1" ] && tail -3 "$LOGS/$(printf '%016x' "$1").log" 2>/dev/null | grep -q operation_stats_utils; }

# servers of the list that are in the wave
inwave=$(rw wave show "$WAVE" </dev/null 2>/dev/null | awk '$1 ~ /-src$/ {sub(/-src$/, "", $1); print $1}')
list=""; for s in $(grep -v '^#' "$CSV" | tail -n +2 | cut -d, -f1); do echo "$inwave" | grep -qx "$s" && list="$list $s"; done
[ -n "$list" ] || { echo "no server of $CSV is in wave $WAVE, nothing to do"; exit 0; }
before=""; for s in $list; do before="$before $s=$(jobof "$s")"; done
was() { echo "$before" | tr ' ' '\n' | awk -F= -v s="$1" '$1 == s {print $2}'; }

echo; echo "----- start"; out=$(WAIT=yes POLL="${POLL_SLOT:-60}" bash "$HERE/rmm-sync.sh" repeat --run $list); echo "$out"
started=""; direct=""; cur=""
while read -r line; do
  case $line in "=== start"*) cur="";; "=== "*) cur=${line#=== };; esac
  [ -n "$cur" ] && case $line in *SKIP*|*"NOT READY"*) cur="";; *"wave item"*) started="$started $cur";;
    "direct: started"*) started="$started $cur"; direct="$direct $cur=${line##* }";; esac
done <<<"$out"
started=$(echo $started | tr ' ' '\n' | sort -u | tr '\n' ' ')
echo "started: ${started:-none}"

if [ -n "${started// /}" ]; then
  echo; echo "----- waiting (check every $POLL s, at most $MAXH h)"
  logdone() { [ -f "$1" ] && tail -3 "$1" | grep -q operation_stats_utils; }
  dlog() { echo "$direct" | tr ' ' '\n' | awk -F= -v s="$1" '$1 == s {print $2}'; }
  end=$(( $(date +%s) + MAXH * 3600 ))
  while :; do
    open=""; for s in $started; do d=$(dlog "$s"); [ -n "$d" ] && { logdone "$d" || open="$open $s"; continue; }; j=$(jobof "$s"); { [ -n "$j" ] && [ "$j" != "$(was "$s")" ] && ended "$j"; } || open="$open $s"; done
    [ -z "$open" ] && { echo "$(date -u '+%T') all ended"; break; }
    [ "$(date +%s)" -ge "$end" ] && { echo "$(date -u '+%T') STOPPED WAITING after $MAXH h, still open:$open"; break; }
    echo "$(date -u '+%T') still running or not started:$open"; sleep "$POLL"
  done
fi

echo; echo "----- status"; st=$(bash "$HERE/rmm-sync.sh" status $list); echo "$st"
echo "$st" | awk -v d="$(date -u '+%F %T')" -v s=" $started " '/^=== / {n = $2} / (wave|direct): / {sub(/^ +/, ""); print d, n, (index(s, " " n " ") ? "" : "(not started tonight) ") $0}' >> "$D/summary.log"
if [ -n "${started// /}" ] && [ "${COMPARE:-yes}" = yes ]; then echo; echo "----- comparison"; bash "$HERE/compare-source-target.sh" $started; fi
find "$D" -name 'nightly-*.log' -mtime +"$KEEP" -delete
echo; echo "===== ended $(date -u '+%F %T UTC')"
