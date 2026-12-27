#!/bin/sh
# Completely remove frame-SLO from Valve Steam Frame and restore stock defaults.
#
# Works both offline and piped via curl:
#   curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/uninstall.sh | sh
#   sudo /var/lib/frame-slo/uninstall.sh
set -eu

REPO_RAW="${FRAME_SLO_RAW_URL:-https://raw.githubusercontent.com/kekkodance/frame-SLO/main}"

if [ "$#" -gt 0 ]; then
    case "$1" in
        -h|--help) echo "Usage: sh uninstall.sh"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
fi

TMP_U=""
cleanup_tmp() {
    if [ -n "$TMP_U" ]; then rm -f -- "$TMP_U" || true; fi
    return 0
}
trap cleanup_tmp EXIT

if [ "$(id -u)" -ne 0 ]; then
    if [ -n "${0:-}" ] && [ -f "$0" ]; then
        TARGET="$0"
    else
        TMP_U=$(mktemp)
        curl -fsSL "${REPO_RAW}/uninstall.sh" -o "$TMP_U"
        TARGET="$TMP_U"
    fi
    sudo sh "$TARGET"
    exit 0
fi

LIB=/var/lib/frame-slo
STATE=/run/frame-slo
MODPROBE=/etc/modprobe.d/ath12k.conf
MODPROBE_STATE="$LIB/ath12k-override"
exec 9>/run/lock/frame-slo-install.lock
flock -w 15 9 || { echo "ERROR: Another frame-SLO operation is in progress." >&2; exit 1; }

echo "=== Uninstalling frame-SLO ==="
for unit in frame-slo-resume.service frame-slo.service; do
    if [ "$(systemctl show -p LoadState --value "$unit")" = loaded ]; then
        systemctl disable --now "$unit" >/dev/null ||
            { echo "ERROR: Could not stop $unit; frame-SLO files retained." >&2; exit 1; }
    fi
done

if [ -f "$STATE/resume-pending" ]; then bash "$LIB/frame-slo-resume.sh" --recover; fi
if [ -f "$STATE/wifi.lock" ]; then bash "$LIB/frame-slo.sh" --recover; fi

if command -v nft >/dev/null 2>&1; then
    for table in frame_slo_qos frame_slo_mtuprobe; do
        if nft list table inet "$table" >/dev/null 2>&1; then nft delete table inet "$table"; fi
    done
fi

REBOOT=0
if [ -f "$MODPROBE_STATE/applied" ]; then
    if [ ! -L "$MODPROBE" ] && cmp -s "$MODPROBE_STATE/applied" "$MODPROBE"; then
        if [ -e "$MODPROBE_STATE/prior" ] || [ -L "$MODPROBE_STATE/prior" ]; then
            tmp_modprobe=$(mktemp "/etc/modprobe.d/.frame-slo.XXXXXX")
            cp -aTf -- "$MODPROBE_STATE/prior" "$tmp_modprobe"
            mv -Tf -- "$tmp_modprobe" "$MODPROBE"
        else
            rm -f -- "$MODPROBE"
        fi
        rm -f -- "$MODPROBE_STATE/applied" "$MODPROBE_STATE/prior"
        rmdir -- "$MODPROBE_STATE"
        REBOOT=1
    else
        echo "$MODPROBE was changed outside frame-SLO; kept it and retained the backup in $MODPROBE_STATE."
    fi
elif [ -e "$MODPROBE" ]; then
    echo "No recorded frame-SLO ownership of $MODPROBE; kept the existing file."
fi

rm -f /etc/systemd/system/frame-slo.service \
      /etc/systemd/system/multi-user.target.wants/frame-slo.service \
      /etc/systemd/system/frame-slo-resume.service \
      /etc/systemd/system/suspend.target.wants/frame-slo-resume.service \
      /etc/systemd/system/hibernate.target.wants/frame-slo-resume.service \
      /etc/systemd/system/hybrid-sleep.target.wants/frame-slo-resume.service \
      /etc/systemd/system/suspend-then-hibernate.target.wants/frame-slo-resume.service \
      /etc/default/frame-slo \
      /etc/atomic-update.conf.d/frame-slo.conf \
      /var/lib/frame-slo/frame-slo.sh \
      /var/lib/frame-slo/frame-slo-resume.sh \
      /var/lib/frame-slo/uninstall.sh \
      /var/lib/frame-slo/status.sh \
      /run/frame-slo.log \
      /run/frame-slo.softap-laststate \
      "$STATE/wifi.lock" \
      "$STATE/watcher.lock"
rmdir "$STATE" "$LIB" 2>/dev/null || true

systemctl daemon-reload

echo "Removed the frame-SLO service, scripts, and keep list."
if [ "$REBOOT" -eq 1 ]; then echo "Reboot to apply the restored ath12k module configuration."; fi
