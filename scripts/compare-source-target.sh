#!/bin/bash
# Compare each source server with its RackWare target after a sync. Linux only.
# READ-ONLY on both sides (only reads; results are written on the RMM server in /root/compare).
# Run on the RMM server as root:
#   bash scripts/compare-source-target.sh web01 app01 ...
# Names: <server>-src and <server>-tgt in RackWare. Login: SRC_USER from config.env (or root) + sudo.
# Results: OK = same | EXPECTED = different by design (Right Size, IP, DNS ...) | CHECK = look at it
export LC_ALL=C
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
SRC_USER=${SRC_USER:-migration}
OUT=${OUT:-/root/compare}; SHOW=${SHOW:-12} # lines per area on the screen; the CSV has all
[ $# -gt 0 ] || { echo "usage: $0 <server> [<server> ...]"; exit 1; }
mkdir -p "$OUT" || exit 1
chmod 700 "$OUT"
STAMP=$(date +%Y%m%d-%H%M%S); SUM="$OUT/summary-$STAMP.csv"
echo "server,source_ip,target_ip,ok,expected,check,verdict" > "$SUM"
BASE="-o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR"
SRCO="$BASE -o StrictHostKeyChecking=accept-new"
# the target shows the source's host key after the sync, so its key is not stored
TGTO="$BASE -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
W=$(mktemp -d) || exit 1; trap 'rm -rf "$W"' EXIT

cat > "$W/collect.sh" <<'COLLECT'
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
s() { printf 'S\t%s\t%s\n' "$1" "$2"; }
s clock "$(date +%s)"
s hostname "$(hostname -s)"
s os "$(head -1 /etc/redhat-release 2>/dev/null || echo 'no redhat-release')"
s kernel "$(uname -r)"
s platform "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)"
s firmware "$([ -d /sys/firmware/efi ] && echo UEFI || echo BIOS)"
s vcpu "$(nproc)"
s ram_gb "$(awk '/^MemTotal/{printf "%.0f", $2/1048576}' /proc/meminfo)"
s swap_mb "$(awk '/^SwapTotal/{printf "%.0f", $2/1024}' /proc/meminfo)"
s timezone "$(date +%Z)"
s selinux "$(getenforce 2>/dev/null)"
s boot_target "$(systemctl get-default 2>/dev/null)"
s ip "$(ip -4 -o addr show scope global | awk '{print $4}' | paste -sd' ' -)"
s gateway "$(ip -4 route show default | awk '{print $3}' | paste -sd' ' -)"
s dns "$(awk '/^nameserver/{print $2}' /etc/resolv.conf | paste -sd' ' -)"
lvs --noheadings --units b --nosuffix --separator '|' -o vg_name,lv_name,lv_size 2>/dev/null |
  awk -F'|' '{gsub(/ /,""); printf "L\t%s/%s\t%s\n", $1, $2, $3}'
X="-x tmpfs -x devtmpfs -x overlay -x squashfs -x iso9660 -x nfs -x nfs4 -x cifs -x gpfs -x autofs -x efivarfs"
timeout 60 df -P -T -B1 $X 2>/dev/null | awk 'NR>1{printf "F\t%s\t%s\t%s\t%s\n", $7, $2, $3, $4}'
timeout 60 df -P -i $X 2>/dev/null | awk 'NR>1{printf "I\t%s\t%s\n", $6, $3}'
awk '$3 ~ /^(nfs|nfs4|cifs|gpfs)$/ {printf "N\t%s\t%s\t%s\n", $2, $3, $1}' /proc/mounts
awk '$1 !~ /^#/ && NF >= 4 {k = ($3 == "swap") ? "swap " $1 : $2; printf "T\t%s\t%s\t%s\t%s\n", k, $1, $3, $4}' /etc/fstab
lsblk -d -n -o NAME,TYPE | awk '$2 == "disk" {print $1}' | while read -r d; do
  [ "$(lsblk -n -o NAME "/dev/$d" | wc -l)" -eq 1 ] || continue
  [ -z "$(lsblk -n -o FSTYPE "/dev/$d" | tr -d ' ')" ] || continue
  grep -q "^/dev/$d " /proc/mounts && continue
  nz=$(dd if="/dev/$d" bs=1M count=64 2>/dev/null | tr -d '\0' | wc -c)
  printf 'D\t%s\t%s\t%s\n' "$d" "$(lsblk -d -n -b -o SIZE "/dev/$d" | tr -d ' ')" "$nz"
done
rpm -qa 2>/dev/null | sort -u | awk '{printf "P\t%s\t1\n", $0}'
systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null | awk '$2 == "enabled" {printf "E\t%s\t1\n", $1}'
u() { awk -v t="$1" '{for (i = 1; i <= 2; i++) if ($i ~ /\./) {if ($i !~ /^(user@|getty@|serial-getty@)/) printf "%s\t%s\t1\n", t, $i; break}}'; }
systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null | u R
systemctl list-units --state=failed --no-legend --no-pager 2>/dev/null | u X
ss -lntp 2>/dev/null | awk 'NR > 1 {p = $4; sub(/.*:/, "", p); n = ""; if (match($0, /\(\("[^"]+"/)) n = substr($0, RSTART + 3, RLENGTH - 4); if (!(p in a)) {a[p] = 1; printf "O\t%s\t%s\n", p, n}}'
{ find /etc /var/spool/cron -xdev -type f -size -10240k -print0 2>/dev/null
  find /root/.ssh /home/*/.ssh -maxdepth 1 -type f -name 'authorized_keys*' -print0 2>/dev/null
} | xargs -0 -r sha256sum 2>/dev/null | awk '{h = $1; sub(/^[^ ]+ +\*?/, ""); printf "H\t%s\t%s\n", $0, h}'
echo "END"
COLLECT

cat > "$W/compare.awk" <<'AWK'
function emit(r, a, i, x, y, n) { printf "%s\t%s\t%s\t%s\t%s\t%s\n", r, a, i, x, y, n }
function gb(b) { return sprintf("%.1f GB", b / 1073741824) }
function abs(v) { return v < 0 ? -v : v }
function sc(k, lab, bad, note,   a, b) {          # scalar that should be the same
  a = V[1, "S", k]; b = V[2, "S", k]
  if (a == b) emit("OK", "system", lab, a, b, ""); else emit(bad, "system", lab, a, b, note)
}
function sets(t, area, only1, only2,   k, p, c) { # lists: names on one side only
  c = 0
  for (p in K) { split(p, q, SUBSEP); if (q[2] != t) continue; k = q[3]
    if (q[1] == 1 && ((2, t, k) in K)) { c++; continue }
    if (q[1] == 1) emit((only1 != "" && k ~ only1) ? "EXPECTED" : "CHECK", area, k, "yes", "no", (only1 != "" && k ~ only1) ? "VMware only" : "only on source")
    if (q[1] == 2 && !((1, t, k) in K)) emit((only2 != "" && k ~ only2) ? "EXPECTED" : "CHECK", area, k, "no", "yes", (only2 != "" && k ~ only2) ? "cloud only" : "only on target")
  }
  emit("OK", area, "same on both", c, c, "")
}
BEGIN { FS = "\t" }
FNR == 1 { side++ }
$1 == "END" { next }
{ K[side, $1, $2] = 1; V[side, $1, $2] = $3; V2[side, $1, $2] = $4; V3[side, $1, $2] = $5 }
END {
  sc("hostname", "hostname", "CHECK", "names differ")
  sc("os", "OS release", "CHECK", "")
  sc("kernel", "running kernel", "CHECK", "")
  sc("firmware", "firmware", "CHECK", "boot mode differs")
  sc("timezone", "time zone", "CHECK", "")
  sc("selinux", "SELinux", "CHECK", "")
  sc("boot_target", "boot target", "CHECK", "")
  a = V[1, "S", "platform"]; b = V[2, "S", "platform"]
  if (a ~ /VMware/ && b !~ /VMware/) emit("OK", "system", "platform", a, b, "source is VMware, target is not")
  else emit("CHECK", "system", "platform", a, b, "source should be VMware and target IBM Cloud")
  a = V[1, "S", "vcpu"] + 0; b = V[2, "S", "vcpu"] + 0
  emit(a == b ? "OK" : (b > a ? "EXPECTED" : "CHECK"), "system", "vCPU", a, b, b > a ? "nearest IBM profile" : (b < a ? "fewer than source" : ""))
  a = V[1, "S", "ram_gb"] + 0; b = V[2, "S", "ram_gb"] + 0
  emit(abs(a - b) <= 1 ? "OK" : (b > a ? "EXPECTED" : "CHECK"), "system", "RAM GB", a, b, b > a + 1 ? "nearest IBM profile" : (b < a - 1 ? "less than source" : ""))
  a = V[1, "S", "swap_mb"] + 0; b = V[2, "S", "swap_mb"] + 0
  emit(abs(a - b) <= 16 ? "OK" : "CHECK", "system", "swap MB", a, b, "")
  a = V[1, "S", "clock"] - t1; b = V[2, "S", "clock"] - t2
  emit((abs(a) <= 10 && abs(b) <= 10) ? "OK" : "CHECK", "system", "clock, seconds off the RMM", a, b, (abs(a) <= 10 && abs(b) <= 10) ? "" : "time not in sync")
  sc("ip", "IP address", "EXPECTED", "staging address until cutover")
  sc("gateway", "gateway", "EXPECTED", "staging subnet")
  sc("dns", "DNS servers", "EXPECTED", "staging DNS; set the final DNS before cutover")

  for (p in K) { split(p, q, SUBSEP); t = q[2]; k = q[3]
    if (t == "F") {
      if (q[1] == 2) { if (!((1, t, k) in K)) emit("CHECK", "file system", k, "-", gb(V2[2, t, k]), "only on target"); continue }
      if (!((2, t, k) in K)) { emit("CHECK", "file system", k, gb(V2[1, t, k]), "-", "MISSING on target"); continue }
      if (V[1, t, k] != V[2, t, k]) emit("CHECK", "file system", k " type", V[1, t, k], V[2, t, k], "")
      a = V2[1, t, k]; b = V2[2, t, k]
      if (abs(a - b) <= a * 0.03 + 67108864) emit("OK", "size", k, gb(a), gb(b), "")
      else emit(b < a ? "EXPECTED" : "CHECK", "size", k, gb(a), gb(b), b < a ? "Right Size" : "larger than source")
      x = V3[1, t, k]; y = V3[2, t, k]
      d = x * 0.1; if (d < 1073741824) d = 1073741824
      emit(abs(x - y) <= d ? "OK" : "CHECK", "used", k, gb(x), gb(y), abs(x - y) <= d ? "" : "used space differs")
      if (b > 0 && y / b > 0.85) emit("CHECK", "used", k " fill", sprintf("%.0f%%", 100 * x / a), sprintf("%.0f%%", 100 * y / b), "over 85% full on target")
      x = V[1, "I", k] + 0; y = V[2, "I", k] + 0; d = x * 0.05; if (d < 500) d = 500
      emit(abs(x - y) <= d ? "OK" : "CHECK", "number of files", k, x, y, abs(x - y) <= d ? "" : "file count differs")
    }
    if (t == "L") {
      if (q[1] == 2) { if (!((1, t, k) in K)) emit("CHECK", "logical volume", k, "-", gb(V[2, t, k]), "only on target"); continue }
      if (!((2, t, k) in K)) { emit("CHECK", "logical volume", k, gb(V[1, t, k]), "-", "not on target"); continue }
      a = V[1, t, k]; b = V[2, t, k]
      if (abs(a - b) <= a * 0.02) emit("OK", "logical volume", k, gb(a), gb(b), "")
      else emit(b < a ? "EXPECTED" : "CHECK", "logical volume", k, gb(a), gb(b), b < a ? "Right Size" : "larger than source")
    }
    if (t == "N" && q[1] == 1 && !((2, t, k) in K)) emit("CHECK", "network mount", k, V[1, t, k] " " V2[1, t, k], "not mounted", "RackWare does not copy it; needs the file share or access after cutover")
    if (t == "D" && q[1] == 1) emit(V2[1, t, k] + 0 > 0 ? "CHECK" : "EXPECTED", "raw disk on source", k, gb(V[1, t, k]), "not copied", V2[1, t, k] + 0 > 0 ? "NOT EMPTY: " V2[1, t, k] " data bytes in first 64 MB, no file system" : "first 64 MB is blank")
    if (t == "T") {
      if (q[1] == 2) { if (!((1, t, k) in K)) emit(k ~ /^swap/ ? "EXPECTED" : "CHECK", "fstab", k, "-", V[2, t, k], "only on target"); continue }
      if (!((2, t, k) in K)) { emit(k ~ /^swap/ ? "EXPECTED" : "CHECK", "fstab", k, V[1, t, k], "-", "not in target fstab"); continue }
      if (V2[1, t, k] != V2[2, t, k] || V3[1, t, k] != V3[2, t, k]) emit("CHECK", "fstab", k, V2[1, t, k] " " V3[1, t, k], V2[2, t, k] " " V3[2, t, k], "type or options differ")
      else if (V[1, t, k] != V[2, t, k]) emit("EXPECTED", "fstab", k, V[1, t, k], V[2, t, k], "device name changed")
      else emit("OK", "fstab", k, V[1, t, k], V[2, t, k], "")
    }
    if (t == "X") {
      if (q[1] == 2) emit(((1, t, k) in K) ? "OK" : "CHECK", "failed service", k, ((1, t, k) in K) ? "failed" : "not failed", "failed", ((1, t, k) in K) ? "same on source" : "fails only on target")
      else if (!((2, t, k) in K)) emit("OK", "failed service", k, "failed", "not failed", "only on source")
    }
    if (t == "O") {
      dyn = (k + 0 >= 32768)
      if (q[1] == 1 && !((2, t, k) in K)) emit(dyn ? "EXPECTED" : "CHECK", "listening port", "tcp " k, V[1, t, k], "-", dyn ? "dynamic port" : "not listening on target")
      if (q[1] == 2 && !((1, t, k) in K)) emit(dyn ? "EXPECTED" : "CHECK", "listening port", "tcp " k, "-", V[2, t, k], dyn ? "dynamic port" : "only on target")
      if (q[1] == 1 && ((2, t, k) in K)) po++
    }
    if (t == "H") {
      ex = (k ~ /^\/etc\/(resolv\.conf|fstab|adjtime|mtab|machine-id|\.updated|ld\.so\.cache|dracut|grub|lvm\/|udev\/|cloud\/|rackware|NetworkManager\/|sysconfig\/(network|grub|kernel)|default\/grub|multipath\/)/)
      if (q[1] == 1 && ((2, t, k) in K)) { if (V[1, t, k] == V[2, t, k]) hs++; else emit(ex ? "EXPECTED" : "CHECK", "config file", k, "", "", ex ? "changed for IBM Cloud" : "content differs") }
      else if (q[1] == 1) emit(ex ? "EXPECTED" : "CHECK", "config file", k, "yes", "no", "only on source")
      else if (!((1, t, k) in K)) emit(ex ? "EXPECTED" : "CHECK", "config file", k, "no", "yes", "only on target")
    }
  }
  emit("OK", "listening port", "same on both", po + 0, po + 0, "")
  emit("OK", "config file", "same content", hs + 0, hs + 0, "files in /etc, cron, authorized_keys")
  sets("P", "package", "", "")
  sets("E", "enabled service", "^(vmtoolsd|vgauthd)", "^(cloud-|qemu-guest)")
  sets("R", "running service", "^(vmtoolsd|vgauthd)", "^(cloud-|qemu-guest)")
}
AWK

hostip() { rw host show "$1" 2>/dev/null | awk -F: '/^Host IP/ {gsub(/[ \r]/, "", $2); print $2; exit}'; }
fetch() {  # ip file options...: collect as root; tries the service login first, then root
  local ip=$1 f=$2 u c; shift 2
  for u in $SRC_USER root; do
    [ $u = root ] && c="bash -s" || c="sudo -n bash -s"
    timeout 900 ssh "$@" $u@"$ip" "$c" < "$W/collect.sh" > "$f" 2> "$f.err"
    [ "$(tail -1 "$f")" = END ] && return 0
  done
  return 1
}

for s in "$@"; do
  echo; echo "=================== $s"
  sip=$(hostip "$s-src"); tip=$(hostip "$s-tgt"); why=""
  if [ -z "$sip" ] || [ -z "$tip" ]; then why="no IP in RackWare for $s-src ($sip) or $s-tgt ($tip)"
  elif [ "$sip" = "$tip" ]; then why="source and target have the same IP $sip"
  else
    echo "source $sip   target $tip   (collecting, 1-2 minutes)"
    t1=$(date +%s); fetch "$sip" "$W/a" $SRCO || why="source $sip: $(tail -1 "$W/a.err")"
    if [ -z "$why" ]; then t2=$(date +%s); fetch "$tip" "$W/b" $TGTO || why="target $tip: $(tail -1 "$W/b.err")"; fi
  fi
  if [ -n "$why" ]; then echo "NOT COMPARED: $why"; echo "$s,$sip,$tip,,,,NOT COMPARED" >> "$SUM"; continue; fi
  awk -v t1="$t1" -v t2="$t2" -f "$W/compare.awk" "$W/a" "$W/b" | sort -t "$(printf '\t')" -k1,1 -k2,2 -k3,3 > "$W/r"
  csv="$OUT/$s-$STAMP.csv"
  { echo "result,area,item,source,target,note"
    awk -F'\t' '{for (i = 1; i <= 6; i++) {gsub(/"/, "\"\"", $i); printf "\"%s\"%s", $i, (i < 6 ? "," : "\n")}}' "$W/r"; } > "$csv"
  for r in CHECK EXPECTED; do
    n=$(grep -c "^$r" "$W/r"); echo; echo "--- $r: $n"
    awk -F'\t' -v r=$r -v m="$SHOW" '$1 == r {c[$2]++; if (c[$2] <= m) printf "%-19s %-44s %-26s %-26s %s\n", $2, $3, $4, $5, $6}
      END {for (a in c) if (c[a] > m) printf "%-19s ... %d more in the CSV\n", a, c[a] - m}' "$W/r"
  done
  o=$(grep -c '^OK' "$W/r"); e=$(grep -c '^EXPECTED' "$W/r"); c=$(grep -c '^CHECK' "$W/r")
  [ "$c" -eq 0 ] && v=MATCH || v="REVIEW"
  echo; echo "--- OK: $o   full list: $csv"
  echo "$s,$sip,$tip,$o,$e,$c,$v" >> "$SUM"
done
echo; echo "=================== SUMMARY ($SUM)"
awk -F, '{printf "%-22s %-15s %-15s %6s %9s %6s  %s\n", $1, $2, $3, $4, $5, $6, $7}' "$SUM"
date
