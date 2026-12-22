#!/bin/bash
# Read-only check of RackWare targets after a sync. Run on the RMM server as root:
#   bash scripts/check-targets.sh web01 app01 ...
# Host keys are not stored: after the sync the target shows the source's host key.
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
SRC_USER=${SRC_USER:-migration}
O="-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
for s in "$@"; do
  echo "=================== $s"
  ip=$(rw host show "$s-tgt" 2>/dev/null | awk -F: '/^Host IP/ {gsub(/[ \r]/, "", $2); print $2; exit}')
  if [ -z "$ip" ]; then echo "NO TARGET IP in: rw host show $s-tgt"; continue; fi
  u=""
  for t in root $SRC_USER; do ssh $O $t@$ip true </dev/null 2>/dev/null && { u=$t; break; }; done
  echo "ip=$ip login=${u:-NONE}"
  if [ -z "$u" ]; then ssh $O root@$ip true </dev/null 2>&1 | tail -1; continue; fi
  ssh $O $u@$ip 'bash -s' <<'REMOTE'
S=""; [ "$(id -u)" = 0 ] || S="sudo -n"
echo "hostname=$(hostname) kernel=$(uname -r) up=$(uptime | sed 's/,.*user.*//')"
head -1 /etc/redhat-release 2>/dev/null || echo "no /etc/redhat-release (microkernel?)"
echo "--- disks"; lsblk -d -n -o NAME,SIZE,TYPE | grep disk
echo "--- volumes"; $S /usr/sbin/lvs --noheadings --units g -o vg_name,lv_name,lv_size 2>&1
echo "--- file systems"; df -hT -x tmpfs -x devtmpfs
echo "--- in fstab but not mounted"
awk '$1!~/^#/ && NF>=4 && $3!="swap" && $2~/^\// {print $2,$3}' /etc/fstab | while read m t; do grep -q " $m " /proc/mounts || echo "$m ($t)"; done
echo "--- swap: $(free -m | awk '/Swap/{print $2}') MB"
echo "--- failed services"; systemctl --failed --no-legend --no-pager 2>&1 | head
echo "--- dns"; grep -E '^(search|nameserver)' /etc/resolv.conf
REMOTE
done
date
