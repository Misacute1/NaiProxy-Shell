//
//  SingBoxNormalizer.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/24/26.
//

import Foundation

enum SingBoxNormalizer: JSONCoreNormalizer {
    private static let logFloor = "warn"
    private static let logOrder = ["trace", "debug", "info", "warn", "error", "fatal", "panic"]

    static func normalize(_ content: String, useZashboard: Bool) throws -> String {
        var root = try parseJSONObject(content)
        let decoderMode = (root["decoderMode"] as? String) ?? "global"
        root.removeValue(forKey: "decoderMode")
        // .conf rule config rules injected by the app; strict
        // decoder would reject the carrier key, so lift it out.
        let confRules: [ConfRule] = ((root["decoderRules"] as? [[String]]) ?? [])
            .compactMap { parts in
                guard parts.count >= 3 else { return nil }
                return ConfRule(type: parts[0], value: parts[1], policy: parts[2], raw: "")
            }
        root.removeValue(forKey: "decoderRules")
        let converted = convertXrayOutboundsIfNeeded(&root, decoderMode: decoderMode, confRules: confRules)
        if !converted {
            sanitizeNativeReferences(&root)
            applyModeToNativeConfig(&root, decoderMode: decoderMode, confRules: confRules)
        }
        var inbounds = (root["inbounds"] as? [[String: Any]]) ?? []
        if let first = inbounds.firstIndex(where: { isTunInbound($0, typeKey: "type") }) {
            var patched = inbounds[first]
            patched["type"] = "tun"
            patched["tag"] = decoderTunTag
            patched["address"] = [tunnelPrefix, tunnelPrefix6]
            patched["mtu"] = tunnelMTU
            patched["stack"] = tunStack
            patched.removeValue(forKey: "interface_name")
            patched.removeValue(forKey: "platform")
            inbounds[first] = patched
            removeOtherTunInbounds(&inbounds, keep: first, typeKey: "type")
        } else {
            inbounds.append([
                "type": "tun",
                "tag": decoderTunTag,
                "address": [tunnelPrefix, tunnelPrefix6],
                "mtu": tunnelMTU,
                "stack": tunStack,
            ])
        }
        root["inbounds"] = inbounds
        
        if var route = root["route"] as? [String: Any] {
            route.removeValue(forKey: "auto_detect_interface")
            route.removeValue(forKey: "default_interface")
            root["route"] = route
        }
        
        if useZashboard {
            var experimental = (root["experimental"] as? [String: Any]) ?? [:]
            experimental["clash_api"] = ["external_controller": clashAPIAddress]
            root["experimental"] = experimental
        }

        root["log"] = cappedLog(root["log"] as? [String: Any])

        return try serializeJSON(root)
    }
    
    private static func cappedLog(_ existing: [String: Any]?) -> [String: Any] {
        var log = existing ?? [:]
        log["level"] = cappedLevel(log["level"] as? String, order: logOrder, floor: logFloor)
        if let output = log["output"] as? String, isLogFilePath(output) { log["output"] = "" }
        return log
    }
}

