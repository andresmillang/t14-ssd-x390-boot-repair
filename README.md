# T14 SSD → X390 boot repair runbook

**Written:** 2026-07-15 · **Inspected on:** WINPC-29900 (disk attached via USB as `/dev/sdm`)
**Goal:** make the Ubuntu 24.04 NVMe SSD from the dead ThinkPad T14 Gen 2i boot in a ThinkPad X390, repaired from a live USB.

---

## What happened (context)

The installation itself is healthy — the last journal entry (2026-07-12) shows a normal boot in the T14 that stopped mid-startup when the hardware died. The problem was introduced **after** removal: when the disk was imported on WINPC-29900 (which has its own `ubuntu-vg`), the volume group was renamed and re-UUID'd (`vgimportclone`-style) to avoid a clash:

| | Original (what configs expect) | On disk now |
|---|---|---|
| VG name | `ubuntu-vg` | `oldsys` |
| VG UUID | `VCcsGT-gC5D-cVOU-h3Ae-EiBz-RDY2-gQBU1A` | `0d6CkH-6ciG-Rd2G-Iunp-CXer-VvGv-3Pk3vL` |
| Root LV device | `/dev/mapper/ubuntu--vg-ubuntu--lv` | `/dev/mapper/oldsys-ubuntu--lv` |

Two things are therefore broken:

1. **GRUB kernel cmdline** — `root=/dev/mapper/ubuntu--vg-ubuntu--lv` no longer exists → initramfs drops to BusyBox. (Boot blocker.)
2. **`/etc/fstab` root entry** — points at `dm-uuid-LVM-VCcsGTgC…` (the *old* VG UUID), which can never come back even after a rename. Must be switched to the filesystem UUID.

Everything else checked out: ESP intact (shim/grub + `EFI/BOOT` fallback), kernels 6.8.0-124/-111 with good initrds (lvm, nvme, e1000e included), fstab entries for /boot and /boot/efi correct, no broken packages, no NVIDIA/DKMS boot dependencies, Intel→Intel hardware, iwlwifi-9000 firmware present for the X390's Wireless-AC 9560, Secure Boot was disabled on the T14.

## Key identifiers (verified 2026-07-14)

| Thing | Value |
|---|---|
| Root filesystem UUID (ext4, on the LV — rename-proof) | `e97d94a9-7e2d-43f3-91ce-464bf86427f7` |
| /boot partition UUID (ext4, partition 2) | `bd44b289-5258-43d6-8d42-25fb757bf765` |
| ESP UUID (vfat, partition 1) | `6E19-8BAE` |
| LV name | `ubuntu-lv` (100 GiB of a 473.9 GiB PV on partition 3) |
| Broken fstab `/` device path | `/dev/disk/by-id/dm-uuid-LVM-VCcsGTgC5DcVOUh3AeEiBzRDY2gQBU1ALTljsvdY9jmcjNRJq69iQ3zXMCkzOaIM` |

In the X390 the SSD will appear as `/dev/nvme0n1` with partitions `p1` (ESP), `p2` (/boot), `p3` (LVM PV). Adjust device names below if `lsblk` shows otherwise.

---

## What you need

- The SSD physically installed in the X390.
- An Ubuntu live USB (22.04/24.04 desktop "Try Ubuntu", or server live — anything with `lvm2`).
- X390 firmware set to **UEFI-only** boot. Secure Boot can stay off (matches how the T14 ran; also lets the v4l2loopback DKMS module load).

## Automated repair script

`~/claudedocs/fix-t14-ssd-boot.sh` automates Steps 1-5 below with safety guards
(verifies the disk by VG UUID, refuses to run when booted from the SSD itself,
refuses to create a duplicate `ubuntu-vg` name, idempotent). Get it into the
live session (second USB stick, `scp` from WINPC over LAN, or copy-paste from
the artifact page), then:

```bash
sudo bash fix-t14-ssd-boot.sh
```

The manual procedure below does exactly the same and remains the reference.

## Procedure (from the live USB)

Boot the live USB on the X390, open a terminal, become root:

```bash
sudo -i
```

### Step 1 — Confirm what you're looking at

```bash
lsblk -o NAME,SIZE,FSTYPE,UUID
vgs -o vg_name,vg_uuid
lvs
```

Expected: `nvme0n1` with 3 partitions; a VG named `oldsys` with UUID `0d6CkH-6ciG-Rd2G-Iunp-CXer-VvGv-3Pk3vL`; one LV `ubuntu-lv`.
**Stop here if the VG is already named `ubuntu-vg`** — then only Step 3 (fstab) is needed.

### Step 2 — Filesystem check (recommended)

The disk's last two sessions ended in unclean shutdowns (the T14 died mid-boot), so run a forced check while nothing is mounted:

