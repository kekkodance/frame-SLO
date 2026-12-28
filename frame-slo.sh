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
#      (ss -unap on vrlinkrunthread) and releases it after link loss:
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
#   6) Restores interface settings and PCIe ASPM after use, and reconciles the
#      service-wide nftables tables until shutdown.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

LOG=/run/frame-slo.log
STATE_DIR=/run/frame-slo
WLAN0_STATE="$STATE_DIR/wlan0"
WLANAP_STATE="$STATE_DIR/wlanap"
SCAN_STATE="$STATE_DIR/scans"
POWER_SAVE_STATE="$STATE_DIR/power-save"
ASPM_STATE="$STATE_DIR/aspm"
BLOCK_SCANS_PARAM=/sys/module/cfg80211/parameters/cfg80211_block_scans

# Configurable via /etc/default/frame-slo
ROUTER_TEARDOWN_WLANAP="${ROUTER_TEARDOWN_WLANAP:-1}"
DONGLE_SUPPRESS_WLAN0="${DONGLE_SUPPRESS_WLAN0:-1}"
REGDOM_TARGET="${REGDOM_TARGET:-}"        # e.g. "US" (empty = do not touch regdom)
# PCIe ASPM control on WCN7850: 1=disable on active stream/traffic (zero idle drain), 2=always disable, 0=untouched
DISABLE_ASPM_ON_STREAM="${DISABLE_ASPM_ON_STREAM:-1}"
ASPM_TRAFFIC_THRESHOLD_BYTES="${ASPM_TRAFFIC_THRESHOLD_BYTES:-1000000}"  # 1 MB / 2 s = 4 Mbps
ASPM_IDLE_TICKS="${ASPM_IDLE_TICKS:-5}"                                  # 5 * 2 s = 10 s hysteresis
ASPM_KNOBS="l0s_aspm l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm"
# Tag outbound SteamVR Link UDP port 10400 packets as DSCP CS5 (40 / WMM AC_VI) via nftables
TAG_VRLINK_UPLINK_QOS="${TAG_VRLINK_UPLINK_QOS:-1}"
NFT_QOS_TABLE="frame_slo_qos"
# 1=drop on standard MTU; 2=drop regardless of local MTU (PC plain UDP); 0=leave alone
DROP_VRLINK_MTU_PROBE="${DROP_VRLINK_MTU_PROBE:-1}"
NFT_PROBE_TABLE="frame_slo_mtuprobe"
PROBE_MTU_LIMIT=3180   # largest probe (3152 B payload) + 28 B IPv4/UDP headers

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"
}

save_state() {
    local file="$1"
    shift
    (umask 077; printf '%s\n' "$@" > "$file.tmp") && mv -fT -- "$file.tmp" "$file"
}

state_of() {
    local value
    value=$(timeout 3s nmcli -g GENERAL.STATE device show wlan0 2>/dev/null) || return 1
    printf '%s\n' "${value%% *}"
}

wlan0_profile() {
    timeout 3s nmcli -t -f UUID,DEVICE connection show --active 2>/dev/null |
        awk -F: '$2 == "wlan0" { print $1; exit }'
}

is_streaming() {
    ps -eo comm= 2>/dev/null | grep -qx 'vrlinkrunthread' && return 0
    ps -eo args= 2>/dev/null | grep -q '/opt/steamvr/tools/vrlink/bin/linuxarm64/run_vrlink[.]sh' && return 0
    return 1
}

