#!/bin/bash
# EXPERIMENTAL: RAM-only 320 MHz 6 GHz STA test for SteamOS 7.2 ath12k.ko.
#
# Valve's SteamOS 7.2.0-g72c2485b7cd2 ath12k.ko patches `ath12k_mac_copy_eht_cap()`
# inside `case NL80211_IFTYPE_STATION:` to mask out 320 MHz EHT PHY bits
# (`phy_cap_info[0..3] &= 0xfe3f1ffd` and `phy_cap_info[6] &= 0xbf`), whereas
# upstream Linux ath12k leaves 320 MHz enabled for WCN7850 stations.
#
# This script:
#   1) NEVER modifies /lib/modules on disk (operates strictly on a /tmp copy).
#   2) Verifies the exact instruction bytes in ath12k_mac_copy_sband_iftype_data
#      before patching and aborts on any other kernel build.
#   3) Strips the stale appended module signature trailer via objcopy (requires
#      CONFIG_MODULE_SIG_FORCE=n and lockdown=[none], which is stock SteamOS 0.5.12).
#   4) Hot-swaps ath12k in RAM via a detached systemd unit with an automatic
#      gateway-ping watchdog that rolls back to stock ath12k if Wi-Fi fails.
#   5) Rebooting the Steam Frame always returns 100% stock ath12k.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root: sudo bash $0 [gateway_ip]" >&2
    exit 1
fi

GW="${1:-$(ip -4 route show default | awk '{print $3; exit}')}"
if [ -z "$GW" ]; then
    echo "Could not determine default gateway IP; pass it explicitly: sudo bash $0 192.168.1.1" >&2
    exit 1
fi

KREL=$(uname -r)
STOCK_KO="/lib/modules/${KREL}/kernel/drivers/net/wireless/ath/ath12k/ath12k.ko"
PATCHED_KO="/tmp/ath12k_320_unsigned.ko"

if [ ! -f "$STOCK_KO" ]; then
    echo "Missing stock module: $STOCK_KO" >&2
    exit 1
fi

if grep -qv '\[none\]' /sys/kernel/security/lockdown 2>/dev/null; then
    echo "Kernel lockdown is active; unsigned test modules cannot be loaded." >&2
    exit 1
fi

python3 - "$STOCK_KO" "/tmp/ath12k_320_raw.ko" <<'PY'
import subprocess, sys

src, dst = sys.argv[1], sys.argv[2]

# Locate .text file offset and ath12k_mac_copy_sband_iftype_data symbol offset
sec_out = subprocess.check_output(["readelf", "-SW", src], text=True)
text_off = None
for line in sec_out.splitlines():
    if " .text " in line:
        parts = line.split()
        text_off = int(parts[parts.index(".text") + 3], 16)
        break
if text_off is None:
    sys.exit("Could not locate .text section in ath12k.ko")

sym_out = subprocess.check_output(["readelf", "-sW", src], text=True)
fn_off = fn_size = None
for line in sym_out.splitlines():
    parts = line.split()
    if len(parts) >= 8 and parts[7] == "ath12k_mac_copy_sband_iftype_data":
        fn_off = int(parts[1], 16)
        fn_size = int(parts[2], 10)
        break
if fn_off is None:
    sys.exit("Could not locate ath12k_mac_copy_sband_iftype_data symbol")

data = bytearray(open(src, "rb").read())

# Exact AArch64 signature of Valve's STA 320 MHz strip inside ath12k_mac_copy_sband_iftype_data:
#   mov  w2, #0x1ffd             (a2 ff 83 52)
#   movk w2, #0xfe3f, lsl #16    (e2 c7 bf 72)
#   and  w1, w1, w2              (21 00 02 0a)  --> nop (1f 20 03 d5)
#   stur w1, [x25, #62]          (21 e3 03 b8)
#   ldrh w1, [x25, #68]          (21 8b 40 79)
#   mov  w2, #0xffff81bf         (02 c8 8f 12)  --> mov w2, #0xffff81ff (02 c0 8f 12)
#   and  w1, w1, w2              (21 00 02 0a)
needle = bytes.fromhex(
    "a2ff8352" "e2c7bf72" "2100020a" "21e303b8" "218b4079" "02c88f12" "2100020a"
)
region_start = text_off + fn_off
region = data[region_start:region_start + fn_size]
pos = region.find(needle)
if pos < 0:
    sys.exit("Exact STA 320 MHz strip pattern not found in this kernel build; aborting safely.")