// MARK: - Xray-format config conversion
// Subscription import produces Xray JSON (protocol/settings/streamSettings).
// sing-box cannot read that shape, so convert outbounds before use.
extension SingBoxNormalizer {
    @discardableResult
    static func convertXrayOutboundsIfNeeded(_ root: inout [String: Any], decoderMode: String = "global", confRules: [ConfRule] = []) -> Bool {
        guard let outbounds = root["outbounds"] as? [[String: Any]],
              outbounds.contains(where: { $0["protocol"] != nil }) else { return false }
        var converted: [[String: Any]] = []
        var proxyTags: [String] = []
        for ob in outbounds {
            guard let proto = (ob["protocol"] as? String)?.lowercased() else { continue }
            var tag = (ob["tag"] as? String) ?? proto
            if converted.contains(where: { ($0["tag"] as? String) == tag }) {
                var n = 2
                while converted.contains(where: { ($0["tag"] as? String) == "\(tag)-\(n)" }) { n += 1 }
                tag = "\(tag)-\(n)"
            }
            let settings = (ob["settings"] as? [String: Any]) ?? [:]
            let stream = (ob["streamSettings"] as? [String: Any]) ?? [:]
            // sing-box has no xhttp/kcp/quic transport. Converting those
            // nodes to plain TCP produced a selector entry that could
            // never connect; skip them so the selector only holds
            // nodes that can actually run (Xray core still sees all).
            let network = ((stream["network"] as? String) ?? "tcp").lowercased()
            if ["xhttp", "splithttp", "kcp", "mkcp", "quic", "domainsocket"].contains(network),
               ["vless", "vmess", "trojan", "shadowsocks", "socks"].contains(proto) {
                continue
            }
            switch proto {
            case "freedom":
                // "proxy" freedom maps to tag "direct", which can collide
                // with an existing direct outbound; sing-box rejects
                // duplicate tags, so skip if already present.
                let directTag = tag == "proxy" ? "direct" : tag
                if !converted.contains(where: { ($0["tag"] as? String) == directTag }) {
                    converted.append(["type": "direct", "tag": directTag])
                }
            case "blackhole":
                if !converted.contains(where: { ($0["tag"] as? String) == tag }) {
                    converted.append(["type": "block", "tag": tag])
                }
            case "dns":
                if !converted.contains(where: { ($0["tag"] as? String) == tag }) {
                    converted.append(["type": "dns", "tag": tag])
                }
            case "vless", "vmess":
                guard let vnext = (settings["vnext"] as? [[String: Any]])?.first,
                      let user = (vnext["users"] as? [[String: Any]])?.first else { continue }
                var o: [String: Any] = [
                    "type": proto, "tag": tag,
                    "server": vnext["address"] as? String ?? "",
                    "server_port": intVal(vnext["port"]) ?? 443,
                    "uuid": user["id"] as? String ?? "",
                ]
                if proto == "vless" {
                    if let flow = user["flow"] as? String, !flow.isEmpty {
                        // sing-box only knows xtls-rprx-vision; the
                        // -udp443 variant is an Xray spelling.
                        o["flow"] = flow == "xtls-rprx-vision-udp443"
                            ? "xtls-rprx-vision" : flow
                    }
                    // packetEncoding (xudp/packetaddr) selects UDP
                    // framing; sing-box spells it packet_encoding
                    // and only accepts those two values.
                    let pe = ((user["packetEncoding"] as? String) ?? "").lowercased()
                    if ["xudp", "packetaddr"].contains(pe) {
                        o["packet_encoding"] = pe
                    }
                } else {
                    o["alter_id"] = intVal(user["alterId"]) ?? 0
                    // Xray vmess security "zero" is sing-box "none";
                    // unknown values reject the whole config.
                    let sec = ((user["security"] as? String) ?? "auto").lowercased()
                    o["security"] = ["auto", "aes-128-gcm",
                                     "chacha20-poly1305", "none"].contains(sec)
                        ? sec : (sec == "zero" ? "none" : "auto")
                }
                applyStream(&o, stream)
                converted.append(o); proxyTags.append(tag)
            case "trojan", "shadowsocks", "shadowsocksr", "socks", "hysteria", "hysteria2", "tuic", "anytls", "wireguard", "ssh", "http", "naive", "snell", "shadowtls":
                guard let server = (settings["servers"] as? [[String: Any]])?.first else { continue }
                var o: [String: Any] = [
                    "type": proto == "socks" ? "socks" : proto, "tag": tag,
                    "server": server["address"] as? String ?? "",
                    "server_port": intVal(server["port"]) ?? 443,
                ]
                if proto == "shadowsocksr" {
                    // sing-box shadowsocksr: method/password plus
                    // protocol/obfs plugins from ssrSettings.
                    o["method"] = server["method"] as? String ?? ""
                    o["password"] = server["password"] as? String ?? ""
                    let ssr = (stream["ssrSettings"] as? [String: Any]) ?? [:]
                    if let v = ssr["protocol"] as? String, !v.isEmpty {
                        o["protocol"] = v
                    }
                    if let v = ssr["protocolParam"] as? String, !v.isEmpty {
                        o["protocol_param"] = v
                    }
                    if let v = ssr["obfs"] as? String, !v.isEmpty {
                        o["obfs"] = v
                    }
                    if let v = ssr["obfsParam"] as? String, !v.isEmpty {
                        o["obfs_param"] = v
                    }
                } else if proto == "shadowsocks" {
                    o["method"] = server["method"] as? String ?? ""
                    o["password"] = server["password"] as? String ?? ""
                    if let plugin = server["plugin"] as? String, !plugin.isEmpty {
                        o["plugin"] = plugin
                        if let opts = server["plugin_opts"] as? String, !opts.isEmpty {
                            o["plugin_opts"] = opts
                        }
                    }
                } else if proto == "socks" {
                    o["version"] = "5"
                    if let u = (server["users"] as? [[String: Any]])?.first {
                        o["username"] = u["user"] as? String ?? ""
                        o["password"] = u["pass"] as? String ?? ""
                    }
                } else {
                    o["password"] = server["password"] as? String ?? ""
                }
                if proto == "anytls" {
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true,
                        "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    if let alpn = tls["alpn"] as? [String], !alpn.isEmpty { t["alpn"] = alpn }
                    o["tls"] = t
                    if let anytls = stream["anytlsSettings"] as? [String: Any] {
                        if let v = anytls["idleSessionCheckInterval"] as? String, !v.isEmpty {
                            o["idle_session_check_interval"] = v
                        }
                        if let v = anytls["idleSessionTimeout"] as? String, !v.isEmpty {
                            o["idle_session_timeout"] = v
                        }
                        if let v = intVal(anytls["minIdleSession"]) {
                            o["min_idle_session"] = v
                        }
                    }
                } else if proto == "tuic" {
                    o["uuid"] = server["uuid"] as? String ?? ""
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true,
                        "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    if let alpn = tls["alpn"] as? [String], !alpn.isEmpty { t["alpn"] = alpn }
                    o["tls"] = t
                    if let tuic = stream["tuicSettings"] as? [String: Any] {
                        if let cc = tuic["congestionControl"] as? String, !cc.isEmpty {
                            o["congestion_control"] = cc
                        }
                        if let mode = tuic["udpRelayMode"] as? String, !mode.isEmpty {
                            o["udp_relay_mode"] = mode
                        }
                        if (tuic["zeroRttHandshake"] as? Bool) == true {
                            o["zero_rtt_handshake"] = true
                        }
                        if let hb = tuic["heartbeat"] as? String, !hb.isEmpty {
                            o["heartbeat"] = hb
                        }
                        if (tuic["disableSNI"] as? Bool) == true {
                            var t2 = (o["tls"] as? [String: Any]) ?? [:]
                            t2["disable_sni"] = true
                            o["tls"] = t2
                        }
                    }
                } else if proto == "hysteria" {
                    // sing-box hysteria (v1): auth_str + bandwidth
                    // caps; password key from the Xray shape must
                    // not leak through (strict decoder).
                    o.removeValue(forKey: "password")
                    let auth = server["password"] as? String ?? ""
                    if !auth.isEmpty { o["auth_str"] = auth }
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true, "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    if let alpn = tls["alpn"] as? [String], !alpn.isEmpty { t["alpn"] = alpn }
                    o["tls"] = t
                    if let hy = stream["hysteriaSettings"] as? [String: Any] {
                        if let up = intVal(hy["upMbps"]) { o["up_mbps"] = up }
                        if let down = intVal(hy["downMbps"]) { o["down_mbps"] = down }
                        if let obfs = hy["obfs"] as? String, !obfs.isEmpty { o["obfs"] = obfs }
                    }
                } else if proto == "hysteria2" {
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true, "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    if let alpn = tls["alpn"] as? [String], !alpn.isEmpty { t["alpn"] = alpn }
                    o["tls"] = t
                    if let hy2 = stream["hy2Settings"] as? [String: Any] {
                        if let obfs = hy2["obfs"] as? [String: Any] {
                            o["obfs"] = ["type": obfs["type"] as? String ?? "salamander",
                                         "password": obfs["password"] as? String ?? ""]
                        }
                        if let ports = hy2["ports"] as? String, !ports.isEmpty {
                            o["server_ports"] = ports.split(separator: ",").map {
                                $0.trimmingCharacters(in: .whitespaces)
                                    .replacingOccurrences(of: "-", with: ":")
                            }
                        }
                        if let hop = hy2["hopInterval"] as? String, !hop.isEmpty {
                            o["hop_interval"] = hop
                        }
                        if let up = intVal(hy2["upMbps"]) { o["up_mbps"] = up }
                        if let down = intVal(hy2["downMbps"]) { o["down_mbps"] = down }
                        if let pin = hy2["pinSHA256"] as? String, !pin.isEmpty {
                            var t2 = (o["tls"] as? [String: Any]) ?? [:]
                            t2["certificate_public_key_sha256"] = [pin]
                            o["tls"] = t2
                        }
                    }
                } else if proto == "wireguard" {
                    // The Xray shape carries the private key in
                    // server.password and peer data in
                    // streamSettings.wireguardSettings; falling
                    // through to applyStream left a stray "password"
                    // key (strict decoder rejects the config) and
                    // none of the fields sing-box actually needs.
                    o.removeValue(forKey: "password")
                    o["private_key"] = server["password"] as? String ?? ""
                    let wg = (stream["wireguardSettings"] as? [String: Any]) ?? [:]
                    o["peer_public_key"] = wg["publicKey"] as? String ?? ""
                    if let addrs = wg["localAddress"] as? [String], !addrs.isEmpty {
                        o["local_address"] = addrs
                    }
                    if let psk = wg["preSharedKey"] as? String, !psk.isEmpty {
                        o["pre_shared_key"] = psk
                    }
                    if let mtu = intVal(wg["mtu"]) { o["mtu"] = mtu }
                    if let ka = intVal(wg["persistentKeepalive"]), ka > 0 {
                        o["persistent_keepalive_interval"] = ka
                    }
                    if let raw = wg["reserved"] as? [Any] {
                        let reserved = raw.compactMap { intVal($0) }
                        if reserved.count == 3 { o["reserved"] = reserved }
                    }
                } else if proto == "ssh" {
                    // sing-box ssh wants user+password; applyStream
                    // dropped the username, so auth always failed.
                    o["user"] = server["user"] as? String ?? ""
                    if let ssh = stream["sshSettings"] as? [String: Any] {
                        if let key = ssh["privateKey"] as? String, !key.isEmpty {
                            o["private_key"] = key
                        }
                        if let pass = ssh["privateKeyPassphrase"] as? String, !pass.isEmpty {
                            o["private_key_passphrase"] = pass
                        }
                        if let hostKey = ssh["hostKey"] as? [String], !hostKey.isEmpty {
                            o["host_key"] = hostKey
                        }
                    }
                } else if proto == "naive" {
                    // sing-box naive: username/password + tls;
                    // the generic password key must not leak.
                    o.removeValue(forKey: "password")
                    if let u = (server["users"] as? [[String: Any]])?.first {
                        o["username"] = u["user"] as? String ?? ""
                        o["password"] = u["pass"] as? String ?? ""
                    }
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true,
                        "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    o["tls"] = t
                    if let naive = stream["naiveSettings"] as? [String: Any] {
                        if (naive["quic"] as? Bool) == true { o["quic"] = true }
                        if let cc = naive["quicCongestionControl"] as? String, !cc.isEmpty {
                            o["quic_congestion_control"] = cc
                        }
                    }
                } else if proto == "snell" {
                    // sing-box snell: psk + version/obfs; the
                    // generic password key must not leak.
                    o.removeValue(forKey: "password")
                    o["psk"] = server["password"] as? String ?? ""
                    if let snell = stream["snellSettings"] as? [String: Any] {
                        if let v = intVal(snell["version"]) { o["version"] = v }
                        if let m = snell["obfsMode"] as? String, !m.isEmpty {
                            o["obfs_mode"] = m
                        }
                        if let h = snell["obfsHost"] as? String, !h.isEmpty {
                            o["obfs_host"] = h
                        }
                        if (snell["reuse"] as? Bool) == true { o["reuse"] = true }
                    }
                } else if proto == "shadowtls" {
                    // sing-box shadowtls: version + password + tls
                    // handshake server name; password key stays.
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true,
                        "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    o["tls"] = t
                    if let st = stream["shadowtlsSettings"] as? [String: Any],
                       let v = intVal(st["version"]), (1...3).contains(v) {
                        o["version"] = v
                    }
                } else if proto == "http" {
                    o.removeValue(forKey: "password")
                    if let u = (server["users"] as? [[String: Any]])?.first {
                        o["username"] = u["user"] as? String ?? ""
                        o["password"] = u["pass"] as? String ?? ""
                    }
                    applyStream(&o, stream)
                } else {
                    applyStream(&o, stream)
                }
                converted.append(o); proxyTags.append(tag)
            default:
                continue
            }
        }
        guard !proxyTags.isEmpty else { return false }
        // A proxy node may itself be tagged "direct"/"proxy-select"/
        // "dns-out"; appending our helpers with those tags makes
        // sing-box reject the whole config for duplicate tags.
        // Pick collision-free tags and reference them below.
        func uniqueTag(_ base: String) -> String {
            if !converted.contains(where: { ($0["tag"] as? String) == base }) { return base }
            var n = 2
            while converted.contains(where: { ($0["tag"] as? String) == "\(base)-\(n)" }) { n += 1 }
            return "\(base)-\(n)"
        }
        let directTag = converted.first { ($0["type"] as? String) == "direct" }
            .flatMap { $0["tag"] as? String } ?? uniqueTag("direct")
        if !converted.contains(where: { ($0["type"] as? String) == "direct" }) {
            converted.append(["type": "direct", "tag": directTag])
        }
        if !converted.contains(where: { ($0["type"] as? String) == "block" }) {
            converted.append(["type": "block", "tag": uniqueTag("block")])
        }
        let dnsTag = converted.first { ($0["type"] as? String) == "dns" }
            .flatMap { $0["tag"] as? String } ?? uniqueTag("dns-out")
        if !converted.contains(where: { ($0["type"] as? String) == "dns" }) {
            converted.append(["type": "dns", "tag": dnsTag])
        }
        let selectorTag = uniqueTag("proxy-select")
        // Selector so dashboard can switch nodes; route final points at it.
        var preferred = proxyTags[0]
        if let rules = (root["routing"] as? [String: Any])?["rules"] as? [[String: Any]] {
            for rule in rules {
                if let t = rule["outboundTag"] as? String, proxyTags.contains(t) { preferred = t; break }
            }
        }
        converted.insert([
            "type": "selector", "tag": selectorTag,
            "outbounds": proxyTags, "default": preferred,
        ], at: 0)
        root["outbounds"] = converted
        root.removeValue(forKey: "routing")
        var route = (root["route"] as? [String: Any]) ?? [:]
        route["final"] = decoderMode == "direct" ? directTag : selectorTag
        var singRules: [[String: Any]] = [["protocol": "dns", "outbound": dnsTag]]
        if decoderMode == "rule", !confRules.isEmpty {
            let blockTag = converted.first { ($0["type"] as? String) == "block" }
                .flatMap { $0["tag"] as? String } ?? "block"
            let translated = translateConfRules(confRules, directTag: directTag,
                                                proxyTag: selectorTag, blockTag: blockTag)
            singRules += translated.rules
            if let final = translated.final { route["final"] = final }
        } else if decoderMode == "rule" {
            // Use the resolved directTag, not the literal "direct":
            // when a proxy node owns that tag the real direct
            // outbound is renamed (direct-2), and literal rules
            // would send private/CN traffic through that proxy.
            singRules.append(["ip_is_private": true, "outbound": directTag])
            singRules.append(["domain_suffix": ["cn"], "outbound": directTag])
        }
        route["rules"] = singRules
        root["route"] = route
        if root["dns"] == nil {
            root["dns"] = [
                "servers": [
                    ["tag": "remote", "address": "https://8.8.8.8/dns-query", "detour": decoderMode == "direct" ? directTag : selectorTag],
                    ["tag": "local", "address": "223.5.5.5", "detour": directTag],
                ],
                "final": decoderMode == "direct" ? "local" : "remote",
                "strategy": "prefer_ipv4",
            ]
        }
        return true
    }

