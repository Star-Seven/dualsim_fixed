#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PAYLOAD_DIR="$ROOT_DIR/payload"
MODE="apply"
BACKUP=1
HELPERS=1
ROM_DIR=""

usage()
{
    cat <<'EOF'
Usage: ./apply.sh [options] <rom-tree>

Apply the dual-SIM vendor configuration to an extracted ROM tree.

The tree may be a Star7ROM work dir (system/system + vendor) or a plain
partition dump (system + vendor). Existing files are backed up with a
.dualsim.bak suffix unless --no-backup is used.

Options:
  --check        Validate the tree and payload, change nothing
  --dry-run      Print the changes that would be made
  --no-backup    Do not create .dualsim.bak copies
  --no-helpers   Install only the vendor configuration, not zTool helpers
  -h, --help     Show this help
EOF
}

die()
{
    printf 'error: %s\n' "$*" >&2
    exit 1
}

info()
{
    printf '%s\n' "$*"
}

require_file()
{
    [ -f "$1" ] || die "missing file: ${1#"$ROM_DIR"/}"
}

require_dir()
{
    [ -d "$1" ] || die "missing directory: ${1#"$ROM_DIR"/}"
}

check_payload()
{
    require_file "$PAYLOAD_DIR/SHA256SUMS"
    ( cd "$PAYLOAD_DIR" && sha256sum -c SHA256SUMS >/dev/null ) \
        || die "payload checksum mismatch"
}

check_target()
{
    require_dir "$SYSTEM_ROOT"
    require_dir "$VENDOR_ROOT"

    local REQUIRED
    for REQUIRED in \
        bin/hw/rild \
        lib64/libsec-ril.so \
        lib64/libsecril-client.so \
        lib64/libSemTelephonyProps.so \
        lib64/android.hardware.radio@1.5.so \
        lib64/android.hardware.radio@1.6.so \
        lib64/android.hardware.radio.config@1.3.so \
        etc/vintf/manifest.xml \
        etc/vintf/manifest/vendor.samsung.hardware.radio_manifest_2_31.xml \
        etc/vintf/manifest/vendor.samsung.hardware.sehradio_manifest_2_31.xml \
        etc/init/init.vendor.rilchip.rc \
        etc/init/init.vendor.rilcommon.rc \
        etc/init/init.baseband.rc \
        build.prop; do
        require_file "$VENDOR_ROOT/$REQUIRED"
    done

    grep -q 'radio_manifest_ds\.xml' "$VENDOR_ROOT/etc/vintf/manifest.xml" \
        || die "vendor VINTF manifest does not import radio_manifest_ds.xml"

    for REQUIRED in \
        "$VENDOR_ROOT/etc/vintf/manifest/vendor.samsung.hardware.radio_manifest_2_31.xml" \
        "$VENDOR_ROOT/etc/vintf/manifest/vendor.samsung.hardware.sehradio_manifest_2_31.xml"; do
        grep -q 'slot2' "$REQUIRED" \
            || die "radio manifest does not declare slot2: ${REQUIRED#"$ROM_DIR"/}"
    done

    grep -q 'ro\.vendor\.multisim\.simslotcount' \
        "$VENDOR_ROOT/etc/init/init.baseband.rc" \
        || die "baseband init does not handle ro.vendor.multisim.simslotcount"

    require_file "$SYSTEM_ROOT/etc/vintf/compatibility_matrix.device.xml"
    grep -q '<name>android.hardware.radio</name>' \
        "$SYSTEM_ROOT/etc/vintf/compatibility_matrix.device.xml" \
        || die "framework compatibility matrix does not declare android.hardware.radio"
    grep -q '<instance>slot2</instance>' \
        "$SYSTEM_ROOT/etc/vintf/compatibility_matrix.device.xml" \
        || die "framework compatibility matrix does not declare radio slot2"
}

backup_file()
{
    [ "$BACKUP" -eq 1 ] || return 0
    [ -e "$1" ] || return 0
    if [ -e "$1.dualsim.bak" ]; then
        return 0
    fi
    cp -a "$1" "$1.dualsim.bak"
}

