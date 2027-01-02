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
        let decoderSelectedTag = root["decoderSelectedTag"] as? String
        root.removeValue(forKey: "decoderMode")
        root.removeValue(forKey: "decoderSelectedTag")
        let converted = convertXrayOutboundsIfNeeded(&root, decoderMode: decoderMode, selectedTag: decoderSelectedTag)
        if !converted {
            applyModeToNativeConfig(&root, decoderMode: decoderMode, selectedTag: decoderSelectedTag)
        }
        var inbounds = (root["inbounds"] as? [[String: Any]]) ?? []
        if let first = inbounds.firstIndex(where: { isTunInbound($0, typeKey: "type") }) {
            var patched = inbounds[first]
            patched["type"] = "tun"
            patched["tag"] = decoderTunTag
            patched["address"] = [tunnelPrefix, tunnelPrefix6]
            patched["mtu"] = tunnelMTU
            patched["stack"] = tunStack
            // iOS NE owns routing via setTunnelNetworkSettings; the
            // core must not also try to install routes (auto_route)
            // or hijack DNS (strict_route) inside the extension.
            patched["auto_route"] = false
            patched["strict_route"] = false
            patched["endpoint_independent_nat"] = true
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
                "auto_route": false,
                "strict_route": false,
                "endpoint_independent_nat": true,
            ])
        }
        root["inbounds"] = inbounds
        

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
    static func convertXrayOutboundsIfNeeded(_ root: inout [String: Any], decoderMode: String = "global", selectedTag: String? = nil) -> Bool {
        guard let outbounds = root["outbounds"] as? [[String: Any]],
              outbounds.contains(where: { $0["protocol"] != nil }) else { return false }
        var converted: [[String: Any]] = []
        var proxyTags: [String] = []
        for ob in outbounds {
            guard let proto = (ob["protocol"] as? String)?.lowercased() else { continue }
            let tag = (ob["tag"] as? String) ?? proto
            let settings = (ob["settings"] as? [String: Any]) ?? [:]
            let stream = (ob["streamSettings"] as? [String: Any]) ?? [:]
            let network = ((stream["network"] as? String) ?? "tcp").lowercased()
            if ["xhttp", "splithttp", "kcp", "mkcp", "quic", "domainsocket"].contains(network),
               ["vless", "vmess", "trojan", "shadowsocks", "socks"].contains(proto) {
                continue
            }
            switch proto {
            case "freedom":
                converted.append(["type": "direct", "tag": tag == "proxy" ? "direct" : tag])
            case "blackhole":
                converted.append(["type": "block", "tag": tag])
            case "dns":
                converted.append(["type": "dns", "tag": tag])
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
                        o["flow"] = flow == "xtls-rprx-vision-udp443" ? "xtls-rprx-vision" : flow
                    }
                    let pe = ((user["packetEncoding"] as? String) ?? "").lowercased()
                    if ["xudp", "packetaddr"].contains(pe) { o["packet_encoding"] = pe }
                } else {
                    o["alter_id"] = intVal(user["alterId"]) ?? 0
                    let sec = ((user["security"] as? String) ?? "auto").lowercased()
                    o["security"] = ["auto", "aes-128-gcm", "chacha20-poly1305", "none"].contains(sec)
                        ? sec : (sec == "zero" ? "none" : "auto")
                }
                applyStream(&o, stream)
                converted.append(o); proxyTags.append(tag)
            case "trojan", "shadowsocks", "socks", "hysteria2":
                guard let server = (settings["servers"] as? [[String: Any]])?.first else { continue }
                var o: [String: Any] = [
                    "type": proto == "socks" ? "socks" : proto, "tag": tag,
                    "server": server["address"] as? String ?? "",
                    "server_port": intVal(server["port"]) ?? 443,
                ]
                if proto == "shadowsocks" {
                    o["method"] = server["method"] as? String ?? ""
                    o["password"] = server["password"] as? String ?? ""
                } else if proto == "socks" {
                    o["version"] = "5"
                    if let u = (server["users"] as? [[String: Any]])?.first {
                        o["username"] = u["user"] as? String ?? ""
                        o["password"] = u["pass"] as? String ?? ""
                    }
                } else {
                    o["password"] = server["password"] as? String ?? ""
                }
                if proto == "hysteria2" {
                    let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
                    var t: [String: Any] = ["enabled": true, "server_name": tls["serverName"] as? String ?? (server["address"] as? String ?? "")]
                    if (tls["allowInsecure"] as? Bool) == true { t["insecure"] = true }
                    o["tls"] = t
                    if let hy2 = stream["hy2Settings"] as? [String: Any],
                       let obfs = hy2["obfs"] as? [String: Any] {
                        o["obfs"] = ["type": obfs["type"] as? String ?? "salamander",
                                     "password": obfs["password"] as? String ?? ""]
                    }
                } else {
                    applyStream(&o, stream)
                }
                converted.append(o); proxyTags.append(tag)
            default:
                continue
            }
        }
        guard !proxyTags.isEmpty else { return false }
        if !converted.contains(where: { ($0["type"] as? String) == "direct" }) {
            converted.append(["type": "direct", "tag": "direct"])
        }
        if !converted.contains(where: { ($0["type"] as? String) == "block" }) {
            converted.append(["type": "block", "tag": "block"])
        }
        if !converted.contains(where: { ($0["type"] as? String) == "dns" }) {
            converted.append(["type": "dns", "tag": "dns-out"])
        }
        // Selector so dashboard can switch nodes; route final points at it.
        var preferred = proxyTags[0]
        if let selectedTag, proxyTags.contains(selectedTag) {
            preferred = selectedTag
        } else if let rules = (root["routing"] as? [String: Any])?["rules"] as? [[String: Any]] {
            for rule in rules {
                if let t = rule["outboundTag"] as? String, proxyTags.contains(t) { preferred = t; break }
            }
        }
        converted.insert([
            "type": "selector", "tag": "proxy-select",
            "outbounds": proxyTags, "default": preferred,
        ], at: 0)
        root["outbounds"] = converted
        root.removeValue(forKey: "routing")
        var route = (root["route"] as? [String: Any]) ?? [:]
        route["final"] = decoderMode == "direct" ? "direct" : "proxy-select"
        route["auto_detect_interface"] = true
        // Entry domains must resolve outside the proxy itself; otherwise
        // remote DNS detouring through proxy-select deadlocks bootstrap.
        route["default_domain_resolver"] = ["server": "local", "strategy": "prefer_ipv4"]
        var singRules: [[String: Any]] = [["ip_cidr": ["127.0.0.0/8"], "outbound": "direct"], ["protocol": "dns", "outbound": "dns-out"]]
        if decoderMode == "rule" {
            singRules.append(["ip_is_private": true, "outbound": "direct"])
            singRules.append(["domain_suffix": [".cn"], "outbound": "direct"])
        }
        route["rules"] = singRules
        root["route"] = route
        ensureDNS(&root, decoderMode: decoderMode, proxyTag: "proxy-select")
        return true
    }

    private static func ensureDNS(_ root: inout [String: Any], decoderMode: String, proxyTag: String) {
        var dns = (root["dns"] as? [String: Any]) ?? [:]
        var servers = (dns["servers"] as? [[String: Any]]) ?? []
        servers.removeAll { ["remote", "local"].contains(($0["tag"] as? String) ?? "") }
        servers.insert(["tag": "local", "address": "223.5.5.5", "detour": "direct"], at: 0)
        servers.insert(["tag": "remote", "address": "https://8.8.8.8/dns-query", "detour": decoderMode == "direct" ? "direct" : proxyTag], at: 0)
        dns["servers"] = servers
        dns["final"] = decoderMode == "direct" ? "local" : "remote"
        dns["strategy"] = "prefer_ipv4"
        root["dns"] = dns
    }

    private static func applyModeToNativeConfig(_ root: inout [String: Any], decoderMode: String, selectedTag: String?) {
        var outbounds = (root["outbounds"] as? [[String: Any]]) ?? []
        let proxyTags = outbounds.compactMap { ob -> String? in
            let type = ((ob["type"] as? String) ?? "").lowercased()
            guard !["direct", "block", "dns", "selector", "urltest"].contains(type) else { return nil }
            return ob["tag"] as? String
        }
        if !outbounds.contains(where: { ($0["type"] as? String) == "direct" }) {
            outbounds.append(["type": "direct", "tag": "direct"])
        }
        if !outbounds.contains(where: { ($0["type"] as? String) == "dns" }) {
            outbounds.append(["type": "dns", "tag": "dns-out"])
        }
        let selected = selectedTag.flatMap { proxyTags.contains($0) ? $0 : nil } ?? proxyTags.first
        var selectorTag: String?
        if let idx = outbounds.firstIndex(where: { ($0["type"] as? String) == "selector" }) {
            selectorTag = outbounds[idx]["tag"] as? String
            if let selected { outbounds[idx]["default"] = selected }
            if !proxyTags.isEmpty { outbounds[idx]["outbounds"] = proxyTags }
        } else if let selected {
            selectorTag = "proxy-select"
            outbounds.insert(["type": "selector", "tag": "proxy-select", "outbounds": proxyTags, "default": selected], at: 0)
        }
        root["outbounds"] = outbounds
        var route = (root["route"] as? [String: Any]) ?? [:]
        route["final"] = decoderMode == "direct" ? "direct" : (selectorTag ?? selected ?? "direct")
        route["auto_detect_interface"] = true
        route["default_domain_resolver"] = ["server": "local", "strategy": "prefer_ipv4"]
        var rules: [[String: Any]] = [["ip_cidr": ["127.0.0.0/8"], "outbound": "direct"], ["protocol": "dns", "outbound": "dns-out"]]
        if decoderMode == "rule" {
            rules.append(["ip_is_private": true, "outbound": "direct"])
            rules.append(["domain_suffix": [".cn"], "outbound": "direct"])
        }
        route["rules"] = rules
        root["route"] = route
        ensureDNS(&root, decoderMode: decoderMode, proxyTag: selectorTag ?? selected ?? "direct")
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
            var sni = (tlsS["serverName"] as? String) ?? (realityS["serverName"] as? String) ?? ""
            if sni.isEmpty || sni.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil {
                let ws = (stream["wsSettings"] as? [String: Any]) ?? [:]
                let headers = (ws["headers"] as? [String: Any]) ?? [:]
                if let host = (headers["Host"] as? String) ?? (headers["host"] as? String), !host.isEmpty {
                    sni = host
                }
            }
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
            if let qIndex = wsPath.firstIndex(of: "?") {
                let query = String(wsPath[wsPath.index(after: qIndex)...])
                wsPath = String(wsPath[..<qIndex])
                if wsPath.isEmpty { wsPath = "/" }
                transport["path"] = wsPath
                for pair in query.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2, kv[0] == "ed", let ed = Int(kv[1]), ed > 0 {
                        transport["max_early_data"] = ed
                        transport["early_data_header_name"] = "Sec-WebSocket-Protocol"
                    }
                }
            }
            if let headers = ws["headers"] as? [String: Any], !headers.isEmpty {
                transport["headers"] = headers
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
            let http = (stream["httpSettings"] as? [String: Any]) ?? [:]
            var transport: [String: Any] = [
                "type": "http",
                "path": http["path"] as? String ?? "/",
            ]
            if let hosts = http["host"] as? [String], !hosts.isEmpty {
                transport["host"] = hosts
            } else if let host = http["host"] as? String, !host.isEmpty {
                transport["host"] = [host]
            }
            o["transport"] = transport
        default:
            break // tcp / xhttp unsupported by sing-box transport: plain tcp
        }
    }
}
