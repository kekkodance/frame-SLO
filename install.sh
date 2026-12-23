#!/bin/sh
# Install or update frame-SLO (Single Link Operation) on Valve Steam Frame.
#
# Works both from a local clone and piped directly via curl:
#   curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh -s -- --regdom US
#   sudo sh install.sh [--regdom CC] [--no-ath12k]
set -eu

REPO_RAW="${FRAME_SLO_RAW_URL:-https://raw.githubusercontent.com/kekkodance/frame-SLO/main}"
REGDOM_OPT=""
INSTALL_ATH12K=1

# Parse arguments early so --help works without elevation
ARGS_SAVE=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --regdom)
            shift
            REGDOM_OPT="${1:-}"
            if ! printf '%s' "$REGDOM_OPT" | grep -Eq '^[A-Z]{2}$'; then
                echo "Invalid --regdom code '$REGDOM_OPT' (expected 2 uppercase letters, e.g. US)" >&2
                exit 1
            fi
            ARGS_SAVE="$ARGS_SAVE --regdom $REGDOM_OPT"
            ;;
        --no-ath12k)
            INSTALL_ATH12K=0
            ARGS_SAVE="$ARGS_SAVE --no-ath12k"
            ;;
        -h|--help)
            sed -n '2,8p' "$0" 2>/dev/null || echo "Usage: sh install.sh [--regdom CC] [--no-ath12k]"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
    shift
done

# Detect whether we have local repo files alongside this script or need to fetch them
SCRIPT_DIR=""
if [ -n "${0:-}" ] && [ -f "$0" ]; then
    SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
fi

STAGE=""
cleanup_stage() {
    if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
    if [ -n "${FRAME_SLO_CLEANUP_DIR:-}" ]; then rm -rf "$FRAME_SLO_CLEANUP_DIR"; fi
    return 0
}
trap cleanup_stage EXIT

if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/frame-slo.sh" ] && [ -f "$SCRIPT_DIR/systemd/frame-slo.service" ]; then
    SRC="$SCRIPT_DIR"
else
    STAGE=$(mktemp -d)
    mkdir -p "$STAGE/systemd" "$STAGE/modprobe" "$STAGE/atomic-update"
    echo "Downloading frame-SLO files from ${REPO_RAW}..."
    for rel in \
        frame-slo.sh \
        frame-slo-resume.sh \
        install.sh \
        uninstall.sh \
        status.sh \
        systemd/frame-slo.service \
        systemd/frame-slo-resume.service \
        modprobe/ath12k.conf \
        atomic-update/frame-slo.conf; do
        curl -fsSL "${REPO_RAW}/${rel}" -o "${STAGE}/${rel}"
    done
    SRC="$STAGE"
fi

# Re-exec under sudo using /dev/tty so `curl ... | sh` can prompt for password
if [ "$(id -u)" -ne 0 ]; then
    if [ -r /dev/tty ]; then
        # shellcheck disable=SC2086
        exec sudo env "FRAME_SLO_CLEANUP_DIR=$STAGE" sh "${SRC}/install.sh" $ARGS_SAVE </dev/tty
    else
        # shellcheck disable=SC2086
        exec sudo env "FRAME_SLO_CLEANUP_DIR=$STAGE" sh "${SRC}/install.sh" $ARGS_SAVE
    fi
fi

LIB=/var/lib/frame-slo
SCRIPT="$LIB/frame-slo.sh"
RESUME_SCRIPT="$LIB/frame-slo-resume.sh"
UNIT=/etc/systemd/system/frame-slo.service
RESUME_UNIT=/etc/systemd/system/frame-slo-resume.service
ENV_FILE=/etc/default/frame-slo
KEEP=/etc/atomic-update.conf.d/frame-slo.conf
MODPROBE=/etc/modprobe.d/ath12k.conf
NEEDS_REBOOT=0

echo "=== frame-SLO install ($(date '+%Y-%m-%d %H:%M:%S')) ==="
install -d -m 0755 "$LIB" /etc/atomic-update.conf.d /etc/default /etc/modprobe.d

if [ "$INSTALL_ATH12K" -eq 1 ]; then
    echo "--- Installing ath12k rx_reorder_timeout override ---"
    if ! cmp -s "$SRC/modprobe/ath12k.conf" "$MODPROBE" 2>/dev/null; then
        install -m 0644 -o root -g root "$SRC/modprobe/ath12k.conf" "$MODPROBE"
    fi
    runtime_reorder=$(cat /sys/module/ath12k/parameters/rx_reorder_timeout 2>/dev/null || echo unknown)
    echo "runtime rx_reorder_timeout=${runtime_reorder}"
    if [ "$runtime_reorder" != "0,0,0,0" ]; then
        NEEDS_REBOOT=1
    fi
fi

echo "--- Installing /etc/default/frame-slo ---"
if [ -n "$REGDOM_OPT" ]; then
    cat > "$ENV_FILE" <<EOF
# frame-SLO runtime configuration
ROUTER_TEARDOWN_WLANAP=1
DONGLE_SUPPRESS_WLAN0=1
RELOAD_ATH12K_ON_RESUME=1
DISABLE_ASPM_ON_STREAM=1
TAG_VRLINK_UPLINK_QOS=1
DROP_VRLINK_MTU_PROBE=1
REGDOM_TARGET="${REGDOM_OPT}"
EOF
    if [ -f /etc/conf.d/wireless-regdom ]; then
        if grep -Eq '^[[:space:]]*WIRELESS_REGDOM=' /etc/conf.d/wireless-regdom; then
            sed -i -E "s|^[[:space:]]*WIRELESS_REGDOM=.*|WIRELESS_REGDOM=\"${REGDOM_OPT}\"|" /etc/conf.d/wireless-regdom
        else
            printf '\nWIRELESS_REGDOM="%s"\n' "$REGDOM_OPT" >> /etc/conf.d/wireless-regdom
        fi
    fi
    echo "Configured REGDOM_TARGET=${REGDOM_OPT}"