install_payload()
{
    local SRC="$1"
    local DEST="$2"
    local MODE_BITS="$3"

    if [ "$MODE" = "dry-run" ]; then
        info "would install ${DEST#"$ROM_DIR"/} ($MODE_BITS)"
        return 0
    fi

    mkdir -p "$(dirname -- "$DEST")"
    cp -f "$SRC" "$DEST"
    chmod "$MODE_BITS" "$DEST"
}

set_prop()
{
    local FILE="$1"
    local KEY="$2"
    local VALUE="$3"

    if [ "$MODE" = "dry-run" ]; then
        info "would set $KEY=$VALUE in ${FILE#"$ROM_DIR"/}"
        return 0
    fi
    backup_file "$FILE"

    if grep -q "^$KEY=" "$FILE"; then
        sed -i "s|^$KEY=.*|$KEY=$VALUE|" "$FILE"
    else
        printf '\n%s=%s\n' "$KEY" "$VALUE" >> "$FILE"
    fi
}

remove_service_block()
{
    local FILE="$1"
    local SERVICE="$2"

    grep -q "^service $SERVICE " "$FILE" || return 0

    if [ "$MODE" = "dry-run" ]; then
        info "would remove service $SERVICE from ${FILE#"$ROM_DIR"/}"
        return 0
    fi
    backup_file "$FILE"

    awk -v service="$SERVICE" '
        index($0, "service " service " ") == 1 { skip = 1; next }
        skip && /^(service |on |#|$)/ { skip = 0 }
        !skip { print }
    ' "$FILE" > "$FILE.dualsim.tmp" && mv "$FILE.dualsim.tmp" "$FILE"
}

remove_on_block()
{
    local FILE="$1"
    local TRIGGER="$2"

    grep -q "^on $TRIGGER$" "$FILE" || return 0

    if [ "$MODE" = "dry-run" ]; then
        info "would remove on $TRIGGER from ${FILE#"$ROM_DIR"/}"
        return 0
    fi
    backup_file "$FILE"

    awk -v trigger="$TRIGGER" '
        $0 == "on " trigger { skip = 1; next }
        skip && /^(service |on |#|$)/ { skip = 0 }
        !skip { print }
    ' "$FILE" > "$FILE.dualsim.tmp" && mv "$FILE.dualsim.tmp" "$FILE"
}

add_handoff()
{
    local FILE="$1"

    if grep -q 'ro\.telephony\.sim_slots\.count' "$FILE"; then
        return 0
    fi

    if [ "$MODE" = "dry-run" ]; then
        info "would add the SIM slot count hand-off to ${FILE#"$ROM_DIR"/}"
        return 0
    fi
    backup_file "$FILE"

    cat >> "$FILE" <<'EOF'

on property:ro.vendor.multisim.simslotcount=*
    setprop ro.telephony.sim_slots.count ${ro.vendor.multisim.simslotcount}
EOF
}

add_metadata()
{
    local PARTITION="$1"
    local ENTRY="$2"
    local USER_ID="$3"
    local GROUP_ID="$4"
    local MODE_BITS="$5"
    local LABEL="$6"
    local FS_CONFIG="$ROM_DIR/configs/fs_config-$PARTITION"
    local FILE_CONTEXT="$ROM_DIR/configs/file_context-$PARTITION"
    local ESCAPED

    if [ ! -f "$FS_CONFIG" ] || [ ! -f "$FILE_CONTEXT" ]; then
        info "metadata configs not found; merge configs/*.add manually"
        return 0
    fi

    if [ "$MODE" = "dry-run" ]; then
        info "would add $ENTRY metadata to configs/$PARTITION"
        return 0
    fi

    grep -qxF "$ENTRY $USER_ID $GROUP_ID $MODE_BITS capabilities=0x0" "$FS_CONFIG" \
        || printf '%s %s %s %s capabilities=0x0\n' \
            "$ENTRY" "$USER_ID" "$GROUP_ID" "$MODE_BITS" >> "$FS_CONFIG"

    ESCAPED="$(printf '%s' "$ENTRY" | sed 's/\./\\./g')"
    grep -qxF "/$ESCAPED $LABEL" "$FILE_CONTEXT" \
        || printf '/%s %s\n' "$ESCAPED" "$LABEL" >> "$FILE_CONTEXT"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check)
            MODE="check"
            shift
            ;;
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --no-backup)
            BACKUP=0
            shift
            ;;
        --no-helpers)
            HELPERS=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --*)
            die "unknown option: $1"
            ;;
        *)
            [ -z "$ROM_DIR" ] || die "only one ROM tree may be supplied"
            ROM_DIR="$1"
            shift
            ;;
    esac
