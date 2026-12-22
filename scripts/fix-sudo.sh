#!/bin/bash
# fix-sudo.sh - sudo settings RackWare needs on the source servers. Run on a server that can log in to the sources with the migration key.
#   bash scripts/fix-sudo.sh <wave or server> [...]          read-only check
#   bash scripts/fix-sudo.sh --run <wave or server> [...]    write /etc/sudoers.d/zz-rackware-umask (change on the source servers)
#   bash scripts/fix-sudo.sh --undo <wave or server> [...]   remove the file again (after the migration)
# The file gets two lines: umask 0022 (RackWare's files must be executable), and NOPASSWD: ALL for the migration account, read last,
# so that a stricter rule in another file cannot block RackWare (it must read /etc/fstab, or the target does not boot).
# This gives the account full root rights: get approval, and use --undo after the migration.
# The new file is tested with visudo before it is installed. Servers that are already right are not touched.
# Site settings: config.env in the main folder (see config.env.example). Environment variables win over the file.
HERE=$(cd "$(dirname "$0")" && pwd); CONF=${CONF:-$HERE/../config.env}; [ -f "$CONF" ] && . "$CONF"
T=${T:-$HERE/../survey-targets.csv}; SRC_USER=${SRC_USER:-migration}; PAR=${PAR:-10}; MODE=check
case $1 in --run) MODE=run; shift;; --undo) MODE=undo; shift;; -*) sed -n '2,9p' "$0"; exit 2;; esac
[ $# -gt 0 ] || { sed -n '2,9p' "$0"; exit 2; }
export MODE SRC_USER
one() {
  timeout 60 ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o LogLevel=ERROR "$SRC_USER@$3" "MODE=$MODE; A=$SRC_USER; "'
    F=/etc/sudoers.d/zz-rackware-umask; V=/usr/sbin/visudo
    st() { sudo -n true 2>/dev/null || { echo NO-SUDO; return; }
      u=$(sudo -n sh -c umask); for c in "cat /etc/fstab" "tail -1 /etc/fstab"; do sudo -n $c >/dev/null 2>&1 || { echo "BLOCKED umask=$u"; return; }; done
      [ "$u" = 0022 ] && echo "READY umask=$u" || echo "UMASK umask=$u"; }
    a=$(st); b=$a
    # also renew our own file when it is there without the NOPASSWD: ALL line
    if [ $MODE = run ] && [ "${a%% *}" = READY ] && sudo -n ls $F >/dev/null 2>&1 && ! sudo -n grep -q "NOPASSWD: ALL" $F; then a="OLD-FILE $a"; fi
    if [ $MODE = run ]; then case $a in BLOCKED*|UMASK*|OLD-FILE*)
        t=$(mktemp); printf "%s\n" "Defaults:$A umask=0022,umask_override" "$A ALL=(ALL) NOPASSWD: ALL" > $t
        if sudo -n $V -cf $t >/dev/null 2>&1; then sudo -n install -o root -g root -m 440 $t $F; b=$(st); else b="FILE-REJECTED nothing changed"; fi; rm -f $t;; esac
    elif [ $MODE = undo ]; then sudo -n rm -f $F; b=$(st); fi
    [ "$MODE" = check ] && echo "$a" || echo "$a -> $b"' 2>/dev/null | tail -1 | { read -r r; printf '%-3s %-30s %s\n' "$1" "$2" "${r:-NO-LOGIN}"; }
}
export -f one
for x in "$@"; do tr -d '\r' < "$T" | awk -F, -v x="$x" '$1 !~ /^#/ && $1 != "wave" && ($1 == x || $2 == x) {print $1, $2, $3}'; done | sort -u |
  xargs -P "$PAR" -L 1 bash -c 'one "$0" "$1" "$2"' | sort | tee "/tmp/fix-sudo-$MODE.txt"
echo "--- totals"; sed -E 's/^.* -> //; s/^[^ ]+ +[^ ]+ +//' "/tmp/fix-sudo-$MODE.txt" | sort | uniq -c
