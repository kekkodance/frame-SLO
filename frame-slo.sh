#!/bin/bash
# frame-SLO (Single Link Operation) watcher for Valve Steam Frame.
#
# The Steam Frame shares a single Qualcomm WCN7850 (ath12k) radio between:
#   - wlan0  : NetworkManager client station (home Wi-Fi router)
#   - wlanap : softapmanager SoftAP (Steam Frame wireless USB dongle)
#
# Running both active on the same phy causes Multi-Channel Concurrency (MCC)
# time-slicing and background scan stalls during VR Link streaming.
#
# What this daemon does:
#   1) Detects the active VR Link transport via live kernel UDP sockets
#      (ss -unap on vrlinkrunthread) and latches it until VR Link exits:
#      - Router Wi-Fi stream (wlan0): enforces power_save off, keeps
#        cfg80211_block_scans=6 active, and tears down idle wlanap (after
#        saving its exact SSID/password) to eliminate 5/6 GHz MCC.
#      - Dongle stream (wlanap): disconnects and unmanages wlan0 to stop
#        NetworkManager scans and MCC on the shared phy.
#   2) Disables PCIe ASPM (L0s/L1/L1.1/L1.2) on the WCN7850 Wi-Fi card while
#      any VR/game stream or sustained Wi-Fi traffic (>= 4 Mbps) is active
#      (works for SteamVR Link, Virtual Desktop, ALVR, WiVRn, Moonlight, etc.)
#      to eliminate 8-15 ms tail-packet RX freezes, then restores ASPM after
#      10 s of idle so standby battery life is untouched.
#   3) Marks outbound SteamVR Link UDP port 10400 packets with DSCP CS5 (40,
#      tos 0xa0 -> WMM AC_VI) via nftables so uplink tracking/ACK packets avoid
#      AC_BE retry backoff stalls (CWmax=1023 vs AC_VI CWmax=15).
#   4) Drops the headset's own SteamVR Link UberLink MTU-probe requests on
#      wlan0 (UDP 10400, magic 0x459b4c33 type 2 mode 1). vrlink sends one per
#      second cycling 12/1376/2212/3152 B; the PC echoes the 2212/3152 B ones
#      back as IPv4 fragments in the middle of the video burst, which stalls
#      the downlink ~20-25 ms. Skipped when wlan0 MTU >= 3180 (probes would not
#      fragment) and never applied to wlanap (dongle link).
#   5) Optionally enforces a target regulatory domain (REGDOM_TARGET in
#      /etc/default/frame-slo, disabled by default).
#   6) Always restores interfaces, PCIe ASPM, and nftables tables when streaming
#      stops, if the active link drops, or when this service stops.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C

LOG=/run/frame-slo.log
SOFTAP_SAVED_STATE=/run/frame-slo.softap-laststate
SOFTAP_LASTSTATE=/var/run/softapmanager.laststate
BLOCK_SCANS_PARAM=/sys/module/cfg80211/parameters/cfg80211_block_scans

# Configurable via /etc/default/frame-slo
ROUTER_TEARDOWN_WLANAP="${ROUTER_TEARDOWN_WLANAP:-1}"
DONGLE_SUPPRESS_WLAN0="${DONGLE_SUPPRESS_WLAN0:-1}"
REGDOM_TARGET="${REGDOM_TARGET:-}"        # e.g. "US" (empty = do not touch regdom)
TRAFFIC_FALLBACK_BYTES="${TRAFFIC_FALLBACK_BYTES:-500000}"
# PCIe ASPM control on WCN7850: 1=disable on active stream/traffic (zero idle drain), 2=always disable, 0=untouched
DISABLE_ASPM_ON_STREAM="${DISABLE_ASPM_ON_STREAM:-1}"
ASPM_TRAFFIC_THRESHOLD_BYTES="${ASPM_TRAFFIC_THRESHOLD_BYTES:-1000000}"  # 1 MB / 2 s = 4 Mbps
ASPM_IDLE_TICKS="${ASPM_IDLE_TICKS:-5}"                                  # 5 * 2 s = 10 s hysteresis
ASPM_KNOBS="l0s_aspm l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm"
# Tag outbound SteamVR Link UDP port 10400 packets as DSCP CS5 (40 / WMM AC_VI) via nftables
TAG_VRLINK_UPLINK_QOS="${TAG_VRLINK_UPLINK_QOS:-1}"
NFT_QOS_TABLE="frame_slo_qos"
# Drop headset-originated UberLink MTU-probe requests on wlan0 (see header item 4)
DROP_VRLINK_MTU_PROBE="${DROP_VRLINK_MTU_PROBE:-1}"
NFT_PROBE_TABLE="frame_slo_mtuprobe"
PROBE_MTU_LIMIT=3180   # largest probe (3152 B payload) + 28 B IPv4/UDP headers

