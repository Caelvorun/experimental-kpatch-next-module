#!/bin/sh

MODDIR="/data/adb/modules/KPatch-Next"
KPNDIR="/data/adb/kp-next"
PATH="$MODDIR/bin:$PATH"

PROP_FILE="$MODDIR/module.prop"
PROP_BAK="$PROP_FILE.bak"
STATE_FILE="$KPNDIR/upgrade_state"

set_prop() {
    local prop="$1"
    local value="$2"
    local file="$3"

    if ! grep -q "^$prop=" "$file"; then
        echo "$prop=$value" >> "$file"
        return
    fi
    sed "s/^$prop=.*/$prop=$value/" "$file" > "$file.tmp"
    cat "$file.tmp" > "$file"
    rm -f "$file.tmp"
}

restore_prop_if_needed() {
    grep -q "^id=" "$PROP_FILE" && return
    [ -f "$PROP_BAK" ] && cat "$PROP_BAK" > "$PROP_FILE"
}

read_state_val() {
    local key="$1"
    [ -f "$STATE_FILE" ] || return 0
    sed -n "s/^${key}=//p" "$STATE_FILE" | head -n 1 | tr -d '\r'
}

# self cleanup if module removed improperly
if [ ! -d "$MODDIR" ]; then
    rm -f "$(realpath "$0")"
    exit 0
fi

active="Status: active 😊"
inactive="Status: inactive 😕"
info="info: kernel not patched yet ❌"
string="$inactive | $info"

until [ "$(getprop sys.boot_completed)" = "1" ]; do
    sleep 1
done

if [ -n "$(kpatch hello)" ]; then
    KPM_COUNT="$(kpatch kpm num 2>/dev/null || echo 0)"
    [ -z "$KPM_COUNT" ] && KPM_COUNT=0

    REHOOK_MODE="$(kpatch rehook_status 2>/dev/null | awk '{print $NF}')"
    [ -z "$REHOOK_MODE" ] && REHOOK_MODE="enabled"

    string="$active | kpmodule: $KPM_COUNT 💉 | rehook: $REHOOK_MODE 🪝"
fi

if [ -f "$STATE_FILE" ]; then
    UP_STATUS=$(read_state_val "status")
    NEED_REPATCH=$(read_state_val "need_repatch")
    NEED_REBOOT=$(read_state_val "need_reboot")
    if [ "$UP_STATUS" = "abi_incompatible" ]; then
        string="$string | ABI mismatch ⚠️"
    elif [ "$NEED_REPATCH" = "true" ] && [ "$UP_STATUS" = "backend_upgrade" ]; then
        string="$string | re-patch needed 🔄"
    elif [ "$NEED_REBOOT" = "true" ]; then
        string="$string | reboot needed 🔁"
    fi
fi

restore_prop_if_needed

set_prop "description" "$string" "$PROP_FILE"