    /// Native configs from panels can carry duplicate outbound
    /// tags and references (route rules / selector members / dns
    /// detours) to tags that do not exist; sing-box rejects the
    /// whole config for any of those. Rename later duplicate tags
    /// (references keep resolving to the first) and drop or repair
    /// dangling references.
    private static func sanitizeNativeReferences(_ root: inout [String: Any]) {
        var outbounds = (root["outbounds"] as? [[String: Any]]) ?? []
        var seen: Set<String> = []
        outbounds = outbounds.map { ob in
            var copy = ob
            if let tag = copy["tag"] as? String, !tag.isEmpty {
                if seen.contains(tag) {
                    var n = 2
                    while seen.contains("\(tag)-\(n)") { n += 1 }
                    copy["tag"] = "\(tag)-\(n)"
                    seen.insert("\(tag)-\(n)")
                } else {
                    seen.insert(tag)
                }
            }
            return copy
        }
        // Selector/urltest members and defaults must exist.
        outbounds = outbounds.map { ob in
            var copy = ob
            let type = ((copy["type"] as? String) ?? "").lowercased()
            if type == "selector" || type == "urltest",
               let members = copy["outbounds"] as? [String] {
                let kept = members.filter { seen.contains($0) }
                if !kept.isEmpty {
                    copy["outbounds"] = kept
                    if let def = copy["default"] as? String, !kept.contains(def) {
                        copy["default"] = kept[0]
                    }
                }
            }
            return copy
        }
        root["outbounds"] = outbounds
        if var route = root["route"] as? [String: Any] {
            if let rules = route["rules"] as? [[String: Any]] {
                route["rules"] = rules.filter { rule in
                    guard let out = rule["outbound"] as? String else { return true }
                    return seen.contains(out)
                }
            }
            if let final = route["final"] as? String, !seen.contains(final) {
                route.removeValue(forKey: "final")
            }
            root["route"] = route
        }
        if var dns = root["dns"] as? [String: Any],
           var servers = dns["servers"] as? [[String: Any]] {
            servers = servers.map { server in
                var copy = server
                if let detour = copy["detour"] as? String, !seen.contains(detour) {
                    copy.removeValue(forKey: "detour")
                }
                return copy
            }
            dns["servers"] = servers
            root["dns"] = dns
        }
    }