: > "$LOG" 2>/dev/null || true

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"
}

state_of() {
    nmcli -t -f DEVICE,STATE device status 2>/dev/null | awk -F: '$1=="wlan0"{print $2; exit}'
}

wlan0_ipv4() {
    ip -4 -o addr show dev wlan0 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}'
}

first_phy() {
    iw phy 2>/dev/null | awk '/^Wiphy phy[0-9]+/{print $2; exit}'
}

is_streaming() {
    ps -eo comm= 2>/dev/null | grep -qx 'vrlinkrunthread' && return 0
    ps -eo args= 2>/dev/null | grep -q '/opt/steamvr/tools/vrlink/bin/linuxarm64/run_vrlink[.]sh' && return 0
    return 1
}

is_other_streamer() {
    ps -eo args= 2>/dev/null | grep -Eq '[V]irtualDesktop\.(Client|Android|Streamer)|[c]om\.guy_godin\.virtualdesktop|[v]dclient|[w]ivrn-server|[a]lvr_client|[m]oonlight-qt' && return 0
    return 1
}

find_wifi_aspm_dir() {
    local d
    for d in /sys/class/net/wlan0/device/link /sys/class/net/wlanap/device/link /sys/class/ieee80211/*/device/link; do
        if [ -d "$d" ] && [ -e "$d/l1_aspm" ]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

read_u64() {
    local v
    v=$(cat "$1" 2>/dev/null) || v=0
    case "$v" in
        ''|*[!0-9]*) v=0 ;;
    esac
    printf '%s\n' "$v"
}

softap_is_running() {
    local st
    st=$(softapcmd status 2>/dev/null | head -n 1 || true)
    case "$st" in
        2*) return 0 ;;
    esac
    return 1
}

detect_vrlink_mode() {
    local delta_ap="$1"
    local delta_w0="$2"
    local socks estab has_ap has_w0 w0_ip ep_ip route_dev

    # Primary: live kernel-bound ESTAB UDP socket of vrlinkrunthread (works even at 0 B/s).
    socks=$(ss -unap 2>/dev/null | grep 'vrlinkrunthread' || true)
    estab=$(printf '%s\n' "$socks" | awk '$1 == "ESTAB"' || true)
    if [ -n "$estab" ]; then
        has_ap=0
        has_w0=0
        if printf '%s\n' "$estab" | grep -Eq '%wlanap:|10\.35\.78\.'; then
            has_ap=1
        fi
        if printf '%s\n' "$estab" | grep -Eq '%wlan0:'; then
            has_w0=1
        else
            w0_ip=$(wlan0_ipv4)
            if [ -n "$w0_ip" ] && printf '%s\n' "$estab" | grep -Fq "${w0_ip}:"; then
                has_w0=1
            fi
        fi

        if [ "$has_ap" -eq 1 ] && [ "$has_w0" -eq 0 ]; then
            printf 'dongle\n'
            return 0
        elif [ "$has_w0" -eq 1 ] && [ "$has_ap" -eq 0 ]; then
            printf 'router\n'
            return 0
        fi
    fi

    # Fallback 1: endpoint IP passed to run_vrlink.sh (-e <ip>~...).
    ep_ip=$(ps -eo args= 2>/dev/null | awk '
        /run_vrlink\.sh/ {
            for (i = 1; i < NF; i++) {
                if ($i == "-e") {
                    sub(/~.*/, "", $(i+1))
                    print $(i+1)
                    exit
                }
            }
        }
    ')
    if [ -n "$ep_ip" ]; then
        route_dev=$(ip -o route get "$ep_ip" 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')
        if [ "$route_dev" = "wlanap" ]; then
            printf 'dongle\n'
            return 0
        elif [ "$route_dev" = "wlan0" ]; then
            printf 'router\n'
            return 0
        fi
    fi

    # Fallback 2: interface traffic comparison.
    if [ "$delta_ap" -ge "$TRAFFIC_FALLBACK_BYTES" ] && [ "$delta_ap" -gt "$delta_w0" ]; then
        printf 'dongle\n'
        return 0
    elif [ "$delta_w0" -ge "$TRAFFIC_FALLBACK_BYTES" ] && [ "$delta_w0" -gt "$delta_ap" ]; then
        printf 'router\n'
        return 0
    fi

    printf 'unknown\n'
}

