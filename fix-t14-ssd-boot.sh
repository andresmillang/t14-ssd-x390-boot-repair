#!/usr/bin/env bash
#
# fix-t14-ssd-boot.sh — make the T14's Ubuntu 24.04 NVMe SSD bootable in the X390.
#
# WHAT IT FIXES (introduced when the disk was imported on WINPC-29900):
#   1. /etc/fstab "/" entry points at a dm-uuid path for a VG UUID that no
#      longer exists  -> rewritten to the root filesystem UUID (rename-proof).
#   2. Volume group was renamed ubuntu-vg -> oldsys (with a new VG UUID),
#      breaking GRUB's root=/dev/mapper/ubuntu--vg-ubuntu--lv
#      -> renamed back to ubuntu-vg.
#
# HOW TO RUN: boot an Ubuntu live USB on the X390 ("Try Ubuntu"), open a
# terminal, then:   sudo bash fix-t14-ssd-boot.sh
# It is safe to re-run; completed steps are skipped. Nothing else on the
# disk is modified. A pre-edit copy of fstab is kept as /etc/fstab.bak-*.
#
# Runbook + background: ~/claudedocs/t14-ssd-x390-boot-repair.md
# (also https://claude.ai/code/artifact/b669b5e5-dd3b-44d7-a8c1-293fe180fc05)

set -u

# ---- identifiers verified during the 2026-07-14 inspection -----------------
ROOT_FS_UUID="e97d94a9-7e2d-43f3-91ce-464bf86427f7"   # ext4 on the root LV
BOOT_UUID="bd44b289-5258-43d6-8d42-25fb757bf765"      # /boot partition (ext4)
ESP_UUID="6E19-8BAE"                                  # EFI System Partition
VG_UUID="0d6CkH-6ciG-Rd2G-Iunp-CXer-VvGv-3Pk3vL"      # VG UUID after import
VG_UUID_NODASH="0d6CkH6ciGRd2GIunpCXerVvGv3Pk3vL"     # same, as matched by scripts
LV_NAME="ubuntu-lv"
TARGET_VG="ubuntu-vg"
BROKEN_FSTAB_PREFIX="/dev/disk/by-id/dm-uuid-LVM-VCcsGTgC"
# -----------------------------------------------------------------------------

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root:  sudo bash $0"
command -v vgs >/dev/null || die "lvm2 tools not found (apt install lvm2 in the live session)"

# ---- guard: never run from the installed system itself ---------------------
running_root_uuid="$(blkid -s UUID -o value "$(findmnt -n -o SOURCE /)" 2>/dev/null || true)"
if [ "$running_root_uuid" = "$ROOT_FS_UUID" ]; then
    die "you are booted FROM this SSD. Run this from a live USB instead."
fi

# ---- locate the VG by UUID (name may be oldsys or already ubuntu-vg) -------
log "Scanning for the target volume group"
vgscan --quiet >/dev/null 2>&1
cur_vg=""
while read -r name uuid; do
    if [ "$(printf '%s' "$uuid" | tr -d -- '-')" = "$VG_UUID_NODASH" ]; then
        cur_vg="$name"
    fi
done < <(vgs --noheadings -o vg_name,vg_uuid | awk '{print $1, $2}')
[ -n "$cur_vg" ] || die "no VG with UUID $VG_UUID_NODASH found. Is the SSD installed/detected? (check: lsblk, vgs -o vg_name,vg_uuid)"
info "found VG '$cur_vg' (UUID matches the T14 disk)"

# ---- guard: another ubuntu-vg present (e.g. running on WINPC-29900) --------
if [ "$cur_vg" != "$TARGET_VG" ]; then
    dup="$(vgs --noheadings -o vg_name,vg_uuid | awk -v n="$TARGET_VG" '$1==n{print $2}')"
    if [ -n "$dup" ] && [ "${FORCE_DUPLICATE:-0}" != "1" ]; then
        die "a different VG already named '$TARGET_VG' exists on this machine (UUID $dup).
Renaming would create a duplicate name. Run this from a live USB on the X390,
or re-run with FORCE_DUPLICATE=1 and detach the disk immediately afterwards."
    fi
fi

# ---- confirm ----------------------------------------------------------------
echo
echo "This will, on the T14 SSD only:"
echo "  1. force-fsck the root LV, /boot, and the ESP"
echo "  2. fix the '/' line in /etc/fstab (backup kept)"
[ "$cur_vg" != "$TARGET_VG" ] && echo "  3. rename VG '$cur_vg' -> '$TARGET_VG'"
if [ "${ASSUME_YES:-0}" != "1" ]; then
    read -r -p "Proceed? [y/N] " ans
    case "$ans" in y|Y|yes|YES) ;; *) echo "Aborted, nothing changed."; exit 0;; esac
fi