elif [ ! -f "$ENV_FILE" ]; then
    cat > "$ENV_FILE" <<'EOF'
# frame-SLO runtime configuration
ROUTER_TEARDOWN_WLANAP=1
DONGLE_SUPPRESS_WLAN0=1
RELOAD_ATH12K_ON_RESUME=1
DISABLE_ASPM_ON_STREAM=1
TAG_VRLINK_UPLINK_QOS=1
DROP_VRLINK_MTU_PROBE=1
# Optional: set a 2-letter country code (e.g. "US") to enforce regulatory domain.
# Leave empty to keep your system/router regulatory domain untouched.
REGDOM_TARGET=""
EOF
else
    if ! grep -Eq '^[[:space:]]*RELOAD_ATH12K_ON_RESUME=' "$ENV_FILE"; then
        printf '\nRELOAD_ATH12K_ON_RESUME=1\n' >> "$ENV_FILE"
    fi
    if ! grep -Eq '^[[:space:]]*DISABLE_ASPM_ON_STREAM=' "$ENV_FILE"; then
        printf '\nDISABLE_ASPM_ON_STREAM=1\n' >> "$ENV_FILE"
    fi
    if ! grep -Eq '^[[:space:]]*TAG_VRLINK_UPLINK_QOS=' "$ENV_FILE"; then
        printf '\nTAG_VRLINK_UPLINK_QOS=1\n' >> "$ENV_FILE"
    fi
    if ! grep -Eq '^[[:space:]]*DROP_VRLINK_MTU_PROBE=' "$ENV_FILE"; then
        printf '\nDROP_VRLINK_MTU_PROBE=1\n' >> "$ENV_FILE"
    fi
fi
chmod 0644 "$ENV_FILE"
chown root:root "$ENV_FILE"

echo "--- Installing atomic-update keep drop-in ---"
install -m 0644 -o root -g root "$SRC/atomic-update/frame-slo.conf" "$KEEP"

echo "--- Installing frame-slo scripts and systemd units ---"
tmp_script=$(mktemp "$LIB/.frame-slo.sh.XXXXXX")
cp -- "$SRC/frame-slo.sh" "$tmp_script"
chmod 0755 "$tmp_script"
chown root:root "$tmp_script"
mv -f -- "$tmp_script" "$SCRIPT"

if [ -f "$SRC/frame-slo-resume.sh" ]; then
    install -m 0755 -o root -g root "$SRC/frame-slo-resume.sh" "$RESUME_SCRIPT"
fi

[ -f "$SRC/uninstall.sh" ] && install -m 0755 -o root -g root "$SRC/uninstall.sh" "$LIB/uninstall.sh"
[ -f "$SRC/status.sh" ] && install -m 0755 -o root -g root "$SRC/status.sh" "$LIB/status.sh"

tmp_unit=$(mktemp "/etc/systemd/system/.frame-slo.service.XXXXXX")
cp -- "$SRC/systemd/frame-slo.service" "$tmp_unit"
chmod 0644 "$tmp_unit"
chown root:root "$tmp_unit"
mv -f -- "$tmp_unit" "$UNIT"

if [ -f "$SRC/systemd/frame-slo-resume.service" ]; then
    install -m 0644 -o root -g root "$SRC/systemd/frame-slo-resume.service" "$RESUME_UNIT"
fi

echo "--- Retiring legacy watchers (if present) ---"
for old in frame-wifi-fix.service steam-frame-regdom-watch.service wlan0-stream-watch.service; do
    if systemctl list-unit-files "$old" >/dev/null 2>&1 || systemctl is-active "$old" >/dev/null 2>&1; then
        systemctl disable --now "$old" >/dev/null 2>&1 || true
    fi
done
rm -f /etc/systemd/system/frame-wifi-fix.service \
      /etc/systemd/system/multi-user.target.wants/frame-wifi-fix.service \
      /etc/atomic-update.conf.d/frame-wifi-fix.conf \
      /etc/systemd/system/steam-frame-regdom-watch.service \
      /etc/systemd/system/multi-user.target.wants/steam-frame-regdom-watch.service \
      /run/wlan0-stream-watch.sh /run/wlan0-stream-watch.log
rm -rf /var/lib/frame-wifi-fix

systemctl daemon-reload
systemctl enable frame-slo.service >/dev/null
if [ -f "$RESUME_UNIT" ]; then
    systemctl enable frame-slo-resume.service >/dev/null
fi
systemctl restart frame-slo.service

sleep 2
echo "--- Verification ---"
echo "frame-slo enabled=$(systemctl is-enabled frame-slo.service 2>&1 || true) active=$(systemctl is-active frame-slo.service 2>&1 || true)"
echo "frame-slo-resume enabled=$(systemctl is-enabled frame-slo-resume.service 2>&1 || true)"
tail -n 6 /run/frame-slo.log 2>/dev/null || true

if [ "$NEEDS_REBOOT" -eq 1 ]; then
    echo "NOTE: Reboot the Steam Frame to apply rx_reorder_timeout=0,0,0,0."
else
    echo "All settings active; no reboot needed."
fi