reg_matches_target() {
    [ -z "$REGDOM_TARGET" ] && return 0
    iw reg get 2>/dev/null | awk -v cc="$REGDOM_TARGET" '
        /^global$/ { section = "global"; next }
        /^phy#[0-9]+([[:space:]]|$)/ { section = "phy"; phy_seen = 1; next }
        $1 == "country" && $2 == (cc ":") {
            if (section == "global") global_ok = 1
            if (section == "phy") phy_ok = 1
        }
        END { exit !(global_ok && (!phy_seen || phy_ok)) }
    '
}

reg_attempts=0
reg_window_start=0
reg_last_attempt=0
reg_warned=0

repair_regdom() {
    [ -z "$REGDOM_TARGET" ] && return 0
    if reg_matches_target; then
        return 0
    fi
    local now
    now=$(date +%s)
    if (( now - reg_window_start >= 3600 )); then
        reg_attempts=0
        reg_window_start=$now
        reg_warned=0
    fi
    if (( reg_attempts >= 3 )); then
        if (( reg_warned == 0 )); then
            log "Regulatory domain is not ${REGDOM_TARGET}; stopped after three attempts in one hour."
            reg_warned=1
        fi
        return 0
    fi
    if (( now - reg_last_attempt < 5 )); then
        return 0
    fi
    reg_attempts=$((reg_attempts + 1))
    reg_last_attempt=$now
    log "Regulatory state is not ${REGDOM_TARGET}; requesting ${REGDOM_TARGET}."
    if ! iw reg set "$REGDOM_TARGET"; then
        log "ERROR: could not request ${REGDOM_TARGET} regulatory state."
        return 0
    fi
    sleep 1
    if reg_matches_target; then
        log "Regulatory state confirmed ${REGDOM_TARGET} (global + active phy)."
    else
        log "ERROR: ${REGDOM_TARGET} requested but global and active phy were not both confirmed."
    fi
}

wlan0_suppressed=0
wlanap_suppressed=0
scans_blocked_by_us=0
aspm_disabled_by_us=0
declare -A aspm_orig_vals=()
qos_installed_by_us=0
probe_filter_installed_by_us=0
saved_ap_ssid=""
saved_ap_pass=""

enable_vrlink_qos() {
    [ "$TAG_VRLINK_UPLINK_QOS" -ne 1 ] && return 0
    command -v nft >/dev/null 2>&1 || return 0
    nft delete table inet "$NFT_QOS_TABLE" >/dev/null 2>&1 || true
    if nft -f - <<EOF >/dev/null 2>&1
table inet ${NFT_QOS_TABLE} {
    chain output {
        type route hook output priority mangle; policy accept;
        oifname { "wlan0", "wlanap" } udp sport 10400 ip dscp set cs5
        oifname { "wlan0", "wlanap" } udp dport 10400 ip dscp set cs5
    }
}
EOF
    then
        qos_installed_by_us=1
        log "enabled SteamVR Link uplink QoS (nftables inet ${NFT_QOS_TABLE}: UDP 10400 -> DSCP CS5 / AC_VI)"
    else
        log "WARNING: failed to install nftables SteamVR Link uplink QoS table"
    fi
}

