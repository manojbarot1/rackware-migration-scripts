#!/bin/bash
# rmm-sync.sh - RackWare migration from the command line, one or many servers. Run on the RMM server as root.
#
#   bash scripts/rmm-sync.sh <command> [--run] <server> [<server> ...]
#
#   check       read-only: login, sudo, umask, what RackWare already has
#   fix-umask   source change: sudoers file zz-rackware-umask (umask 0022; NOPASSWD: ALL as the last rule)
#   prepare     add the host, Autoprovision settings, sync options
#   copy        FIRST copy with "rw host sync" (creates the target, applies Right Size)
#   wave        after the first copy: put the server in the wave, linked to its existing target
#   repeat      REPEAT sync (only changes): through the wave; servers of LIVE directly with "rw host sync" (see below)
#   status      read-only: progress and result of the last job of each server
#
# Without --run the commands that change something are only printed (dry run).
# Values per server come from servers.csv (see examples/servers.csv), site settings from config.env.
# Settings: WAVE=<wave>  MAX=3 (copies at the same time)  CLEAN_TARGET=yes (use the existing empty target)
#           NEW_TARGET=yes (after a failed login: the target was deleted, create a new one)
#           LIVE=<pattern> (servers with full volume groups)  WAIT=yes (repeat waits for a free place instead of skipping)
#
# Why it works like this (seen with RackWare 7.7.6.5, check it with your version):
#   - a wave ignores Right Size, so the first copy is always "rw host sync"
#   - "wave edit-item --sync-profile" removes passthrough, so the WAVE never gets a named sync profile;
#     "host sync --autoprovision" does need one (--profile-name), so prepare creates it for the first copy
#   - a failed target in the microkernel must not be used again: delete it first
#   - a wave ignores --allow-direct-fscopy and --snapalloc: servers whose volume groups
#     have no room for a snapshot fail in the wave. Their repeat sync is a direct "rw host sync" with these options.
export LC_ALL=C
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
CSV=${CSV:-$HERE/../servers.csv}; WAVE=${WAVE:-migration-w1}; MAX=${MAX:-3}
PROFILE=${SYNC_PROFILE:-migration-sync}; JOBS=${JOBS:-/root/jobs}; LOGS=${LOGS:-/var/log/rackware/by-jobid}; U=${SRC_USER:-migration}
REGION=${REGION:-us-south}; CLOUDUSER=${CLOUDUSER:-ibmcloudvpc}; VPC_SSH_KEY=${VPC_SSH_KEY:-rmmserver}; IMAGE_USER=${IMAGE_USER:-root}
SSH="ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR -o StrictHostKeyChecking=accept-new"
OPTS="--passthrough yes --xfer-compress no --target-dns SOURCE --snapalloc 5% --allow-direct-fscopy yes"
ITEMOPTS="--snapalloc 5% --xfer-compress no --allow-direct-fscopy yes"
LIVE=${LIVE:-} # pattern (grep -E) of servers whose volume groups have no room for a snapshot, for example 'db|sql'

CMD=$1; shift; RUN=0; LIST=""
for a in "$@"; do case $a in --run) RUN=1;; -*) echo "unknown option $a"; exit 2;; *) LIST="$LIST $a";; esac; done
case $CMD in check|fix-umask|prepare|copy|wave|repeat|status) ;; *) sed -n '2,26p' "$0"; exit 2;; esac
[ -n "$LIST" ] || { echo "no server given"; exit 2; }
[ -f "$CSV" ] || { echo "no server list: $CSV"; exit 2; }

say() { echo "   $*"; }
do_it() { # print the command; run it only with --run
  echo "   + $*"; [ $RUN = 1 ] || return 0
  "$@" </dev/null 2>&1 | sed 's/^/     /'; return "${PIPESTATUS[0]}"; }
load() { # server -> variables from the list
  local line; line=$(python3 - "$CSV" "$1" <<'PY'
import csv, sys
rows = csv.DictReader(l for l in open(sys.argv[1]) if not l.startswith("#"))
for r in rows:
    if r["name"] == sys.argv[2]:
        print("|".join([r["ip"], r["vsi_profile"], r["provision_disks"].replace("+", ","), r["zone"], r["vpc"], r["subnet"],
                        r["security_group"], r["resource_group"], r["image"], r["right_size"]]))
PY
)
  [ -n "$line" ] || return 1
  IFS='|' read -r IP PROF DISKS ZONE VPC SUBNET SG RG IMAGE RSIZE <<<"$line"; }
