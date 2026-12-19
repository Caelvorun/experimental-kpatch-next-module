#!/system/bin/sh
#######################################################################################
# APatch Boot Image Patcher
# Imported from https://github.com/bmax121/APatch/blob/main/app/src/main/assets/boot_patch.sh
#######################################################################################
#
# Usage: boot_patch.sh <superkey> <bootimage> [ARGS_PASS_TO_KPTOOLS]
#
# This script should be placed in a directory with the following files:
#
# File name          Type          Description
#
# boot_patch.sh      script        A script to patch boot image for APatch.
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

if kptools -i kernel -f | grep -q "CONFIG_KPM=y"; then
	echo "! Patcher has Aborted."
	echo "! Detected built-in KPM (CONFIG_KPM=y)."
	echo "! KPatch-Next is not compatible alongside built-in KPM."
	exit 1
fi

if ! kptools -i kernel -f | grep -q "^CONFIG_KALLSYMS=y"; then
    echo "! Patcher has Aborted."
    echo "! CONFIG_KALLSYMS is required."
    exit 1
fi

if ! kptools -i kernel -f | grep -q "^CONFIG_KALLSYMS_ALL=y"; then
    echo "! Warning: CONFIG_KALLSYMS_ALL not enabled"
fi

if [  $(kptools -i kernel -l | grep patched=false) ]; then
	echo "- Backing boot.img "
  cp "$BOOTIMAGE" "ori.img" >/dev/null 2>&1
fi

mv kernel kernel.ori

echo "- Patching kernel"

set -x
kptools -p -i kernel.ori -k kpimg -o kernel "$@"
patch_rc=$?
set +x

if [ $patch_rc -ne 0 ]; then
  ori_size=$(wc -c < kernel.ori 2>/dev/null | tr -d '[:space:]')
  ori_hdr_size=$(read_arm64_image_size kernel.ori 2>/dev/null)
  >&2 echo "! Patch kernel error: $patch_rc (kernel.ori actual=${ori_size} bytes, header image_size=${ori_hdr_size} bytes)"
  exit 1
fi

echo "- Repacking boot image"
magiskboot repack "$BOOTIMAGE" >/dev/null 2>&1
repack_rc=$?

if [ $repack_rc -ne 0 ]; then
  >&2 echo "! Repack error: $repack_rc"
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
      save_image_to_storage "new-boot.img"
      exit 1
    fi
  fi

  echo "- Successfully Flashed!"
else
  save_image_to_storage "new-boot.img"
  echo "- Successfully Patched!"
fi
