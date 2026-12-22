# Technical Findings

Hardware & software baseline tested:
- **Headset:** Valve Steam Frame (SteamOS `0.5.12`, `BUILD_ID=20261214.6151335`, Linux `7.2.0-g72c2485b7cd2` aarch64)
- **Wi-Fi chip:** Qualcomm WCN7850 (`hw2.0`, PCI `17cb:1107`, `ath12k_wifi7_pci`), firmware `WLAN.IOE_HMT.1.1-00018-QCAHMTSWPL_V1.0_V2.0_SILICONZ-1`, BDF `board_77.bin`

---

## 1. Shared-Radio MCC Between `wlan0` and `wlanap`

Both `wlan0` (managed station) and `wlanap` (SoftAP for the Valve wireless USB dongle) share the single WCN7850 radio (`phy`).

- **When streaming over the USB dongle (`wlanap`):** leaving `wlan0` managed by NetworkManager triggers periodic background scans (`filtered scan on phy0`) and Multi-Channel Concurrency (MCC) radio switches. Unmanaging `wlan0` while VR Link is active on `wlanap` eliminates these scans.
- **When streaming over a home Wi-Fi router (`wlan0`):** `softapmanager` normally keeps `wlanap` running concurrently on the same radio. Tearing down `wlanap` (`softapcmd teardown`) while VR Link is active on `wlan0` (after saving its live SSID/password from `softapcmd status` / `/var/run/softapmanager.laststate`), while preserving `cfg80211_block_scans=6` and `wlan0 power_save off`, enforces true Single Link Operation.
- **Transport detection:** polling `ss -unap` for `ESTAB` UDP sockets owned by `vrlinkrunthread` accurately identifies `wlan0` vs `wlanap` even during low-traffic menu scenes without flapping.

---

## 2. `ath12k` `rx_reorder_timeout` Override (SteamOS#2952)

Stock SteamOS ships `/usr/lib/modprobe.d/ath12k.conf`:

```conf
options ath12k rx_reorder_timeout=2,2,2,2
```

A 2 ms BA reorder timer is too tight for 6 GHz wireless A-MPDU retries on a router link and causes premature reorder drops. Overriding it in `/etc/modprobe.d/ath12k.conf` with:

```conf
options ath12k rx_reorder_timeout=0,0,0,0
```

restores upstream `ath12k` defaults (`BE=100 ms, BK=100 ms, VI=100 ms, VO=40 ms`), verified via `dmesg`:

```text
ath12k: rx reorder timeout BE=100 BK=100 VI=100 VO=40
```

Because SteamOS atomic updates wipe unlisted files in `/etc`, `/etc/atomic-update.conf.d/frame-slo.conf` whitelists `/etc/modprobe.d/ath12k.conf`, `/etc/default/frame-slo`, and `/etc/conf.d/wireless-regdom`.

---

## 3. Why `80 MHz` Saturated at 250 Mbps CBR (and Why `160 MHz` Wi-Fi 7 Won)

Controlled A/B tests at fixed `250 Mbps` CBR (`automaticBandwidth: false`, `2540x2540 @ 90 Hz`):
- **`80 MHz` (`HE`):** `Link BW hist` dipped `< 250 Mbps` for **4.7-9.8%** of windows (down to `70 Mbps`), spiking `Bad link` to **`29.26/min`**, `Holdoff` to **`68.6/min`**, and `fpsVR` dropped frames to **`1.23%`**.
- **`160 MHz` (`HE`):** `Link BW hist` stayed `>= 350 Mbps` for **99.6-100%** of windows, dropping `Bad link` to **`3.88-5.06/min`** and `Holdoff` to **`7.1-10.6/min`**.
- **`160 MHz` (`EHT` / Wi-Fi 7):** enables 4096-QAM (`MCS 12-13`, `2,882 Mbps` max PHY vs `2,402 Mbps` on Wi-Fi 6), further cutting `Bad link` to **`2.38/min`**, `Holdoff` to **`3.8/min`**, `HostRxLoss` to **`0/min`**, `StreamReset` to **`0.2/min`**, and `fpsVR` dropped frames to **`0.07%`** (`49` frames across `74,291` frames, `0` reprojected).
- **`320 MHz` (`EHT` / Wi-Fi 7, experimental RAM patch):** performed **significantly worse** than `160 MHz` Wi-Fi 7 across two back-to-back runs (29 min + 10 min, including after power-cycling the switch): `StreamReset` jumped to **`8.8-12.1/min`**, `HostRxLoss` jumped from `0` to **`306-310/min`**, `Bad link` rose to **`4.90/min`**, `Link BW < 250 Mbps` rose from `0.4%` to **`6.6-7.0%`**, and `fpsVR` dropped frames rose to **`0.29-0.30%`**.

