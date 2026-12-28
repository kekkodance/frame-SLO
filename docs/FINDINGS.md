# Technical Findings

Hardware & software baseline tested:
- **Headset:** Valve Steam Frame (SteamOS `0.5.12`, `BUILD_ID=20261214.6151335`, Linux `7.2.0-g72c2485b7cd2` aarch64)
- **Wi-Fi chip:** Qualcomm WCN7850 (`hw2.0`, PCI `17cb:1107`, `ath12k_wifi7_pci`), firmware `WLAN.IOE_HMT.1.1-00018-QCAHMTSWPL_V1.0_V2.0_SILICONZ-1`, BDF `board_77.bin`

---

## 1. Shared-Radio MCC Between `wlan0` and `wlanap`

Both `wlan0` (managed station) and `wlanap` (SoftAP for the Valve wireless USB dongle) share the single WCN7850 radio (`phy`).

- **When streaming over the USB dongle (`wlanap`):** leaving `wlan0` managed by NetworkManager triggers periodic background scans (`filtered scan on phy0`) and Multi-Channel Concurrency (MCC) radio switches. Unmanaging `wlan0` while VR Link is active on `wlanap` eliminates these scans.
- **When streaming over a home Wi-Fi router (`wlan0`):** `softapmanager` normally keeps `wlanap` running concurrently on the same radio. Tearing down `wlanap` (`softapcmd teardown`) while VR Link is active on `wlan0` (after saving its live SSID/password from `softapcmd status` / `/var/run/softapmanager.laststate`), while preserving `cfg80211_block_scans=6` and `wlan0 power_save off`, enforces true Single Link Operation.
- **Transport detection:** established UDP sockets owned by `vrlinkrunthread` provide transport evidence even during low-traffic menu scenes. The watcher checks the local endpoint and link health before suppressing the other interface.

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
- **`160 MHz` (`EHT` / Wi-Fi 7):** enables 4096-QAM (`MCS 12-13`, `2,882 Mbps` max PHY vs `2,402 Mbps` on Wi-Fi 6), further cutting `Bad link` to **`2.38/min`**, `Holdoff` to **`3.8/min`**, `HostRxLoss` to **`0/min`**, `StreamReset` to **`0.2/min`**, and `fpsVR` dropped frames to **`0.07%`** (`49` frames across `74,291` frames, `0` reprojected). With stock `IT` regdom (`18.5 dBm`) and fresh `ath12k` state, `99.42%` of in-game windows stayed `>= 350 Mbps` (`< 300 Mbps` only `0.41%`).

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

### Clean `320 MHz` vs `160 MHz` STA benchmark (`18.5 dBm`, fresh `ath12k`)

Tested in a 22-minute VR Link run (`250 Mbps` CBR, `90 Hz`) at full `18.5 dBm` hardware TX power (`country IT`, `-25 dBm` signal) immediately after a fresh `ath12k` load (no deep suspend). Even under ideal conditions, stock **`160 MHz` Wi-Fi 7 (`EHT`)** outperformed `320 MHz`:

| Metric | Clean `160 MHz` Wi-Fi 7 (`18.5 dBm`) | Clean `320 MHz` Wi-Fi 7 (`18.5 dBm`) |
|---|---|---|
| `StreamResets / min` | **`0.13-0.20 / min`** | `0.41 / min` (`9` in 22 min) |
| `Bad link / min` (in-game) | **`2.4-3.2 / min`** | `7.11 / min` (`157` in 22 min) |
| `Link BW < 250 Mbps` / `< 300 Mbps` | **`0.36%`** / **`0.41%`** (`99.42% >= 350 Mbps`) | `2.11%` / `2.30%` (`97.51% >= 350 Mbps`) |
| WCN7850 `htt_stats` `tx_mcs` / `rx_mcs` | **`MCS 9-11`** (`17k` TX / `7k` RX MCS 12+) | **`MCS 4-7`** (`0` RX MCS 12/13, `94k` TX drops to `NSS=1`) |
| `tx_xretry` rate | `5.5%` | `6.7%` (`52,953 / 787,551`) |

On `320 MHz`, WCN7850 modulation dropped down to `MCS 4-7` (and fell back to single-stream `NSS=1` ~12% of the time), producing 2.5x more `Bad link` events and 6x more `< 250 Mbps` dips than `160 MHz` holding `MCS 9-11` in 2x2. Stick to stock **`160 MHz` Wi-Fi 7 (`EHT`)**; `tools/experimental/test_320mhz_ram.sh` is kept strictly as a RAM-only research script with an automatic rollback watchdog.

---

## 5. Why Forcing `US` Regulatory Domain Hurts 6 GHz in Europe

Forcing `iw reg set US` (or `WIRELESS_REGDOM="US"` in `/etc/conf.d/wireless-regdom`) on a Steam Frame connected to an EU 6 GHz router (TP-Link Archer BE550 broadcasting `Country: DE`, ch `5` / `5975 MHz`) **cut actual WCN7850 hardware TX power by 13.5 dB (22x less power)** compared to leaving regdom stock (`IT`):

