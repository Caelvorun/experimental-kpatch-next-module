MODDIR="/data/adb/modules/KPatch-Next"
KPNDIR="/data/adb/kp-next"

# Conflict with APatch
if [ "$APATCH" ]; then
    abort "! APatch is unsupported"
fi

# We only support arm64
if [ "$ARCH" != "arm64" ]; then
    abort "! Only arm64 is supported"
fi

set_perm_recursive "$MODPATH/bin" 0 2000 0755 0755

mkdir -p "$KPNDIR"

# try get package_config from APatch
if [ -f "/data/adb/ap/package_config" ] && [ ! -f "$KPNDIR/package_config" ]; then
    cp "/data/adb/ap/package_config" "$KPNDIR/package_config"
fi

# Installation preflight: validate the *staged* payload before KSU/SukiSU
# commits it during reboot. Never hot-copy new WebUI / executables into
# the currently active (old) module: that produces mismatched versions and
# can make the UI appear updated while module.prop and tools remain old.
for required in module.prop webroot/index.html bin/kpatch bin/kptools bin/kpimg patch/upgrade_check.sh; do
    [ -s "$MODPATH/$required" ] || abort "! Missing staged file: $required"
done
grep -qx 'id=KPatch-Next' "$MODPATH/module.prop" ||
    abort "! This is not a KPatch-Next module package"

# Load shared upgrade-compatibility helper
. "$MODPATH/patch/upgrade_check.sh"

# Read staged package metadata
NEW_MOD_VER=$(read_prop_value "version" "$MODPATH/module.prop")
NEW_MOD_CODE=$(read_prop_value "versionCode" "$MODPATH/module.prop")
NEW_PIN=$(read_provenance_sha "$MODPATH/BUILD-PROVENANCE.txt")
NEW_KPVER_RAW=$(read_kpimg_field "$MODPATH/bin/kpimg" "version" "$MODPATH/bin/kptools")
NEW_KPVER=$(hex_to_ver "$NEW_KPVER_RAW")
NEW_KP_TIME=$(read_kpimg_field "$MODPATH/bin/kpimg" "compile_time" "$MODPATH/bin/kptools")

if [ -z "$NEW_KPVER" ]; then
    abort "! Failed to parse staged bin/kpimg; keeping existing module intact"
fi

# Detect already-installed module metadata (if any)
HAS_OLD_MOD="false"
OLD_MOD_VER=""
OLD_MOD_CODE=""
OLD_PIN=""
OLD_KPVER=""
OLD_KP_TIME=""
if [ -f "$MODDIR/module.prop" ]; then
    HAS_OLD_MOD="true"
    OLD_MOD_VER=$(read_prop_value "version" "$MODDIR/module.prop")
    OLD_MOD_CODE=$(read_prop_value "versionCode" "$MODDIR/module.prop")
    OLD_PIN=$(read_provenance_sha "$MODDIR/BUILD-PROVENANCE.txt")
    if [ -x "$MODDIR/bin/kptools" ] && [ -s "$MODDIR/bin/kpimg" ]; then
        OLD_KPVER_RAW=$(read_kpimg_field "$MODDIR/bin/kpimg" "version" "$MODDIR/bin/kptools")
        OLD_KPVER=$(hex_to_ver "$OLD_KPVER_RAW")
        OLD_KP_TIME=$(read_kpimg_field "$MODDIR/bin/kpimg" "compile_time" "$MODDIR/bin/kptools")
    elif [ -x "$MODPATH/bin/kptools" ] && [ -s "$MODDIR/bin/kpimg" ]; then
        OLD_KPVER_RAW=$(read_kpimg_field "$MODDIR/bin/kpimg" "version" "$MODPATH/bin/kptools")
        OLD_KPVER=$(hex_to_ver "$OLD_KPVER_RAW")
        OLD_KP_TIME=$(read_kpimg_field "$MODDIR/bin/kpimg" "compile_time" "$MODPATH/bin/kptools")
    fi
fi

# Detect currently running kernel patch status (best effort; non-fatal if inactive)
KERNEL_PATCHED="false"
KERNEL_KPVER=""
ACTIVE_KPATCH=""
if [ -x "$MODDIR/bin/kpatch" ]; then
    ACTIVE_KPATCH="$MODDIR/bin/kpatch"
elif [ -x "$MODPATH/bin/kpatch" ]; then
    ACTIVE_KPATCH="$MODPATH/bin/kpatch"