find_wifi_aspm_dir() {
    local d
    for d in /sys/class/net/wlan0/device /sys/class/net/wlanap/device /sys/class/ieee80211/*/device; do
        if [ -d "$d/link" ] && [ "$(cat "$d/vendor" 2>/dev/null)" = "0x17cb" ] &&
           [ "$(cat "$d/device" 2>/dev/null)" = "0x1107" ]; then
            readlink -f -- "$d/link"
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

softap_credentials() {
    local status
    status=$(timeout 3s softapcmd status 2>/dev/null) || return 1
    printf '%s\n' "$status" |
        awk -F '\t' 'NR == 1 && $1 == "2" && NF == 4 && $3 != "" && $4 != "" { print $3; print $4 }'
}

detect_vrlink_mode() {
    local addresses sockets detected
    addresses=$(ip -o addr show 2>/dev/null) || return 1
    sockets=$(timeout 3s ss -H -unap 2>/dev/null) || return 1
    # Inspect the local endpoint, not peer IPs or aggregate interface traffic.
    detected=$(printf '%s\n' "$sockets" | ADDRESSES="$addresses" awk '
        BEGIN {
            n = split(ENVIRON["ADDRESSES"], rows, "\n")
            for (i = 1; i <= n; i++) {
                split(rows[i], fields, " ")
                sub(/\/.*/, "", fields[4])
                if (fields[2] == "wlan0") station[fields[4]] = 1
                if (fields[2] == "wlanap") ap[fields[4]] = 1
            }
        }
        ($1 == "ESTAB" || $2 == "ESTAB") && index($0, "\"vrlinkrunthread\",") {
            local_addr = ($1 == "ESTAB" ? $4 : $5)
            sub(/:[^:]*$/, "", local_addr)
            gsub(/[\[\]]/, "", local_addr)
            sub(/^::ffff:/, "", local_addr)
            if (local_addr ~ /%wlan0$/ || local_addr in station) router = 1
            if (local_addr ~ /%wlanap$/ || local_addr in ap) dongle = 1
        }
        END {
            if (router && !dongle) print "router"
            if (dongle && !router) print "dongle"
        }
    ')
    case "$detected" in
        router)
            [ "$(state_of)" = "100" ] || return 1
            ;;
        dongle)
            timeout 3s iw dev wlanap station dump 2>/dev/null | grep -q '^Station ' || return 1
            ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$detected"
}