```bash
vgchange -ay oldsys
e2fsck -f /dev/mapper/oldsys-ubuntu--lv   # root
e2fsck -f /dev/nvme0n1p2                  # /boot
fsck.fat -v -n /dev/nvme0n1p1             # ESP, read-only check
```

Answer `y` to any repair prompts on the ext4 volumes. If `fsck.fat -n` reports problems, rerun it with `-a` to fix.

### Step 3 — Fix the fstab root entry

```bash
mount /dev/mapper/oldsys-ubuntu--lv /mnt
cp /mnt/etc/fstab /mnt/etc/fstab.bak-2026-07-15
sed -i 's|^/dev/disk/by-id/dm-uuid-LVM-VCcsGTgC[^ ]*|UUID=e97d94a9-7e2d-43f3-91ce-464bf86427f7|' /mnt/etc/fstab
grep -n ' / ' /mnt/etc/fstab
```

The grep must show exactly:

```
UUID=e97d94a9-7e2d-43f3-91ce-464bf86427f7 / ext4 defaults 0 1
```

Leave the `/boot`, `/boot/efi`, and `/swap.img` lines untouched — they're already correct.

```bash
umount /mnt
```

### Step 4 — Rename the VG back

```bash
vgchange -an oldsys
vgrename oldsys ubuntu-vg
vgchange -ay ubuntu-vg
ls -l /dev/mapper/ubuntu--vg-ubuntu--lv   # must exist now
```

This single rename makes the existing GRUB config, the curtin udev rule, and every other reference correct again. **No `update-grub`, no `grub-install`, no initramfs rebuild is needed.**

### Step 5 — Optional sanity check of GRUB

```bash
mount /dev/mapper/ubuntu--vg-ubuntu--lv /mnt
mount /dev/nvme0n1p2 /mnt/boot
grep -m2 'root=/dev/mapper' /mnt/boot/grub/grub.cfg
umount /mnt/boot /mnt
vgchange -an ubuntu-vg
```

Expected: lines containing `root=/dev/mapper/ubuntu--vg-ubuntu--lv` — which now matches the real device.

### Step 6 — Reboot

```bash
reboot
```

Remove the live USB when prompted.

---

## First boot on the X390 — what to expect

- **Boot entry:** even with no "ubuntu" NVRAM entry, the firmware boots the fallback loader `EFI/BOOT/BOOTX64.EFI`, and `fbx64.efi` recreates the "ubuntu" entry from `BOOTX64.CSV` automatically (the machine may reboot once while doing so). If nothing happens, press **F12** and pick the NVMe drive.
- **Slow first boot:** the install autostarts a large docker fleet, ollama, tailscaled, etc. Give it a few minutes.
- **Hostname** is `t14_thinkpad` — rename later if you care (`hostnamectl set-hostname …`).
- **Network:** the T14 used `enp0s31f6` (Ethernet) and `wlp0s20f3` (Wi-Fi); the X390's Intel NICs sit at the same PCI addresses and should get identical names. If networking doesn't come up, check for MAC pinning:
  ```bash
  sudo cat /etc/netplan/50-cloud-init.yaml
  ```
  If it contains a `match: macaddress:` for the old NICs, update or remove it, then `sudo netplan apply`. Worst case is also a ~2-minute `systemd-networkd-wait-online` delay — harmless.
- **Secure Boot:** the shim → signed GRUB → signed kernel chain works with SB on or off, but the unsigned `v4l2loopback` DKMS module only loads with SB **off** (its MOK signature from the T14 doesn't travel in firmware).
- **Disk space:** root LV is 93% full (~7 GB free). Not urgent, but worth pruning docker images soon.

## If it still drops to `(initramfs)` BusyBox

Something in Steps 3–4 didn't take. Two rescues:

**A. One-shot GRUB edit** — at the GRUB menu (hold `Shift`/`Esc` during boot if hidden), press `e`, find the `linux` line, and change `root=/dev/mapper/ubuntu--vg-ubuntu--lv` to whatever `ls /dev/mapper/` shows in the BusyBox shell (probably `…oldsys-ubuntu--lv` if the rename didn't happen). `Ctrl-X` to boot, then redo Step 4 from the running system.

**B. From the BusyBox shell directly:**

```
vgchange -ay
ls /dev/mapper/
```

then `exit` after mounting, or reboot to the live USB and redo the procedure.

## Rollback

- fstab: restore `/mnt/etc/fstab.bak-2026-07-15`.
- VG name: `vgrename ubuntu-vg oldsys` reverses Step 4 exactly.
- Nothing else on the disk is modified by this procedure.

## Warning — reattaching to WINPC-29900

After the rename, the disk again carries a VG named `ubuntu-vg` — the **same name** as WINPC-29900's own root VG. Don't attach it to that machine casually: LVM tolerates duplicate names but commands become ambiguous. If you must, address the VGs by UUID (`vgs -o vg_name,vg_uuid`) or rename one first.
