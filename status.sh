#!/bin/bash
# One-shot Wi-Fi / Single Link Operation status snapshot on the Steam Frame.
set -u

echo "DATE: $(date '+%Y-%m-%d %H:%M:%S')"
echo "KERNEL: $(uname -r)"

echo "--- SERVICE ---"
echo "frame-slo: enabled=$(systemctl is-enabled frame-slo.service 2>&1 || true) active=$(systemctl is-active frame-slo.service 2>&1 || true)"
echo "frame-slo-resume: enabled=$(systemctl is-enabled frame-slo-resume.service 2>&1 || true)"
systemctl show frame-slo.service -p MainPID -p ActiveEnterTimestamp -p NRestarts --no-pager 2>&1 || true
[ -f /etc/default/frame-slo ] && grep -v '^#' /etc/default/frame-slo | grep -v '^$' || true

echo "--- WATCHER LOG ---"
tail -n 12 /run/frame-slo.log 2>/dev/null || echo "(no /run/frame-slo.log)"

echo "--- DRIVER PARAMETERS ---"
echo "rx_reorder_timeout=$(cat /sys/module/ath12k/parameters/rx_reorder_timeout 2>/dev/null || echo unavailable)"
echo "cfg80211_block_scans=$(cat /sys/module/cfg80211/parameters/cfg80211_block_scans 2>/dev/null || echo unavailable)"
echo "pcie_aspm_policy=$(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo unavailable)"
for d in /sys/class/net/wlan0/device/link /sys/class/net/wlanap/device/link /sys/class/ieee80211/*/device/link; do
    if [ -d "$d" ] && [ -e "$d/l1_aspm" ]; then
        printf 'wifi_pcie_aspm:'
        for k in l0s_aspm l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do
            [ -r "$d/$k" ] && printf ' %s=%s' "$k" "$(cat "$d/$k" 2>/dev/null)"
        done
        printf '\n'
        break
    fi
done
if [ "$(id -u)" -eq 0 ] && command -v nft >/dev/null 2>&1; then
    if nft list table inet frame_slo_qos >/dev/null 2>&1; then
        echo "vrlink_uplink_qos=active (nftables inet frame_slo_qos: UDP 10400 -> DSCP CS5 / AC_VI)"
    else
        echo "vrlink_uplink_qos=inactive"
    fi
    probe_counter=$(nft list table inet frame_slo_mtuprobe 2>/dev/null | grep -o 'counter packets [0-9]*' | awk '{print $3}')
    if [ -n "$probe_counter" ]; then
        echo "vrlink_mtu_probe_filter=active (wlan0, dropped ${probe_counter} probe requests since start)"
    else
        echo "vrlink_mtu_probe_filter=inactive"
    fi
elif grep -q 'enabled SteamVR Link uplink QoS' /run/frame-slo.log 2>/dev/null; then
    echo "vrlink_uplink_qos=active (per /run/frame-slo.log; run as root to query nft)"
    grep -q 'enabled SteamVR Link MTU-probe filter' /run/frame-slo.log 2>/dev/null && echo "vrlink_mtu_probe_filter=active (per /run/frame-slo.log)"
else
    echo "vrlink_uplink_qos=unknown (run as root to query nft)"
fi
[ -f /etc/modprobe.d/ath12k.conf ] && cat /etc/modprobe.d/ath12k.conf || echo "(no /etc/modprobe.d/ath12k.conf)"

echo "--- REGULATORY DOMAIN ---"
iw reg get 2>/dev/null | grep -E '^(global|phy#[0-9]+|country )' || true

echo "--- WLAN0 (ROUTER CLIENT) ---"
nmcli -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | grep -E 'DEVICE|wlan' || true
iw dev wlan0 info 2>/dev/null | grep -E 'Interface|channel|txpower' || true
iw dev wlan0 get power_save 2>/dev/null || true
iw dev wlan0 link 2>/dev/null | grep -E 'Connected|freq|signal|bitrate' || true
iw dev wlan0 station dump 2>/dev/null | grep -E 'signal:|tx retries|tx failed|beacon loss|rx drop misc' || true

echo "--- WLANAP (DONGLE SOFTAP) ---"
softapcmd status 2>/dev/null | awk -F'\t' '{print $1 "\t" $2 "\t" $3}' || true

echo "--- ATOMIC-UPDATE KEEP DROP-IN ---"
[ -f /etc/atomic-update.conf.d/frame-slo.conf ] && cat /etc/atomic-update.conf.d/frame-slo.conf || echo "(missing)"