disable_vrlink_qos() {
    [ "$qos_installed_by_us" -ne 1 ] && return 0
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet "$NFT_QOS_TABLE" >/dev/null 2>&1 || true
    fi
    qos_installed_by_us=0
}

# Match: wlan0 egress, UDP dport 10400, payload bytes 0-11 = 33 4c 9b 45 | 02 00 00 00 | 01 00 00 00
# (MTU-probe request). Echo replies (mode 2) and all other vrlink traffic are untouched.
enable_vrlink_probe_filter() {
    nft delete table inet "$NFT_PROBE_TABLE" >/dev/null 2>&1 || true
    if nft -f - <<EOF >/dev/null 2>&1
table inet ${NFT_PROBE_TABLE} {
    chain output {
        type filter hook output priority -10; policy accept;
        oifname "wlan0" udp dport 10400 @th,64,64 0x334c9b4502000000 @th,128,32 0x01000000 counter drop
    }
}
EOF
    then
        probe_filter_installed_by_us=1
        log "enabled SteamVR Link MTU-probe filter on wlan0 (nftables inet ${NFT_PROBE_TABLE}, wlan0 mtu=$1)"
    else
        log "WARNING: failed to install nftables SteamVR Link MTU-probe filter"
    fi
}

disable_vrlink_probe_filter() {
    [ "$probe_filter_installed_by_us" -ne 1 ] && return 0
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet "$NFT_PROBE_TABLE" >/dev/null 2>&1 || true
    fi
    probe_filter_installed_by_us=0
    log "$1 -> removed SteamVR Link MTU-probe filter"
}

sync_vrlink_probe_filter() {
    [ "$DROP_VRLINK_MTU_PROBE" -ne 1 ] && return 0
    command -v nft >/dev/null 2>&1 || return 0
    local mtu
    mtu=$(read_u64 /sys/class/net/wlan0/mtu)
    # mtu=0 means wlan0 is absent right now: keep the (inert) rule so it is ready when wlan0 returns.
    if [ "$mtu" -ge "$PROBE_MTU_LIMIT" ]; then
        disable_vrlink_probe_filter "wlan0 mtu=${mtu} (probes do not fragment)"
    elif [ "$probe_filter_installed_by_us" -eq 0 ]; then
        enable_vrlink_probe_filter "$mtu"
    fi
}

disable_pcie_aspm() {
    local reason="$1"
    [ "$DISABLE_ASPM_ON_STREAM" -eq 0 ] && return 0
    local dir k val changed=0
    dir=$(find_wifi_aspm_dir) || return 0

    # Snapshot all original values BEFORE writing any 0 (clearing l1_aspm also clears l1_1/l1_2).
    if [ "$aspm_disabled_by_us" -eq 0 ]; then
        for k in $ASPM_KNOBS; do
            [ -r "$dir/$k" ] || continue
            val=$(cat "$dir/$k" 2>/dev/null || echo "")
            if [ -z "${aspm_orig_vals[$k]:-}" ] && [ -n "$val" ]; then
                aspm_orig_vals[$k]="$val"
            fi
        done
    fi

    for k in $ASPM_KNOBS; do
        [ -w "$dir/$k" ] || continue
        val=$(cat "$dir/$k" 2>/dev/null || echo "")
        if [ "$val" != "0" ]; then
            printf '0' > "$dir/$k" 2>/dev/null && changed=1 || true
        fi
    done

    if [ "$aspm_disabled_by_us" -eq 0 ]; then
        aspm_disabled_by_us=1
        log "${reason} -> disabled Wi-Fi PCIe ASPM (${dir})"
    elif [ "$changed" -eq 1 ]; then
        log "${reason} -> re-disabled Wi-Fi PCIe ASPM after driver reset (${dir})"
    fi
}