| Setting | `iw reg get` 6 GHz global limit | `iw dev wlan0 info` `txpower` | `ath12k` `fw_stats/pdev_stats` `Channel TX power` | Real output |
|---|---|---|---|---|
| Forced `US` (`DFS-FCC`) | `(5925 - 7125 @ 320), (N/A, 12)` | `5.00 dBm` | `10` (half-dBm) = **`5.0 dBm`** | `3.2 mW` |
| Stock `IT` (`DFS-ETSI`) | `(5945 - 6425 @ 320), (N/A, 23)` | **`18.00 dBm`** | `37` (half-dBm) = **`18.5 dBm`** | **`70.8 mW`** |

Linux's `US` `regulatory.db` entry enforces the FCC 6 GHz LPI client cap (`12 dBm`), which combined with an EU router's `DE` Transmit Power Envelope (TPE) beacons and WCN7850 firmware clamps the headset down to `5.0 dBm` (while also adding 35 upper-6 GHz channels that EU routers never transmit on). Removing the `US` override and rebooting into stock `IT` (`DFS-ETSI`) immediately raised hardware `Channel TX power` from `10` (`5.0 dBm`) to `37` (`18.5 dBm`). This is why `frame-SLO` leaves the regulatory domain untouched by default.

---

## 6. Post-Deep-Suspend `ath12k` Degradation (`1.0006 s` `StreamReset` / `HostRxLoss`)

After `PM: suspend entry (deep)`, `mhi0` powers the WCN7850 firmware back on without unloading `ath12k` (`dmesg` logs `debugfs: 'simulate_fw_crash' already exists` and `debugfs: 'device_dp_stats' already exists`, and does not re-log `ath12k: rx reorder timeout BE=100 BK=100 VI=100 VO=40`).

Across controlled tests on stock `160 MHz` Wi-Fi 7 (`18.5 dBm`, `IT`), VR Link immediately entered a degraded state after a single deep sleep, and hot-reloading ONLY `ath12k_wifi7` + `ath12k` (no router, switch, or PC change) eliminated it immediately:

| Metric | Post-deep-suspend (`160 MHz`, `18.5 dBm`) | Immediately after `modprobe -r/-a ath12k_wifi7` |
|---|---|---|
| `StreamResets / min` | `13.14 / min` (`390` resets, locked at `1.00060 s`, `p = 5.3e-65`) | **`0.13 / min`** (`1` reset total; `0` across 7 of 8 mins) |
| `HostRxLoss / min` | `321.2 / min` (`9,534` total) | **`0` in 8 of 9 mins** (`13.8/min` avg incl. map load) |
| `ClientRxLoss / min` | `701.7 / min` | **`214.9 / min`** |
| `NotDecoded / min` | `15.4 / min` | **`1.4 / min`** |
| `Link BW >= 350 Mbps` (in-game) | `94.8%` | **`99.42%`** (`< 250 Mbps`: `0.36%`, `< 300 Mbps`: `0.41%`) |

`frame-slo-resume.service` (`After=suspend.target`) automatically reloads `ath12k_wifi7` after wake so the radio always starts streaming with fresh firmware state, `rx_reorder_timeout=0,0,0,0`, and freshly spread MSI IRQs across CPUs `0-7`.

> [!NOTE]
> The `1.00060 s` period above matches the SteamVR Link UberLink MTU-probe timer described in §7 (`1.000592 s` on the PC). The post-suspend state most likely made each probe-induced stall much worse rather than being an independent `1 s` source. The reload measurably helped, but the periodicity itself comes from `vrlink`.

---

## 7. SteamVR Link UberLink MTU-Probe Stalls (`~1.000 s` clock)