    /// Native sing-box config: decoderMode was previously left in the JSON
    /// (strict decoder rejects unknown fields) and the mode never applied.
    private static func applyModeToNativeConfig(_ root: inout [String: Any], decoderMode: String, confRules: [ConfRule] = []) {
        // Leftover Xray "routing" is an unknown field for sing-box's
        // strict decoder; drop it on the native path too.
        root.removeValue(forKey: "routing")
        var outbounds = (root["outbounds"] as? [[String: Any]]) ?? []
        func tagOf(_ o: [String: Any]) -> String? { o["tag"] as? String }
        func typeOf(_ o: [String: Any]) -> String {
            ((o["type"] as? String) ?? "").lowercased()
        }
        // A proxy node may own the literal tag "direct"; reusing it
        // as the direct outbound made direct mode proxy everything
        // (and no real direct outbound was ever added).
        let directTag: String
        if let existing = outbounds.first(where: { typeOf($0) == "direct" }).flatMap(tagOf),
           !existing.isEmpty {
            directTag = existing
        } else {
            var candidate = "direct"
            var n = 2
            while outbounds.contains(where: { tagOf($0) == candidate }) {
                candidate = "direct-\(n)"; n += 1
            }
            directTag = candidate
            outbounds.append(["type": "direct", "tag": directTag])
            root["outbounds"] = outbounds
        }
        var route = (root["route"] as? [String: Any]) ?? [:]
        // Preserve an existing final that already points at a real
        // proxy/selector (node selection rewrites it / the selector
        // default); forcing the first outbound undid the selection.
        let existingFinal = route["final"] as? String
        let existingFinalType = existingFinal.flatMap { tag in
            outbounds.first { tagOf($0) == tag }.map(typeOf)
        }
        let proxyTag: String?
        if let existingFinal, let existingFinalType,
           !["direct", "block", "dns"].contains(existingFinalType) {
            proxyTag = existingFinal
        } else {
            proxyTag = outbounds.first {
                !["direct", "block", "dns"].contains(typeOf($0))
            }.flatMap(tagOf)
        }
        switch decoderMode {
        case "direct":
            route["final"] = directTag
        case "rule" where !confRules.isEmpty:
            if let proxyTag {
                var blockTag = outbounds.first { typeOf($0) == "block" }.flatMap(tagOf)
                if blockTag == nil {
                    var candidate = "block"
                    var n = 2
                    while outbounds.contains(where: { tagOf($0) == candidate }) {
                        candidate = "block-\(n)"; n += 1
                    }
                    blockTag = candidate
                    outbounds.append(["type": "block", "tag": candidate])
                    root["outbounds"] = outbounds
                }
                let translated = translateConfRules(confRules, directTag: directTag,
                                                    proxyTag: proxyTag, blockTag: blockTag ?? "block")
                route["rules"] = translated.rules
                route["final"] = translated.final ?? proxyTag
            }
        case "rule":
            if let proxyTag { route["final"] = proxyTag }
            var rules = (route["rules"] as? [[String: Any]]) ?? []
            // Idempotent: re-normalizing an already-normalized
            // config used to stack another copy of our rules.
            rules.removeAll { rule in
                ((rule["ip_is_private"] as? Bool) == true
                    || (rule["domain_suffix"] as? [String]) == ["cn"])
                    && (rule["outbound"] as? String) == directTag
            }
            let ours: [[String: Any]] = [
                ["ip_is_private": true, "outbound": directTag],
                ["domain_suffix": ["cn"], "outbound": directTag],
            ]
            route["rules"] = ours + rules
        default:
            if let proxyTag { route["final"] = proxyTag }
        }
        root["route"] = route
    }