done

[ -n "$ROM_DIR" ] || { usage; exit 1; }
[ -d "$ROM_DIR" ] || die "not a directory: $ROM_DIR"
ROM_DIR="$(cd -- "$ROM_DIR" && pwd)"

if [ -d "$ROM_DIR/system/system" ]; then
    SYSTEM_ROOT="$ROM_DIR/system/system"
else
    SYSTEM_ROOT="$ROM_DIR/system"
fi
VENDOR_ROOT="$ROM_DIR/vendor"

check_payload
check_target

if [ "$MODE" = "check" ]; then
    info "OK: dual-SIM prerequisites and payload are valid"
    exit 0
fi

set_prop "$VENDOR_ROOT/build.prop" "ro.multisim.simslotcount" "2"
remove_service_block "$VENDOR_ROOT/etc/init/init.vendor.rilchip.rc" "ril-daemon1"
remove_on_block "$VENDOR_ROOT/etc/init/init.vendor.rilcommon.rc" \
    "property:ro.vendor.multisim.simslotcount=1"
add_handoff "$VENDOR_ROOT/etc/init/init.vendor.rilcommon.rc"

install_payload "$PAYLOAD_DIR/vendor/bin/secril_config_svc" \
    "$VENDOR_ROOT/bin/secril_config_svc" 755
add_metadata "vendor" "vendor/bin/secril_config_svc" 0 2000 755 \
    "u:object_r:vendor_file:s0"

if [ "$HELPERS" -eq 1 ]; then
    install_payload "$PAYLOAD_DIR/system/bin/zToolBoot" \
        "$SYSTEM_ROOT/bin/zToolBoot" 755
    install_payload "$PAYLOAD_DIR/system/bin/loideptraiboot" \
        "$SYSTEM_ROOT/bin/loideptraiboot" 755
    install_payload "$PAYLOAD_DIR/system/bin/zToolD" \
        "$SYSTEM_ROOT/bin/zToolD" 755

    install_payload "$PAYLOAD_DIR/system/etc/init/loideptraiboot.rc" \
        "$SYSTEM_ROOT/etc/init/loideptraiboot.rc" 644
    install_payload "$PAYLOAD_DIR/system/etc/init/ztoolboot.rc" \
        "$SYSTEM_ROOT/etc/init/ztoolboot.rc" 644
    install_payload "$PAYLOAD_DIR/system/etc/init/ztoold.rc" \
        "$SYSTEM_ROOT/etc/init/ztoold.rc" 644

    add_metadata "system" "system/bin/zToolBoot" 0 2000 755 \
        "u:object_r:system_file:s0"
    add_metadata "system" "system/bin/loideptraiboot" 0 2000 755 \
        "u:object_r:system_file:s0"
    add_metadata "system" "system/bin/zToolD" 0 0 755 \
        "u:object_r:shell_exec:s0"
    add_metadata "system" "system/etc/init/loideptraiboot.rc" 0 0 644 \
        "u:object_r:system_file:s0"
    add_metadata "system" "system/etc/init/ztoolboot.rc" 0 0 644 \
        "u:object_r:system_file:s0"
    add_metadata "system" "system/etc/init/ztoold.rc" 0 0 644 \
        "u:object_r:system_file:s0"
fi

if [ "$MODE" = "dry-run" ]; then
    info "dry run complete; no files were changed"
else
    info "dual-SIM configuration applied to $ROM_DIR"
fi
