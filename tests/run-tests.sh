#!/bin/bash
# Tests the scripts with a fake "rw" and a fake "ssh": no RackWare, no servers, about 30 seconds.
#   bash tests/run-tests.sh
HERE=$(cd "$(dirname "$0")" && pwd); MAIN=$(cd "$HERE/.." && pwd)
export T; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T"/{bin,logs,jobs,nightly}; cp "$HERE"/bin/* "$T/bin/"
# commands that macOS does not have
command -v flock >/dev/null || printf '#!/bin/bash\nexit 0\n' > "$T/bin/flock"
command -v timeout >/dev/null || printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/bin/timeout"
chmod +x "$T"/bin/*; export PATH="$T/bin:$PATH"
{ echo "name,ip,user,vsi_profile,provision_disks,zone,vpc,subnet,security_group,resource_group,image,wave,sync_profile,right_size"
  for s in web01 app01 app02 mq01 db01; do echo "$s,192.0.2.10,migration,cx2-4x8,100GiB,z,v,s,g,r,i,w,p,"; done; } > "$T/servers.csv"
export CONF=/dev/null CSV="$T/servers.csv" WAVE=test-w1 LIVE='^db' LOGS="$T/logs" JOBS="$T/jobs" PAUSE=0 POLL_SLOT=1 POLL=1 SETTLE=1
BAD=0; ok() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: expected '$3', got '$2'"; BAD=1; fi; }

for f in "$MAIN"/scripts/*.sh "$MAIN"/scripts/diagnostics/*.sh; do bash -n "$f" || BAD=1; done; ok "syntax" $BAD 0

o=$(bash "$MAIN/scripts/rmm-sync.sh" repeat web01 db01)
ok "dry run starts nothing" "$(grep -c -E 'wave start|-a host sync' "$T/calls")" 0
ok "dry run: db01 directly, web01 in the wave" "$(echo "$o" | grep -c -E '\+ rw (-a host sync db01-src --target db01-tgt|wave start test-w1 .*--seq 0)')" 2

sed 's#PATH=/opt/rackware/bin:\$PATH#PATH=$PATH#' "$MAIN/scripts/nightly-sync.sh" > "$T/n.sh" # keep the fake rw first
mkdir -p "$T/scripts"; cp "$MAIN"/scripts/*.sh "$T/scripts/"; mv "$T/n.sh" "$T/scripts/nightly-sync.sh"
OUT="$T/compare" D="$T/nightly" RMM="$T" MAXH=1 bash "$T/scripts/nightly-sync.sh"
ok "nightly run: 5 servers ended OK" "$(grep -c 'ENDED OK' "$T/nightly/summary.log")" 5
ok "nightly run: 1 direct" "$(grep -c ' direct: ENDED OK' "$T/nightly/summary.log")" 1
ok "nightly run: not more than 3 at the same time" "$(awk '$1 == "start" {c++} $1 == "end" {c--} c > m {m = c} END {print (m <= 3) ? "yes" : m}' "$T/events")" yes
touch "$T/nightly/PAUSE"; D="$T/nightly" RMM="$T" bash "$T/scripts/nightly-sync.sh"
ok "PAUSE file" "$(tail -1 "$T/nightly/summary.log" | grep -c paused)" 1

o=$(OUT="$T/compare" bash "$MAIN/scripts/compare-source-target.sh" db01)
ok "compare: smaller volume is expected" "$(echo "$o" | grep -c -E 'logical volume +dbvg/datalv .*Right Size')" 1
ok "compare: closed port is reported" "$(echo "$o" | grep -c -E 'tcp 3306 .*not listening on target')" 1

o=$(CONF="$MAIN/config.env.example" MAX=1 SHOW=5 OUT="$T/compare" bash "$MAIN/scripts/compare-source-target.sh" db01)
ok "compare: MAX does not shorten the output" "$(echo "$o" | grep -c 'more in the CSV')" 0

mkdir -p "$T/survey/raw"; g=1073741824
{ echo "TARGET|W1|db01|192.0.2.13|RHEL 9|500|60"; echo "INFO|db01|RHEL 9|5|4|16777216|sudo -n"; echo "DISK|sda|$((100 * g))"; echo "DISK|sdb|$((400 * g))"
  echo "VG|rootvg|$((99 * g))|0|1|1"; echo "VG|dbvg|$((400 * g))|0|1|1"
  echo "FSB|/|xfs|/dev/mapper/rootvg-rootlv|$((90 * g))|$((20 * g))|$((70 * g))"; echo "FSB|/data|xfs|/dev/mapper/dbvg-datalv|$((400 * g))|$((100 * g))|$((300 * g))"; echo END; echo "STATUS|ok|"; } > "$T/survey/raw/db01.txt"
bash "$MAIN/scripts/disk-survey.sh" --report "$T/survey" >/dev/null
ok "survey: Right Size for 100 GB used" "$(grep -c 'dbvg/datalv=130GiB' "$T/survey/survey-plan.csv")" 1
[ $BAD = 0 ] && echo "all tests passed" || echo "SOME TESTS FAILED"; exit $BAD