reg_matches_target() {
    [ -z "$REGDOM_TARGET" ] && return 0
    local phy
    phy=$(cat /sys/class/net/wlan0/phy80211/index 2>/dev/null ||
          cat /sys/class/net/wlanap/phy80211/index 2>/dev/null) || return 1
    iw reg get 2>/dev/null | awk -v cc="$REGDOM_TARGET" -v phy="phy#$phy" '
        /^global$/ { section = "global"; next }
        /^phy#[0-9]+([[:space:]]|$)/ { section = $1; next }
        $1 == "country" && $2 == (cc ":") {
            if (section == "global") global_ok = 1
            if (section == phy) phy_ok = 1
        }
        END { exit !(global_ok && phy_ok) }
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

remove_nft_table() {
    nft list table inet "$1" >/dev/null 2>&1 || return 0
    nft delete table inet "$1" >/dev/null 2>&1
}

sync_vrlink_qos() {
    command -v nft >/dev/null 2>&1 || return 0
    if [ "$TAG_VRLINK_UPLINK_QOS" != 1 ]; then
        remove_nft_table "$NFT_QOS_TABLE"
        return
    fi
    nft list table inet "$NFT_QOS_TABLE" >/dev/null 2>&1 && return 0
    if nft -f - <<EOF >/dev/null 2>&1
table inet ${NFT_QOS_TABLE} {
    chain output {
        type route hook output priority mangle; policy accept;
        oifname { "wlan0", "wlanap" } udp sport 10400 ip dscp set cs5
        oifname { "wlan0", "wlanap" } udp dport 10400 ip dscp set cs5
        oifname { "wlan0", "wlanap" } udp sport 10400 ip6 dscp set cs5
        oifname { "wlan0", "wlanap" } udp dport 10400 ip6 dscp set cs5
    }
}
EOF
    then
        log "enabled SteamVR Link uplink QoS (nftables inet ${NFT_QOS_TABLE}: UDP 10400 -> DSCP CS5 / AC_VI)"
    else
        log "WARNING: failed to install nftables SteamVR Link uplink QoS table"
    fi
}

# Match: wlan0 egress, UDP dport 10400, payload bytes 0-11 = 33 4c 9b 45 | 02 00 00 00 | 01 00 00 00
# (MTU-probe request). Echo replies (mode 2) and all other vrlink traffic are untouched.
enable_vrlink_probe_filter() {
    if nft -f - <<EOF >/dev/null 2>&1
table inet ${NFT_PROBE_TABLE} {
    chain output {
        type filter hook output priority -10; policy accept;
        oifname "wlan0" udp dport 10400 @th,64,64 0x334c9b4502000000 @th,128,32 0x01000000 counter drop
    }
}
EOF
    then
        log "enabled SteamVR Link MTU-probe filter on wlan0 (nftables inet ${NFT_PROBE_TABLE}, wlan0 mtu=$1)"
    else
        log "WARNING: failed to install nftables SteamVR Link MTU-probe filter"
    fi
}

sync_vrlink_probe_filter() {
    command -v nft >/dev/null 2>&1 || return 0
    local mtu
    mtu=$(read_u64 /sys/class/net/wlan0/mtu)
    if [ "$DROP_VRLINK_MTU_PROBE" = 0 ] ||
       { [ "$DROP_VRLINK_MTU_PROBE" = 1 ] && [ "$mtu" -ge "$PROBE_MTU_LIMIT" ]; }; then
        remove_nft_table "$NFT_PROBE_TABLE"
    elif ! nft list table inet "$NFT_PROBE_TABLE" >/dev/null 2>&1; then
        enable_vrlink_probe_filter "$mtu"
    fi
}

disable_pcie_aspm() {
    local reason="$1"
    local dir k changed=0 may_disable_l1=1
    local -a state=()
    dir=$(find_wifi_aspm_dir) || return 0

    if [ -f "$ASPM_STATE" ]; then
        mapfile -t state < "$ASPM_STATE" || return 1
        [ "${state[0]:-}" = "$dir" ] || return 1
    else
        state=("$dir")
        # Turning off L1 also disables its substates. Leave L1 alone if a
        # visible substate is off or unreadable and we cannot undo that change.
        for k in l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do
            if [ -e "$dir/$k" ] &&
               { [ ! -w "$dir/$k" ] || [ "$(cat "$dir/$k" 2>/dev/null)" != 1 ]; }; then
                may_disable_l1=0
            fi
        done
        for k in $ASPM_KNOBS; do
            if [ "$k" = l1_aspm ] && [ "$may_disable_l1" -eq 0 ]; then continue; fi
            [ -w "$dir/$k" ] && [ "$(cat "$dir/$k" 2>/dev/null)" = 1 ] && state+=("$k")
        done
        [ "${#state[@]}" -gt 1 ] || return 0
        save_state "$ASPM_STATE" "${state[@]}" || return 1
    fi

    for k in "${state[@]:1}"; do
        if [ "$(cat "$dir/$k" 2>/dev/null)" = 1 ]; then
            if printf '0' > "$dir/$k" 2>/dev/null; then
                changed=1
            else
                log "WARNING: could not disable Wi-Fi PCIe $k"
            fi
        fi
    done
    if [ "$changed" -eq 1 ]; then
        log "$reason -> applied Wi-Fi PCIe ASPM overrides ($dir)"
    fi
}

restore_pcie_aspm() {
    local reason="$1"
    [ -f "$ASPM_STATE" ] || return 0
    local dir k
    local -a state pending
    mapfile -t state < "$ASPM_STATE" || return 1
    dir="${state[0]:-}"
    [ -n "$dir" ] && [ "$(cat "$dir/../vendor" 2>/dev/null)" = 0x17cb ] &&
        [ "$(cat "$dir/../device" 2>/dev/null)" = 0x1107 ] || return 1
    pending=("$dir")
    for k in "${state[@]:1}"; do
        if [ "$(cat "$dir/$k" 2>/dev/null)" != 1 ] &&
           { [ ! -w "$dir/$k" ] || ! printf '1' > "$dir/$k" 2>/dev/null ||
             [ "$(cat "$dir/$k" 2>/dev/null)" != 1 ]; }; then
            pending+=("$k")
        fi
    done
    if [ "${#pending[@]}" -gt 1 ]; then
        save_state "$ASPM_STATE" "${pending[@]}"
        return 1
    fi
    rm -f -- "$ASPM_STATE" || return 1
    log "$reason -> restored Wi-Fi PCIe ASPM"
}

suppress_wlan0() {
    [ "$DONGLE_SUPPRESS_WLAN0" = 1 ] || return 0
    local st profile
    st=$(state_of) || return 0
    [ "$st" != 10 ] || return 0
    if [ ! -f "$WLAN0_STATE" ]; then
        profile=$(wlan0_profile)
        if [ "$st" = 100 ] && [ -z "$profile" ]; then return 1; fi
        save_state "$WLAN0_STATE" "$profile" || return 1
    fi
    # Unmanaging deactivates the link without setting NM's manual-disconnect flag.
    if timeout 4s nmcli device set wlan0 managed no >/dev/null 2>&1; then
        log "dongle stream active -> wlan0 managed no (was:$st)"
    fi
}

restore_wlan0() {
    local reason="$1"
    [ -f "$WLAN0_STATE" ] || return 0
    local st profile saved_profile
    IFS= read -r saved_profile < "$WLAN0_STATE" || return 1
    st=$(state_of) || return 1
    if [ "$st" = 10 ]; then
        timeout 4s nmcli device set wlan0 managed yes >/dev/null 2>&1 || return 1
        st=$(state_of) || return 1
        [ "$st" != 10 ] || return 1
    fi
    if [ -n "$saved_profile" ]; then
        profile=$(wlan0_profile)
        if [ "$st" = 100 ] && [ -n "$profile" ]; then
            # A different profile may have been brought up by the user meanwhile.
            :
        elif [ "$st" = 30 ] || [ "$st" = 120 ]; then
            timeout 8s nmcli --wait 6 connection up uuid "$saved_profile" ifname wlan0 >/dev/null 2>&1 || return 1
            [ "$(state_of)" = 100 ] && [ "$(wlan0_profile)" = "$saved_profile" ] || return 1
        else
            return 1
        fi
    fi
    rm -f -- "$WLAN0_STATE" || return 1
    log "$reason -> wlan0 management restored"
}

enforce_scan_block() {
    [ -w "$BLOCK_SCANS_PARAM" ] || return 0
    if [ "$(cat "$BLOCK_SCANS_PARAM" 2>/dev/null)" = 0 ] &&
       save_state "$SCAN_STATE" 0 &&
       printf '6' > "$BLOCK_SCANS_PARAM" 2>/dev/null &&
       [ "$(cat "$BLOCK_SCANS_PARAM" 2>/dev/null)" = 6 ]; then
        log "router stream active -> set cfg80211_block_scans=6"
    fi
}

release_scan_block() {
    [ -f "$SCAN_STATE" ] || return 0
    local current
    if [ -e "$BLOCK_SCANS_PARAM" ]; then
        current=$(cat "$BLOCK_SCANS_PARAM" 2>/dev/null) || return 1
        if [ "$current" = 6 ]; then
            printf '0' > "$BLOCK_SCANS_PARAM" 2>/dev/null || return 1
            [ "$(cat "$BLOCK_SCANS_PARAM" 2>/dev/null)" = 0 ] || return 1
        fi
    fi
    rm -f -- "$SCAN_STATE"
}

wlan0_power_save() {
    timeout 3s iw dev wlan0 get power_save 2>/dev/null | awk '$1 == "Power" && $2 == "save:" { print $3 }'
}

suppress_power_save() {
    if [ "$(wlan0_power_save)" = on ]; then
        save_state "$POWER_SAVE_STATE" on || return 1
        timeout 3s iw dev wlan0 set power_save off >/dev/null 2>&1
    fi
}

restore_power_save() {
    [ -f "$POWER_SAVE_STATE" ] || return 0
    local current
    current=$(wlan0_power_save)
    if [ "$current" = off ]; then
        timeout 3s iw dev wlan0 set power_save on >/dev/null 2>&1 || return 1
        current=$(wlan0_power_save)
    fi
    [ "$current" = on ] || return 1
    rm -f -- "$POWER_SAVE_STATE"
}

suppress_wlanap() {
    [ "$ROUTER_TEARDOWN_WLANAP" = 1 ] && [ -d /sys/class/net/wlanap ] || return 0
    local credentials
    credentials=$(softap_credentials) || return 1
    [ -n "$credentials" ] || return 0
    if [ -f "$WLANAP_STATE" ]; then
        # Leave a newly configured AP alone.
        [ "$credentials" = "$(cat "$WLANAP_STATE")" ] || return 0
    else
        save_state "$WLANAP_STATE" "$credentials" || return 1
        softapmanager_restarted=0
        next_ap_create=0
    fi
    if timeout 3s softapcmd teardown >/dev/null 2>&1; then
        log "router stream active -> requested SoftAP teardown"
    fi
}

next_ap_create=0
softapmanager_restarted=0
restore_wlanap() {
    local reason="$1"
    [ -f "$WLANAP_STATE" ] || return 0
    local current expected st
    local -a credentials
    current=$(softap_credentials) || return 1
    expected=$(cat "$WLANAP_STATE") || return 1
    if [ -n "$current" ]; then
        if [ "$current" = "$expected" ]; then
            log "$reason -> wlanap restored"
        else
            log "$reason -> wlanap is already running with a different configuration"
        fi
        rm -f -- "$WLANAP_STATE"
        softapmanager_restarted=0
        next_ap_create=0
        return
    fi
    if [ "$SECONDS" -ge "$next_ap_create" ]; then
        mapfile -t credentials < "$WLANAP_STATE" || return 1
        if [ "${#credentials[@]}" -eq 2 ] && [ -n "${credentials[0]}" ] && [ -n "${credentials[1]}" ]; then
            # Clear softapmanager's cached 6 GHz STA frequency once when wlan0 is disconnected,
            # otherwise HBS6 splits AP down to 5 GHz 80 MHz instead of 6 GHz 160 MHz.
            st=$(state_of 2>/dev/null || true)
            if [ "$st" != 100 ] && [ "$softapmanager_restarted" -eq 0 ]; then
                softapmanager_restarted=1
                if timeout 8s systemctl restart softapmanager >/dev/null 2>&1; then
                    log "$reason -> restarted softapmanager (wlan0 disconnected, clearing cached STA band)"
                    sleep 1
                fi
                current=$(softap_credentials 2>/dev/null || true)
                if [ -n "$current" ]; then
                    if [ "$current" = "$expected" ]; then
                        log "$reason -> wlanap restored"
                    else
                        log "$reason -> wlanap is already running with a different configuration"
                    fi
                    rm -f -- "$WLANAP_STATE"
                    softapmanager_restarted=0
                    next_ap_create=0
                    return 0
                fi
            fi
            if ! timeout 3s softapcmd create "${credentials[0]}" "${credentials[1]}" hbs6 noroute >/dev/null 2>&1; then
                log "WARNING: $reason -> SoftAP recreation failed; keeping saved credentials for retry"
            fi
            # softapmanager takes ~5-7s for firewall-cmd, hostapd, and refresh; do not interrupt it.
            next_ap_create=$((SECONDS + 15))
        fi
    fi
    return 1
}

restore_interfaces() {
    local failed=0
    release_scan_block || failed=1
    restore_power_save || failed=1
    restore_wlan0 "$1" || failed=1
    restore_wlanap "$1" || failed=1
    return "$failed"
}

recover() {
    local failed attempt
    for attempt in 1 2 3; do
        failed=0
        restore_interfaces "$1" || failed=1
        restore_pcie_aspm "$1" || failed=1
        if [ "$failed" -eq 0 ]; then return 0; fi
        if [ "$attempt" -lt 3 ]; then sleep 3; fi
    done
    log "WARNING: recovery incomplete; state saved in $STATE_DIR"
    return 1
}

install -d -m 0700 "$STATE_DIR" || exit 1
exec 7>"$STATE_DIR/watcher.lock"
exec 8>"$STATE_DIR/wifi.lock"
if [ "${1:-}" = --recover ]; then
    flock -w 8 7 && flock -w 8 8 || exit 1
    cleanup_failed=0
    if command -v nft >/dev/null 2>&1; then
        remove_nft_table "$NFT_QOS_TABLE" || cleanup_failed=1
        remove_nft_table "$NFT_PROBE_TABLE" || cleanup_failed=1
    fi
    recover "service recovery" || cleanup_failed=1
    exit "$cleanup_failed"
fi
flock -n 7 || { log "ERROR: another frame-SLO watcher is running"; exit 1; }

for toggle in "$ROUTER_TEARDOWN_WLANAP" "$DONGLE_SUPPRESS_WLAN0" "$TAG_VRLINK_UPLINK_QOS"; do
    case "$toggle" in 0|1) ;; *) log "ERROR: expected 0 or 1 for a feature toggle"; exit 1 ;; esac