restore_pcie_aspm() {
    local reason="$1"
    [ "$aspm_disabled_by_us" -ne 1 ] && return 0
    local dir k orig
    dir=$(find_wifi_aspm_dir) || dir=""
    if [ -n "$dir" ]; then
        for k in $ASPM_KNOBS; do
            [ -w "$dir/$k" ] || continue
            orig="${aspm_orig_vals[$k]:-1}"
            printf '%s' "$orig" > "$dir/$k" 2>/dev/null || true
        done
    fi
    aspm_disabled_by_us=0
    aspm_orig_vals=()
    log "${reason} -> restored Wi-Fi PCIe ASPM"
}

suppress_wlan0() {
    [ "$DONGLE_SUPPRESS_WLAN0" -ne 1 ] && return 0
    local st
    st=$(state_of)
    if [ "$st" = "unmanaged" ]; then
        wlan0_suppressed=1
        return 0
    fi
    if [ "$st" = "connected" ] || [ "$st" = "connecting" ]; then
        nmcli device disconnect wlan0 >/dev/null 2>&1 || true
    fi
    if nmcli device set wlan0 managed no >/dev/null 2>&1; then
        wlan0_suppressed=1
        log "dongle stream active -> wlan0 managed no (was:${st})"
    fi
}

restore_wlan0() {
    local reason="$1"
    local st
    st=$(state_of)
    if [ "$st" = "unmanaged" ]; then
        if nmcli device set wlan0 managed yes >/dev/null 2>&1; then
            log "${reason} -> wlan0 managed yes (was:unmanaged)"
        fi
    fi
    wlan0_suppressed=0
}

save_softap_creds() {
    local line st_line
    if [ -r "$SOFTAP_LASTSTATE" ]; then
        line=$(head -n 1 "$SOFTAP_LASTSTATE" 2>/dev/null || true)
        if [ -n "$line" ]; then
            printf '%s\n' "$line" > "$SOFTAP_SAVED_STATE" 2>/dev/null || true
        fi
    fi
    # Parse live SSID/password from `softapcmd status` (tab-separated: 2\tSoftAP Running\t<ssid>\t<pass>).
    st_line=$(softapcmd status 2>/dev/null | head -n 1 || true)
    if printf '%s\n' "$st_line" | grep -q '^2'; then
        saved_ap_ssid=$(printf '%s\n' "$st_line" | awk -F'\t' '{print $3}')
        saved_ap_pass=$(printf '%s\n' "$st_line" | awk -F'\t' '{print $4}')
    fi
}

enforce_scan_block() {
    [ -w "$BLOCK_SCANS_PARAM" ] || return 0
    if [ "$(cat "$BLOCK_SCANS_PARAM" 2>/dev/null || echo 0)" = "0" ]; then
        printf '6' > "$BLOCK_SCANS_PARAM" 2>/dev/null || true
        scans_blocked_by_us=1
        log "router stream active -> set cfg80211_block_scans=6"
    fi
}

release_scan_block() {
    [ "$scans_blocked_by_us" -ne 1 ] && return 0
    if [ -w "$BLOCK_SCANS_PARAM" ]; then
        printf '0' > "$BLOCK_SCANS_PARAM" 2>/dev/null || true
    fi
    scans_blocked_by_us=0
}

suppress_wlanap() {
    [ "$ROUTER_TEARDOWN_WLANAP" -ne 1 ] && return 0
    [ "$wlanap_suppressed" -eq 1 ] && return 0
    # Safety: never tear down wlanap unless wlan0 is actually connected.
    [ "$(state_of)" != "connected" ] && return 0
    # Avoid polling softapcmd IPC every 2 s when no wlanap interface exists.
    [ -d /sys/class/net/wlanap ] || return 0
    softap_is_running || return 0

    save_softap_creds
    if [ -z "$saved_ap_ssid" ] || [ -z "$saved_ap_pass" ]; then
        log "router stream active -> skipped wlanap teardown (could not read SSID/password to restore)"
        return 0
    fi
    if softapcmd teardown >/dev/null 2>&1; then
        wlanap_suppressed=1
        log "router stream active on wlan0 -> softapcmd teardown (saved ssid=${saved_ap_ssid})"
        sleep 1
        if is_streaming && [ "$(state_of)" = "connected" ]; then
            enforce_scan_block
        fi
    fi
}