After every other fix, router Wi-Fi sessions still showed `~2` short stalls per minute (`SVLFEC: substantive retry` bursts in the headset's `vrlink.txt`, `15–40 ms`, `200–550` downlink packets lost, `CAudioJitterBuffer fade out` at the same moment).

**Two independent periodic clocks.** Every stall in a `72 min` (Dec 22) and a `45 min` (Dec 23) session fell on one of two clocks:

| Clock | Period | Phase resets when | Lives in |
|---|---|---|---|
| A | `1.000592 s` | only when PC `vrserver.exe` restarts (survived a headset cold reboot and an `ath12k` reload with no phase change) | PC `driver_vrlink.dll` |
| B | `1.000466 s` | every time headset `vrlink` restarts | headset `vrlink` |

**What the clocks are.** `SVLDataLinkUber`'s `1,000,000 µs` maintenance tick (headset `vrlink` `0x4dd08`; it resets `last = now`, hence the `+0.47–0.59 ms/s` drift) sends one MTU probe per link per second on UDP `10400`: `33 4c 9b 45 | 02 00 00 00 | 01 00 00 00 | zero padding`. The size cycles through a table at `.rodata 0x1c3018`: **`12, 1376, 2212, 3152` bytes**. The receiver echoes the full datagram back with mode `2` (`0x48b68`). The sockets do not set `IP_PMTUDISC_DO`, so on a `1500`-MTU path the `2212` and `3152 B` probes (and their echoes) go out as 2–3 IPv4 fragments.

**Correlation.** Taking each clock's tick index `k mod 4`, stalls landed on only 2 consecutive residues out of 4 in every session (e.g. Clock A `{0: 0, 1: 22, 2: 33, 3: 0}`, Clock B `{0: 0, 1: 0, 2: 13, 3: 17}`), i.e. on the two fragmenting sizes and never on `12` or `1376 B`.

**Reproduction (synthetic, no SteamVR running).** One extra datagram inserted at position `100` of a `240 × 1400 B` PC → headset burst, same 5-tuple (both router and direct Valve 8832CU dongle tested at `MTU 1500` on the same PC and headset):

| Inserted datagram | BE550 router (`wlan0`) | Valve 8832CU dongle (`wlanap`) |
|---|---:|---:|
| none | `1.90 ms` | `4.12 ms` |
| `1472 B` (exactly fits 1500 MTU) | `3.09 ms` | `3.84 ms` |
| `1473 B` (1 byte over → 2 fragments) | **`24.39 ms`** | `4.80 ms` |
| `2212 B` | **`23.04 ms`** | `5.45 ms` |
| `3152 B` | **`23.88 ms`** | `4.23 ms` |
| `2212 B` on a *different* UDP port | `< 10.8 ms` | – |
| `2212 B` headset → PC direction | `1.54 ms` | – |

A `tcpdump` on headset `wlan0` shows packets `0–99` arriving within `0.8 ms`, then the next `~20` packets each arriving `1.0–2.4 ms` apart, then the rest at full speed. The PC finishes sending the whole burst in `1.0–1.6 ms`, and the exact same test over the direct Valve 8832CU USB dongle (`MTU 1500`, no router in the path) shows no fragmentation cliff at all (`4.23–5.45 ms`). That isolates the ~24 ms stall to the router's Ethernet → Wi-Fi per-flow forwarding path (likely a flow-acceleration cache falling back to a slow path on fragments, though not inspected inside the router) and also explains why the bug does not surface on the USB dongle.

**Fix and result.** Headset: drop outgoing probe *requests* on `wlan0` (`frame_slo_mtuprobe`). PC: `"disableUberLink": true` (plain `SVLDataLinkUDP`, which sends no probes; confirmed by the filter's echo-side counter staying at `0`). One `15.2 min` session vs. a `14.0 min` session earlier the same day (same PC, router, game type):

| Metric | Before | After |
|---|---:|---:|
| `SVLFEC: substantive retry` bursts | `32` | `0` |
| `NotReceived` / `NotDecoded` frames | `9` / `12` | `0` / `0` |
| `AudioClientDrop` | `29` | `0` |
| `StreamReset` + `ClientResetRequest` | `3` | `0` |
| `NetworkSlow` frames | `18.5/min` | `5.0/min` |
| Probe requests dropped by the filter | – | `988` |

This is one before/after pair, not a controlled A/B series, and `HostRxLoss`/`ClientRxLoss` are not compared because they may be UberLink-only counters.

**Dongle-compatible PC alternative (`Jumbo Frame = 4088 Bytes` on Ethernet, UberLink ON).** Setting `*JumboPacket = 4088 Bytes` (`NlMtu = 4074`) on the PC's wired Realtek 2.5GbE NIC (leaving the USB dongle at `1500`) stops Windows from IPv4-fragmenting the PC's `2212 B` and `3152 B` probes. On the BE550 6 GHz link, the router's `1500`-MTU L2 bridge drops those oversized frames silently (`probe_rx = []`) without triggering the flow-cache stall:

- **Synthetic mid-burst stress test (`270` frames @ `90 Hz`, `68 × 2212/3152 B` probes at `p100`):** bad frames (`>= 10 ms` or lost) dropped from **`184 / 270` (`max 92.83 ms`)** to **`0 / 270` (`p50 = 2.07 ms`, `p99 = 4.94 ms`, `max = 5.52 ms`, `0 / 64,800` lost)**; single-burst spans were `2.31 ms` (`2212 B`) and `2.34 ms` (`3152 B`), and an unfragmented `1473 B` probe passed in `1.70 ms`.
- **Live upstairs BE550 session (`9,457` active frames with UberLink ON + `allowMultipleLinks: true`):** **`0` `SVLFEC: substantive retry`**, **`0` `ClientRxLoss`**, **`0` `HostRxLoss`**, **`0` `NotReceived`**, **`0` `AudioClientDrop`**, and `3` `NetworkSlow` frames total.
- **WAN & LAN sanity:** BE550 returned `ICMP Fragmentation Needed (MTU 1492)` for WAN `DF=1` probes (`1.1.1.1`), and `32 KB` HTTPS POST + `64 KB` LAN SSH upload succeeded normally.
