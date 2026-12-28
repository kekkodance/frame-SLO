# Router, Switch, and PC Checklist (6 GHz VR Link)

`frame-SLO` fixes headset-side Wi-Fi contention, but wireless PCVR is only as smooth as the worst hop in the chain (`PC NIC -> Switch -> Router -> 6 GHz -> Steam Frame`). Every item below was isolated and verified during real multi-hour troubleshooting.

---

## 1. 6 GHz Router Settings (Dedicated SSID)

- **Dedicated 6 GHz SSID** exclusively for the Steam Frame (do not share with phones/laptops).
- **Mode:** `802.11ax/be mixed` (Wi-Fi 7) or `802.11ax` (Wi-Fi 6E).
- **Channel Width:** **`160 MHz`** (recommended for both Wi-Fi 6E and Wi-Fi 7; avoids `80 MHz` saturation at `250 Mbps` and avoids `320 MHz` WCN7850 firmware TX thrashing).
- **Channel:** Fixed **PSC** channel (e.g. `5 (PSC)` or `37 (PSC)`), never `Auto`.
- **OFDMA:** **OFF** *(turning OFDMA off on a TP-Link Archer BE550 immediately cut `Frame -> Router` Wi-Fi ping spikes from `40-185 ms` down to `8.18 ms max`, `p50 = 3.16 ms`)*.
- **TWT (Target Wake Time):** **OFF**.
- **MLO (Multi-Link Operation):** **OFF** *(keeps the headset locked on 6 GHz so it never hops to 5 GHz)*.
- **QoS / HomeShield / Traffic Prioritization:** **OFF**.
- **LAN Flow Control:** **OFF**.

---

## 2. Wired Ethernet & Unmanaged Switches

- **Watch out for wedged unmanaged 2.5G switches!**
  - A wedged budget unmanaged 2.5G switch produced a clockwork `1.0006 s` periodic stall (`40-258 ms` LAN freezes + up to `28 StreamResets/min`) that survived PC reboots, NIC driver swaps, Frame sleep, and router power-cycles, and only went away after cold power-cycling the switch for 15 seconds.
  - Use `python tools/analyze_vrlink.py --period-scan` to detect clockwork periodic stalls instantly.
- **Realtek 2.5GbE (RTL8125) on Windows 11:**
  - Prefer Realtek's official **NDIS (`10.x`, *Not Support Power Saving*)** driver over inbox/NetAdapterCx if seeing post-sleep instability.
  - In Device Manager → Advanced: disable **Energy-Efficient Ethernet (EEE)**, **Advanced EEE**, **Green Ethernet**, **Power Saving Mode**, **Gigabit Lite**, and **Flow Control**.
  - Set **Receive Buffers** and **Transmit Buffers** to `2048` (if supported), keep **Receive Side Scaling (RSS)** enabled.
  - Uncheck *"Allow the computer to turn off this device to save power"* in Power Management.
  - **Optional (eliminates PC-side `1 s` UberLink MTU-probe stalls on affected routers while keeping the Valve dongle working):** set **Jumbo Frame** to **`4088 Bytes`** on the wired Ethernet NIC only (leave the USB dongle at `1500`). Windows sends SteamVR Link's `2212 B` / `3152 B` probes as unfragmented Ethernet frames that drop cleanly at a `1500`-MTU L2 Ethernet→Wi-Fi bridge instead of IPv4-fragmenting mid-burst (see [FINDINGS.md §7](FINDINGS.md#7-steamvr-link-uberlink-mtu-probe-stalls-1000-s-clock)).
- **Windows Downlink WMM `AC_VI` QoS (pairs with `frame-SLO`'s uplink QoS):**
  - Enable `"enableQoS": true` in `steamvr.vrsettings` (under `driver_vrlink`) and add a Windows QoS policy so `vrserver.exe` UDP traffic is marked `DSCP 40` (`CS5` → `AC_VI`):
    ```powershell
    New-NetQosPolicy -Name "SteamVR-Link-AC_VI" -AppPathNameMatchCondition "vrserver.exe" -IPProtocolMatchCondition UDP -DSCPAction 40 -NetworkProfile All
    ```

---

## 3. Windows PCVR Hygiene (Especially 8 GB GPUs)

- **Disable HAGS** (Hardware-Accelerated GPU Scheduling) on Windows 11 if experiencing compositor/VRLink frame pacing hitches.
- **Free idle VRAM before launching VR:** close browser tabs / hardware-accelerated Electron apps, disable Steam client GPU-accelerated web views, and if running multi-monitor setups on an 8 GB GPU, `Win + P` → single display can reclaim hundreds of MB of DWM VRAM.
- **Bitrate vs headroom:** on `160 MHz` 6 GHz with eye-tracked foveated encoding, **`200-250 Mbps`** is the sweet spot. If you see occasional `Holdoff` purple ticks on the SteamVR graph at fixed `250 Mbps`, try **`200 Mbps`** or **`automaticBandwidth: true`**.
