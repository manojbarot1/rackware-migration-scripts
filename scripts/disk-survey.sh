#!/bin/bash
# disk-survey.sh - collect disk, LVM and file system usage from every source server
# and work out how much disk space right-sizing would save. READ-ONLY on the servers.
#
# Run on the RMM server, or on any Linux server that can log in to the sources with the migration key:
#   bash scripts/disk-survey.sh survey-targets.csv               # all servers, 10 at a time
#   bash scripts/disk-survey.sh survey-targets.csv web01 db01   # only these
#   PARALLEL=20 bash scripts/disk-survey.sh survey-targets.csv
#   bash scripts/disk-survey.sh --report ~/disk-survey-<date>     # rebuild the CSVs from collected data
#
# On each server it runs only: hostname, cat /etc/*release, uname, nproc, /proc/meminfo, /proc/swaps,
# and with sudo -n: lsblk, df, pvs, vgs, lvs (df needs sudo to see file systems mounted below folders the account cannot read).
# Nothing is written on the servers.
#
# Output folder $HOME/disk-survey-<date-time>/:
#   raw/<server>.txt          what each server returned
#   survey-plan.csv           one line per server: today, target, saving, Provision Disks and RackWare Right Size string
#   survey-targetdisks.csv    one line per target volume: OS / Data / Database / Backup, profile, size, volume groups on it
#   survey-checks.csv         things to review: empty disks, unmounted LVs, mounted file systems df did not measure
#   survey-servers.csv        one line per server: allocated, used, LVM free, target, saving, flags
#   survey-filesystems.csv    one line per file system: size, used, target size, sizing used
#   survey-vgs.csv            one line per volume group: file systems, size, used, target
#   survey-disks.csv          one line per source disk
#   survey-summary.txt        totals per wave and overall
#
# Sizing (example rules: change them to your own, then run --report again):
#   file systems up to KEEP_GB: keep; /boot, /var/crash, swap: keep
#   others: used x HEADROOM (at least used + MIN_FREE_GB), rounded up to ROUND_GB, never larger than today;
#     database data x 1.5, database backups and binlogs x 2, database temp >= 50 GB,
#     message queue journals >= 25 GB, SFTP landing areas x 2 and >= 100 GB;
#     never below FLOOR_GB, or today's size if that is smaller
#   disks: OS = /boot + root VG + swap (BOOT_MIN_GB..BOOT_MAX_GB, rest to Data); Data = other VGs;
#     Database = database VGs (5iops-tier, >= DB_MIN_GB); Backup = backup VGs; rounded up to DISK_STEP_GB,
#     split at VOL_MAX_GB; free VG space and space outside file systems are not provisioned
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
KEEP_GB=${KEEP_GB:-10}
HEADROOM=${HEADROOM:-1.30}
MIN_FREE_GB=${MIN_FREE_GB:-2}
ROUND_GB=${ROUND_GB:-5}
FLOOR_GB=${FLOOR_GB:-20}
BOOT_MIN_GB=${BOOT_MIN_GB:-100}
BOOT_MAX_GB=${BOOT_MAX_GB:-250}
VOL_MAX_GB=${VOL_MAX_GB:-16000}
DB_MIN_GB=${DB_MIN_GB:-200}
DISK_STEP_GB=${DISK_STEP_GB:-50}
PARALLEL=${PARALLEL:-10}
TIMEOUT=${TIMEOUT:-120}

set -u
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

