#!/system/bin/sh
#######################################################################################
# APatch Boot Image Patcher
# Imported from https://github.com/bmax121/APatch/blob/main/app/src/main/assets/boot_patch.sh
#######################################################################################
#
# Usage: boot_patch.sh <bootimage> <flash_to_device> [ARGS_PASS_TO_KPTOOLS]
#
# This script should be placed in a directory with the following files:
#
# File name          Type          Description
#
# boot_patch.sh      script        A script to patch boot image for KPatch-Next.
#                  (this file)      The script will use files in its same
#                                  directory to complete the patching process.
# bootimg            binary        The target boot image
# kpimg              binary        KernelPatch core Image
# kptools            executable    The KernelPatch tools binary to inject kpimg to kernel Image
# magiskboot         executable    Magisk tool to unpack boot.img.
#
#######################################################################################

MODPATH=${0%/*}
ARCH=$(getprop ro.product.cpu.abi)

# Load utility functions
. "$MODPATH/util_functions.sh"
[ -f "$MODPATH/upgrade_check.sh" ] && . "$MODPATH/upgrade_check.sh"

is_arm64_image() {
  [ -f "$1" ] || return 1
  local sz magic
  sz=$(wc -c < "$1" 2>/dev/null | tr -d '[:space:]')
  [ -n "$sz" ] && [ "$sz" -ge 64 ] || return 1
  magic=$(dd if="$1" bs=1 skip=56 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
  [ "$magic" = "41524d64" ]
}

read_arm64_image_size() {
  local bytes val mult b
  bytes=$(dd if="$1" bs=1 skip=16 count=8 2>/dev/null | od -An -tu1 | tr -s '[:space:]' ' ')
  val=0
  mult=1
  for b in $bytes; do
    val=$((val + b * mult))
    mult=$((mult * 256))
  done
  echo "$val"
}

ensure_uncompressed_kernel() {
  local kfile="$1"
  local actual_size header_size dec_file dec_size

  dec_file="${kfile}.decompressed"

  if ! is_arm64_image "$kfile"; then
    echo "- Kernel is not a raw ARM64 Image, running magiskboot decompress"
    rm -f "$dec_file"
    if magiskboot decompress "$kfile" "$dec_file" >/dev/null 2>&1 && is_arm64_image "$dec_file"; then
      mv -f "$dec_file" "$kfile"
      echo "- Decompressed kernel image successfully"
    else
      rm -f "$dec_file"
      >&2 echo "! Kernel image is neither a raw ARM64 Image nor decompressible by magiskboot."
      >&2 echo "! Aborting before kptools to avoid misleading kallsyms token_table errors."
      exit 1
    fi
  fi

  actual_size=$(wc -c < "$kfile" 2>/dev/null | tr -d '[:space:]')
  header_size=$(read_arm64_image_size "$kfile")
  echo "- Kernel image size: actual=${actual_size} bytes, header image_size=${header_size} bytes"

  # On real ARM64 Images, .bss is not stored on disk, so actual_size is usually
  # slightly below header_size. If actual_size is less than half of header_size,
  # the extracted kernel is truncated or still compressed (e.g. AK3 LZ4 boot.img).
  if [ -n "$header_size" ] && [ "$header_size" -gt 0 ] && [ $((actual_size * 2)) -lt "$header_size" ]; then
    echo "- Extracted kernel looks truncated/compressed; retrying magiskboot decompress"
    rm -f "$dec_file"
    if magiskboot decompress "$kfile" "$dec_file" >/dev/null 2>&1 && is_arm64_image "$dec_file"; then
      dec_size=$(wc -c < "$dec_file" 2>/dev/null | tr -d '[:space:]')
      if [ "$dec_size" -gt "$actual_size" ]; then
        mv -f "$dec_file" "$kfile"
        actual_size="$dec_size"
        echo "- Decompressed kernel image size: actual=${actual_size} bytes, header image_size=${header_size} bytes"
      else
        rm -f "$dec_file"
      fi
    else
      rm -f "$dec_file"
    fi
  fi

  if [ -n "$header_size" ] && [ "$header_size" -gt 0 ] && [ $((actual_size * 2)) -lt "$header_size" ]; then
    >&2 echo "! Kernel image truncated: extracted kernel is ${actual_size} bytes, but ARM64 header image_size is ${header_size} bytes."
    >&2 echo "! Likely cause: boot.img kernel is compressed (e.g. LZ4 from AK3) and magiskboot did not decompress it."
    >&2 echo "! Aborting before kptools to avoid misleading kallsyms token_table errors."
    exit 1
  elif [ -n "$header_size" ] && [ "$header_size" -gt 0 ] && [ "$actual_size" -lt "$header_size" ]; then
    echo "- Note: kernel file is smaller than header image_size (normal if .bss is omitted)"
  fi
}

parse_kptools_field() {
  local out="$1"
  local key="$2"
  printf '%s\n' "$out" | sed -n "s/^${key}=//p" | head -n 1 | tr -d '\r'
}

has_preserve_extra_flag() {
  for arg in "$@"; do
    case "$arg" in
      -E|--embed-extra-name) return 0 ;;
    esac
  done
  return 1
}

BOOTIMAGE=$1
FLASH_TO_DEVICE=$2
shift 2

[ -e "$BOOTIMAGE" ] || { >&2 echo "! $BOOTIMAGE does not exist"; exit 1; }

# Check for dependencies
command -v magiskboot >/dev/null 2>&1 || { >&2 echo "! Command magiskboot not found"; exit 1; }
command -v kptools >/dev/null 2>&1 || { >&2 echo "! Command kptools not found"; exit 1; }

if [ ! -f kernel ]; then
  echo "- Unpacking boot image"
  magiskboot unpack "$BOOTIMAGE" >/dev/null 2>&1
  unpack_rc=$?
  if [ $unpack_rc -ne 0 ]; then
    >&2 echo "! Unpack error: $unpack_rc"
    exit 1
  fi
fi

ensure_uncompressed_kernel kernel

KCFG_OUT=$(kptools -i kernel -f 2>/dev/null)
if printf '%s\n' "$KCFG_OUT" | grep -q "CONFIG_KPM=y"; then
  >&2 echo "! Patcher has Aborted."
  >&2 echo "! Detected built-in KPM (CONFIG_KPM=y)."
  >&2 echo "! KPatch-Next is not compatible alongside built-in KPM."
  exit 1
fi

if ! printf '%s\n' "$KCFG_OUT" | grep -q "^CONFIG_KALLSYMS=y"; then
  >&2 echo "! Patcher has Aborted."
  >&2 echo "! CONFIG_KALLSYMS is required."
  exit 1
fi

if ! printf '%s\n' "$KCFG_OUT" | grep -q "^CONFIG_KALLSYMS_ALL=y"; then
  echo "! Warning: CONFIG_KALLSYMS_ALL not enabled"
fi

KERNEL_INFO_OUT=$(kptools -i kernel -l 2>/dev/null)
OLD_PATCHED=$(parse_kptools_field "$KERNEL_INFO_OUT" "patched")
OLD_KPVER_RAW=$(parse_kptools_field "$KERNEL_INFO_OUT" "version")
TARGET_BANNER=$(parse_kptools_field "$KERNEL_INFO_OUT" "banner")
NEW_KPINFO_OUT=$(kptools -l -k kpimg 2>/dev/null)
NEW_KPVER_RAW=$(parse_kptools_field "$NEW_KPINFO_OUT" "version")
OLD_KPVER="$OLD_KPVER_RAW"
NEW_KPVER="$NEW_KPVER_RAW"
if command -v hex_to_ver >/dev/null 2>&1; then
  [ -n "$OLD_KPVER_RAW" ] && OLD_KPVER=$(hex_to_ver "$OLD_KPVER_RAW")
  [ -n "$NEW_KPVER_RAW" ] && NEW_KPVER=$(hex_to_ver "$NEW_KPVER_RAW")
fi

BACKUP_DIR="${KPN_BACKUP_DIR:-/data/adb/kp-next/backup}"
UPGRADE_BACKUP=""
if [ "$OLD_PATCHED" = "false" ]; then
  echo "- Backing up clean boot.img"
  cp "$BOOTIMAGE" "ori.img" >/dev/null 2>&1
  if mkdir -p "$BACKUP_DIR" 2>/dev/null; then
    cp -f "$BOOTIMAGE" "$BACKUP_DIR/ori.img" >/dev/null 2>&1 || true
  fi
else
  echo "- Detected already-patched kernel (backend kpimg: ${OLD_KPVER:-unknown} -> ${NEW_KPVER:-unknown})"
  if mkdir -p "$BACKUP_DIR" 2>/dev/null; then
    UPGRADE_BACKUP="$BACKUP_DIR/boot_before_upgrade.img"
  else
    UPGRADE_BACKUP="boot_before_upgrade.img"
  fi
  if cp -f "$BOOTIMAGE" "$UPGRADE_BACKUP" 2>/dev/null; then
    echo "- Saved pre-upgrade boot backup to $UPGRADE_BACKUP"
  else
    >&2 echo "! Warning: failed to save pre-upgrade backup to $UPGRADE_BACKUP"
  fi
fi

# Safe migration path when kernel is already patched with an older backend:
# 1. If no -E (preserve embedded extra) flags are passed, restore the clean kernel first
#    (using kptools -u and verifying patched=false) before applying the new kpimg.
# 2. If -E flags are passed, rely on kptools' built-in parse_image_patch_info() which
#    restores header_backup/image_size and patches from ori_kimg_len while preserving extras.
if [ "$OLD_PATCHED" = "true" ]; then
  if has_preserve_extra_flag "$@"; then
    echo "- Embedded KPM preservation (-E) requested: using kptools in-place preset replacement"
    mv -f kernel kernel.ori
  else
    echo "- Restoring clean kernel before re-patching with new backend"
    rm -f kernel.unpatched
    kptools -u -i kernel -o kernel.unpatched
    unpatch_rc=$?
    if [ $unpatch_rc -ne 0 ] || [ ! -s kernel.unpatched ]; then
      >&2 echo "! Failed to unpatch existing kernel (rc=$unpatch_rc)."
      >&2 echo "! Aborting without flashing to prevent bricking; backup remains at: ${UPGRADE_BACKUP:-original partition}"
      rm -f kernel.unpatched
      exit 1
    fi
    ensure_uncompressed_kernel kernel.unpatched
    UNPATCHED_INFO=$(kptools -i kernel.unpatched -l 2>/dev/null)
    if [ "$(parse_kptools_field "$UNPATCHED_INFO" "patched")" != "false" ]; then
      >&2 echo "! Verification failed: unpatched kernel still reports patched=true."
      >&2 echo "! Aborting without flashing; backup remains at: ${UPGRADE_BACKUP:-original partition}"
      rm -f kernel.unpatched
      exit 1
    fi
    echo "- Clean kernel restored successfully; proceeding with new backend patch"
    mv -f kernel kernel.prev_patched
    mv -f kernel.unpatched kernel.ori
  fi
else
  mv -f kernel kernel.ori
fi

echo "- Patching kernel"

set -x
kptools -p -i kernel.ori -k kpimg -o kernel "$@"
patch_rc=$?
set +x

if [ $patch_rc -ne 0 ] || [ ! -s kernel ]; then
  ori_size=$(wc -c < kernel.ori 2>/dev/null | tr -d '[:space:]')
  ori_hdr_size=$(read_arm64_image_size kernel.ori 2>/dev/null)
  >&2 echo "! Patch kernel error: $patch_rc (kernel.ori actual=${ori_size} bytes, header image_size=${ori_hdr_size} bytes)"
  >&2 echo "! Rolling back working kernel; no changes were flashed to $BOOTIMAGE"
  [ -f kernel.prev_patched ] && mv -f kernel.prev_patched kernel || mv -f kernel.ori kernel
  exit 1
fi

# Post-patch verification gate before repack/flash
PATCHED_OUT_INFO=$(kptools -i kernel -l 2>/dev/null)
OUT_PATCHED=$(parse_kptools_field "$PATCHED_OUT_INFO" "patched")
OUT_KPVER_RAW=$(parse_kptools_field "$PATCHED_OUT_INFO" "version")
OUT_KPVER="$OUT_KPVER_RAW"
if command -v hex_to_ver >/dev/null 2>&1; then
  [ -n "$OUT_KPVER_RAW" ] && OUT_KPVER=$(hex_to_ver "$OUT_KPVER_RAW")
fi
if [ "$OUT_PATCHED" != "true" ]; then
  >&2 echo "! Post-patch verification failed: output kernel does not report patched=true"
  >&2 echo "! Aborting without flashing; backup remains at: ${UPGRADE_BACKUP:-original partition}"
  exit 1
fi
if [ -n "$NEW_KPVER_RAW" ] && [ -n "$OUT_KPVER_RAW" ] && [ "$OUT_KPVER_RAW" != "$NEW_KPVER_RAW" ]; then
  >&2 echo "! Post-patch verification failed: expected kpimg ${NEW_KPVER} (${NEW_KPVER_RAW}), got ${OUT_KPVER} (${OUT_KPVER_RAW})"
  >&2 echo "! Aborting without flashing; backup remains at: ${UPGRADE_BACKUP:-original partition}"
  exit 1
fi
echo "- Post-patch verification passed: patched=true, kpimg=${OUT_KPVER:-unknown}"

echo "- Repacking boot image"
magiskboot repack "$BOOTIMAGE" >/dev/null 2>&1
repack_rc=$?

if [ $repack_rc -ne 0 ]; then
  >&2 echo "! Repack error: $repack_rc"
  >&2 echo "! Aborting without flashing; backup remains at: ${UPGRADE_BACKUP:-original partition}"
  exit 1
fi

if [ "$FLASH_TO_DEVICE" = "true" ]; then
  # flash
  if [ -b "$BOOTIMAGE" ] || [ -c "$BOOTIMAGE" ] && [ -f "new-boot.img" ]; then
    echo "- Flashing new boot image"
    flash_image new-boot.img "$BOOTIMAGE"
    flash_rc=$?
    if [ $flash_rc -ne 0 ]; then
      >&2 echo "! Flash error: $flash_rc"
      >&2 echo "! Previous boot backup is at: ${UPGRADE_BACKUP:-original partition}"
      save_image_to_storage "new-boot.img"
      exit 1
    fi
  fi

  # Update upgrade_state so WebUI switches from re-patch needed to reboot needed
  STATE_FILE="${KPN_STATE_FILE:-/data/adb/kp-next/upgrade_state}"
  if [ -f "$STATE_FILE" ]; then
    sed -e 's/^need_repatch=.*/need_repatch=false/' -e 's/^need_reboot=.*/need_reboot=true/' "$STATE_FILE" > "${STATE_FILE}.tmp" 2>/dev/null && mv -f "${STATE_FILE}.tmp" "$STATE_FILE" 2>/dev/null || true
  fi

  echo "- Successfully Flashed! (backend: kpimg ${OUT_KPVER:-unknown})"
  echo "- Reboot required to activate the new backend."
  echo "- Compatibility note: verify older KPMs (ABI) after reboot; unload incompatible KPMs if any."
else
  save_image_to_storage "new-boot.img"
  echo "- Successfully Patched! (backend: kpimg ${OUT_KPVER:-unknown})"
  echo "- Flash the saved image and reboot to activate the new backend."
fi