if region.find(needle, pos + 1) >= 0:
    sys.exit("Ambiguous pattern match; aborting safely.")

patch_base = region_start + pos
data[patch_base + 8:patch_base + 12] = bytes.fromhex("1f2003d5")   # nop
data[patch_base + 20:patch_base + 24] = bytes.fromhex("02c08f12")  # mov w2, #0xffff81ff

open(dst, "wb").write(data)
print(f"Patched 2 instructions at file offsets {hex(patch_base + 8)} and {hex(patch_base + 20)}")
PY

# Strip stale appended kernel signature trailer via objcopy
objcopy /tmp/ath12k_320_raw.ko "$PATCHED_KO"
rm -f /tmp/ath12k_320_raw.ko

REORDER=$(cat /sys/module/ath12k/parameters/rx_reorder_timeout 2>/dev/null || echo "0,0,0,0")
REGDOM=$(iw reg get 2>/dev/null | awk '/^global$/{g=1;next} g && /^country /{sub(/:/,"",$2); print $2; exit}')
CONN=$(nmcli -t -f DEVICE,CONNECTION device status | awk -F: '$1=="wlan0"{print $2; exit}')

cat > /tmp/ath12k_320_runner.sh <<EOF
#!/bin/bash
exec > /tmp/ath12k_320_test.log 2>&1
set -x
date

softapcmd teardown || true
sleep 1

if ! modprobe -r ath12k_wifi7 ath12k; then
    echo "ABORT: could not unload ath12k_wifi7/ath12k"
    exit 1
fi
sleep 1

if ! insmod "${PATCHED_KO}" "rx_reorder_timeout=${REORDER}"; then
    echo "ROLLBACK: insmod failed"
    modprobe ath12k_wifi7
    exit 1
fi

modprobe ath12k_wifi7
sleep 4
[ -n "${REGDOM}" ] && [ "${REGDOM}" != "00" ] && iw reg set "${REGDOM}" || true
sleep 2
nmcli device set wlan0 managed yes || true
if [ -n "${CONN}" ] && [ "${CONN}" != "--" ]; then
    nmcli connection up "${CONN}" || nmcli device connect wlan0 || true
else
    nmcli device connect wlan0 || true
fi

OK=0
for i in \$(seq 1 15); do
    if ping -c 1 -W 2 "${GW}" >/dev/null 2>&1; then
        OK=1
        echo "CONNECTED to ${GW} on try \$i"
        break
    fi
    sleep 2
done

if [ "\$OK" -ne 1 ]; then
    echo "WATCHDOG ROLLBACK: gateway ${GW} unreachable, restoring stock ath12k!"
    modprobe -r ath12k_wifi7 ath12k || true
    sleep 1
    modprobe ath12k_wifi7 || true
    sleep 4
    [ -n "${REGDOM}" ] && [ "${REGDOM}" != "00" ] && iw reg set "${REGDOM}" || true
    nmcli device connect wlan0 || true
    exit 2
fi

iw dev wlan0 info
iw dev wlan0 link
EOF
chmod 755 /tmp/ath12k_320_runner.sh

UNIT="ath12k-320-test-$(date +%s)"
echo "Launching detached RAM-only swap (${UNIT}); SSH will blip ~10-15s while wlan0 reconnects..."
systemd-run --unit="$UNIT" /tmp/ath12k_320_runner.sh
echo "Check result in /tmp/ath12k_320_test.log and via: iw dev wlan0 info; iw dev wlan0 link"
