#!/bin/bash
# Reinitialize the Steam Frame's Wi-Fi driver after deep suspend.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C

LOG=/run/frame-slo.log
STATE_DIR=/run/frame-slo
PENDING="$STATE_DIR/resume-pending"
WIFI_MODULE=/sys/module/ath12k_wifi7
RELOAD_ATH12K_ON_RESUME="${RELOAD_ATH12K_ON_RESUME:-1}"

log() {
    printf '%s resume: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"
}

recover_wifi() {
    [ -f "$PENDING" ] || return 0
    local attempt ap_was_up
    IFS= read -r ap_was_up < "$PENDING" || return 1
    for attempt in 1 2 3; do
        [ ! -d "$WIFI_MODULE" ] || break
        if timeout 5s modprobe ath12k_wifi7 && [ -d "$WIFI_MODULE" ]; then break; fi
        sleep 1
    done
    if [ ! -d "$WIFI_MODULE" ]; then
        log "ERROR: could not restore ath12k_wifi7"
        return 1
    fi
    for attempt in 1 2 3 4 5 6 7 8; do
        [ ! -d /sys/class/net/wlan0 ] || break
        sleep 1
    done
    if [ ! -d /sys/class/net/wlan0 ]; then
        log "ERROR: ath12k_wifi7 loaded but wlan0 did not reappear"
        return 1
    fi
    if [ "$ap_was_up" = 1 ] && [ ! -e "$STATE_DIR/wlanap" ]; then
        if ! timeout 3s softapcmd delayrefresh >/dev/null 2>&1; then
            log "WARNING: could not request SoftAP refresh"
            return 1
        fi
    fi
    rm -f -- "$PENDING" || return 1
    local reorder
    reorder=$(cat /sys/module/ath12k/parameters/rx_reorder_timeout 2>/dev/null || echo unknown)
    log "wlan0 available (rx_reorder_timeout=$reorder)"
}

if [ "${1:-}" != --recover ]; then
    case "$RELOAD_ATH12K_ON_RESUME" in
        0) exit 0 ;;
        1) ;;
        *) log "ERROR: RELOAD_ATH12K_ON_RESUME must be 0 or 1"; exit 1 ;;
    esac
    grep -Fq '[deep]' /sys/power/mem_sleep 2>/dev/null || exit 0
    sleep 2
fi

install -d -m 0700 "$STATE_DIR" || exit 1
exec 8>"$STATE_DIR/wifi.lock"
if ! flock -w 8 8; then
    log "ERROR: timed out waiting for the Wi-Fi watcher"
    exit 1
fi

if [ "${1:-}" = --recover ] || [ -f "$PENDING" ]; then
    recover_wifi
    exit $?
fi
if [ ! -d "$WIFI_MODULE" ]; then
    log "ath12k_wifi7 not loaded; skipping reload"
    exit 0
fi

ap_was_up=0
if [ ! -e "$STATE_DIR/wlanap" ] && [ -d /sys/class/net/wlanap ] &&
   timeout 3s softapcmd status 2>/dev/null | grep -q $'^2\t'; then
    ap_was_up=1
fi
(umask 077; printf '%s\n' "$ap_was_up" > "$PENDING.tmp") && mv -fT -- "$PENDING.tmp" "$PENDING" || exit 1
if [ "$ap_was_up" -eq 1 ]; then
    timeout 3s softapcmd teardown >/dev/null 2>&1 || log "WARNING: SoftAP teardown failed"
fi

log "reloading ath12k_wifi7 after deep suspend"
unloaded=0
for attempt in 1 2 3; do
    if timeout 5s modprobe -r ath12k_wifi7 ath12k; then
        unloaded=1
        break
    fi
    # kmod may have removed the PCI module before failing on a dependency.
    [ -d "$WIFI_MODULE" ] || break
    sleep 1
done

recover_wifi || exit 1
if [ "$unloaded" -ne 1 ]; then
    log "WARNING: full driver unload failed; Wi-Fi was recovered without confirming a fresh reload"
    exit 1
fi
log "ath12k_wifi7 reload completed"
