<div align="center">
  <img src="assets/icon.svg" width="128" height="128" alt="frame-SLO logo" />
  <h1>frame-SLO</h1>
</div>

> [!IMPORTANT]
> **`frame-SLO` has moved into [Cornice](https://github.com/kekkodance/cornice).**
> All source code, updates, technical findings, and documentation are now maintained in [kekkodance/cornice/modules/slo](https://github.com/kekkodance/cornice/tree/main/modules/slo). This repository is archived as a redirect so existing links and install commands keep working.

## Install with Cornice

Open **Konsole** on your Steam Frame and run:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/cornice/main/install.sh | sh -s -- --enable slo
```

This installs [Cornice](https://github.com/kekkodance/cornice) with **Single-Link Operation** enabled and automatically migrates any older standalone install.

## Documentation

- [Single-Link Operation guide](https://github.com/kekkodance/cornice/blob/main/modules/slo/README.md)
- [Technical findings (`FINDINGS.md`)](https://github.com/kekkodance/cornice/blob/main/modules/slo/docs/FINDINGS.md)
- [Router and PC checklist](https://github.com/kekkodance/cornice/blob/main/modules/slo/docs/ROUTER_AND_PC_CHECKLIST.md)

## Uninstall

Toggle **Single-Link Operation** off in **Settings -> Cornice**, or remove Cornice completely:

```sh
curl -fsSL https://raw.githubusercontent.com/kekkodance/cornice/main/uninstall.sh | sh
```

If you are still on an older standalone install, run `sudo /var/lib/frame-slo/uninstall.sh` or `curl -fsSL https://raw.githubusercontent.com/kekkodance/frame-SLO/main/uninstall.sh | sh`.