restore_wlanap() {
    local reason="$1"
    [ "$wlanap_suppressed" -ne 1 ] && return 0

    local ssid="$saved_ap_ssid"
    local pass="$saved_ap_pass"
    if [ -z "$ssid" ] || [ -z "$pass" ]; then
        if [ -r "$SOFTAP_SAVED_STATE" ]; then
            ssid=$(awk -F'\t' '{print $2}' "$SOFTAP_SAVED_STATE" 2>/dev/null || true)
            pass=$(awk -F'\t' '{print $3}' "$SOFTAP_SAVED_STATE" 2>/dev/null || true)
        fi
    fi

    if [ -n "$ssid" ] && [ -n "$pass" ]; then
        softapcmd create "$ssid" "$pass" hbs6 noroute >/dev/null 2>&1 || true
        sleep 3
    fi

    if ! softap_is_running; then
        if [ -r "$SOFTAP_SAVED_STATE" ]; then
            cp -f "$SOFTAP_SAVED_STATE" "$SOFTAP_LASTSTATE" 2>/dev/null || true
        fi
        systemctl restart softapmanager >/dev/null 2>&1 || true
        sleep 3
    fi

    if softap_is_running; then
        log "${reason} -> wlanap restored (ssid=${ssid:-unknown})"
    else
        log "WARNING: ${reason} -> wlanap restore requested but softapcmd status did not report running yet"
    fi
    wlanap_suppressed=0
}