done
for mode in "$DISABLE_ASPM_ON_STREAM" "$DROP_VRLINK_MTU_PROBE"; do
    case "$mode" in 0|1|2) ;; *) log "ERROR: expected 0, 1 or 2 for ASPM and probe settings"; exit 1 ;; esac
done
for number in "$ASPM_TRAFFIC_THRESHOLD_BYTES" "$ASPM_IDLE_TICKS"; do
    if ! [[ "$number" =~ ^[0-9]{1,9}$ ]] || [ "$number" -eq 0 ]; then
        log "ERROR: expected a positive integer for ASPM traffic and idle settings"
        exit 1
    fi
done
if [ -n "$REGDOM_TARGET" ] && ! [[ "$REGDOM_TARGET" =~ ^[A-Z]{2}$ ]]; then
    log "ERROR: expected a two-letter REGDOM_TARGET or an empty value"
    exit 1
fi

trap 'exit 0' TERM INT

stream_label=no
is_streaming && stream_label=yes
log "frame-SLO started stream=${stream_label} wlan0=$(state_of) regdom_target=${REGDOM_TARGET:-none} router_teardown_wlanap=${ROUTER_TEARDOWN_WLANAP} dongle_suppress_wlan0=${DONGLE_SUPPRESS_WLAN0} disable_aspm=${DISABLE_ASPM_ON_STREAM} vrlink_uplink_qos=${TAG_VRLINK_UPLINK_QOS} drop_vrlink_mtu_probe=${DROP_VRLINK_MTU_PROBE}"