# ---------------------------------------------------------------- remote part (read-only)
REMOTE='
S=""; if [ "$(id -u)" != 0 ]; then sudo -n true 2>/dev/null && S="sudo -n"; fi
OSN=$(cat /etc/redhat-release 2>/dev/null | head -1); [ -n "$OSN" ] || OSN=$(grep "^PRETTY_NAME=" /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d "\"")
echo "INFO|$(hostname)|$OSN|$(uname -r)|$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo)|$(awk "/MemTotal/{print \$2}" /proc/meminfo)|${S:-root-or-nosudo}"
lsblk -b -d -n -o NAME,SIZE,TYPE 2>/dev/null | awk "\$3==\"disk\"{print \"DISK|\"\$1\"|\"\$2}"
lsblk -b -P -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null | sed "s/^/BLK|/"
$S pvs --noheadings --units b --nosuffix --separator "|" -o pv_name,vg_name,pv_size,pv_free 2>/dev/null | sed "s/^ *//;s/^/PV|/"
$S vgs --noheadings --units b --nosuffix --separator "|" -o vg_name,vg_size,vg_free,pv_count,lv_count 2>/dev/null | sed "s/^ *//;s/^/VG|/"
$S lvs --noheadings --units b --nosuffix --separator "|" -o vg_name,lv_name,lv_size,lv_attr 2>/dev/null | sed "s/^ *//;s/^/LV|/"
X="-x tmpfs -x devtmpfs -x overlay -x squashfs -x iso9660 -x nfs -x nfs4 -x cifs -x gpfs -x autofs -x fuse.sshfs -x efivarfs"
D=$($S df -P -T -B1 -l $X 2>/dev/null); [ -n "$D" ] || { D=$(df -P -T -B1 -l $X 2>/dev/null); echo "DFNOSUDO|1"; }; echo "$D" | awk "NR>1{print \"FSB|\"\$7\"|\"\$2\"|\"\$1\"|\"\$3\"|\"\$4\"|\"\$5}"
D=$($S df -P -T -i -l $X 2>/dev/null); [ -n "$D" ] || D=$(df -P -T -i -l $X 2>/dev/null); echo "$D" | awk "NR>1{print \"FSI|\"\$7\"|\"\$4}"
$S df -P -T -B1 -t nfs -t nfs4 -t cifs -t gpfs 2>/dev/null | awk "NR>1{print \"NETFS|\"\$7\"|\"\$2\"|\"\$1\"|\"\$3\"|\"\$4}"
awk "NR>1{print \"SWAP|\"\$1\"|\"\$3*1024\"|\"\$4*1024}" /proc/swaps
echo "END"
'

collect_one() {   # one CSV line -> raw/<server>.txt
  local line="$1" out="$2" wave name ip os user prov used f
  IFS=, read -r wave name ip os user prov used <<<"$line"
  f="$out/raw/$name.txt"
  echo "TARGET|$wave|$name|$ip|$os|$prov|$used" > "$f"
  case "$os" in *[Ww]indows*) echo "STATUS|skipped|Windows: not collected" >> "$f"; echo "$name: skipped (Windows)"; return;; esac
  [ -n "$ip" ] || { echo "STATUS|failed|no IP" >> "$f"; echo "$name: no IP"; return; }
  local err; err=$(mktemp)
  if timeout "$TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
       "${user:-${SRC_USER:-migration}}@$ip" 'sh -s' <<<"$REMOTE" >> "$f" 2>"$err" && grep -q '^END$' "$f"; then
    if grep -q '^VG|' "$f" || ! grep -q '^INFO|.*|root-or-nosudo$' "$f"; then echo "STATUS|ok|" >> "$f"; else echo "STATUS|partial|no sudo: LVM data missing" >> "$f"; fi
    echo "$name: ok"
  else
    echo "STATUS|failed|$(tr -d '\r' < "$err" | tail -1 | tr '|,' '/;' | cut -c1-120)" >> "$f"; echo "$name: FAILED $(tr -d '\r' < "$err" | tail -1 | cut -c1-80)"
  fi
  rm -f "$err"
}

