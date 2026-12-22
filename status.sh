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
