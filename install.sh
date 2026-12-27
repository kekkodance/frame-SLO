#!/bin/sh
# Install or update frame-SLO (Single Link Operation) on Valve Steam Frame.
#
# Works both from a local clone and piped directly via curl:
#   curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh -s -- --regdom US
#   sudo sh install.sh [--regdom CC] [--no-ath12k]
set -eu

REPO_RAW="${FRAME_SLO_RAW_URL:-}"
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
    if [ -n "$STAGE" ]; then rm -rf -- "$STAGE" || true; fi
    return 0
}
trap cleanup_stage EXIT

if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/frame-slo.sh" ] && [ -f "$SCRIPT_DIR/systemd/frame-slo.service" ]; then
    SRC="$SCRIPT_DIR"
else
    STAGE=$(mktemp -d)
    if [ -z "$REPO_RAW" ]; then
        echo "Downloading a single frame-SLO source snapshot..."
        curl -fsSL https://github.com/kekkodance/frame-SLO/archive/refs/heads/main.tar.gz -o "$STAGE/source.tar.gz"
        tar -xzf "$STAGE/source.tar.gz" -C "$STAGE" --strip-components=1
    else
        mkdir -p "$STAGE/systemd" "$STAGE/modprobe" "$STAGE/atomic-update"
        echo "Downloading frame-SLO files from ${REPO_RAW}..."
        for rel in frame-slo.sh frame-slo-resume.sh install.sh uninstall.sh status.sh \
            systemd/frame-slo.service systemd/frame-slo-resume.service \
            modprobe/ath12k.conf atomic-update/frame-slo.conf; do
            curl -fsSL "${REPO_RAW}/${rel}" -o "${STAGE}/${rel}"
        done
    fi
    SRC="$STAGE"
fi

if [ "$(id -u)" -ne 0 ]; then
    # Keep the stage's cleanup trap in the process that created it.
    # shellcheck disable=SC2086
    sudo sh "${SRC}/install.sh" $ARGS_SAVE
    exit 0
fi

LIB=/var/lib/frame-slo
SCRIPT="$LIB/frame-slo.sh"
RESUME_SCRIPT="$LIB/frame-slo-resume.sh"
UNIT=/etc/systemd/system/frame-slo.service
RESUME_UNIT=/etc/systemd/system/frame-slo-resume.service
ENV_FILE=/etc/default/frame-slo
KEEP=/etc/atomic-update.conf.d/frame-slo.conf
MODPROBE=/etc/modprobe.d/ath12k.conf
MODPROBE_STATE="$LIB/ath12k-override"
NEEDS_REBOOT=0

for tool in systemctl flock timeout iw nmcli ss ip; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool is required." >&2; exit 1; }
done
for rel in frame-slo.sh frame-slo-resume.sh systemd/frame-slo.service \
    systemd/frame-slo-resume.service modprobe/ath12k.conf atomic-update/frame-slo.conf; do
    [ -s "$SRC/$rel" ] || { echo "ERROR: Missing source file: $rel" >&2; exit 1; }
done
exec 9>/run/lock/frame-slo-install.lock
flock -w 15 9 || { echo "ERROR: Another frame-SLO operation is in progress." >&2; exit 1; }

echo "=== frame-SLO install ($(date '+%Y-%m-%d %H:%M:%S')) ==="
install -d -m 0755 "$LIB"
(umask 022; mkdir -p /etc/atomic-update.conf.d /etc/default /etc/modprobe.d /etc/systemd/system)

if [ "$INSTALL_ATH12K" -eq 1 ]; then
    echo "--- Installing ath12k rx_reorder_timeout override ---"
    if [ -f "$MODPROBE_STATE/applied" ]; then
        if ! cmp -s "$MODPROBE_STATE/applied" "$MODPROBE" &&
           ! cmp -s "$MODPROBE_STATE/prior" "$MODPROBE" &&
           { [ -e "$MODPROBE" ] || [ -L "$MODPROBE" ]; }; then
            echo "ERROR: $MODPROBE changed outside frame-SLO. Use --no-ath12k to leave it untouched." >&2
            exit 1
        fi
    elif ! cmp -s "$SRC/modprobe/ath12k.conf" "$MODPROBE"; then
        owner=$(mktemp -d "$LIB/.ath12k-override.XXXXXX")
        if { [ -e "$MODPROBE" ] || [ -L "$MODPROBE" ]; } &&
           ! cmp -s "$SRC/modprobe/ath12k.conf" "$MODPROBE"; then
            cp -a -- "$MODPROBE" "$owner/prior"
        fi
        install -m 0644 "$SRC/modprobe/ath12k.conf" "$owner/applied"
        mv -Tf -- "$owner" "$MODPROBE_STATE"
    fi
    if [ -f "$MODPROBE_STATE/applied" ] && ! cmp -s "$SRC/modprobe/ath12k.conf" "$MODPROBE"; then
        tmp_modprobe=$(mktemp "/etc/modprobe.d/.frame-slo.XXXXXX")
        install -m 0644 -o root -g root "$SRC/modprobe/ath12k.conf" "$tmp_modprobe"
        mv -Tf -- "$tmp_modprobe" "$MODPROBE"
        install -m 0644 "$SRC/modprobe/ath12k.conf" "$MODPROBE_STATE/applied"
    fi
    runtime_reorder=$(cat /sys/module/ath12k/parameters/rx_reorder_timeout 2>/dev/null || echo unknown)
    echo "runtime rx_reorder_timeout=${runtime_reorder}"
    if [ "$runtime_reorder" != "0,0,0,0" ]; then
        NEEDS_REBOOT=1
    fi
fi

echo "--- Installing /etc/default/frame-slo ---"
if [ ! -f "$ENV_FILE" ]; then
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
if [ -n "$REGDOM_OPT" ]; then
    tmp_env=$(mktemp "/etc/default/.frame-slo.XXXXXX")
    awk -v country="$REGDOM_OPT" '
        !/^[[:space:]]*REGDOM_TARGET[[:space:]]*=/ { print }
        END { printf "REGDOM_TARGET=\"%s\"\n", country }
    ' "$ENV_FILE" > "$tmp_env"
    mv -Tf -- "$tmp_env" "$ENV_FILE"
    echo "Configured REGDOM_TARGET=${REGDOM_OPT}"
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

systemctl daemon-reload
systemctl enable frame-slo.service >/dev/null
if [ -f "$RESUME_UNIT" ]; then
    systemctl reenable frame-slo-resume.service >/dev/null
fi
systemctl restart frame-slo.service

sleep 2
echo "--- Verification ---"
echo "frame-slo enabled=$(systemctl is-enabled frame-slo.service 2>&1 || true) active=$(systemctl is-active frame-slo.service 2>&1 || true)"
echo "frame-slo-resume enabled=$(systemctl is-enabled frame-slo-resume.service 2>&1 || true)"
tail -n 6 /run/frame-slo.log 2>/dev/null || true
if ! systemctl is-active --quiet frame-slo.service; then
    echo "ERROR: the frame-SLO watcher did not stay running." >&2
    exit 1
fi

if [ "$NEEDS_REBOOT" -eq 1 ]; then
    echo "NOTE: Reboot the Steam Frame to apply rx_reorder_timeout=0,0,0,0."
else
    echo "frame-SLO is running; no driver reboot requested."
fi
