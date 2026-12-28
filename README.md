<div align="center">
  <img src="assets/icon.svg" width="128" height="128" alt="frame-SLO logo" />
  <h1>
    frame-SLO
  </h1>
</div>

Enforces **Single Link Operation** on Valve Steam Frame's shared Qualcomm WCN7850 (`ath12k`) radio while SteamVR Link has a verified router or dongle connection.

- **Automatic mutual exclusion**: detects whichever interface VR Link is streaming over and temporarily silences the idle one (`wlanap` off during router streaming, `wlan0` unmanaged during dongle streaming)
- **Reduces PCIe ASPM tail-packet stalls**: temporarily disables enabled WCN7850 ASPM controls during a verified SteamVR Link connection or sustained Wi-Fi traffic (`>= 4 Mbps` at the default sampling interval), and restores them after idle
- **Marks SteamVR Link uplink for WMM**: sets `DSCP CS5` on outbound UDP port `10400` using `nftables`. CS5 maps to `AC_VI` with the default Linux mapping; the wireless QoS policy determines the final queue
- **Stops SteamVR Link's once-per-second MTU-probe stalls**: the headset's `vrlink` sends an UberLink MTU probe every second cycling `12 / 1376 / 2212 / 3152 B`; on a normal `1500`-MTU network the PC echoes the `2212`/`3152 B` ones back as IPv4 fragments in the middle of the video burst, stalling the downlink `~20–25 ms` (`SVLFEC: substantive retry` + audio fade-outs, `~2/min`). `frame-SLO` drops only the headset's probe *requests* on `wlan0` (never on the dongle link, skipped if `wlan0` MTU `>= 3180`). See [docs/FINDINGS.md](docs/FINDINGS.md#7-steamvr-link-uberlink-mtu-probe-stalls-1000-s-clock) and the optional PC tweak below.
- **Fixes premature packet drops**: overrides stock `rx_reorder_timeout=2,2,2,2` back to upstream `ath12k` defaults (`100/100/100/40 ms`, [SteamOS#2952](https://github.com/ValveSoftware/SteamOS/issues/2952))
- **Fixes post-sleep Wi-Fi degradation**: reloads `ath12k_wifi7` after deep suspend so WCN7850 firmware, `rx_reorder_timeout`, and MSI IRQs come back fresh instead of hitting periodic `1.0006 s` `StreamReset` / `HostRxLoss` bursts
- **Automatic recovery**: restores owned settings when the verified link drops, changes, or the service stops. Unfinished restoration is kept in a root-only runtime directory for retries
- **Survives SteamOS updates**: installs a `/etc/atomic-update.conf.d/` keep drop-in and stores scripts on persistent `/var`

> [!NOTE]
> `frame-SLO` does **not** touch your Wi-Fi regulatory domain by default. On EU 6 GHz routers, forcing `--regdom US` actually **reduces** hardware TX power on Steam Frame (measured `5.0 dBm` under `US` vs `18.5 dBm` under stock `IT`; see [docs/FINDINGS.md](docs/FINDINGS.md)). Only pass `--regdom` if you have a specific reason and verify local RF regulations first.

## Install

Open **Konsole** on your Steam Frame, and type in:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh
```

Reboot once if the installer asks (required the first time to apply `rx_reorder_timeout=0,0,0,0`).
Pass `--no-ath12k` to leave your current module configuration alone. If an install replaces an existing `/etc/modprobe.d/ath12k.conf`, it saves the previous file for uninstall.

Optional regulatory domain override:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh -s -- --regdom US
```

Check live status anytime from Konsole:

```sh
/var/lib/frame-slo/status.sh
```

## How does it work?

1. **[frame-slo.sh](frame-slo.sh)** + **[systemd/frame-slo.service](systemd/frame-slo.service)**
   - Runs as a lightweight systemd daemon on persistent `/var/lib/frame-slo/frame-slo.sh`.
   - Identifies the transport from the local endpoints of established `vrlinkrunthread` UDP sockets and checks the corresponding link. Ambiguous socket evidence never starts interface suppression. Three unconfirmed polls release a previously selected transport.
   - **Router mode (`wlan0`):** enforces `power_save off`, saves `wlanap`'s live SSID/password, runs `softapcmd teardown` to eliminate 5/6 GHz MCC time-slicing, and keeps `cfg80211_block_scans=6` active.
   - **Dongle mode (`wlanap`):** unmanages `wlan0` without setting NetworkManager’s manual-disconnect flag, then returns it to management and verifies connection recovery when appropriate.
   - **On-demand Wi-Fi PCIe ASPM:** temporarily disables the enabled ASPM controls it can restore on the WCN7850. It uses a verified VR Link connection or the combined interface byte rate, so traffic from Virtual Desktop, ALVR, WiVRn, and Moonlight can also qualify. The default idle delay is five polls, approximately ten seconds. Set `DISABLE_ASPM_ON_STREAM=2` for always-off or `0` to leave ASPM alone.
   - **SteamVR Link uplink QoS:** marks IPv4 and IPv6 UDP port `10400` traffic on `wlan0`/`wlanap` as `DSCP CS5` (`TAG_VRLINK_UPLINK_QOS=1`). The watcher recreates its table after a ruleset reload and removes it on stop or uninstall.
   - **SteamVR Link MTU-probe filter:** drops outgoing `wlan0` UDP `10400` UberLink probe requests, leaving echo replies and `wlanap` untouched. `DROP_VRLINK_MTU_PROBE=1` skips the rule at local MTU `>= 3180`; `2` keeps it active regardless of local MTU; `0` turns it off. A high local MTU is not a measurement of path MTU.

2. **[frame-slo-resume.sh](frame-slo-resume.sh)** + **[systemd/frame-slo-resume.service](systemd/frame-slo-resume.service)**
   - Triggered after `suspend.target` when deep sleep is selected (`RELOAD_ATH12K_ON_RESUME=1`).
   - Coordinates the `ath12k_wifi7` reload with the watcher, retries recovery after a partial unload, and checks that `wlan0` reappears. On the tested build, a fresh reload reduced the observed post-suspend resets from `13.14/min` to `0.13/min`. See [the technical findings](docs/FINDINGS.md).

3. **[modprobe/ath12k.conf](modprobe/ath12k.conf)** + **[atomic-update/frame-slo.conf](atomic-update/frame-slo.conf)**
   - Installs `/etc/modprobe.d/ath12k.conf` (`options ath12k rx_reorder_timeout=0,0,0,0`), overriding Valve's stock `/usr/lib/modprobe.d/ath12k.conf` (`2,2,2,2` ms).
   - Whitelists `/etc/modprobe.d/ath12k.conf`, `/etc/default/frame-slo`, and `/etc/conf.d/wireless-regdom` in `/etc/atomic-update.conf.d/frame-slo.conf` so SteamOS atomic updates preserve them.

4. **[tools/analyze_vrlink.py](tools/analyze_vrlink.py)**
   - Cross-platform Python helper to inspect `driver_vrlink.txt`. Rates use the selected log’s elapsed time. `--bandwidth` sets one Mbps threshold for all histogram windows (default `250`); `--period-scan` reports an approximate scan-adjusted Rayleigh result.

5. **[tools/experimental/test_320mhz_ram.sh](tools/experimental/test_320mhz_ram.sh)** *(experimental, RAM-only)*
   - Valve's SteamOS `7.2.0` `ath12k.ko` patches out `320 MHz` in `NL80211_IFTYPE_STATION` mode. This script tests restoring upstream `320 MHz` STA **strictly in RAM** on a `/tmp` copy with an automatic gateway-ping rollback watchdog (never touches `/lib/modules`, reboot restores stock `ath12k.ko`; see [docs/FINDINGS.md](docs/FINDINGS.md)).

> [!TIP]
> For companion router, switch, and Windows PC settings (OFDMA/TWT/MLO, `160 MHz` vs `80 MHz`, Realtek NDIS tuning, and unmanaged switch stall diagnostics), see [docs/ROUTER_AND_PC_CHECKLIST.md](docs/ROUTER_AND_PC_CHECKLIST.md).

### Optional PC tweaks (eliminates the PC's `1 s` probe clock)

The headset filter removes the headset's own `1 s` probe clock (Clock B). The PC (`vrserver.exe`) runs a second, independent `1 s` probe clock (Clock A) that `frame-SLO` cannot touch from the headset. If your router hits the fragmentation stall (see [docs/FINDINGS.md](docs/FINDINGS.md#7-steamvr-link-uberlink-mtu-probe-stalls-1000-s-clock)), you have two PC-side options:

- **Option A — `Jumbo Frame = 4088 Bytes` on PC Ethernet (works with UberLink & the Valve dongle):**
  Run in an Administrator PowerShell (replace `"Ethernet"` if your wired NIC has a different name; leave the dongle at `1500`):
  ```powershell
  Set-NetAdapterAdvancedProperty -Name "Ethernet" -DisplayName "Jumbo Frame" -DisplayValue "4088 Bytes"
  ```
  Windows then sends the PC's `2212 B` and `3152 B` probes as single unfragmented Ethernet frames instead of IPv4 fragments. On routers whose `1500`-MTU Ethernet → Wi-Fi L2 bridge silently drops oversized frames (verified on a TP-Link Archer BE550), those probes never fragment or stall the video burst, while normal `1376 B` VR Link traffic and TCP (`MSS = 1460`) pass unchanged. UberLink and `"allowMultipleLinks": true` stay enabled, so both router Wi-Fi and the Valve dongle work with no config toggling.
  *(Revert anytime with `"Disabled"`. Caveat: depends on your router/switch dropping `>1500 B` L2 frames cleanly rather than fragmenting them, and any local-LAN UDP app attempting to send `>1500 B` to a `1500`-MTU LAN peer will have those datagrams dropped.)*

- **Option B — `disableUberLink` (router Wi-Fi only, no dongle):**
  Switches the PC to the plain UDP transport, which sends no MTU probes:
  1. On the Frame, set `DROP_VRLINK_MTU_PROBE=2` in `/etc/default/frame-slo`, restart `frame-slo.service`, and use `sudo /var/lib/frame-slo/status.sh` to verify the filter is active.
  2. Close SteamVR, then add `"disableUberLink" : true,` inside the `"driver_vrlink"` block in `C:\Program Files (x86)\Steam\config\steamvr.vrsettings`.
  3. Start SteamVR and connect from the headset. Remove the PC setting before disabling or uninstalling the headset filter.

> [!WARNING]
> Option B (`disableUberLink`) **requires** `frame-SLO`'s MTU-probe filter on the headset. Without it, the PC's plain UDP transport rejects the headset's first probe as an invalid session and kicks the headset with *"Wrong Streaming Key (Please re-launch)"* about one second after connecting. It is also untested with the Valve dongle; use Option A if you use both router Wi-Fi and the dongle.

## Uninstall

Open **Konsole** on your Steam Frame, and type in:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/uninstall.sh | sh
```

Or offline from the headset:

```sh
sudo /var/lib/frame-slo/uninstall.sh
```

Reboot if asked to apply the restored module configuration. The uninstaller leaves files whose ownership it cannot establish in place. If an older release changed `/etc/conf.d/wireless-regdom`, restore that previous setting separately; current releases change only `REGDOM_TARGET` in their own configuration.

## License

**All Rights Reserved.**

Copyright © 2026 [kekkodance](https://github.com/kekkodance)

The source code in this repository is made publicly available for **viewing purposes only**. No license is granted to copy, modify, distribute, sublicense, or use this code in any project, commercial or non-commercial, _without explicit written permission from the author._

Per [GitHub's Terms of Service](https://docs.github.com/en/site-policy/github-terms/github-terms-of-service#5-license-grant-to-other-users), you are permitted to view and fork this repository solely for the purpose of submitting Pull Requests or contributing back to **this** upstream project.