hostip() { rw host show "$1" </dev/null 2>/dev/null | awk -F: '/^Host IP/ {gsub(/[ \r]/, "", $2); print $2; exit}'; }
known() { ! rw host show "$1" </dev/null 2>&1 | grep -q -i -E "not.found"; } # RackWare has a record, with or without an address
has_profile() { rw -j host show "$1-src" </dev/null 2>/dev/null | grep -q "\"$PROFILE\""; }
umask_of() { $SSH $U@"$1" 'sudo -n true && sudo -n sh -c umask' 2>&1 | tail -1; }
sudo_blocked() { # commands RackWare needs that still ask for a password (a later sudo rule can override NOPASSWD: ALL)
  $SSH $U@"$1" 'for c in "cat /etc/fstab" "tail -1 /etc/fstab" "ls /root" "/usr/sbin/lvs"; do sudo -n $c >/dev/null 2>&1 || printf "[%s] " "$c"; done' 2>/dev/null; }
seq_of() { rw wave show "$WAVE" </dev/null 2>/dev/null | awk -v h="$1-src" '$1 == h {print $NF}'; }
wavejob() { rw wave show "$WAVE" </dev/null 2>/dev/null | awk -v h="$1-src" '$1 ~ /-src$/ {f = ($1 == h)} f && /Job ID/ {print $NF; exit}'; }
item() { # server -> "passthrough profile target allow_direct_fscopy" as the wave will really use them
  rw -j wave show "$WAVE" </dev/null 2>/dev/null | python3 -c '
import json, sys
def find(o, k):
    if isinstance(o, dict) and k in o: return o[k]
    for v in (o.values() if isinstance(o, dict) else o if isinstance(o, list) else []):
        r = find(v, k)
        if r is not None: return r
def w(o):
    if isinstance(o, dict):
        for v in o.values():
            if isinstance(v, dict) and v.get("origin_friendlyname") == sys.argv[1]:
                print(o.get("passthrough", "MISSING"), v.get("profile_name", "-"), v.get("target_id", "-"), find(v, "allow_direct_fscopy"))
        for v in o.values(): w(v)
    elif isinstance(o, list):
        for v in o: w(v)
w(json.load(sys.stdin))' "$1-src" 2>/dev/null; }
logstate() { # log file -> running | ended
  tail -3 "$1" 2>/dev/null | grep -q operation_stats_utils && echo ended || echo running; }
NOTUNNEL='SSH connection to [^ ]+ from [^ ]+ failed' # target cannot reach the source. "SSH connection (root@target) failed" is harmless: RackWare then uses the other login
spoiled() { # log of a sync that failed after the microkernel was loaded on the target
  grep -a -q DEPLOYING_MICROKERNEL "$1" && grep -a -q -E "SYNC_ERROR_[A-Z_]+|$NOTUNNEL" "$1"; }
joblog() { awk '/Jobid file/ {print $3; exit}' "$1" 2>/dev/null; }
running() { # number of first copies and direct repeat syncs still running
  local n=0 f l; for f in "$JOBS"/*.start "$JOBS"/*.repeat; do [ -f "$f" ] || continue
    l=$(joblog "$f"); [ -f "$l" ] && [ "$(logstate "$l")" = running ] && n=$((n + 1)); done; echo $n; }
running_all() { # the same plus the syncs of the wave
  local n j l; n=$(running); for j in $(rw wave show "$WAVE" </dev/null 2>/dev/null | awk '/Job ID/ && $NF ~ /^[0-9]+$/ {print $NF}'); do
    l="$LOGS/$(printf '%016x' "$j").log"; [ -f "$l" ] && [ "$(logstate "$l")" = running ] && n=$((n + 1)); done; echo "$n"; }
islive() { [ -n "$LIVE" ] && echo "$1" | grep -q -E "$LIVE"; }
jobline() { # label log
  local st bad; [ -f "$2" ] || { say "$1: no job log"; return; }
  st=$(logstate "$2"); bad=$(grep -a -o -E 'SYNC_ERROR_[A-Z_]+|INSUFFICIENT_[A-Z_]+' "$2" | sort -u | tr '\n' ' ')
  local sf tr tun; sf=$(grep -a -c -E "$NOTUNNEL" "$2"); tr=$(grep -a -c TRANSFERRED "$2")
  tun=$(grep -a -o -E -- '-R [0-9]+:[0-9.]+:22' "$2" | head -1)
  if [ $st = running ]; then st="RUNNING"; elif [ -n "$bad" ] || [ "$sf" -gt 0 ]; then st="FAILED"; elif [ "$tr" -gt 0 ]; then st="ENDED OK"; else st="ENDED, NOTHING COPIED"; fi
  say "$1: $st  volumes=$tr tunnel=${tun:-none} ssh_fail=$sf ${bad:+errors=$bad} $(head -1 "$2" | cut -c1-15) -> $(tail -1 "$2" | cut -c1-15)"; }

[ $RUN = 1 ] || case $CMD in fix-umask|prepare|copy|wave|repeat) echo "DRY RUN: nothing is changed. Add --run to do it.";; esac
SEQS=""; LIVEQ=""; RC=0
for s in $LIST; do
  echo; echo "=== $s"
  load "$s" || { say "SKIP: not in $CSV"; RC=1; continue; }
  case $CMD in
  check)
    um=$(umask_of "$IP"); say "source $IP  sudo umask: $um $([ "$um" = 0022 ] && echo ok || echo '-> run fix-umask (or fix login/sudo)')"
    bl=$(sudo_blocked "$IP"); [ -z "$bl" ] && say "sudo without password: ok" || { say "PROBLEM: sudo asks for a password for $bl-> fix the sudo rule first (fix-sudo.sh)"; RC=1; }
    say "in RackWare: source=$(hostip "$s-src") target=$(hostip "$s-tgt") wave item=$(seq_of "$s")"
    say "plan: $PROF $IMAGE disks $DISKS right size ${RSIZE:-none}";;
  fix-umask)
    um=$(umask_of "$IP"); bl=$(sudo_blocked "$IP"); [ "$um" = 0022 ] && [ -z "$bl" ] && { say "sudo already right, nothing to do"; continue; }
    [ "$um" = 0077 ] || [ "$um" = 0022 ] || { say "SKIP: login or sudo problem: $um"; RC=1; continue; }
    say "+ on $IP: create /etc/sudoers.d/zz-rackware-umask, remove /var/tmp/rackware"; [ $RUN = 1 ] || continue
    $SSH $U@"$IP" 'printf "%s\n" "Defaults:'$U' umask=0022,umask_override" "'$U' ALL=(ALL) NOPASSWD: ALL" | sudo -n tee /etc/sudoers.d/zz-rackware-umask >/dev/null && sudo -n chmod 440 /etc/sudoers.d/zz-rackware-umask; sudo -n /usr/sbin/visudo -c 2>&1 | grep -E "zz-rackware|error"; sudo -n rm -rf /var/tmp/rackware' | sed 's/^/     /'
    um=$(umask_of "$IP"); bl=$(sudo_blocked "$IP"); say "sudo umask now: $um, still blocked: ${bl:-none}"; [ "$um" = 0022 ] && [ -z "$bl" ] || RC=1;;
  prepare)
    um=$(umask_of "$IP"); [ "$um" = 0022 ] || { say "SKIP: sudo umask is '$um', must be 0022 (fix-umask first)"; RC=1; continue; }
    bl=$(sudo_blocked "$IP"); [ -z "$bl" ] || { say "SKIP: sudo asks for a password for $bl-> the target would not boot. Fix sudo first."; RC=1; continue; }
    have=$(hostip "$s-src")
    if [ -n "$have" ]; then [ "$have" = "$IP" ] && say "host already added" || { say "SKIP: $s-src has IP $have in RackWare, the list says $IP"; RC=1; continue; }
    else do_it rw host discover "$IP" --friendlyname "$s-src" --os linux --user $U --type source --sync-type direct --target-ap-type pre --target-clouduser "$CLOUDUSER" --target-friendlyname "$s-tgt"
      [ $RUN = 0 ] || [ "$(hostip "$s-src")" = "$IP" ] || { say "SKIP: host was not added"; RC=1; continue; }; fi
    do_it rw host config-ap "$s-src" --datacenter "$REGION" --zone "$ZONE" --vpc-name "$VPC" --resource-group "$RG" --ibm-subnet "$SUBNET" --security-group "$SG" --vsi-profile-name "$PROF" --image-name "$IMAGE" --image-username "$IMAGE_USER" --ssh-key "$VPC_SSH_KEY" --target-no-public-ip --provision-disks "$DISKS" &&
    do_it rw host modify-syncprofile "$s-src" --profile-name default $OPTS || { say "FAILED"; RC=1; continue; }
    has_profile "$s" || do_it rw host create-syncprofile "$s-src" --profile-name "$PROFILE" --sync-type direct || { say "FAILED"; RC=1; continue; }
    do_it rw host modify-syncprofile "$s-src" --profile-name "$PROFILE" $OPTS || { say "FAILED"; RC=1; };;
  copy)
    [ -n "$(hostip "$s-src")" ] || { say "SKIP: not in RackWare yet (prepare first)"; RC=1; continue; }
    bl=$(sudo_blocked "$IP"); [ -z "$bl" ] || { say "SKIP: sudo asks for a password for $bl-> the target would not boot. Fix sudo first."; RC=1; continue; }
    old=$(awk '/Jobid file/ {print $3; exit}' "$JOBS/$s.start" 2>/dev/null)
    [ -n "$old" ] && [ -f "$old" ] && [ "$(logstate "$old")" = running ] && { say "SKIP: a copy is still running ($old)"; RC=1; continue; }
    tgt=$(hostip "$s-tgt"); how="--autoprovision --profile-name $PROFILE"
    if [ -z "$tgt" ] && known "$s-tgt"; then say "SKIP: RackWare has a record of $s-tgt without an address (creation failed). Delete it, with its server:"
      say "  rw host delete $s-tgt --clouduser $CLOUDUSER --delete-vm   (permanent)"; RC=1; continue; fi
    if [ -z "$tgt" ] && [ "${CLEAN_TARGET:-no}" = yes ]; then say "SKIP: CLEAN_TARGET=yes, but RackWare does not know $s-tgt (a copy would order a new server)"; RC=1; continue; fi
    if [ -z "$tgt" ] && [ "${NEW_TARGET:-no}" != yes ] && [ -f "$old" ] && grep -a -q SYNC_ERROR_DETERMINE_BOOTED_OS "$old"; then
      say "SKIP: the last copy failed at the login to the new $s-tgt. Check in IBM Cloud that this server is gone, then run with NEW_TARGET=yes"; RC=1; continue; fi
    if [ -n "$tgt" ]; then
      if [ -f "$old" ] && spoiled "$old"; then say "SKIP: the last copy failed after the microkernel was loaded ($old). Delete the target first:"
        say "  rw host delete $s-tgt --clouduser $CLOUDUSER --delete-vm   (permanent)"; RC=1; continue
      elif [ "${CLEAN_TARGET:-no}" = yes ]; then how="--target $s-tgt"
      else say "SKIP: target $s-tgt ($tgt) exists. Already copied: use wave + repeat. Stopped BEFORE the microkernel: run with CLEAN_TARGET=yes. Failed later: delete it first:"
        say "  rw host delete $s-tgt --clouduser $CLOUDUSER --delete-vm   (permanent)"; RC=1; continue; fi; fi
    case $how in --auto*) has_profile "$s" || { say "SKIP: sync profile $PROFILE missing on $s-src (run prepare again)"; RC=1; continue; };; esac
    r=$(running); [ "$r" -lt "$MAX" ] || { say "SKIP: $r copies are running (MAX=$MAX). Run this again when one has ended."; RC=1; continue; }
    set -- rw -a host sync "$s-src" $how ${RSIZE:+--right-size "$RSIZE"} --passthrough --allow-direct-fscopy --snapalloc 5%
    echo "   + $*"; [ $RUN = 1 ] || continue
    mkdir -p "$JOBS"; "$@" </dev/null > "$JOBS/$s.start" 2>&1; l=$(awk '/Jobid file/ {print $3; exit}' "$JOBS/$s.start")
    [ -n "$l" ] && say "started $(date)  $l" || { say "NOT STARTED: $(tail -1 "$JOBS/$s.start")"; RC=1; }; sleep "${PAUSE:-5}";;
  wave|repeat)
    tgt=$(hostip "$s-tgt"); [ -n "$tgt" ] || { say "SKIP: no target yet (copy first)"; RC=1; continue; }
    l=$(awk '/Jobid file/ {print $3; exit}' "$JOBS/$s.start" 2>/dev/null)
    [ -n "$l" ] && [ -f "$l" ] && [ "$(logstate "$l")" = running ] && { say "SKIP: the first copy is still running"; RC=1; continue; }
    j=$(wavejob "$s"); jl="$LOGS/$(printf '%016x' "${j:-0}").log"; last="$l"
    [ -n "$j" ] && [ -f "$jl" ] && { [ -z "$l" ] || [ "$jl" -nt "$l" ]; } && last="$jl"
    dl=$(joblog "$JOBS/$s.repeat"); [ -n "$dl" ] && [ -f "$dl" ] && { [ ! -f "$last" ] || [ "$dl" -nt "$last" ]; } && last="$dl"
    if [ -f "$last" ]; then
      [ "$(logstate "$last")" = running ] && { say "SKIP: a sync is still running ($last)"; RC=1; continue; }
      spoiled "$last" && { say "SKIP: the last sync failed after the microkernel was loaded ($last). Do not use this target again: delete it and copy again."; RC=1; continue; }
    fi
    if [ $CMD = repeat ] && islive "$s"; then say "full volume groups: synced directly, not through the wave"; LIVEQ="$LIVEQ $s"; continue; fi
    q=$(seq_of "$s")
    if [ $CMD = wave ]; then
      if [ -z "$q" ]; then
        if rw wave show "$WAVE" </dev/null 2>/dev/null | grep -q "ORIGIN HOST"; then do_it rw wave add-host "$WAVE" --host "$s-src"
        else do_it rw wave add "$WAVE" --host "$s-src" --passthrough; fi
        [ $RUN = 1 ] || { say "+ rw wave edit-item $WAVE --seq <new> --target-id $tgt $ITEMOPTS"; continue; }
        q=$(seq_of "$s"); [ -n "$q" ] || { say "FAILED: not in the wave"; RC=1; continue; }; fi
      do_it rw wave edit-item "$WAVE" --seq "$q" --target-id "$tgt" $ITEMOPTS; [ $RUN = 1 ] || continue; fi
    [ -n "$q" ] || { say "SKIP: not in wave $WAVE (wave first)"; RC=1; continue; }
    read -r pt pr ti fs <<<"$(item "$s")"
    say "wave item $q: passthrough=$pt profile=$pr target=$ti live_copy=$fs"
    if [ "$pt" != True ] || [ "$ti" != "$tgt" ]; then say "NOT READY: needs passthrough=True and target=$tgt. Take it out (rw wave delete-host $WAVE --host $s-src) and run 'wave' again."; RC=1; continue; fi
    [ $CMD = wave ] && say "READY for repeat" || SEQS="$SEQS $q";;
  status)
    l=$(awk '/Jobid file/ {print $3; exit}' "$JOBS/$s.start" 2>/dev/null); [ -n "$l" ] && jobline "first copy" "$l"
    j=$(wavejob "$s"); jl="$LOGS/$(printf '%016x' "${j:-0}").log"; dl=$(joblog "$JOBS/$s.repeat")
    if [ -n "$dl" ] && [ -f "$dl" ] && ! [ "$jl" -nt "$dl" ]; then jobline "direct" "$dl"; elif [ -n "$j" ]; then jobline "wave" "$jl"; fi
    [ -z "$l$j$dl" ] && say "no job found";;
  esac
done
if [ $CMD = repeat ] && [ -n "$SEQS" ]; then
  echo; echo "=== start in wave $WAVE: items$SEQS"
  do_it rw wave start "$WAVE" --parallel "$MAX" --seq $SEQS || RC=1
  [ $RUN = 1 ] && [ -n "$LIVEQ" ] && sleep "${SETTLE:-60}" # let the wave start its jobs before counting them
fi
end=$(( $(date +%s) + ${MAXWAIT:-4} * 3600 ))
late() { [ "$(date +%s)" -ge "$end" ]; }
if [ $RUN = 1 ] && [ "${WAIT:-no}" = yes ] && [ -n "$SEQS" ] && [ -n "$LIVEQ" ]; then # first the whole wave: nothing running, seen twice
  idle=0; while [ $idle -lt 2 ] && ! late; do [ "$(running_all)" = 0 ] && idle=$((idle + 1)) || idle=0; sleep "${POLL:-60}"; done; fi
for s in $LIVEQ; do
  echo; echo "=== $s"
  set -- rw -a host sync "$s-src" --target "$s-tgt" --passthrough --allow-direct-fscopy --snapalloc 5%
  if [ $RUN = 0 ]; then echo "   + $*"; continue; fi
  while r=$(running_all); [ "$r" -ge "$MAX" ] && [ "${WAIT:-no}" = yes ] && ! late; do sleep "${POLL:-60}"; done
  [ "${WAIT:-no}" = yes ] && late && { say "SKIP: waited ${MAXWAIT:-4} hours for a free place, not started"; RC=1; continue; }
  [ "$r" -lt "$MAX" ] || { say "SKIP: $r syncs are running (MAX=$MAX). Run this again when one has ended."; RC=1; continue; }
  echo "   + $*"; mkdir -p "$JOBS"; "$@" </dev/null > "$JOBS/$s.repeat" 2>&1; l=$(joblog "$JOBS/$s.repeat")
  [ -n "$l" ] && say "direct: started $(date) $l" || { say "NOT STARTED: $(tail -1 "$JOBS/$s.repeat")"; RC=1; }; sleep "${PAUSE:-5}"
done
echo; [ $RC = 0 ] && echo "done, no problems  $(date)" || echo "done, READ THE SKIP / FAILED LINES ABOVE  $(date)"
exit $RC