if flock -w 8 8; then
    sync_vrlink_qos
    sync_vrlink_probe_filter
    recover "watcher startup" || true
    repair_regdom
    flock -u 8
fi

prev_ap_rx=$(read_u64 /sys/class/net/wlanap/statistics/rx_bytes)
prev_ap_tx=$(read_u64 /sys/class/net/wlanap/statistics/tx_bytes)
prev_w0_rx=$(read_u64 /sys/class/net/wlan0/statistics/rx_bytes)
prev_w0_tx=$(read_u64 /sys/class/net/wlan0/statistics/tx_bytes)

active_mode="none"
aspm_idle_ticks=0
unconfirmed_ticks=0
tick=0

while :; do
    sleep 2
    flock -n 8 || continue
    tick=$((tick + 1))

    if (( tick % 5 == 0 )); then
        repair_regdom
        sync_vrlink_qos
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

    detected=""
    if is_streaming; then
        detected=$(detect_vrlink_mode) || detected=""
    fi

    # On-demand Wi-Fi PCIe ASPM management (covers VR Link, Virtual Desktop, ALVR, WiVRn, Moonlight, etc.)
    if [ "$DISABLE_ASPM_ON_STREAM" -eq 2 ]; then
        disable_pcie_aspm "always-off policy"
    elif [ "$DISABLE_ASPM_ON_STREAM" -eq 1 ]; then
        total_wifi_delta=$((delta_ap + delta_w0))
        if [ -n "$detected" ]; then
            aspm_idle_ticks=0
            disable_pcie_aspm "vrlink active"
        elif [ "$total_wifi_delta" -ge "$ASPM_TRAFFIC_THRESHOLD_BYTES" ]; then
            aspm_idle_ticks=0
            disable_pcie_aspm "active Wi-Fi stream ($((total_wifi_delta / 250000)) Mbps)"
        else
            aspm_idle_ticks=$((aspm_idle_ticks + 1))
            if [ "$aspm_idle_ticks" -ge "$ASPM_IDLE_TICKS" ]; then
                restore_pcie_aspm "Wi-Fi idle"
            fi
        fi
    fi

    if [ -z "$detected" ]; then
        if [ "$unconfirmed_ticks" -lt 3 ]; then unconfirmed_ticks=$((unconfirmed_ticks + 1)); fi
        if [ "$active_mode" = none ] || [ "$unconfirmed_ticks" -ge 3 ]; then
            active_mode="none"
            restore_interfaces "VR Link inactive or transport lost" || true
        fi
    else
        unconfirmed_ticks=0
        if [ "$detected" != "$active_mode" ]; then
            active_mode="none"
            if restore_interfaces "VR Link transport changed"; then
                active_mode="$detected"
                log "vrlink transport verified: $active_mode"
            fi
        fi
        case "$active_mode" in
            dongle) suppress_wlan0 ;;
            router)
                suppress_power_save
                suppress_wlanap
                enforce_scan_block
                ;;
        esac
    fi
    flock -u 8
done
