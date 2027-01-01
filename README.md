<p align="center">
  <img src="docs/logo.png" alt="NaiProxy" width="160" height="160" />
</p>

<h1 align="center">NaiProxy</h1>

<p align="center">
  <strong>Premium iOS proxy client</strong><br/>
  Xray · sing-box · mihomo — your configs, your rules.
</p>

<p align="center">
  <a href="https://github.com/Misacute1/NaiProxy-Shell/actions/workflows/build-ipa.yml"><img src="https://github.com/Misacute1/NaiProxy-Shell/actions/workflows/build-ipa.yml/badge.svg" alt="Build IPA" /></a>
  <a href="https://github.com/Misacute1/NaiProxy-Shell/releases"><img src="https://img.shields.io/github/v/release/Misacute1/NaiProxy-Shell?include_prereleases" alt="Release" /></a>
</p>

## About

**NaiProxy** is a native Swift iOS client for managing proxy tunnels. It supports Xray, sing-box, and mihomo, with Happ-compatible deep links for subscription import.

- Packet Tunnel Network Extension
- Engines via [EverywhereCore](https://github.com/NodePassProject/EverywhereCore): **Xray**, **sing-box**, **mihomo**
- OLED black + neon green UI
- `happ://add/…`, routing profiles, share-links (`vless://`, `vmess://`, …)
- IPA builds on GitHub Actions

## Identity

| | |
|---|---|
| Display name | `˚✧₊+ 𝐍𝐚𝐢 +₊✧˚` |
| Product name | `NaiProxy` |
| Project | `DecoderSec.xcodeproj` |
| Targets | `DecoderSec` · `DecoderSecTunnel` |
| Bundle ID (kept for install compatibility) | `com.decodersec.app` |
| Packet Tunnel (kept for install compatibility) | `com.decodersec.app.PacketTunnel` |

[BRAND.md](./BRAND.md) · [DEEPLINKS.md](./DEEPLINKS.md) · [FORK.md](./FORK.md) · [CHANGELOG.md](./CHANGELOG.md) · [Releases](./docs/RELEASES.md)

## Downloads

**Один файл:** [Releases](https://github.com/Misacute1/NaiProxy-Shell/releases) → `DecoderSec.ipa`. ESign: импорт → подпись (Network Extension) → установка. См. [docs/ESIGN.md](./docs/ESIGN.md).

## Build

```bash
git clone https://github.com/Misacute1/NaiProxy-Shell.git
cd NaiProxy-Shell
./build.sh
open DecoderSec.xcodeproj
```

```bash
./Scripts/ci_export_ipa.sh   # unsigned IPA → build/ipa/
```

## Sideload signing

Every GitHub build ships **two** unsigned IPAs:

| File | What you get | Resign needs |
|------|----------------|--------------|
| `*-lite-unsigned.ipa` | UI + configs, **no VPN** | One profile for `com.decodersec.app` |
| `*-unsigned.ipa` | Full VPN | Network Extension for app + PacketTunnel |

**Want it to open after one simple resign?** Install the **lite** IPA.

Full VPN — one command for both components (no App Groups):

```bash
./Scripts/resign_ipa.sh \
  --ipa DecoderSec-unsigned.ipa \
  --profile DecoderSec.mobileprovision \
  --identity "Apple Development: Your Name (TEAMID)"
```

With a `.p12`:

```bash
./Scripts/resign_ipa.sh \
  --ipa DecoderSec-unsigned.ipa \
  --profile DecoderSec.mobileprovision \
  --p12 cert.p12 --p12-password "$P12_PASSWORD"
```

If Apple gave you a separate extension profile, add `--tunnel-profile DecoderSecTunnel.mobileprovision`.

Lite:

```bash
./Scripts/resign_ipa.sh --lite \
  --ipa DecoderSec-lite-unsigned.ipa \
  --profile DecoderSec.mobileprovision \
  --identity "Apple Development: Your Name (TEAMID)"
```

Requires Xcode 16+ and an Apple Team with Network Extension for the IDs above. No App Group.

## License

GPLv3 — see [LICENSE](./LICENSE).

Upstream cores: Xray-core, sing-box, mihomo.  
Lineage: [NodePassProject/Everywhere](https://github.com/NodePassProject/Everywhere).