cleaned=0
cleanup() {
    [ "$cleaned" -eq 1 ] && return 0
    cleaned=1
    disable_vrlink_qos
    disable_vrlink_probe_filter "service stopping"
    restore_pcie_aspm "service stopping"
    release_scan_block
    restore_wlan0 "service stopping"
    restore_wlanap "service stopping"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

stream_label=no
is_streaming && stream_label=yes
log "frame-SLO started stream=${stream_label} wlan0=$(state_of) regdom_target=${REGDOM_TARGET:-none} router_teardown_wlanap=${ROUTER_TEARDOWN_WLANAP} dongle_suppress_wlan0=${DONGLE_SUPPRESS_WLAN0} disable_aspm=${DISABLE_ASPM_ON_STREAM} vrlink_uplink_qos=${TAG_VRLINK_UPLINK_QOS} drop_vrlink_mtu_probe=${DROP_VRLINK_MTU_PROBE}"

# Wait for wireless phy on cold boot (dynamic phy name, survives module reloads).
for ((i = 0; i < 30; i++)); do
    [ -n "$(first_phy)" ] && break
    sleep 1
done

repair_regdom
enable_vrlink_qos
sync_vrlink_probe_filter

prev_ap_rx=$(read_u64 /sys/class/net/wlanap/statistics/rx_bytes)
prev_ap_tx=$(read_u64 /sys/class/net/wlanap/statistics/tx_bytes)
prev_w0_rx=$(read_u64 /sys/class/net/wlan0/statistics/rx_bytes)
prev_w0_tx=$(read_u64 /sys/class/net/wlan0/statistics/tx_bytes)

active_mode="none"
idle_ticks=0
aspm_idle_ticks=0
w0_lost_ticks=0
tick=0

while :; do
    sleep 2
    tick=$((tick + 1))

    if (( tick % 5 == 0 )); then
        repair_regdom
        sync_vrlink_probe_filter
    fi

    ap_rx=$(read_u64 /sys/class/net/wlanap/statistics/rx_bytes)
    ap_tx=$(read_u64 /sys/class/net/wlanap/statistics/tx_bytes)
    delta_ap=$((10#$ap_rx - 10#$prev_ap_rx + 10#$ap_tx - 10#$prev_ap_tx))
    [ "$delta_ap" -lt 0 ] && delta_ap=0
    prev_ap_rx=$ap_rx
    prev_ap_tx=$ap_tx

    w0_rx=$(read_u64 /sys/class/net/wlan0/statistics/rx_bytes)
    w0_tx=$(read_u64 /sys/class/net/wlan0/statistics/tx_bytes)
    delta_w0=$((10#$w0_rx - 10#$prev_w0_rx + 10#$w0_tx - 10#$prev_w0_tx))
    [ "$delta_w0" -lt 0 ] && delta_w0=0
    prev_w0_rx=$w0_rx
    prev_w0_tx=$w0_tx

    vrlink_active=0
    if is_streaming; then
        vrlink_active=1
    fi

    # On-demand Wi-Fi PCIe ASPM management (covers VR Link, Virtual Desktop, ALVR, WiVRn, Moonlight, etc.)
    if [ "$DISABLE_ASPM_ON_STREAM" -eq 2 ]; then
        disable_pcie_aspm "always-off policy"
    elif [ "$DISABLE_ASPM_ON_STREAM" -eq 1 ]; then
        total_wifi_delta=$((delta_ap + delta_w0))
        if [ "$vrlink_active" -eq 1 ]; then
            aspm_idle_ticks=0
            disable_pcie_aspm "vrlink active"
        elif [ "$total_wifi_delta" -ge "$ASPM_TRAFFIC_THRESHOLD_BYTES" ]; then
            aspm_idle_ticks=0
            disable_pcie_aspm "active Wi-Fi stream ($((total_wifi_delta / 250000)) Mbps)"
        elif is_other_streamer; then
            aspm_idle_ticks=0
            disable_pcie_aspm "VR/game streamer process active"
        else
            aspm_idle_ticks=$((aspm_idle_ticks + 1))
            if [ "$aspm_disabled_by_us" -eq 1 ] && [ "$aspm_idle_ticks" -ge "$ASPM_IDLE_TICKS" ]; then
                restore_pcie_aspm "Wi-Fi idle"
            fi
        fi
    fi

    if [ "$vrlink_active" -eq 1 ]; then
        idle_ticks=0
        detected=$(detect_vrlink_mode "$delta_ap" "$delta_w0")

        # Latch active_mode while VR Link is alive; only switch if explicitly detected.
        if [ "$detected" != "unknown" ] && [ "$detected" != "$active_mode" ]; then
            log "vrlink transport detected: ${detected} (prev=${active_mode})"
            if [ "$active_mode" = "dongle" ] && [ "$detected" = "router" ]; then
                restore_wlan0 "switched to router stream"
            elif [ "$active_mode" = "router" ] && [ "$detected" = "dongle" ]; then
                restore_wlanap "switched to dongle stream"
            fi
            active_mode="$detected"
        fi

        if [ "$active_mode" = "dongle" ]; then
            w0_lost_ticks=0
            suppress_wlan0
        elif [ "$active_mode" = "router" ]; then
            if [ "$(state_of)" = "connected" ]; then
                w0_lost_ticks=0
                if iw dev wlan0 get power_save 2>/dev/null | grep -qi ': on'; then
                    iw dev wlan0 set power_save off >/dev/null 2>&1 || true
                fi
                suppress_wlanap
                enforce_scan_block
            else
                w0_lost_ticks=$((w0_lost_ticks + 1))
                if [ "$w0_lost_ticks" -ge 3 ]; then
                    release_scan_block
                    restore_wlanap "wlan0 disconnected during router mode"
                    active_mode="none"
                fi
            fi
        fi
    else
        w0_lost_ticks=0
        idle_ticks=$((idle_ticks + 1))
        if [ "$idle_ticks" -ge 3 ]; then
            release_scan_block
            if [ "$wlan0_suppressed" -eq 1 ]; then
                restore_wlan0 "vrlink inactive"
            fi
            if [ "$wlanap_suppressed" -eq 1 ]; then
                restore_wlanap "vrlink inactive"
            fi
            active_mode="none"
        fi
    fi
done