report() {        # raw/*.txt -> CSVs
  local out="$1"
  rm -f "$out/survey-disks.csv" "$out/survey-targetdisks.csv"
  cat "$out"/raw/*.txt | awk -F'|' -v OUT="$out" -v KEEP="$KEEP_GB" -v HR="$HEADROOM" -v MINF="$MIN_FREE_GB" \
      -v RND="$ROUND_GB" -v BMIN="$BOOT_MIN_GB" -v BMAX="$BOOT_MAX_GB" -v VMAX="$VOL_MAX_GB" -v DBMIN="$DB_MIN_GB" \
      -v STEP="$DISK_STEP_GB" -v FLOOR="$FLOOR_GB" '
  function gib(b) { return b / 1073741824 }
  function up(x, r) { if (x <= 0) return 0; return (x == int(x / r) * r) ? x : (int(x / r) + 1) * r }
  function mx(a, b) { return (a > b) ? a : b }
  function f1(x) { return sprintf("%.1f", x) }
  function getv(s, k,   i, t) { i = index(s, k "=\""); if (!i) return ""; t = substr(s, i + length(k) + 2); return substr(t, 1, index(t, "\"") - 1) }
  function flushdisk() {
    if (PEND != "" && NOCH) CHK[PN] = CHK[PN] "; " (PENDFS == "LVM2_member" ? "unused LVM disk " : "empty disk ") PEND " (" f1(gib(PENDSZ)) " GB): not provisioned"
    PEND = ""; NOCH = 0 }
  function fskind(m, srv) {
    if (index(m, "/mysqldata")) {
      if (index(m, "backup")) return "Database backup"
      if (index(m, "binlog")) return "Database binlog"
      if (index(m, "temp")) return "Database temp"
      return "Database data" }
    if (index(m, "Backup")) return "Database backup"
    if (index(m, "hornetq") || index(m, "journal") || m ~ /standalone\/data$/) return "Message queue journal"
    if (index(tolower(srv), "sftp") && (m == "/data" || m == "/home")) return "SFTP landing area"
    return "Other" }
  function vgkind(v,   l) { l = tolower(v)
    if (index(l, "backup")) return "Backup"
    if (index(l, "mysql") || index(l, "db2") || index(l, "logdb") || index(l, "binlog")) return "Database"
    return "Data" }
  function adddisk(k, kind, size, holds,   parts, i, sz1, prof) {
    parts = int((size + VMAX - 1) / VMAX); if (parts < 1) parts = 1
    for (i = 1; i <= parts; i++) {
      sz1 = (parts > 1) ? up(size / parts, STEP) : size; NDK[k]++
      prof = (kind == "Database") ? "5iops-tier" : "general-purpose"
      printf "%s,%s,%d,%s,%s,%d,%s\n", WAVE[k], S[k], NDK[k], kind, prof, sz1, holds (parts > 1 ? " (part " i " of " parts ")" : "") > (OUT "/survey-targetdisks.csv")
      PROV[k] = PROV[k] (PROV[k] == "" ? "" : "+") sz1 "GiB"; TOTAL[k] += sz1 } }
  $1 == "TARGET" { flushdisk(); n++; S[n] = $3; WAVE[n] = $2; IP[n] = $4; OS[n] = $5; IPROV[n] = $6; IUSED[n] = $7; next }
  $1 == "INFO"   { CPU[n] = $5; MEM[n] = $6 / 1048576; RHOST[n] = $2; ROS[n] = $3; next }
  $1 == "STATUS" { ST[n] = $2; MSG[n] = $3; next }
  $1 == "DISK"   { DT[n] += $3; ND[n]++; DL[n] = DL[n] (DL[n] == "" ? "" : "+") int(gib($3) + 0.5);
                   print WAVE[n] "," S[n] "," $2 "," f1(gib($3)) > (OUT "/survey-disks.csv"); next }
  $1 == "VG"     { VT[n] += $3; VF[n] += $4; next }
  $1 == "BLK"    { nm = getv($0, "NAME"); ty = getv($0, " TYPE"); fst = getv($0, "FSTYPE"); bs = getv($0, "SIZE"); mp = getv($0, "MOUNTPOINT")
                   if (ty == "disk") { flushdisk(); PEND = nm; PENDSZ = bs; PENDFS = fst; PN = n; NOCH = 1 }
                   else if (ty != "rom" && ty != "loop") NOCH = 0
                   if (fst == "LVM2_member" && !((n, nm) in SEENPV)) { SEENPV[n, nm] = 1; BPV[n] += bs }
                   if (ty == "lvm" && !((n, nm) in SEENLV)) { SEENLV[n, nm] = 1; BLV[n] += bs
                     if (mp == "" && fst != "swap") CHK[n] = CHK[n] "; LV " nm " (" f1(gib(bs)) " GB) not mounted: not copied by a file sync - confirm it is not needed" }
                   if (mp != "" && mp != "[SWAP]" && !((n, mp) in BMP)) { BMP[n, mp] = nm; NBM++; BMK[NBM] = n SUBSEP mp }
                   next }
  $1 == "SWAP"   { SW[n] += $3; next }
  $1 == "DFNOSUDO" { DFNS[n] = 1; next }
  $1 == "NETFS"  { if (!((n, $4) in SEENNET)) { SEENNET[n, $4] = 1; NET[n] += $5 } ; NETMP[n, $2] = 1; next }
  $1 == "FSI"    { INO[n, $2] = $3; next }
  $1 == "FSB"    { FMP[n, $2] = 1; if ((n, $4) in SEENFS) next; SEENFS[n, $4] = 1
                   nf++; FS_S[nf] = n; FS_M[nf] = $2; FS_T[nf] = $3; FS_D[nf] = $4; FS_SZ[nf] = gib($5); FS_U[nf] = gib($6); next }
  END {
    flushdisk()
    METH["Database data"] = "used x 1.5"; METH["Database backup"] = "used x 2"; METH["Database binlog"] = "used x 2"
    METH["Database temp"] = "at least 50 GB"; METH["Message queue journal"] = "at least 25 GB"
    METH["SFTP landing area"] = "used x 2 / at least 100 GB"; METH["Other"] = "used x " HR
    print "wave,server,disk_no,kind,profile,size_gb,holds" > (OUT "/survey-targetdisks.csv")
    hs = "wave,server,ip,os,status,note,cpus,mem_gb,disks,disk_sizes_gb,disk_total_gb,vg_total_gb,vg_free_gb,fs_size_gb,fs_used_gb,swap_gb,other_gb,proposed_gb,saving_gb,saving_pct,suggested_provision_disks,inventory_prov_gb,inventory_used_gb,netfs_size_gb_not_counted,flags"
    hf = "wave,server,mount,type,device,size_gb,used_gb,free_gb,use_pct,inodes_used,proposed_gb,saving_gb,rule,kind"
    print hs > (OUT "/survey-servers.csv"); print hf > (OUT "/survey-filesystems.csv")
    print "wave,server,today_gb,used_gb,target_gb,saving_gb,saving_pct,disks,provision_disks,right_size" > (OUT "/survey-plan.csv")
    print "wave,server,check" > (OUT "/survey-checks.csv")
    # file systems: final target size
    for (i = 1; i <= nf; i++) {
      k = FS_S[i]; m = FS_M[i]; sz = FS_SZ[i]; u = FS_U[i]; knd = "Other"
      if (m ~ /^\/boot/) { t = sz; rule = "keep (boot)"; knd = "OS" }
      else if (m == "/var/crash") { t = sz; rule = "keep (kdump)" }
      else if (sz <= KEEP) { t = sz; rule = "keep (<= " KEEP " GB)" }
      else {
        base = up(mx(u * HR, u + MINF), RND); knd = fskind(m, S[k]); x = base
        if (knd == "Database data") x = up(mx(u * 1.5, u + MINF), RND)
        else if (knd == "Database backup" || knd == "Database binlog") x = up(mx(u * 2, u + MINF), RND)
        else if (knd == "Database temp") x = 50
        else if (knd == "Message queue journal") x = 25
        else if (knd == "SFTP landing area") x = mx(up(u * 2, RND), 100)
        t = mx(x, base)
        low = (t < FLOOR); if (low) t = FLOOR
        if (t >= sz) { t = sz; rule = low ? "keep (minimum " FLOOR " GB)" : "keep (already tight)" }
        else rule = low ? "minimum " FLOOR " GB" : METH[knd]
      }
      dv = FS_D[i]; vg = "(partition)"; lv = ""
      if (substr(dv, 1, 12) == "/dev/mapper/") { nmv = substr(dv, 13); gsub(/--/, "\001", nmv); j = index(nmv, "-")
        if (j > 0) { vg = substr(nmv, 1, j - 1); lv = substr(nmv, j + 1) } else vg = nmv
        gsub(/\001/, "-", vg); gsub(/\001/, "-", lv) }
      if (m == "/") ROOT[k] = vg
      if (vg == "(partition)") { if (m ~ /^\/boot/ || m == "/") PB[k] += t; else { PD[k] += t; PDL[k] = PDL[k] " " m } }
      else { key = k SUBSEP vg; if (!(key in VGN)) { nvg++; VGK[nvg] = key; VGLIST[k] = VGLIST[k] SUBSEP vg }
             VGN[key]++; VGS[key] += sz; VGU[key] += u; VGP[key] += t }
      if (t < sz - 0.05) RSZ[k] = RSZ[k] (RSZ[k] == "" ? "" : ",") ((lv != "") ? vg "/" lv : dv) "=" t "GiB"
      FSZ[k] += sz; FU[k] += u; FP[k] += t; if (u / (sz > 0 ? sz : 1) > 0.9) HOT[k] = HOT[k] " " m
      printf "%s,%s,%s,%s,%s,%s,%s,%s,%d,%s,%s,%s,%s,%s\n", WAVE[k], S[k], m, FS_T[i], dv, f1(sz), f1(u), f1(sz - u), (sz > 0 ? 100 * u / sz : 0), INO[k, m], f1(t), f1(sz - t), rule, knd > (OUT "/survey-filesystems.csv")
    }
    # completeness: every mounted file system in lsblk must be measured by df
    for (i = 1; i <= NBM; i++) { split(BMK[i], kk, SUBSEP); k = kk[1]; mp = kk[2]
      if (!((k, mp) in FMP) && !((k, mp) in NETMP)) CHK[k] = CHK[k] "; mounted " mp " (" BMP[k, mp] ") not measured by df: size it by hand" }
    for (k = 1; k <= n; k++) {
      flags = ""
      dt = gib(DT[k]); vt = gib(VT[k]); vf = gib(VF[k]); sw = gib(SW[k]); lvsrc = ""
      if (VT[k] == 0 && BPV[k] > 0) { vt = gib(BPV[k]); vf = gib(BPV[k] - BLV[k]); if (vf < 0) vf = 0; lvsrc = "; LVM sizes from lsblk (pvs/vgs gave nothing)" }
      other = dt - FSZ[k] - sw - vf; if (other < 0) other = 0
      if (ST[k] == "ok" || ST[k] == "partial") {
        # target disks: OS / Data / Database / Backup
        root = ROOT[k]; rt = (root != "" && root != "(partition)") ? VGP[k SUBSEP root] : 0
        need = PB[k] + rt + sw + 2
        if (need <= BMAX) { os = mx(BMIN, up(need, 10)); rest = 0 } else { os = BMIN; rest = need - BMIN + 2 }
        adddisk(k, "OS", os, "/boot + " (rt > 0 ? root : "/") " + swap")
        dS = rest; dH = (rest > 0) ? root " (rest)" : ""; dbS = 0; dbH = ""; bkS = 0; bkH = ""
        if (PD[k] > 0) { dS += PD[k] + 1; dH = dH (dH == "" ? "" : " ") "partitions:" PDL[k] }
        nv = split(VGLIST[k], vl, SUBSEP)
        for (j = 2; j <= nv; j++) { v = vl[j]; if (v == root) continue
          s2 = VGP[k SUBSEP v] * 1.02 + 1; kv = vgkind(v)
          if (kv == "Backup") { bkS += s2; bkH = bkH (bkH == "" ? "" : " ") v }
          else if (kv == "Database") { dbS += s2; dbH = dbH (dbH == "" ? "" : " ") v }
          else { dS += s2; dH = dH (dH == "" ? "" : " ") v } }
        if (dS > 0) adddisk(k, "Data", mx(50, up(dS, STEP)), dH)
        if (dbS > 0) adddisk(k, "Database", mx(DBMIN, up(dbS, STEP)), dbH)
        if (bkS > 0) adddisk(k, "Backup", mx(50, up(bkS, STEP)), bkH)
        prop = TOTAL[k]; save = dt - prop; sug = PROV[k]
        if (other > 10) flags = flags "; " f1(other) " GB not in any file system (raw disk / unformatted LV / unused partition): check" lvsrc
        if (other <= 10) flags = flags lvsrc
        if (HOT[k] != "") flags = flags "; over 90% used:" HOT[k]
        if (IPROV[k] != "" && IPROV[k] > 0 && (dt / IPROV[k] > 1.2 || dt / IPROV[k] < 0.8)) flags = flags "; disks differ from the inventory (" IPROV[k] " GB)"
        if (save < 0) flags = flags "; grows to the " BMIN " GB minimum boot disk"
        if (ST[k] == "partial") flags = flags "; no sudo: LVM free space unknown"
        if (DFNS[k]) flags = flags "; df without sudo: file systems below unreadable folders may be missing"
        if (NET[k] > 0) flags = flags "; network or GPFS file systems not counted"
        flags = flags CHK[k]
        osn = (ROS[k] != "") ? ROS[k] : OS[k]
        T_DT += dt; T_FU += FU[k]; T_VF += vf; T_PROP += prop; T_SAVE += save; T_N++; T_DK += NDK[k]
        W_DT[WAVE[k]] += dt; W_FU[WAVE[k]] += FU[k]; W_PROP[WAVE[k]] += prop; W_N[WAVE[k]]++
        printf "%s,%s,%s,%s,%s,%s,%s,%s,%d,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%d,%s,%s,%s,%s,%s\n", WAVE[k], S[k], IP[k], osn, ST[k], MSG[k], CPU[k], f1(MEM[k]), ND[k], DL[k], f1(dt), f1(vt), f1(vf), f1(FSZ[k]), f1(FU[k]), f1(sw), f1(other), prop, f1(save), (dt > 0 ? 100 * save / dt : 0), sug, IPROV[k], IUSED[k], f1(gib(NET[k])), substr(flags, 3) > (OUT "/survey-servers.csv")
        printf "%s,%s,%s,%s,%d,%s,%d,%d,%s,\"%s\"\n", WAVE[k], S[k], f1(dt), f1(FU[k]), prop, f1(save), (dt > 0 ? 100 * save / dt : 0), NDK[k], sug, RSZ[k] > (OUT "/survey-plan.csv")
        nc = split(substr(CHK[k], 3), cl, "; "); for (j = 1; j <= nc; j++) { NCHK++; printf "%s,%s,%s\n", WAVE[k], S[k], cl[j] > (OUT "/survey-checks.csv") }
      } else {
        F_N++; F_LIST = F_LIST " " S[k]
        printf "%s,%s,%s,%s,%s,%s,,,,,,,,,,,,,,,,%s,%s,,\n", WAVE[k], S[k], IP[k], OS[k], ST[k], MSG[k], IPROV[k], IUSED[k] > (OUT "/survey-servers.csv")
      }
    }
    print "wave,server,volume_group,file_systems,size_gb,used_gb,proposed_gb" > (OUT "/survey-vgs.csv")
    for (i = 1; i <= nvg; i++) { split(VGK[i], kk, SUBSEP); k = kk[1]
      printf "%s,%s,%s,%d,%s,%s,%s\n", WAVE[k], S[k], kk[2], VGN[VGK[i]], f1(VGS[VGK[i]]), f1(VGU[VGK[i]]), f1(VGP[VGK[i]]) > (OUT "/survey-vgs.csv") }
    sf = OUT "/survey-summary.txt"
    printf "Disk survey: %d servers collected, %d not collected\n", T_N, F_N > sf
    printf "Sizing: file systems <= %s GB kept; others used x %s (database data x 1.5; backups and binlogs x 2; temp >= 50 GB; queue journals >= 25 GB; SFTP x 2 >= 100 GB), minimum %s GB\n", KEEP, HR, FLOOR > sf
    printf "Disks: OS %s-%s GB + Data + Database (5iops-tier, >= %s GB) + Backup, rounded to %s GB\n\n", BMIN, BMAX, DBMIN, STEP > sf
    printf "%-6s %8s %14s %12s %14s %12s %8s\n", "Wave", "Servers", "Allocated GB", "Used GB", "Target GB", "Saving GB", "Saving" > sf
    for (w in W_N) printf "%-6s %8d %14.0f %12.0f %14.0f %12.0f %7.0f%%\n", w, W_N[w], W_DT[w], W_FU[w], W_PROP[w], W_DT[w] - W_PROP[w], (W_DT[w] > 0 ? 100 * (W_DT[w] - W_PROP[w]) / W_DT[w] : 0) > sf
    printf "%-6s %8d %14.0f %12.0f %14.0f %12.0f %7.0f%%\n", "Total", T_N, T_DT, T_FU, T_PROP, T_SAVE, (T_DT > 0 ? 100 * T_SAVE / T_DT : 0) > sf
    printf "\nTarget volumes: %d. Free space inside volume groups (not provisioned): %.0f GB\n", T_DK, T_VF > sf
    printf "Checks to review (survey-checks.csv): %d\n", NCHK > sf
    if (F_N) printf "Not collected (%d):%s\n", F_N, F_LIST > sf
  }'
  { echo "wave,server,disk,size_gb"; sort "$out/survey-disks.csv" 2>/dev/null; } > "$out/.d" && mv "$out/.d" "$out/survey-disks.csv"
  cat "$out/survey-summary.txt"
  echo; echo "Files in $out: survey-plan.csv survey-checks.csv survey-targetdisks.csv survey-servers.csv survey-filesystems.csv survey-vgs.csv survey-disks.csv survey-summary.txt raw/"
}

# ---------------------------------------------------------------- main
case "${1:-}" in
  --one)    collect_one "$2" "$3"; exit 0 ;;
  --report) [ -d "${2:-}/raw" ] || { echo "Usage: $0 --report <survey folder>"; exit 2; }; report "$2"; exit 0 ;;
  ""|-h|--help) sed -n '2,34p' "$0"; exit 0 ;;
esac
CSV="$1"; shift
[ -f "$CSV" ] || { echo "No such file: $CSV"; exit 2; }
OUT="${OUT:-$HOME/disk-survey-$(date +%Y%m%d-%H%M%S)}"; mkdir -p "$OUT/raw"
export REMOTE TIMEOUT CONF
LIST=$(grep -v -e '^#' -e '^wave,' -e '^[[:space:]]*$' "$CSV" | tr -d '\r')
if [ $# -gt 0 ]; then
  pat=$(printf ',%s,|' "$@"); LIST=$(echo "$LIST" | grep -E "${pat%|}")
fi
echo "Disk survey of $(echo "$LIST" | grep -c .) servers, $PARALLEL at a time, into $OUT"
echo "$LIST" | xargs -d '\n' -P "$PARALLEL" -I{} bash "$SELF" --one {} "$OUT"
report "$OUT"
