# NaiProxy — development notes

This repository is the **NaiProxy** product line, based on the decoder-sec client. The visible brand and product UX are maintained here; the internal `DecoderSec` target names and bundle identifiers stay stable for install continuity.

Upstream lineage (GPLv3): [NodePassProject/Everywhere](https://github.com/NodePassProject/Everywhere) + [EverywhereCore](https://github.com/NodePassProject/EverywhereCore).

## Baseline

- [x] NaiProxy visible brand (`Shared/BrandIdentity.swift`)
- [x] Existing Network Extension identifiers retained (`com.decodersec.app` / `com.decodersec.app.PacketTunnel`)
- [x] Happ-compatible deep links + crypt5 + HWID
- [x] IPA via GitHub Actions (single full IPA for ESign)
- [x] EverywhereCore floor `2026.08.09` (Xray `v1.260327.0`)
- [x] Russian UI (`ru`)
- [x] Ideal foundation: iOS 17+, NavigationStack, subscribe sheet, home empty state

## Development roadmap

See **[docs/IDEAL.md](docs/IDEAL.md)** for the full plan.

## Device validation status

- [x] Xray connection and internet access confirmed on a real device.
- [ ] sing-box connection with a converted Xray subscription; conversion is implemented, but this path still needs real-device verification.
- [ ] Verify live dashboard speed and session time, refreshed subscription node names, wallpaper palette updates, and node switching on device.

Do not mark these items complete based on simulator or static inspection alone.

## Layout

```
DecoderSec/           # app target
DecoderSecTunnel/     # packet tunnel appex
Shared/               # models, normalizers, deep links, brand identity
Scripts/              # wire_project.rb, ci_export_ipa.sh
ThirdParty/zashboard/ # dashboard UI bundle
docs/IDEAL.md         # polish roadmap
```

## Env overrides

- `EVERYWHERE_CORE_REPO` — point at a forked EverywhereCore
- `EVERYWHERE_CORE_MIN_VERSION` — raise SwiftPM floor