# ---- activate and unmount anything auto-mounted -----------------------------
log "Activating VG '$cur_vg'"
vgchange -ay "$cur_vg" >/dev/null || die "vgchange -ay $cur_vg failed"
lv_dev="/dev/$cur_vg/$LV_NAME"
[ -e "$lv_dev" ] || die "expected LV $lv_dev not found (lvs to inspect)"

boot_dev="$(readlink -f "/dev/disk/by-uuid/$BOOT_UUID" 2>/dev/null || true)"
esp_dev="$(readlink -f "/dev/disk/by-uuid/$ESP_UUID"  2>/dev/null || true)"
[ -b "${boot_dev:-/nonexistent}" ] || die "/boot partition (UUID $BOOT_UUID) not found"
[ -b "${esp_dev:-/nonexistent}" ]  || die "ESP (UUID $ESP_UUID) not found"
info "root LV: $lv_dev   /boot: $boot_dev   ESP: $esp_dev"

for dev in "$lv_dev" "$boot_dev" "$esp_dev"; do
    while mp="$(findmnt -n -o TARGET --source "$dev" 2>/dev/null | head -1)" && [ -n "$mp" ]; do
        info "unmounting $dev from $mp (auto-mounted)"
        umount "$mp" || die "could not unmount $dev from $mp"
    done
done

# ---- step 1: filesystem checks ----------------------------------------------
log "fsck: root LV (forced)"
e2fsck -f -y "$lv_dev"; rc=$?
[ "$rc" -le 2 ] || die "e2fsck on root LV returned $rc — inspect manually before continuing"

log "fsck: /boot (forced)"
e2fsck -f -y "$boot_dev"; rc=$?
[ "$rc" -le 2 ] || die "e2fsck on /boot returned $rc — inspect manually before continuing"

log "fsck: ESP"
fsck.fat -a "$esp_dev" || info "fsck.fat reported issues; ESP files were verified intact on 2026-07-14, continuing"

# ---- step 2: fix fstab -------------------------------------------------------
log "Fixing /etc/fstab root entry"
mnt="$(mktemp -d /tmp/t14root.XXXXXX)"
mount "$lv_dev" "$mnt" || die "could not mount $lv_dev"
trap 'umount "$mnt" 2>/dev/null; rmdir "$mnt" 2>/dev/null' EXIT

fstab="$mnt/etc/fstab"
[ -f "$fstab" ] || die "$fstab not found — wrong volume?"

if grep -q "^UUID=$ROOT_FS_UUID[[:space:]]\+/[[:space:]]" "$fstab"; then
    info "fstab already fixed — skipping"
elif grep -q "^$BROKEN_FSTAB_PREFIX" "$fstab"; then
    cp -a "$fstab" "$fstab.bak-$(date +%Y%m%d-%H%M%S)"
    sed -i "s|^${BROKEN_FSTAB_PREFIX}[^ ]*|UUID=${ROOT_FS_UUID}|" "$fstab"
    grep -q "^UUID=$ROOT_FS_UUID[[:space:]]\+/[[:space:]]" "$fstab" \
        || die "fstab edit did not verify — restore from $fstab.bak-* and fix by hand"
    info "root line now: $(grep "^UUID=$ROOT_FS_UUID" "$fstab")"
else
    die "fstab '/' line matches neither the known-broken path nor the fixed form:
$(grep -n '[[:space:]]/[[:space:]]' "$fstab")
Fix it manually (see runbook), then re-run."
fi

umount "$mnt"; rmdir "$mnt"; trap - EXIT

# ---- step 3: rename the VG back ----------------------------------------------
if [ "$cur_vg" = "$TARGET_VG" ]; then
    log "VG already named $TARGET_VG — skipping rename"
else
    log "Renaming VG '$cur_vg' -> '$TARGET_VG'"
    vgchange -an "$cur_vg" >/dev/null || die "could not deactivate $cur_vg"
    vgrename "$VG_UUID" "$TARGET_VG" || die "vgrename failed"
fi

vgchange -ay "$TARGET_VG" >/dev/null || die "could not activate $TARGET_VG"
mapper="/dev/mapper/${TARGET_VG//-/--}-${LV_NAME//-/--}"
[ -e "$mapper" ] || die "$mapper missing after rename — inspect with lvs/dmsetup"
info "$mapper exists — matches GRUB's root= parameter"

# ---- step 4: sanity-check grub.cfg -------------------------------------------
log "Sanity check: GRUB config on /boot"
mnt="$(mktemp -d /tmp/t14boot.XXXXXX)"
mount -o ro "$boot_dev" "$mnt"
if grep -q "root=$mapper" "$mnt/grub/grub.cfg"; then
    info "grub.cfg boots root=$mapper — OK"
else
    info "WARNING: grub.cfg does not reference $mapper — inspect $mnt/grub/grub.cfg"
fi
umount "$mnt"; rmdir "$mnt"

vgchange -an "$TARGET_VG" >/dev/null 2>&1

log "DONE. Remove the live USB and reboot — the SSD should boot on its own."
info "If the firmware doesn't pick it up, press F12 and choose the NVMe drive."