Note on Steam VRLink's purple graph blips vs Virtual Desktop: inspecting `driver_vrlink.dll` and `default.vrsettings` confirms VRLink does **not** implement a Virtual Desktop-style +1-frame video jitter buffer (`CAudioJitterBuffer` exists for audio only). VRLink prioritizes minimal latency using FEC + timed UDP retransmit (`enableTimedRetry=1`), so brief 6-11 ms Wi-Fi retries trigger a single-frame `Holdoff` (`NotEncoded`) purple tick on SteamVR's graph rather than adding ~11 ms of permanent buffering latency.

---

## 4. Disassembly of Valve's `ath12k.ko` `320 MHz` STA Strip

`iw phy` on stock SteamOS `7.2.0-g72c2485b7cd2` shows 6 GHz (`Band 4`) EHT capabilities differing by interface type:
- `EHT Iftypes: AP` and `mesh point`: `320MHz in 6GHz Supported`, `Beamformee SS (320MHz): 3`, `EHT-MCS Map (BW = 320): 2 streams MCS 0-13`
- `EHT Iftypes: managed`: **`320MHz in 6GHz` absent** and **`BW = 320` MCS map absent**

Comparing `ath12k_mac_copy_sband_iftype_data` in Valve's `ath12k.ko` (`0x209b0-0x209e0`) against upstream Linux `drivers/net/wireless/ath/ath12k/mac.c` (`ath12k_mac_copy_eht_cap`):

- **Upstream Linux `case NL80211_IFTYPE_STATION:`** only clears `phy_cap_info[7]` (`NON_OFDMA_UL_MU_MIMO_*` and `MU_BEAMFORMER_*`, mask `0x81`).
- **Valve's SteamOS `ath12k.ko`** adds an explicit 320 MHz strip in `case NL80211_IFTYPE_STATION:` (`w24 != 3 && w24 != 7`):

```asm
209c0: ldur w1, [x25, #62]         ; eht_cap_elem.phy_cap_info[0..3]
209c4: mov  w2, #0x1ffd            ; ~0xe002 -> clears CAP0_320MHZ_IN_6GHZ (0x02) + BEAMFORMEE_SS_320MHZ (0xe0)
209c8: movk w2, #0xfe3f, lsl #16   ; ~0x01c0 -> clears SOUNDING_DIM_320MHZ
209cc: and  w1, w1, w2             ; <-- Valve-added strip (patched to NOP in RAM test)
209d0: stur w1, [x25, #62]
209d4: ldrh w1, [x25, #68]         ; phy_cap_info[6..7]
209d8: mov  w2, #0xffff81bf        ; <-- clears phy_cap_info[6] bit 6 + upstream phy_cap_info[7] & 0x81 (patched to 0xffff81ff)
209dc: and  w1, w1, w2
209e0: strh w1, [x25, #68]
```

Because bit 1 of `phy_cap_info[0]` is cleared at `209cc`, the subsequent `ath12k_mac_copy_eht_mcs_nss` check (`20bb0: tbz w1, #1`) also skips copying `eht_mcs_320`.