    /// Translate .conf [Rule] lines to sing-box route rules.
    /// GEOIP/RULE-SET need rule-set databases sing-box loads
    /// separately; they are skipped here rather than guessed.
    private static func translateConfRules(_ confRules: [ConfRule], directTag: String,
                                           proxyTag: String, blockTag: String)
        -> (rules: [[String: Any]], final: String?) {
        func outbound(_ policy: String) -> String {
            switch policy.uppercased() {
            case "DIRECT": return directTag
            case "REJECT", "REJECT-DROP": return blockTag
            default: return proxyTag
            }
        }
        var rules: [[String: Any]] = []
        var final: String?
        for rule in confRules {
            let out = outbound(rule.policy)
            switch rule.type {
            case "DOMAIN":
                rules.append(["domain": [rule.value.lowercased()], "outbound": out])
            case "DOMAIN-SUFFIX":
                rules.append(["domain_suffix": [rule.value.lowercased()], "outbound": out])
            case "DOMAIN-KEYWORD":
                rules.append(["domain_keyword": [rule.value.lowercased()], "outbound": out])
            case "IP-CIDR", "IP-CIDR6":
                rules.append(["ip_cidr": [rule.value], "outbound": out])
            case "FINAL":
                final = out
            default:
                continue
            }
        }
        return (rules, final)
    }

