#!/system/bin/sh
# Shared upgrade-compatibility detection and classification helper.
# Classifies module/backend upgrades into:
#   fresh_install       - no previously installed module found
#   same_backend_minor  - module updated, backend pin/kpimg version unchanged
#   backend_upgrade     - new backend (kpimg/kptools/core pin) with compatible ABI
#   abi_incompatible    - major/minor ABI mismatch or incompatible kernel config

read_prop_value() {
    local key="$1"
    local file="$2"
    [ -f "$file" ] || return 0
    sed -n "s/^${key}=//p" "$file" | head -n 1 | tr -d '\r'
}

read_provenance_sha() {
    local file="$1"
    [ -f "$file" ] || return 0
    sed -n 's/^KPIMG\/source SHA:[[:space:]]*\([0-9a-fA-F]\{7,40\}\).*/\1/p' "$file" | head -n 1 | tr -d '\r'
}

read_kpimg_field() {
    local kpimg_file="$1"
    local field="$2"
    local kptools_bin="${3:-kptools}"
    [ -s "$kpimg_file" ] || return 0
    "$kptools_bin" -l -k "$kpimg_file" 2>/dev/null | sed -n "s/^${field}=//p" | head -n 1 | tr -d '\r'
}

read_kernel_field() {
    local kernel_file="$1"
    local field="$2"
    local kptools_bin="${3:-kptools}"
    [ -s "$kernel_file" ] || return 0
    "$kptools_bin" -i "$kernel_file" -l 2>/dev/null | sed -n "s/^${field}=//p" | head -n 1 | tr -d '\r'
}

hex_to_ver() {
    local raw="$1"
    local dec major minor patch
    [ -n "$raw" ] || { echo ""; return 0; }
    case "$raw" in
        0x*|0X*) dec=$(printf '%d' "$raw" 2>/dev/null) || { echo ""; return 0; } ;;
        [0-9]*.[0-9]*.[0-9]*) echo "$raw"; return 0 ;;
        *) dec=$(printf '%d' "0x$raw" 2>/dev/null) || { echo ""; return 0; } ;;
    esac
    major=$(( (dec >> 16) & 255 ))
    minor=$(( (dec >> 8) & 255 ))
    patch=$(( dec & 255 ))
    echo "${major}.${minor}.${patch}"
}

ver_major_minor() {
    local v="$1"
    [ -n "$v" ] || { echo ""; return 0; }
    echo "$v" | awk -F. '{ if (NF >= 2) print $1 "." $2; else print "" }'
}

# classify_upgrade <has_old_mod> <old_pin> <new_pin> <old_kpver> <new_kpver> <kernel_patched> <kernel_kpver> <kernel_config_kpm>
# Prints one of: fresh_install | same_backend_minor | backend_upgrade | abi_incompatible
classify_upgrade() {
    local has_old_mod="$1"
    local old_pin="$2"
    local new_pin="$3"
    local old_kpver="$4"
    local new_kpver="$5"
    local kernel_patched="$6"
    local kernel_kpver="$7"
    local kernel_config_kpm="$8"

    if [ "$kernel_config_kpm" = "y" ]; then
        echo "abi_incompatible"
        return 0
    fi

    local new_mm old_mm kern_mm
    new_mm=$(ver_major_minor "$new_kpver")
    old_mm=$(ver_major_minor "$old_kpver")
    kern_mm=$(ver_major_minor "$kernel_kpver")

    if [ -n "$new_mm" ] && [ "$kernel_patched" = "true" ] && [ -n "$kern_mm" ] && [ "$kern_mm" != "$new_mm" ]; then
        echo "abi_incompatible"
        return 0
    fi

    if [ -n "$new_mm" ] && [ "$has_old_mod" = "true" ] && [ -n "$old_mm" ] && [ "$old_mm" != "$new_mm" ]; then
        echo "abi_incompatible"
        return 0
    fi

    if [ "$has_old_mod" != "true" ]; then
        if [ "$kernel_patched" = "true" ] && [ -n "$kernel_kpver" ] && [ -n "$new_kpver" ] && [ "$kernel_kpver" != "$new_kpver" ]; then
            echo "backend_upgrade"
        else
            echo "fresh_install"
        fi
        return 0
    fi

    # Existing module installed: compare backend pin and kpimg version
    local pin_changed="false"
    local kp_changed="false"
    if [ -n "$old_pin" ] && [ -n "$new_pin" ] && [ "$old_pin" != "$new_pin" ]; then
        pin_changed="true"
    fi
    if [ -n "$old_kpver" ] && [ -n "$new_kpver" ] && [ "$old_kpver" != "$new_kpver" ]; then
        kp_changed="true"
    fi
    if [ "$kernel_patched" = "true" ] && [ -n "$kernel_kpver" ] && [ -n "$new_kpver" ] && [ "$kernel_kpver" != "$new_kpver" ]; then
        kp_changed="true"
    fi

    if [ "$pin_changed" = "true" ] || [ "$kp_changed" = "true" ]; then
        echo "backend_upgrade"
    else
        echo "same_backend_minor"
    fi
}

write_upgrade_state() {
    local state_file="$1"
    local tmp_file="${state_file}.tmp"
    mkdir -p "$(dirname "$state_file")" || return 1
    cat > "$tmp_file" <<STATE_EOF
status=$UPGRADE_STATUS
old_mod_ver=$OLD_MOD_VER
old_mod_code=$OLD_MOD_CODE
new_mod_ver=$NEW_MOD_VER
new_mod_code=$NEW_MOD_CODE
old_pin=$OLD_PIN
new_pin=$NEW_PIN
old_backend_ver=$OLD_KPVER
new_backend_ver=$NEW_KPVER
old_compile_time=$OLD_KP_TIME
new_compile_time=$NEW_KP_TIME
kernel_patched=$KERNEL_PATCHED
kernel_kpver=$KERNEL_KPVER
need_repatch=$NEED_REPATCH
need_reboot=$NEED_REBOOT
abi_compat=$ABI_COMPAT
checked_at=$CHECKED_AT
STATE_EOF
    mv -f "$tmp_file" "$state_file"
}
