#!/bin/bash
# Reload ath12k_wifi7 after deep suspend on Valve Steam Frame.
#
# After PM: suspend entry (deep), WCN7850 firmware powers back on via MHI
# without unloading ath12k, leaving the driver without fresh rx_reorder_timeout
# init and triggering ~1.0006 s StreamReset / HostRxLoss bursts during VR Link.
# A clean module reload on wake restores fresh firmware state, rx_reorder_timeout,
# and MSI IRQ spread across CPUs 0-7.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C

LOG=/run/frame-slo.log
RELOAD_ATH12K_ON_RESUME="${RELOAD_ATH12K_ON_RESUME:-1}"

if [ -r /etc/default/frame-slo ]; then
    # shellcheck disable=SC1091
    . /etc/default/frame-slo
fi

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
}

if [ "$RELOAD_ATH12K_ON_RESUME" -ne 1 ]; then
    exit 0
fi

# Give systemd-sleep hooks and MHI a brief moment to settle after suspend exit.
sleep 2

if ! lsmod | grep -q '^ath12k_wifi7\b'; then
    log "resume: ath12k_wifi7 not loaded; skipping reload"
    exit 0
fi

log "resume: reloading ath12k_wifi7 after suspend"
softapcmd teardown >/dev/null 2>&1 || true
sleep 1

unloaded=0
for _ in 1 2 3; do
    if modprobe -r ath12k_wifi7 ath12k >/dev/null 2>&1; then
        unloaded=1
        break
    fi
    sleep 1
done

if [ "$unloaded" -ne 1 ]; then
    log "resume: WARNING: could not unload ath12k_wifi7/ath12k (busy)"
    softapcmd delayrefresh >/dev/null 2>&1 || true
    exit 0
fi

sleep 1
if ! modprobe ath12k_wifi7 >/dev/null 2>&1; then
    log "resume: ERROR: modprobe ath12k_wifi7 failed"
    exit 1
fi

for _ in 1 2 3 4 5 6 7 8; do
    if ip link show wlan0 >/dev/null 2>&1; then
        break
    fi
    sleep 1
done

nmcli device set wlan0 managed yes >/dev/null 2>&1 || true
softapcmd delayrefresh >/dev/null 2>&1 || true

reorder=$(cat /sys/module/ath12k/parameters/rx_reorder_timeout 2>/dev/null || echo unknown)
log "resume: ath12k_wifi7 reloaded (rx_reorder_timeout=${reorder})"
exit 0
