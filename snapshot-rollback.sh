#!/usr/bin/env bash
# /opt/bin/snapshot-rollback.sh
# Make the booted snapper snapshot the permanent root. See --help.
set -euo pipefail

ESP_DIR=/efi
BOOT_ID=GRUB
SELF=${0##*/}

usage() {
  cat <<HELP
Usage: $SELF [-h|--help]

Make the snapshot you are booted into the permanent root (@).

How to use it:
  1. Reboot and pick a snapshot from the GRUB menu.
  2. Check that the system works.
  3. Run this script as root.
  4. Type YES twice. Anything else cancels, and nothing is changed.
  5. Reboot.

What it does:
  - copies the booted snapshot to a new, writable @
  - keeps the current @ as @broken-<date>-<time>
  - removes the stale pacman lock from the new @
  - reinstalls GRUB and rebuilds its menu
  - puts the old @ and GRUB back if a step fails

What rolls back:   everything in @, including /etc, /boot and /var/lib
What does not:     /home, /var/log, the pacman package cache, LUKS keys

It never reboots, and never deletes the old root or a snapshot.

To delete the old root once you are happy with the new one (this can't be undone):
  mount --mkdir -o subvolid=5 <device> /mnt/top
  btrfs subvolume list /mnt/top | grep '@broken'    # nested data you still want?
  btrfs subvolume delete --recursive /mnt/top/@broken-<date>-<time>
  umount /mnt/top
The script prints these with the real device and name when it is done.

Expects: subvolumes @ and @snapshots, /boot inside @, the ESP at $ESP_DIR.
Exit codes: 0 done, 2 wrong usage, anything else cancelled or failed.
HELP
}

say() { printf '%s\n' "$*"; }
die() { printf '%s: %s\n' "$SELF" "$*" >&2; exit 1; }

case "${1-}" in
  '') ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

WORK='' TOP='' NEW='' STAGED='' OLD=''
SWAPPED=0 DONE=0

# Put the old root and GRUB back.
undo() {
  local ok=1
  say "Failed. Undoing..." >&2
  if [ "$SWAPPED" = 1 ]; then
    # Go by what is on disk: an interrupt can land between any two steps.
    if [ -e "$TOP/@" ] && [ ! -e "$STAGED" ]; then mv -T "$TOP/@" "$STAGED" || ok=0; fi
    if [ -n "$OLD" ] && [ -e "$OLD" ]; then mv -T "$OLD" "$TOP/@" || ok=0; fi
    if [ -d "$WORK/esp" ]; then cp -r "$WORK/esp/." "$ESP_DIR/EFI/$BOOT_ID/" || ok=0; fi
    sync
  fi
  if [ "$ok" = 1 ] && [ -e "$STAGED" ]; then
    btrfs subvolume delete "$STAGED" >/dev/null || say "Left behind: ${STAGED##*/}" >&2
  fi
  if [ "$ok" = 1 ]; then
    say "Undone: @ is as it was before." >&2
  else
    say "UNDO FAILED. Do not reboot. Check @ and @broken-* in the top-level subvolume." >&2
  fi
}

cleanup() {
  local rc=$?
  trap '' INT TERM HUP
  trap - EXIT
  set +e
  if [ -n "$NEW" ] && mountpoint -q "$NEW"; then umount -R "$NEW"; fi
  if [ "$DONE" = 0 ] && [ -n "$STAGED" ]; then undo; fi
  if [ -n "$TOP" ] && mountpoint -q "$TOP"; then umount "$TOP"; fi
  if [ -n "$WORK" ]; then
    rm -rf --one-file-system "$WORK/esp"
    rmdir "$NEW" "$TOP" "$WORK"    # rmdir, so a stuck mount is never deleted
  fi
  exit "$rc"
}

[ "$EUID" -eq 0 ] || die "run it as root"
[ -t 0 ] || die "run it in a terminal; the confirmation can't be piped in"
for c in arch-chroot awk btrfs findmnt mountpoint; do
  command -v "$c" >/dev/null || die "missing command: $c"
done

# grub-btrfs boots a snapshot with subvol=@snapshots/<N>/snapshot.
re='.*subvol="?/?@snapshots/([0-9]+)/snapshot"?([[:space:],]|$)'
[[ "$(cat /proc/cmdline)" =~ $re ]] ||
  die "not booted into a snapshot; pick one from the GRUB menu first"
N=${BASH_REMATCH[1]}

mountpoint -q /.snapshots || die "/.snapshots is not mounted"
[ "$(findmnt -no FSTYPE /.snapshots)" = btrfs ] || die "/.snapshots is not btrfs"
[ "$(findmnt -no FSROOT /.snapshots)" = /@snapshots ] || die "/.snapshots is not @snapshots"
mountpoint -q "$ESP_DIR" || die "the ESP is not mounted at $ESP_DIR"
FS=$(findmnt -nvo SOURCE /.snapshots)
ESP=$(findmnt -nvo SOURCE "$ESP_DIR")

trap cleanup EXIT
trap 'exit 130' INT TERM HUP
WORK=$(mktemp -d /run/snapshot-rollback.XXXXXX)
TOP=$WORK/top NEW=$WORK/new
mkdir "$TOP" "$NEW"
mount -o subvolid=5 "$FS" "$TOP"

SNAP=$TOP/@snapshots/$N/snapshot
INFO=$TOP/@snapshots/$N/info.xml
[ -d "$SNAP" ] || die "snapshot $N not found"
compgen -G "$SNAP/boot/vmlinuz-*" >/dev/null || die "snapshot $N has no kernel in /boot"
[ -d "$SNAP/usr/lib/modules/$(uname -r)" ] ||
  die "snapshot $N has no modules for the running kernel $(uname -r)"
rootopts=$(awk '$1 !~ /^#/ && $2 == "/" { print $4 }' "$SNAP/etc/fstab")
[[ ",$rootopts," =~ ,subvol=/?@, ]] || die "fstab in snapshot $N does not mount / from subvol=/@"
[[ "$rootopts" != *subvolid=* ]] || die "fstab in snapshot $N pins subvolid= for /; it would not boot"

field() { sed -n "s:.*<$1>\(.*\)</$1>.*:\1:p" "$INFO" 2>/dev/null | head -n 1; }
STAMP=$(date +%Y%m%d-%H%M%S)

say "Snapshot:     $N"
say "Taken (UTC):  $(field date)"
say "Description:  $(field description)"
say "Kernel:       $(uname -r)"
say "Filesystem:   $FS"
if [ -e "$TOP/@" ]; then
  say "Current @:    kept as @broken-$STAMP"
  nested=$(btrfs subvolume list -o "$TOP/@")
  if [ -n "$nested" ]; then
    say ""
    say "These nested subvolumes stay in the old root and will not be in the new one:"
    say "$nested"
  fi
else
  say "Current @:    missing; nothing to keep"
fi
say ""
say "/etc, /boot and /var/lib go back to this snapshot, including databases and containers."
say "/home does not change."
say ""

confirm() {
  local answer=''
  read -r -p "$1" answer || true
  [ "$answer" = YES ] || { say "Cancelled. Nothing was changed."; exit 1; }
}
confirm "Type YES to roll back to snapshot $N: "
confirm "Type YES again to confirm: "

# Prepare the new root completely before touching @.
if [ -d "$ESP_DIR/EFI/$BOOT_ID" ]; then cp -r "$ESP_DIR/EFI/$BOOT_ID" "$WORK/esp"; fi
STAGED=$TOP/@new-$STAMP
btrfs subvolume snapshot "$SNAP" "$STAGED"
rm -f "$STAGED/var/lib/pacman/db.lck"

SWAPPED=1
if [ -e "$TOP/@" ]; then
  OLD=$TOP/@broken-$STAMP
  mv -T "$TOP/@" "$OLD"
fi
mv -T "$STAGED" "$TOP/@"
sync

mount -o subvol=@ "$FS" "$NEW"
mount -o subvol=@snapshots "$FS" "$NEW/.snapshots"
mount "$ESP" "$NEW$ESP_DIR"
arch-chroot "$NEW" grub-install --target=x86_64-efi --efi-directory="$ESP_DIR" --bootloader-id="$BOOT_ID"
arch-chroot "$NEW" grub-mkconfig -o /boot/grub/grub.cfg
grep -Eq 'subvol=/?@([[:space:]]|$)' "$NEW/boot/grub/grub.cfg" ||
  die "the new grub.cfg does not boot @"
sync
DONE=1

say ""
say "Done. Snapshot $N is now @. Reboot to use it."
if [ -n "$OLD" ]; then
  cat <<EOF

The old root is kept as @broken-$STAMP.
To delete it once you are happy with the new one, run as root (this can't be undone):

  mount --mkdir -o subvolid=5 $FS /mnt/top
  btrfs subvolume list /mnt/top | grep '@broken-$STAMP'    # nested data you still want?
  btrfs subvolume delete --recursive /mnt/top/@broken-$STAMP
  umount /mnt/top
EOF
fi