Restoring those 2 instructions to match upstream Linux in a `/tmp` copy (with stale signature trailer removed via `objcopy`, as SteamOS runs with `CONFIG_MODULE_SIG_FORCE=n` and `lockdown=[none]`) immediately exposes `320MHz in 6GHz Supported` + `BW = 320` on `managed` mode and successfully negotiates live `320 MHz` EHT links:

```text
channel 5 (5975 MHz), width: 320 MHz, center1: 6105 MHz
tx bitrate: 4803.8 MBit/s 320MHz EHT-MCS 11 EHT-NSS 2 EHT-GI 0
```

### Real-world `320 MHz` STA benchmark (why Valve likely stripped it)

Inspecting WCN7850 hardware firmware counters (`ath12k` `fw_stats/pdev_stats` and `htt_stats` types `1`, `9`, `10`) after 40 minutes of live `320 MHz` VR Link streaming on ch 5 explains why `320 MHz` performed worse than `160 MHz`:

- **Tested while regdom was forced to `US` (`5.0 dBm` hardware TX power, see Section 5 below):** out of `369,460` TX PPDUs tried over the air at `320 MHz`, WCN7850 firmware recorded **`flush_errs[38] = 316,069`** (`hw_paused = 316,070`, `hw_filt = 316,070`), **`TX timeout = 82,146`**, **`tx_xretry = 18,077`** (~5% of TX PPDUs), **`mpdus_ack_failed = 20,866`**, and **`Dropped due to SW retries = 351,414`**.
- **RX stuck below 4096-QAM:** across `191k` RX PPDUs at `320 MHz`, `rx_mcs` hit `MCS 13 = 0` and `MCS 12 = 12` (peaking at `MCS 7-9`, per-chain RSSI `-47` to `-51 dBm`).
- **Result:** stick to stock **`160 MHz` Wi-Fi 7 (`EHT`)**. `tools/experimental/test_320mhz_ram.sh` is kept strictly as a RAM-only diagnostic/research script with an automatic rollback watchdog.

---

## 5. Why Forcing `US` Regulatory Domain Hurts 6 GHz in Europe

Forcing `iw reg set US` (or `WIRELESS_REGDOM="US"` in `/etc/conf.d/wireless-regdom`) on a Steam Frame connected to an EU 6 GHz router (TP-Link Archer BE550 broadcasting `Country: DE`, ch `5` / `5975 MHz`) **cut actual WCN7850 hardware TX power by 13.5 dB (22x less power)** compared to leaving regdom stock (`IT`):

| Setting | `iw reg get` 6 GHz global limit | `iw dev wlan0 info` `txpower` | `ath12k` `fw_stats/pdev_stats` `Channel TX power` | Real output |
|---|---|---|---|---|
| Forced `US` (`DFS-FCC`) | `(5925 - 7125 @ 320), (N/A, 12)` | `5.00 dBm` | `10` (half-dBm) = **`5.0 dBm`** | `3.2 mW` |
| Stock `IT` (`DFS-ETSI`) | `(5945 - 6425 @ 320), (N/A, 23)` | **`18.00 dBm`** | `37` (half-dBm) = **`18.5 dBm`** | **`70.8 mW`** |

Linux's `US` `regulatory.db` entry enforces the FCC 6 GHz LPI client cap (`12 dBm`), which combined with an EU router's `DE` Transmit Power Envelope (TPE) beacons and WCN7850 firmware clamps the headset down to `5.0 dBm` (while also adding 35 upper-6 GHz channels that EU routers never transmit on). Removing the `US` override and rebooting into stock `IT` (`DFS-ETSI`) immediately raised hardware `Channel TX power` from `10` (`5.0 dBm`) to `37` (`18.5 dBm`). This is why `frame-SLO` leaves the regulatory domain untouched by default.