fi
if [ -n "$ACTIVE_KPATCH" ]; then
    if [ -n "$($ACTIVE_KPATCH hello 2>/dev/null)" ]; then
        KERNEL_PATCHED="true"
        KERNEL_KPVER_RAW=$($ACTIVE_KPATCH kpver 2>/dev/null | head -n 1 | tr -d '[:space:]')
        KERNEL_KPVER=$(hex_to_ver "$KERNEL_KPVER_RAW")
    fi
fi

# Classify upgrade scenario (inspired by APatch HomeCardState / Version checks)
UPGRADE_STATUS=$(classify_upgrade "$HAS_OLD_MOD" "$OLD_PIN" "$NEW_PIN" "$OLD_KPVER" "$NEW_KPVER" "$KERNEL_PATCHED" "$KERNEL_KPVER" "n")
CHECKED_AT=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo "unknown")

NEED_REPATCH="false"
NEED_REBOOT="true"
ABI_COMPAT="compatible"
case "$UPGRADE_STATUS" in
    fresh_install)
        NEED_REPATCH="true"
        ABI_COMPAT="unknown"
        ;;
    same_backend_minor)
        if [ "$KERNEL_PATCHED" = "true" ] && [ -n "$KERNEL_KPVER" ] && [ "$KERNEL_KPVER" = "$NEW_KPVER" ]; then
            NEED_REPATCH="false"
        elif [ "$KERNEL_PATCHED" != "true" ]; then
            NEED_REPATCH="true"
        fi
        ABI_COMPAT="compatible"
        ;;
    backend_upgrade)
        NEED_REPATCH="true"
        ABI_COMPAT="minor_upgrade_check_kpm"
        ;;
    abi_incompatible)
        NEED_REPATCH="true"
        ABI_COMPAT="incompatible"
        ;;
esac

# Preserve old module metadata snapshot for audit/rollback before reboot commits update
if [ "$HAS_OLD_MOD" = "true" ]; then
    cp -f "$MODDIR/module.prop" "$KPNDIR/old_module.prop.bak" 2>/dev/null || true
fi

# Persist pending upgrade state for status.sh and WebUI
if ! write_upgrade_state "$KPNDIR/upgrade_state"; then
    ui_print "! Warning: failed to write $KPNDIR/upgrade_state"
fi

ui_print "- Staged KPatch Next EXP: ${NEW_MOD_VER} (code ${NEW_MOD_CODE})"
ui_print "- Staged backend: kpimg ${NEW_KPVER} (${NEW_KP_TIME:-unknown}), pin ${NEW_PIN:-unknown}"
if [ "$HAS_OLD_MOD" = "true" ]; then
    ui_print "- Installed module: ${OLD_MOD_VER:-unknown} (code ${OLD_MOD_CODE:-unknown}), kpimg ${OLD_KPVER:-unknown}, pin ${OLD_PIN:-unknown}"
fi
if [ "$KERNEL_PATCHED" = "true" ]; then
    ui_print "- Running kernel: patched (kpver ${KERNEL_KPVER:-unknown})"
else
    ui_print "- Running kernel: inactive / not patched"
fi

ui_print "- Upgrade class: ${UPGRADE_STATUS}"
case "$UPGRADE_STATUS" in
    fresh_install)
        ui_print "- 全新安装：重启后请打开 WebUI 修补 boot.img 并再次重启生效。"
        ;;
    same_backend_minor)
        ui_print "- 同后端小更新：后端版本与内核一致，重启后模块更新生效（无需重刷 boot.img）。"
        ;;
    backend_upgrade)
        ui_print "- 检测到新后端（kpimg/kptools/core pin 变更）！"
        ui_print "- 重启后请打开 WebUI 重新修补 boot.img（boot_patch.sh 将先备份当前镜像并尝试还原后再用新后端修补），修补完成需再次重启生效。"
        ui_print "- 兼容性提示：若已加载/嵌入旧 KPM，请确认其 ABI（如 ABI 1）与新后端 ${NEW_KPVER} 兼容；如有异常请卸载旧 KPM 后重试。"
        ;;
    abi_incompatible)
        ui_print "! 警告：检测到后端 ABI 不兼容（主/次版本变化或内核冲突）！"
        ui_print "! 请勿直接混用旧后端与新模块；重启前建议保留原 boot.img 备份，重启后在 WebUI 重新修补并检查旧 KPM 兼容性。"
        ;;
esac
ui_print "- Update will activate after reboot; the active WebUI is left intact."