    private static func intVal(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private static func applyStream(_ o: inout [String: Any], _ stream: [String: Any]) {
        let security = ((stream["security"] as? String) ?? "none").lowercased()
        if security == "tls" || security == "reality" {
            let tlsS = (stream["tlsSettings"] as? [String: Any]) ?? [:]
            let realityS = (stream["realitySettings"] as? [String: Any]) ?? [:]
            var tls: [String: Any] = ["enabled": true]
            let sni = (tlsS["serverName"] as? String) ?? (realityS["serverName"] as? String) ?? ""
            if !sni.isEmpty { tls["server_name"] = sni }
            if let alpn = tlsS["alpn"] as? [String], !alpn.isEmpty { tls["alpn"] = alpn }
            if (tlsS["allowInsecure"] as? Bool) == true { tls["insecure"] = true }
            let fp = (tlsS["fingerprint"] as? String) ?? (realityS["fingerprint"] as? String) ?? ""
            if !fp.isEmpty { tls["utls"] = ["enabled": true, "fingerprint": fp] }
            if security == "reality" {
                tls["reality"] = [
                    "enabled": true,
                    "public_key": realityS["publicKey"] as? String ?? "",
                    "short_id": realityS["shortId"] as? String ?? "",
                ]
            }
            o["tls"] = tls
        }
        switch ((stream["network"] as? String) ?? "tcp").lowercased() {
        case "ws":
            let ws = (stream["wsSettings"] as? [String: Any]) ?? [:]
            var wsPath = ws["path"] as? String ?? "/"
            var transport: [String: Any] = ["type": "ws", "path": wsPath]
            // Panels encode WS early data as path?ed=2048 (Xray
            // spelling). sing-box wants max_early_data instead;
            // leaving ?ed= in the path dials a wrong WS path at
            // strict servers and loses early data everywhere.
            if let qMark = wsPath.firstIndex(of: "?") {
                let query = String(wsPath[wsPath.index(after: qMark)...])
                var kept: [String] = []
                for pair in query.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    if kv.count == 2, kv[0].lowercased() == "ed",
                       let ed = Int(kv[1]), ed > 0 {
                        transport["max_early_data"] = ed
                        transport["early_data_header_name"] = "Sec-WebSocket-Protocol"
                    } else {
                        kept.append(String(pair))
                    }
                }
                wsPath = String(wsPath[..<qMark])
                if !kept.isEmpty { wsPath += "?" + kept.joined(separator: "&") }
                transport["path"] = wsPath
            }
            if let headers = ws["headers"] as? [String: Any] {
                // sing-box decodes headers as [String: String]; one
                // numeric/bool value from a subscription rejects the
                // whole config. Keep string values only.
                let stringHeaders = headers.compactMapValues { $0 as? String }
                if !stringHeaders.isEmpty { transport["headers"] = stringHeaders }
            }
            o["transport"] = transport
        case "grpc":
            let grpc = (stream["grpcSettings"] as? [String: Any]) ?? [:]
            o["transport"] = ["type": "grpc", "service_name": grpc["serviceName"] as? String ?? ""]
        case "httpupgrade":
            let hu = (stream["httpupgradeSettings"] as? [String: Any]) ?? [:]
            o["transport"] = ["type": "httpupgrade", "path": hu["path"] as? String ?? "/",
                              "host": hu["host"] as? String ?? ""]
        case "http", "h2":
            // Xray puts h2 options in httpSettings (host is an array),
            // not httpupgradeSettings; reading the wrong key dropped
            // the Host and broke CDN-fronted nodes.
            let hs = (stream["httpSettings"] as? [String: Any])
                ?? (stream["httpupgradeSettings"] as? [String: Any]) ?? [:]
            var transport: [String: Any] = ["type": "http", "path": hs["path"] as? String ?? "/"]
            if let hosts = hs["host"] as? [String], !hosts.isEmpty {
                transport["host"] = hosts
            } else if let host = hs["host"] as? String, !host.isEmpty {
                transport["host"] = [host]
            }
            o["transport"] = transport
        default:
            break // tcp / xhttp unsupported by sing-box transport: plain tcp
        }
    }
}
