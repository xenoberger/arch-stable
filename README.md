# Stable Arch: LUKS + btrfs + snapper + GRUB

An encrypted Arch install where a bad update is undone from the boot menu.

**Assumes** x86_64, UEFI, one disk, Secure Boot off. Commands run as root. Checked against
upstream docs and Arch packages on 2026-12-24, but not run end to end: **rehearse it in a VM first.**

- [1. How it works](#1-how-it-works)
- [2. Install](#2-install)
- [3. Snapshots](#3-snapshots)
- [4. Rehearse a rollback](#4-rehearse-a-rollback)
- [5. Roll back](#5-roll-back)
- [6. Update routine](#6-update-routine)
- [7. When something breaks](#7-when-something-breaks)
- [8. Backups](#8-backups)
- [9. Traps](#9-traps)
- [10. Fix an existing install](#10-fix-an-existing-install)
- [Sources](#sources)

## 1. How it works

| Piece | Job |
|---|---|
| LUKS2 | Encrypts everything except the ESP, including `/boot` |
| btrfs subvolumes | Separate what rolls back from what doesn't |
| `snapper` | Creates, lists and prunes snapshots |
| `snap-pac` | Takes a snapshot before and after each pacman transaction |
| `grub-btrfs` | Lists snapshots in the GRUB menu; `grub-btrfsd` keeps the list current |
| `sd-volatile` | Puts a temporary writable layer over a read-only snapshot |
| `linux-lts` | Fallback kernel, for when the default `linux` is the problem |

**The rule everything depends on: `/boot` lives inside `@`, and the ESP is mounted at `/efi`.**
A snapshot then holds the kernel, its initramfs and its modules together. With the ESP on
`/boot`, a rollback restores old modules under a new kernel, and the system may not boot.

| Subvolume | Mount | Why separate |
|---|---|---|
| `@` | `/` | This is what you roll back |
| `@home` | `/home` | Your files survive a rollback |
| `@snapshots` | `/.snapshots` | Snapshots survive replacing `@` |
| `@log` | `/var/log` | Logs of the broken boot survive |
| `@pkg` | `/var/cache/pacman/pkg` | Large; needed for downgrades |
| `@swap` | `/swap` | An active swapfile blocks snapshots of its subvolume |

Don't split off all of `/var`: `/var/lib/pacman` has to roll back with `/`.

## 2. Install

Boot the Arch ISO and run `bash`: the ISO's default zsh may reject pasted `#` comments.

**Get online.** Ethernet connects by itself. For Wi-Fi, the ISO uses `iwctl`:

```bash
iwctl device list                       # find the name, usually wlan0
iwctl station wlan0 scan
iwctl station wlan0 get-networks        # empty? wait a few seconds and repeat
iwctl station wlan0 connect "<SSID>"    # asks for the passphrase
ping -c 3 ping.archlinux.org
```

If the device is listed as powered off, run `rfkill unblock wlan` and start again. The address
and DNS are set automatically.

### 2.1 Partition

> **This erases the disk.** Check the name with `lsblk` first.

```bash
DISK=/dev/nvme0n1      # SATA: /dev/sda
ESP=${DISK}p1          # SATA: ${DISK}1
ROOT=${DISK}p2         # SATA: ${DISK}2

sgdisk --zap-all "$DISK"
sgdisk -n1:0:+2G -t1:ef00 -n2:0:0 -t2:8309 "$DISK"
mkfs.fat -F32 "$ESP"
```

### 2.2 Encryption

```bash
cryptsetup luksFormat --type luks2 --pbkdf pbkdf2 "$ROOT"
cryptsetup open "$ROOT" root
FS=/dev/mapper/root
```

GRUB 2.14+ also reads argon2id, but PBKDF2 has the longer track record there. It is weaker
against offline guessing, so use a long passphrase. GRUB asks for it with a US keyboard layout.

### 2.3 Filesystem

```bash
mkfs.btrfs -L arch "$FS"
mount "$FS" /mnt
for sv in @ @home @snapshots @log @pkg @swap; do btrfs subvolume create "/mnt/$sv"; done
umount /mnt

O=noatime,compress=zstd:1
mount -o "$O,subvol=@" "$FS" /mnt
mount --mkdir -o "$O,subvol=@home" "$FS" /mnt/home
mount --mkdir -o "$O,subvol=@snapshots" "$FS" /mnt/.snapshots
mount --mkdir -o "$O,subvol=@log" "$FS" /mnt/var/log
mount --mkdir -o "$O,subvol=@pkg" "$FS" /mnt/var/cache/pacman/pkg
mount --mkdir -o "noatime,subvol=@swap" "$FS" /mnt/swap
mount --mkdir -o umask=0077 "$ESP" /mnt/efi

btrfs filesystem mkswapfile --size 8g --uuid clear /mnt/swap/swapfile
swapon /mnt/swap/swapfile
```

### 2.4 Base system

Use `amd-ucode` or `intel-ucode` to match your CPU.

```bash
pacstrap -K /mnt base linux linux-lts linux-firmware amd-ucode mkinitcpio \
  btrfs-progs dosfstools grub efibootmgr grub-btrfs inotify-tools \
  networkmanager sudo nano man-db pacman-contrib arch-install-scripts

genfstab -U /mnt >> /mnt/etc/fstab
sed -i -E 's/,?subvolid=[0-9]+//' /mnt/etc/fstab    # IDs change on rollback, names don't
cat /mnt/etc/fstab
```

Check that fstab has no `subvolid=`, `/` has `subvol=/@`, the ESP is on `/efi`, and swap is listed.

### 2.5 Configure

```bash
arch-chroot /mnt

ln -sf /usr/share/zoneinfo/Region/City /etc/localtime    # yours
hwclock --systohc
sed -i 's/^#en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen && locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf
echo 'KEYMAP=us' > /etc/vconsole.conf
echo 'myhost' > /etc/hostname

passwd
useradd -m -G wheel me && passwd me
EDITOR=nano visudo                                       # uncomment the %wheel line
```

### 2.6 Initramfs

In `/etc/mkinitcpio.conf`:

```bash
HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck sd-volatile)
```

- `sd-encrypt` unlocks LUKS. It must come after `block` and before `filesystems`. **Without it,
  the system can't boot.**
- `sd-volatile` makes read-only snapshots bootable.

GRUB and the initramfs each unlock the disk. To avoid typing the passphrase twice, embed a key. It
sits on the encrypted disk, so it's only readable once that is unlocked:

```bash
install -d -m 700 /etc/cryptsetup-keys.d
(umask 077; head -c 2048 /dev/urandom > /etc/cryptsetup-keys.d/root.key)
cryptsetup luksAddKey --pbkdf pbkdf2 /dev/nvme0n1p2 /etc/cryptsetup-keys.d/root.key

# in /etc/mkinitcpio.conf
FILES=(/etc/cryptsetup-keys.d/root.key)
```

Then:

```bash
mkinitcpio -P
ls -l /boot        # initramfs images should be -rw-------
```

### 2.7 GRUB

In `/etc/default/grub`:

```bash
GRUB_DEFAULT=0
GRUB_TOP_LEVEL="/boot/vmlinuz-linux"    # without this, GRUB may put linux-lts first

# UUID from: blkid -s UUID -o value /dev/nvme0n1p2
GRUB_ENABLE_CRYPTODISK=y
GRUB_CMDLINE_LINUX="rd.luks.name=<UUID>=root"
```

Leave `GRUB_SAVEDEFAULT` off (see [Traps](#9-traps)).

In `/etc/default/grub-btrfs/config`, so read-only snapshots boot properly:

```bash
GRUB_BTRFS_SNAPSHOT_KERNEL_PARAMETERS="systemd.volatile=overlay systemd.mask=systemd-remount-fs.service"
```

The mask skips a service that would try to apply fstab's btrfs options to the overlay and show a
harmless `[FAILED]`. Normal boots still run it.

Then:

```bash
grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB
grub-mkconfig -o /boot/grub/grub.cfg
systemctl enable NetworkManager systemd-timesyncd
exit
```

Back in the ISO:

```bash
swapoff /mnt/swap/swapfile
umount -R /mnt
reboot
```

## 3. Snapshots

The ISO's Wi-Fi connection isn't carried over. After the first boot, connect again with
NetworkManager, which remembers the network from then on:

```bash
nmcli device wifi list
nmcli --ask device wifi connect "<SSID>"    # asks for the passphrase; nmtui is the menu version
```

Then set up snapper. `create-config` insists on making its own `/.snapshots`, so move yours aside,
then swap it back:

```bash
pacman -Syu snapper

umount /.snapshots && rmdir /.snapshots
snapper -c root create-config /
btrfs subvolume delete /.snapshots
mkdir /.snapshots && mount /.snapshots && chmod 750 /.snapshots

findmnt /.snapshots                  # must show subvol=/@snapshots

snapper -c root set-config TIMELINE_CREATE=no NUMBER_LIMIT=20 NUMBER_LIMIT_IMPORTANT=10
```

`TIMELINE_CREATE=no` keeps hourly snapshots off even if `snapper-timeline.timer` is enabled later:
they use a lot of space, and `snap-pac` already covers updates. A limit of 20 is about 10 transactions.

Install the pacman hooks and mark kernel updates as important, so they're kept longer:

```bash
pacman -S snap-pac
cat >> /etc/snap-pac.ini <<'INI'

[root]
important_packages = ["linux", "linux-lts", "grub", "systemd"]
INI

systemctl enable --now grub-btrfsd snapper-cleanup.timer btrfs-scrub@-.timer paccache.timer
snapper -c root create --description "clean install" --userdata important=yes
grub-mkconfig -o /boot/grub/grub.cfg
```

If `/etc/snap-pac.ini` already has an active `[root]` section, edit that one instead.

### 3.1 Keep GRUB in step

Upgrading the `grub` package doesn't update the copy on the ESP. This hook does:

```bash
cat > /usr/local/bin/grub-refresh <<'SH'
#!/bin/sh
set -eu
mountpoint -q /efi || { echo "grub-refresh: /efi is not mounted" >&2; exit 1; }
grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB
grub-mkconfig -o /boot/grub/grub.cfg
SH
chmod 755 /usr/local/bin/grub-refresh

mkdir -p /etc/pacman.d/hooks
cat > /etc/pacman.d/hooks/zy-grub-refresh.hook <<'HOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = grub

[Action]
Description = Reinstalling GRUB to the ESP...
When = PostTransaction
Exec = /usr/local/bin/grub-refresh
HOOK
```

The `zy-` prefix makes it run just before snap-pac's `zz-` post snapshot.
**If it reports an error, fix that before rebooting.**

### 3.2 Install the rollback script

Copy `snapshot-rollback.sh`, which sits next to this guide, to the machine and install it:

```bash
install -Dm755 snapshot-rollback.sh /opt/bin/snapshot-rollback.sh
/opt/bin/snapshot-rollback.sh --help
snapper -c root create --description "with rollback script" --userdata important=yes
```

`/opt/bin` is part of `@`, so **only snapshots taken after this step contain the script**. `/opt/bin`
isn't on `PATH` by default, so use the full path.

### 3.3 Optional: KDE Plasma

Skip this for a server or another desktop. Installed now, it is one pacman transaction with a
snapshot before it, so it can be rolled back like any update.

```bash
pacman -S plasma-meta konsole dolphin pipewire-pulse
systemctl enable plasmalogin
reboot
```

- `plasma-meta` has no terminal or file manager, so `konsole` and `dolphin` are named here.
- `pipewire-pulse` is the sound server the volume applet needs. If pacman asks for a font,
  `noto-fonts` is a safe choice.
- `plasmalogin` is Plasma Login Manager, which replaced SDDM in `plasma-meta`. Enable only one
  display manager.
- Log in as your normal user, not root. Wi-Fi networks saved with `nmcli` show up in Plasma's
  network applet.

If the login screen doesn't appear, press Ctrl+Alt+F3 for a console, or boot the **pre** snapshot of
this transaction from GRUB.

### 3.4 Optional: Plymouth boot splash

This only changes how booting looks, and it adds one more thing that can fail (see
[Traps](#9-traps)). GRUB still asks for the passphrase in its own text prompt, before Plymouth starts.
The key embedded in [2.6](#26-initramfs) means there is no second prompt.

```bash
pacman -S plymouth
```

In `/etc/mkinitcpio.conf`, add `plymouth` after `systemd` and before `sd-encrypt`:

```bash
HOOKS=(base systemd plymouth autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck sd-volatile)
```

In `/etc/default/grub`, add `splash` to what is already there:

```bash
GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3 quiet splash"
```

In `/etc/default/grub-btrfs/config`, turn it off for snapshots, which otherwise inherit `splash`. A
Plymouth problem then can't block a recovery boot:

```bash
GRUB_BTRFS_SNAPSHOT_KERNEL_PARAMETERS="systemd.volatile=overlay systemd.mask=systemd-remount-fs.service plymouth.enable=0"
```

Then:

```bash
mkinitcpio -P
grub-mkconfig -o /boot/grub/grub.cfg
reboot
```

The default theme, `bgrt`, shows the firmware's logo and needs no setup. Once it boots well, take a
snapshot:

```bash
snapper -c root create --description "with plymouth" --userdata important=yes
```

**To remove it**, take `plymouth` out of `HOOKS` and `splash` out of `/etc/default/grub`, run the
`mkinitcpio` and `grub-mkconfig` commands again, and only then `pacman -Rns plymouth`. In the other
order, `HOOKS` names a hook that no longer exists.

## 4. Rehearse a rollback

An untested rollback is a guess. Do this before you rely on the machine.

1. Install something harmless: `pacman -S cowsay`.
2. Run `snapper -c root list` and note the **pre** snapshot number of that transaction.
3. Reboot, open the snapshots submenu in GRUB and boot that snapshot.
4. Check it:

   ```bash
   findmnt /                           # an overlay
   ls -d "/usr/lib/modules/$(uname -r)"    # must exist
   pacman -Q cowsay                    # must say "not found"
   systemctl --failed                  # should list nothing
   ```

5. Do the full rollback with the script in [section 5](#5-roll-back), reboot normally, and check again.
   `findmnt /` should now show `subvol=/@`.
6. After your first real kernel update, boot the snapshot from before it and repeat the
   `modules` check. That is the case that matters most.

## 5. Roll back

Booting a snapshot is only a preview: changes to `/` vanish on reboot, and pacman shouldn't be used
there. `/home` is the real one. A rollback also takes `/var/lib` back, including databases and
containers, so dump anything newer that you need first.

### 5.1 With the script

Boot a good snapshot from the GRUB menu, check that it works, then run:

```bash
sudo /opt/bin/snapshot-rollback.sh
```

It shows the snapshot's number, date, description and kernel, then asks you to type `YES` **twice**.
Anything else cancels, and nothing is changed. It also lists the subvolumes nested in `@`.
`var/lib/machines` and `var/lib/portables` are expected: systemd creates them, and they're empty
unless you use nspawn or portable services. After you confirm, it:

1. Copies the booted snapshot to a new, writable subvolume and removes the stale pacman lock.
2. Renames the current `@` to `@broken-<date>-<time>` and puts the new one in its place.
3. Reinstalls GRUB and rebuilds its menu.

If a step fails, it puts the old `@` and GRUB back. It never reboots, and never deletes the old root
or any snapshot. When it says `Done`, reboot.

It refuses to run if:

- you aren't booted into a snapshot, or aren't root
- `/.snapshots` or `/efi` isn't mounted
- the snapshot has no kernel, or no modules for the running one
- the snapshot's fstab doesn't mount `/` from `subvol=/@`, or uses `subvolid=` for it

**If the snapshot is older than the script,** run the copy in the current `@`:

```bash
sudo mount --mkdir -o subvolid=5 /dev/mapper/root /run/top
sudo /run/top/@/opt/bin/snapshot-rollback.sh
```

The restored `@` is older than the script, so install it again afterwards
([3.2](#32-install-the-rollback-script)).

> The script has not been tested. Try it in a VM first, as part of [section 4](#4-rehearse-a-rollback).

### 5.2 By hand

Use this if no snapshot boots. If the script refused, fix what it named first: these steps skip its
checks. Boot a good snapshot, or the Arch ISO (there, first run
`cryptsetup open /dev/nvme0n1p2 root`), then:

```bash
FS=/dev/mapper/root
ESP=/dev/nvme0n1p1

mount --mkdir -o subvolid=5 "$FS" /mnt/top
grep -H -E '<(date|description)>' /mnt/top/@snapshots/*/info.xml
N=42                                 # the snapshot to restore
ls "/mnt/top/@snapshots/$N/snapshot" # must list a root filesystem

mv -T /mnt/top/@ "/mnt/top/@broken-$(date +%Y%m%d-%H%M%S)"
btrfs subvolume snapshot "/mnt/top/@snapshots/$N/snapshot" /mnt/top/@
rm -f /mnt/top/@/var/lib/pacman/db.lck    # snap-pac snapshots include pacman's lock

# match GRUB on the ESP to the restored system
mount --mkdir -o subvol=@ "$FS" /mnt/new
mount -o subvol=@snapshots "$FS" /mnt/new/.snapshots
mount "$ESP" /mnt/new/efi
arch-chroot /mnt/new grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB
arch-chroot /mnt/new grub-mkconfig -o /boot/grub/grub.cfg

umount -R /mnt/new /mnt/top
reboot
```

The new subvolume must be called `@`, because GRUB and fstab look for that name.

### 5.3 Clean up

Once you're happy with the result, remove the old root. **This can't be undone:**

```bash
mount --mkdir -o subvolid=5 /dev/mapper/root /mnt/top
btrfs subvolume list /mnt/top | grep '@broken'         # check for nested data you still want
btrfs subvolume delete --recursive /mnt/top/@broken-<date>-<time>
umount /mnt/top
```

**After a rollback, the next `pacman -Syu` brings the bad update back.** Find the cause first.

## 6. Update routine

Weekly is a good rhythm. Long gaps make updates riskier.

1. Read <https://archlinux.org/news/> for manual steps.
2. Run `pacman -Syu` and **read the output**, especially errors from hooks.
3. Run `yay -Sua` as your normal user to update AUR packages ([6.1](#61-aur-packages-with-yay)).
4. Run `pacdiff` and merge the `.pacnew` files.
5. Reboot if the kernel, systemd, GPU driver or glibc changed. After a kernel upgrade, the
   running kernel's modules are gone, so newly plugged hardware may not work until you do.

Don't update right before you need the machine.

**Monthly:**

```bash
systemctl --failed
journalctl -b -p err
btrfs scrub status /
btrfs device stats /           # every counter should be 0
btrfs filesystem usage /       # not df, which misleads on btrfs
pacman -Qdtq                   # orphans; review before removing
```

**Rules**

- Never `pacman -Sy <pkg>`: that is a partial upgrade.
- Use `IgnorePkg` for days, not months.
- With DKMS modules (NVIDIA, ZFS, VirtualBox), install both `linux-headers` and
  `linux-lts-headers`, or the LTS kernel loses the driver.

### 6.1 AUR packages with yay

yay builds AUR packages, then installs them with pacman. The snap-pac hooks therefore run as usual,
and AUR packages roll back with everything else.

Install it as your normal user:

```bash
sudo pacman -S --needed git base-devel rebuild-detector
git clone https://aur.archlinux.org/yay.git
cd yay && makepkg -si
```

| Task | Command |
|---|---|
| Install | `yay -S <pkg>` |
| Update AUR packages only | `yay -Sua` |
| Update everything | `yay` (same as `yay -Syu`) |
| Update `-git` packages too | `yay -Sua --devel` |
| Find packages broken by new libraries | `checkrebuild` |
| Rebuild one | `yay -S --rebuild <pkg>` |
| List AUR packages | `pacman -Qm` |

- **Never run `sudo yay`.** It asks for sudo itself when it needs to install.
- **Read the PKGBUILD diff before building.** Anyone can publish to the AUR, and rolling back `/`
  doesn't undo what a malicious package did to `/home`.
- **Update repo packages first**, then the AUR, as in the routine above. If something breaks, you
  know which half did it.
- **One yay run can make several snapshot pairs**, one per pacman transaction. To undo the whole
  run, restore the **pre** snapshot of the first. Many AUR updates also reach `NUMBER_LIMIT` sooner.
- **Don't use the AUR for the boot chain:** kernel, GRUB, systemd, mkinitcpio, cryptsetup.

**If yay stops working** with a missing `libalpm.so` error after a pacman upgrade, it needs a rebuild.
Repeat the `git clone` and `makepkg -si` steps in a fresh directory.

**Downgrade an AUR package** from yay's build cache, if the old file is still there:

```bash
ls ~/.cache/yay/<pkg>/*.pkg.tar.zst
sudo pacman -U ~/.cache/yay/<pkg>/<old-version>.pkg.tar.zst
```

**After a rollback**, yay's cache in `/home` stays as it was:

- To skip a bad version for now, use `yay -Sua --ignore <pkg>`.
- `--devel` may think a rolled-back `-git` package is current. Fix it with `yay -S --rebuild <pkg>`.

## 7. When something breaks

Start with the smallest fix:

| Problem | Try |
|---|---|
| Hardware or boot trouble after a kernel update | Boot `linux-lts` from GRUB's "Advanced options" menu |
| Black screen after the Plymouth splash | In GRUB press `e`, add `plymouth.enable=0` to the end of the `linux` line and press Ctrl+X. If that helps, [remove Plymouth](#34-optional-plymouth-boot-splash) |
| `Failed to start Remount Root and Kernel File Systems` when booting a snapshot | Harmless. Boot normally, add the `systemd.mask=` parameter from [2.7](#27-grub) and run `grub-mkconfig -o /boot/grub/grub.cfg`. This fixes existing snapshots too |
| One package misbehaves | `pacman -U /var/cache/pacman/pkg/<old-version>.pkg.tar.zst` |
| The package isn't in the cache | [Arch Linux Archive](https://archive.archlinux.org/) |
| One config file is wrong | Copy it from `/.snapshots/<N>/snapshot/etc/...` |
| The update broke many things | [Roll back](#5-roll-back) |
| GRUB doesn't appear, or drops to a rescue prompt | Boot the ISO, `cryptsetup open` the disk, set `FS=/dev/mapper/root` and `ESP`, run 2.3 from the `O=` line through the `/mnt/efi` mount, `arch-chroot /mnt`, run `grub-refresh` |
| Disk full | `snapper -c root list`, then `snapper -c root delete <N>-<M>` |

To see what an update changed, use `snapper -c root status <pre>..<post>` and
`/var/log/pacman.log`.

## 8. Backups

**Snapshots are not backups.** They're on the same disk, so they die with it. `/home` isn't
snapshotted here at all.

Back up to another disk or machine, for example with restic:

```bash
pacman -S restic
restic -r /run/media/backup/repo init          # once; store the password elsewhere
pacman -Qqe > /etc/pkglist.txt                 # packages you installed
restic -r /run/media/backup/repo backup /home /etc /root /usr/local
restic -r /run/media/backup/repo check
```

Dump databases with their own tools (`pg_dump`, `mysqldump`) rather than copying live files.
Restore a file now and then to prove the backup works.

Also save the LUKS header off the machine. If it's damaged, the data is lost:

```bash
cryptsetup luksHeaderBackup /dev/nvme0n1p2 --header-backup-file luks-header.img
```

## 9. Traps

**Boot**

| Trap | Result | Avoid it |
|---|---|---|
| ESP mounted at `/boot` | Old modules under a new kernel after rollback | ESP at `/efi` |
| `grub` upgraded without `grub-install` | GRUB may fail to start | Hook in 3.1 |
| `grub-btrfs-overlayfs` with `systemd` hooks | The overlay never works | Use `sd-volatile` |
| Snapshots from before `sd-volatile` | They have the old initramfs, so boot read-only | Take a new one after changing hooks |
| `GRUB_SAVEDEFAULT` with `/boot` on btrfs | "sparse file not allowed"; GRUB can't save its state on LUKS | Leave it off |
| Expecting a fallback initramfs | New installs no longer build one | Keep `linux-lts` |
| Plymouth hangs when it should quit | It keeps the GPU, and the login screen stays black | Leave it out, or boot with `plymouth.enable=0` |

**Rollback**

| Trap | Result | Avoid it |
|---|---|---|
| `snapper rollback` with this layout | It can report success while you still boot the old `@` | Section 5 |
| `subvolid=` in fstab | Mount fails after a rollback | Use only `subvol=` |
| Leftover `db.lck` | pacman says the database is locked | Delete it in the restored `@` |
| Changing the LUKS passphrase or keys | Not rolled back; old snapshots hold the old embedded key | Keep the passphrase current |
| Newer app data in `/home` | An older app may not read it | Back up `/home` |

**Storage**

| Trap | Result | Avoid it |
|---|---|---|
| Nested subvolumes in `@`, such as systemd's `var/lib/machines` and `var/lib/portables` | Missing from snapshots, left in `@broken-*` | Check for them before deleting it |
| `snapper-cleanup.timer` not enabled | Limits never apply and the disk fills | Section 3 |
| Big files deleted but still in snapshots | No space is freed | Delete old snapshots |
| btrfs quotas (qgroups) | Can be slow with many snapshots | Leave them off |
| `locate` indexing `/.snapshots` | Slow, with duplicate results | Add `.snapshots` to `PRUNENAMES` in `/etc/updatedb.conf` |

## 10. Fix an existing install

For a system already on LUKS and btrfs with root in `@`, but with the ESP on `/boot`. **Back up first and
have an Arch ISO ready.**

GRUB will now unlock the disk to reach `/boot`, so first set `GRUB_ENABLE_CRYPTODISK=y` in
`/etc/default/grub`. Then check the key slot with `cryptsetup luksDump /dev/nvme0n1p2`. If it uses
argon2id, GRUB 2.14+ should read it. To use PBKDF2 instead, back up the header (section 8), then run
`cryptsetup luksConvertKey --pbkdf pbkdf2 /dev/nvme0n1p2`.

```bash
findmnt /                            # must show subvol=/@
findmnt /boot                        # must be the vfat ESP

cp -a /boot /boot.new
rm -rf /boot.new/EFI
umount /boot
cp -a /boot.new/. /boot/             # now inside @

mkdir -p /efi
nano /etc/fstab                      # change the ESP's mount point from /boot to /efi
systemctl daemon-reload
mount /efi && findmnt /efi

mkinitcpio -P
grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB
grub-mkconfig -o /boot/grub/grub.cfg
```

Reboot. Once it works, delete `/boot.new` and the old kernels, initramfs images and `grub/`
directory from `/efi`, leaving `/efi/EFI`. Then follow 2.6 and 2.7 for the overlay and the
embedded key, and sections 3 and 4. Snapshots from before the move have no kernel in them, so don't rely on those.

**Can't move the ESP?** Copy `/boot` into `@` around each transaction:

```bash
pacman -S rsync
mkdir -p /etc/pacman.d/hooks
cat > /etc/pacman.d/hooks/04-bootbackup.hook <<'HOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = usr/lib/modules/*/vmlinuz

[Action]
Depends = rsync
Description = Backing up /boot before the transaction...
When = PreTransaction
Exec = /usr/bin/rsync -a --delete /boot/ /.bootbackup/
AbortOnFail
HOOK

sed -e 's/before the/after the/' -e 's/PreTransaction/PostTransaction/' -e '/AbortOnFail/d' \
  /etc/pacman.d/hooks/04-bootbackup.hook > /etc/pacman.d/hooks/zy-bootbackup.hook
```

After restoring `@`, and before rebooting, copy its `.bootbackup/` back onto the ESP. Booting
snapshots from GRUB remains unreliable in this setup.

### Timeshift instead of snapper

It works with the same `/boot` rule and needs subvolumes named `@` and `@home`. Run
`systemctl edit --full grub-btrfsd` and replace `/.snapshots` with `--timeshift-auto`. Snapshots before
each update need `timeshift-autosnap` from the AUR.

## Sources

The ArchWiki was read through search excerpts, since it blocks automated fetches. Check it for changes.

- ArchWiki: [Installation guide](https://wiki.archlinux.org/title/Installation_guide),
  [Snapper](https://wiki.archlinux.org/title/Snapper),
  [GRUB](https://wiki.archlinux.org/title/GRUB),
  [GRUB tips](https://wiki.archlinux.org/title/GRUB/Tips_and_tricks),
  [Encrypting an entire system](https://wiki.archlinux.org/title/Dm-crypt/Encrypting_an_entire_system)
- grub-btrfs: [README](https://github.com/Antynea/grub-btrfs),
  [systemd hooks and `sd-volatile`, #199](https://github.com/Antynea/grub-btrfs/issues/199)
- [mkinitcpio v40 announcement](https://lists.archlinux.org/archives/list/arch-dev-public@lists.archlinux.org/thread/S2G5NU4YD7OL7TIGLN4GCV2T6F4RUPBJ/)
- [snap-pac manual](https://man.archlinux.org/man/snap-pac.8.en) and
  [snapper's default config](https://raw.githubusercontent.com/openSUSE/snapper/master/data/default-config)
- btrfs: [subvolumes](https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html),
  [swapfiles](https://btrfs.readthedocs.io/en/latest/Swapfile.html)
- Arch packages: [plasma-meta](https://archlinux.org/packages/extra/any/plasma-meta/),
  [plasma-login-manager](https://archlinux.org/packages/extra/x86_64/plasma-login-manager/)
- Plymouth: [ArchWiki](https://wiki.archlinux.org/title/Plymouth),
  [package](https://archlinux.org/packages/extra/x86_64/plymouth/),
  [KDE bug 525843, the black login screen](https://www.mail-archive.com/kde-bugs-dist@kde.org/msg1211469.html)
- yay: [README](https://github.com/Jguer/yay) and [manual](https://github.com/Jguer/yay/blob/next/doc/yay.8)
- [GRUB environment block](https://www.gnu.org/software/grub/manual/grub/html_node/Environment-block.html)
- [Forum: the ESP-on-`/boot` failure](https://bbs.archlinux.org/viewtopic.php?id=286308)
