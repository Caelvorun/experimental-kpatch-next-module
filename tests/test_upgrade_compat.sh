#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
. "$SCRIPT_DIR/module/patch/upgrade_check.sh"

assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="$3"
    if [ "$actual" != "$expected" ]; then
        echo "FAIL: $msg (expected='$expected', actual='$actual')" >&2
        exit 1
    fi
}

# 1. hex_to_ver
assert_eq "$(hex_to_ver 0x0d0f)" "0.13.15" "hex_to_ver 0x0d0f"
assert_eq "$(hex_to_ver 0x0d10)" "0.13.16" "hex_to_ver 0x0d10"
assert_eq "$(hex_to_ver 0xc06)"  "0.12.6"  "hex_to_ver 0xc06"
assert_eq "$(hex_to_ver 0.13.16)" "0.13.16" "hex_to_ver dotted"
assert_eq "$(hex_to_ver '')" "" "hex_to_ver empty"

# 2. 4-way classification
# fresh_install
assert_eq "$(classify_upgrade false "" "f50fc658" "" "0.13.16" false "" n)" "fresh_install" "fresh install unpatched"
assert_eq "$(classify_upgrade false "" "f50fc658" "" "0.13.16" true "0.13.16" n)" "fresh_install" "fresh install same kernel kpver"
# same_backend_minor
assert_eq "$(classify_upgrade true "f50fc658" "f50fc658" "0.13.16" "0.13.16" true "0.13.16" n)" "same_backend_minor" "same pin and kpver"
assert_eq "$(classify_upgrade true "f50fc658" "f50fc658" "0.13.16" "0.13.16" false "" n)" "same_backend_minor" "same pin unpatched"
# backend_upgrade
assert_eq "$(classify_upgrade true "b2a2207c" "f50fc658" "0.13.15" "0.13.16" true "0.13.15" n)" "backend_upgrade" "new pin and patch version"
assert_eq "$(classify_upgrade true "b2a2207c" "f50fc658" "0.13.15" "0.13.15" true "0.13.15" n)" "backend_upgrade" "pin changed same version string"
assert_eq "$(classify_upgrade false "" "f50fc658" "" "0.13.16" true "0.13.15" n)" "backend_upgrade" "no old module but kernel has older compatible kpver"
# abi_incompatible
assert_eq "$(classify_upgrade true "aaa" "bbb" "0.12.6" "0.13.16" true "0.12.6" n)" "abi_incompatible" "minor ABI mismatch 0.12 vs 0.13"
assert_eq "$(classify_upgrade true "aaa" "bbb" "0.13.15" "1.0.0" true "0.13.15" n)" "abi_incompatible" "major ABI mismatch 0.x vs 1.x"
assert_eq "$(classify_upgrade false "" "bbb" "" "0.13.16" true "0.12.6" n)" "abi_incompatible" "kernel patched with incompatible 0.12"
assert_eq "$(classify_upgrade true "f50fc658" "f50fc658" "0.13.16" "0.13.16" false "" y)" "abi_incompatible" "CONFIG_KPM=y incompatible"

# 3. provenance + write_upgrade_state round-trip
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/BUILD-PROVENANCE.txt" <<'PROV'
Module version: v0.1.2 (versionCode 23)
KPIMG/source SHA: f50fc65812094c30bd8c6feb59c724b273044e2f (v0.13.16)
PROV
assert_eq "$(read_provenance_sha "$TMP/BUILD-PROVENANCE.txt")" "f50fc65812094c30bd8c6feb59c724b273044e2f" "read_provenance_sha"

UPGRADE_STATUS="backend_upgrade"
OLD_MOD_VER="v0.1.1"
OLD_MOD_CODE="22"
NEW_MOD_VER="v0.1.2"
NEW_MOD_CODE="23"
OLD_PIN="b2a2207c8d3d8926971f3301b2e468b44214be8b"
NEW_PIN="f50fc65812094c30bd8c6feb59c724b273044e2f"
OLD_KPVER="0.13.15"
NEW_KPVER="0.13.16"
OLD_KP_TIME="t1"
NEW_KP_TIME="t2"
KERNEL_PATCHED="true"
KERNEL_KPVER="0.13.15"
NEED_REPATCH="true"
NEED_REBOOT="true"
ABI_COMPAT="minor_upgrade_check_kpm"
CHECKED_AT="2026-12-19T12:00:00Z"
write_upgrade_state "$TMP/upgrade_state"
assert_eq "$(read_prop_value status "$TMP/upgrade_state")" "backend_upgrade" "state status"
assert_eq "$(read_prop_value need_repatch "$TMP/upgrade_state")" "true" "state need_repatch"
assert_eq "$(read_prop_value new_backend_ver "$TMP/upgrade_state")" "0.13.16" "state new_backend_ver"

echo "upgrade_check.sh unit tests: PASS"
