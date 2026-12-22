<div align="center">
  <img src="assets/icon.svg" width="128" height="128" alt="frame-SLO logo" />
  <h1>
    frame-SLO
  </h1>
</div>

Enforces **Single Link Operation** on Valve Steam Frame's shared Qualcomm WCN7850 (`ath12k`) radio so your home 6 GHz router and the Valve wireless USB dongle never fight each other during VR Link streaming.

- **Automatic mutual exclusion**: detects whichever interface VR Link is streaming over and temporarily silences the idle one (`wlanap` off during router streaming, `wlan0` unmanaged during dongle streaming)
- **Fixes premature packet drops**: overrides stock `rx_reorder_timeout=2,2,2,2` back to upstream `ath12k` defaults (`100/100/100/40 ms`, [SteamOS#2952](https://github.com/ValveSoftware/SteamOS/issues/2952))
- **Fixes post-sleep Wi-Fi degradation**: reloads `ath12k_wifi7` after deep suspend so WCN7850 firmware, `rx_reorder_timeout`, and MSI IRQs come back fresh instead of hitting periodic `1.0006 s` `StreamReset` / `HostRxLoss` bursts
- **Automatic restore**: restores both `wlan0` and `wlanap` (with its original credentials) when VR Link exits, drops, or the service stops
- **Survives SteamOS updates**: installs a `/etc/atomic-update.conf.d/` keep drop-in and stores scripts on persistent `/var`

> [!NOTE]
> `frame-SLO` does **not** touch your Wi-Fi regulatory domain by default. On EU 6 GHz routers, forcing `--regdom US` actually **reduces** hardware TX power on Steam Frame (measured `5.0 dBm` under `US` vs `18.5 dBm` under stock `IT`; see [docs/FINDINGS.md](docs/FINDINGS.md)). Only pass `--regdom` if you have a specific reason and verify local RF regulations first.

## Install

Open **Konsole** on your Steam Frame, and type in:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/install.sh | sh
```

Reboot once if the installer asks (required the first time to apply `rx_reorder_timeout=0,0,0,0`).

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
   - Detects active VR Link transport via live `ESTAB` kernel UDP sockets (`ss -unap` on `vrlinkrunthread`), with `run_vrlink.sh` route and traffic fallbacks so low-bitrate menus never flap.
   - **Router mode (`wlan0`):** enforces `power_save off`, saves `wlanap`'s live SSID/password, runs `softapcmd teardown` to eliminate 5/6 GHz MCC time-slicing, and keeps `cfg80211_block_scans=6` active.
   - **Dongle mode (`wlanap`):** disconnects and unmanages `wlan0` (`nmcli device set wlan0 managed no`) to eliminate NetworkManager background scans on the shared `phy`.
   - Dynamically detects the active `phy#N` (safe across driver reloads) and restores both interfaces on session end or service stop.

2. **[frame-slo-resume.sh](frame-slo-resume.sh)** + **[systemd/frame-slo-resume.service](systemd/frame-slo-resume.service)**
   - Triggered automatically after `suspend.target` (configurable via `RELOAD_ATH12K_ON_RESUME=1` in `/etc/default/frame-slo`).
   - Unloads and reloads `ath12k_wifi7` + `ath12k` on wake so WCN7850 firmware re-initializes `rx_reorder_timeout=0,0,0,0` and spreads all 16 MSI IRQs across CPUs `0-7`, preventing the post-deep-suspend `1.0006 s` `StreamReset` / `HostRxLoss` storm (verified to cut `StreamResets` 100x from `13.1/min` to `0.13/min` and `HostRxLoss` from `321/min` to `0/min` during play).

3. **[modprobe/ath12k.conf](modprobe/ath12k.conf)** + **[atomic-update/frame-slo.conf](atomic-update/frame-slo.conf)**
   - Installs `/etc/modprobe.d/ath12k.conf` (`options ath12k rx_reorder_timeout=0,0,0,0`), overriding Valve's stock `/usr/lib/modprobe.d/ath12k.conf` (`2,2,2,2` ms).
   - Whitelists `/etc/modprobe.d/ath12k.conf`, `/etc/default/frame-slo`, and `/etc/conf.d/wireless-regdom` in `/etc/atomic-update.conf.d/frame-slo.conf` so SteamOS atomic updates preserve them.

4. **[tools/analyze_vrlink.py](tools/analyze_vrlink.py)**
   - Cross-platform Python helper for your PC to inspect SteamVR's `driver_vrlink.txt` (per-minute `StreamReset` / `Bad link` / `ClientRxLoss` / `HostRxLoss`, `Link BW` histogram, and `--period-scan` Rayleigh periodicity check for switch/router/resume stalls).

5. **[tools/experimental/test_320mhz_ram.sh](tools/experimental/test_320mhz_ram.sh)** *(experimental, RAM-only)*
   - Valve's SteamOS `7.2.0` `ath12k.ko` patches out `320 MHz` in `NL80211_IFTYPE_STATION` mode. This script tests restoring upstream `320 MHz` STA **strictly in RAM** on a `/tmp` copy with an automatic gateway-ping rollback watchdog (never touches `/lib/modules`, reboot restores stock `ath12k.ko`; see [docs/FINDINGS.md](docs/FINDINGS.md)).

> [!TIP]
> For companion router, switch, and Windows PC settings (OFDMA/TWT/MLO, `160 MHz` vs `80 MHz`, Realtek NDIS tuning, and unmanaged switch stall diagnostics), see [docs/ROUTER_AND_PC_CHECKLIST.md](docs/ROUTER_AND_PC_CHECKLIST.md).

## Uninstall (removes all traces)

Open **Konsole** on your Steam Frame, and type in:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/uninstall.sh | sh
```

Or offline from the headset:

```sh
sudo /var/lib/frame-slo/uninstall.sh
```

Reboot once afterward to restore stock `rx_reorder_timeout=2,2,2,2`.

## License

**All Rights Reserved.**

Copyright © 2026 [kekkodance](https://github.com/kekkodance)

The source code in this repository is made publicly available for **viewing purposes only**. No license is granted to copy, modify, distribute, sublicense, or use this code in any project, commercial or non-commercial, _without explicit written permission from the author._

Per [GitHub's Terms of Service](https://docs.github.com/en/site-policy/github-terms/github-terms-of-service#5-license-grant-to-other-users), you are permitted to view and fork this repository solely for the purpose of submitting Pull Requests or contributing back to **this** upstream project.
