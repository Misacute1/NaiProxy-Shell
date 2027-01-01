# Brand — NaiProxy

| Token | Value |
|-------|-------|
| Product | NaiProxy |
| Display name | `˚✧₊+ 𝐍𝐚𝐢 +₊✧˚` |
| Xcode | `DecoderSec.xcodeproj` |
| App target | `DecoderSec` |
| Tunnel target | `DecoderSecTunnel` |
| Bundle ID | `com.decodersec.app` |
| Network Extension | `com.decodersec.app.PacketTunnel` |
| Accent | neon emerald `#00FF6A` |
| Background | true black `#000000` |

Assets: `DecoderSec/Assets.xcassets` (`BrandLogo`, `AppIcon`), `DecoderSec/AppIcon.icon`, README logo `docs/logo.png`.

The Xcode target names and bundle identifiers remain `DecoderSec` / `com.decodersec.app` for install continuity. Do not rename them as part of a visual or documentation change.

App Store / VPN profile short blurb:

> NaiProxy — private tunnels on Xray, sing-box, and mihomo. Import Happ links, bring your own config, stay in control.

No App Groups. Configs stay in the app; the tunnel receives the full payload at start. Register Network Extension capability for the IDs above before device installs.
