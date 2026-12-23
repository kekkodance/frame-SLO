#!/bin/sh
# Completely remove frame-SLO from Valve Steam Frame and restore stock defaults.
#
# Works both offline and piped via curl:
#   curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/uninstall.sh | sh
#   sudo /var/lib/frame-slo/uninstall.sh
set -eu

REPO_RAW="${FRAME_SLO_RAW_URL:-https://raw.githubusercontent.com/kekkodance/frame-SLO/main}"

TMP_U=""
cleanup_tmp() {
    if [ -n "$TMP_U" ]; then rm -f "$TMP_U"; fi
    if [ -n "${FRAME_SLO_CLEANUP_FILE:-}" ]; then rm -f "$FRAME_SLO_CLEANUP_FILE"; fi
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
    if [ -r /dev/tty ]; then
        exec sudo env "FRAME_SLO_CLEANUP_FILE=$TMP_U" sh "$TARGET" </dev/tty
    else
        exec sudo env "FRAME_SLO_CLEANUP_FILE=$TMP_U" sh "$TARGET"
    fi
fi

echo "=== Uninstalling frame-SLO ==="
systemctl disable --now frame-slo.service >/dev/null 2>&1 || true
systemctl disable frame-slo-resume.service >/dev/null 2>&1 || true

rm -f /etc/systemd/system/frame-slo.service \
      /etc/systemd/system/multi-user.target.wants/frame-slo.service \
      /etc/systemd/system/frame-slo-resume.service \
      /etc/systemd/system/suspend.target.wants/frame-slo-resume.service \
      /etc/systemd/system/hibernate.target.wants/frame-slo-resume.service \
      /etc/systemd/system/hybrid-sleep.target.wants/frame-slo-resume.service \
      /etc/systemd/system/suspend-then-hibernate.target.wants/frame-slo-resume.service \
      /etc/default/frame-slo \
      /etc/atomic-update.conf.d/frame-slo.conf \
      /etc/modprobe.d/ath12k.conf \
      /var/lib/frame-slo/frame-slo.sh \
      /var/lib/frame-slo/frame-slo-resume.sh \
      /var/lib/frame-slo/uninstall.sh \
      /var/lib/frame-slo/status.sh \
      /run/frame-slo.log \
      /run/frame-slo.softap-laststate
rmdir /var/lib/frame-slo 2>/dev/null || true

systemctl daemon-reload

# Make sure wlan0 is managed, softapmanager is running, nft tables are removed, and Wi-Fi PCIe ASPM is restored.
command -v nft >/dev/null 2>&1 && nft delete table inet frame_slo_qos >/dev/null 2>&1 || true
command -v nft >/dev/null 2>&1 && nft delete table inet frame_slo_mtuprobe >/dev/null 2>&1 || true
for d in /sys/class/net/wlan0/device/link /sys/class/net/wlanap/device/link /sys/class/ieee80211/*/device/link; do
    if [ -d "$d" ] && [ -e "$d/l1_aspm" ]; then
        for k in l0s_aspm l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do
            [ -w "$d/$k" ] && printf '1' > "$d/$k" 2>/dev/null || true
        done
        break
    fi
done
nmcli device set wlan0 managed yes >/dev/null 2>&1 || true
systemctl restart softapmanager >/dev/null 2>&1 || true

echo "Removed frame-SLO service, scripts, atomic-update keep list, and /etc/modprobe.d/ath12k.conf."
echo "NOTE: Reboot to restore stock ath12k rx_reorder_timeout (2,2,2,2)."
echo "NOTE: If you passed --regdom during install, restore /etc/conf.d/wireless-regdom manually if desired."
