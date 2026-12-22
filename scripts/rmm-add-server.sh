#!/bin/bash
# rmm-add-server.sh - add source servers to RackWare RMM from a CSV file.
# First version, kept for reference: rmm-sync.sh prepare + wave does the same and more.
#
# Run on the RMM server as root.
#
#   bash scripts/rmm-add-server.sh servers.csv web02          # dry run: prints the rw commands, changes nothing
#   bash scripts/rmm-add-server.sh servers.csv web02 --run    # does it
#   bash scripts/rmm-add-server.sh servers.csv --run                    # every server in the CSV
#
# Per server it does, in this order:
#   1. Check (read-only): SSH to the source works and sudo umask is 0022.
#      If not, it stops for that server and prints the sudoers fix.
#   2. rw host discover     - Add Host: source, Direct Sync, Pre-Provisioning target <name>-tgt
#   3. rw host config-ap    - Autoprovision Config: IBM VPC, size, Provision Disks, subnet, SG, image
#   4. rw syncprofile apply - sync profile from the CSV (a global profile, created once)
#   5. rw wave add / add-host - puts the host in the wave from the CSV
# It never starts a sync. Start the wave yourself after checking:
#   rw wave start <wave> --parallel <n>        (default parallel is 1)
#
# Servers already known to RMM (rw host show <name>-src) are skipped, not changed.
# Output is also written to /root/rmm-add-server-<date-time>.log

set -u

# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
DATACENTER="${REGION:-us-south}"       # IBM region, as entered in the GUI
CLOUDUSER="${CLOUDUSER:-ibmcloudvpc}"  # RackWare cloud user
SSHKEY="${VPC_SSH_KEY:-rmmserver}"     # VPC SSH key name; Key Name, not key content (duplicate-key error)
IMAGE_USER="${IMAGE_USER:-root}"       # login user of the image

CSV=""; MODE="dry"; NAMES=()
for a in "$@"; do
  case "$a" in
    --run) MODE="run" ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) if [ -z "$CSV" ]; then CSV="$a"; else NAMES+=("$a"); fi ;;
  esac
done
[ -n "$CSV" ] && [ -f "$CSV" ] || { echo "Usage: $0 <servers.csv> [server ...] [--run]"; exit 2; }
command -v rw >/dev/null || export PATH="$PATH:/opt/rackware/bin"

LOG="${LOG:-/root}/rmm-add-server-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
echo "rmm-add-server.sh  mode=$MODE  csv=$CSV  servers=${NAMES[*]:-all}  $(date)"

run() {                       # print the command; execute it only with --run
  echo "+ $*"
  [ "$MODE" = "run" ] || return 0
  "$@"; local rc=$?
  [ $rc -eq 0 ] || echo "FAILED (exit $rc): $1 $2 $3"
  return $rc
}
host_exists() { rw host show "$1" 2>/dev/null | grep -q "^Host Name"; }
wave_exists() { rw wave show "$1" 2>/dev/null | grep -q "^Wave Name"; }
wanted() {
  [ ${#NAMES[@]} -eq 0 ] && return 0
  local n; for n in "${NAMES[@]}"; do [ "$n" = "$1" ] && return 0; done; return 1
}

NEWWAVES=" "                # waves created during this run
ok=0; skipped=0; failed=0; seen=0

while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  case "$line" in ""|\#*|name,*) continue ;; esac
  IFS=, read -r name ip user vsi disks zone vpc subnet sg rg image wave sp rest <<<"$line"
  wanted "$name" || continue
  seen=$((seen+1))
  src="${name}-src"; tgt="${name}-tgt"; disks="${disks//+/,}"
  echo; echo "=================== $name  ($ip)  -> $tgt in $subnet ==================="

  for f in name ip user vsi disks zone vpc subnet sg rg image wave sp; do
    [ -n "${!f}" ] || { echo "SKIP: column '$f' is empty"; failed=$((failed+1)); continue 2; }
  done

  if host_exists "$src"; then
    echo "SKIP: $src already exists in RMM (not changed). Use the GUI or rw host modify / config-ap for changes."
    skipped=$((skipped+1)); continue
  fi

  # 1. read-only check of the source
  um=$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$user@$ip" 'sudo -n sh -c umask' 2>/dev/null)
  if [ -z "$um" ]; then
    echo "STOP: cannot SSH to $user@$ip or sudo needs a password. Test: ssh $user@$ip 'sudo -n true'"
    failed=$((failed+1)); continue
  fi
  if [ "$um" != "0022" ]; then
    echo "STOP: sudo umask on $ip is $um (needs 0022), Add Host would fail on /var/tmp/rackware."
    echo "      Fix (needs approval), run on the RMM server as root:"
    echo "      ssh $user@$ip 'echo \"Defaults:$user umask=0022,umask_override\" | sudo -n tee /etc/sudoers.d/zz-rackware-umask >/dev/null && sudo -n chmod 440 /etc/sudoers.d/zz-rackware-umask'"
    echo "      ssh $user@$ip 'sudo -n /usr/sbin/visudo -c; sudo -n rm -rf /var/tmp/rackware; echo sudo-umask \$(sudo -n sh -c umask)'"
    failed=$((failed+1)); continue
  fi
  echo "check: ssh ok, sudo umask $um"

  if [ "$MODE" = "run" ] && ! rw syncprofile show "$sp" 2>/dev/null | grep -q -i "$sp"; then
    echo "STOP: sync profile '$sp' not found (rw syncprofile show). Create it once first."
    failed=$((failed+1)); continue
  fi

  # 2. Add Host
  run rw host discover "$ip" --friendlyname "$src" --os linux --user "$user" --type source \
      --sync-type direct --target-ap-type pre --target-clouduser "$CLOUDUSER" --target-friendlyname "$tgt" \
    || { failed=$((failed+1)); continue; }

  # 3. Autoprovision Config
  run rw host config-ap "$src" --datacenter "$DATACENTER" --zone "$zone" --vpc-name "$vpc" \
      --resource-group "$rg" --ibm-subnet "$subnet" --security-group "$sg" --vsi-profile-name "$vsi" \
      --image-name "$image" --image-username "$IMAGE_USER" --ssh-key "$SSHKEY" --target-no-public-ip \
      --provision-disks "$disks" \
    || { failed=$((failed+1)); continue; }

  # 4. Sync profile
  run rw syncprofile apply "$sp" --host "$src" || { failed=$((failed+1)); continue; }

  # 5. Wave
  if wave_exists "$wave" || [[ "$NEWWAVES" == *" $wave "* ]]; then
    run rw wave add-host "$wave" --host "$src" || { failed=$((failed+1)); continue; }
  else
    run rw wave add "$wave" --host "$src" --passthrough || { failed=$((failed+1)); continue; }
    NEWWAVES="$NEWWAVES$wave "
  fi

  [ "$MODE" = "run" ] && rw host show "$src" | sed -n '1,14p'
  ok=$((ok+1))
done < "$CSV"

echo
[ $seen -eq 0 ] && echo "No matching server in $CSV (names: ${NAMES[*]:-all})."
echo "Done ($MODE): ok $ok, skipped $skipped, stopped/failed $failed.  Log: $LOG"
[ "$MODE" = "dry" ] && echo "Dry run only: nothing was changed. Add --run to do it."
echo "No sync was started. Check in the GUI (Autoprovision Config), then: rw wave start <wave> --parallel <n>"
