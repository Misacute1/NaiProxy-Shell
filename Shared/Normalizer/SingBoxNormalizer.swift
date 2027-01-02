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
        convertXrayOutboundsIfNeeded(&root)
        var inbounds = (root["inbounds"] as? [[String: Any]]) ?? []
        if let first = inbounds.firstIndex(where: { isTunInbound($0, typeKey: "type") }) {
            var patched = inbounds[first]
            patched["type"] = "tun"
            patched["tag"] = decoderTunTag
            patched["address"] = [tunnelPrefix, tunnelPrefix6]
            patched["mtu"] = tunnelMTU
            patched["stack"] = tunStack
            patched["auto_route"] = false
            patched["strict_route"] = false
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
            ])
        }
        root["inbounds"] = inbounds
        
        if var route = root["route"] as? [String: Any] {
            route["auto_detect_interface"] = true
            route.removeValue(forKey: "default_interface")
            root["route"] = route
        }
        stripLegacyDNSOutbound(&root)
        fixDNSBootstrap(&root)
        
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
    static func convertXrayOutboundsIfNeeded(_ root: inout [String: Any]) {
        guard let outbounds = root["outbounds"] as? [[String: Any]],
              outbounds.contains(where: { $0["protocol"] != nil }) else { return }
        var converted: [[String: Any]] = []
        var proxyTags: [String] = []
        for ob in outbounds {
            guard let proto = (ob["protocol"] as? String)?.lowercased() else { continue }
            let tag = (ob["tag"] as? String) ?? proto
            let settings = (ob["settings"] as? [String: Any]) ?? [:]
            let stream = (ob["streamSettings"] as? [String: Any]) ?? [:]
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
                    if let flow = user["flow"] as? String, !flow.isEmpty { o["flow"] = flow }
                } else {
                    o["alter_id"] = intVal(user["alterId"]) ?? 0
                    o["security"] = (user["security"] as? String) ?? "auto"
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
        guard !proxyTags.isEmpty else { return }
        if !converted.contains(where: { ($0["type"] as? String) == "direct" }) {
            converted.append(["type": "direct", "tag": "direct"])
        }
        if !converted.contains(where: { ($0["type"] as? String) == "block" }) {
            converted.append(["type": "block", "tag": "block"])
        }
        // Selector so dashboard can switch nodes; route final points at it.
        var preferred = proxyTags[0]
        if let rules = (root["routing"] as? [String: Any])?["rules"] as? [[String: Any]] {
            for rule in rules {
                if let t = rule["outboundTag"] as? String, proxyTags.contains(t) { preferred = t; break }
            }
        }
        converted.insert([
            "type": "selector", "tag": "proxy-select",
            "outbounds": proxyTags, "default": preferred,
        ], at: 0)
        root["outbounds"] = converted
        let decoderMode = (root["decoderMode"] as? String) ?? "global"
        root.removeValue(forKey: "decoderMode")
        root.removeValue(forKey: "routing")
        var route = (root["route"] as? [String: Any]) ?? [:]
        route["final"] = decoderMode == "direct" ? "direct" : "proxy-select"
        route["auto_detect_interface"] = true
        var singRules: [[String: Any]] = [["protocol": "dns", "action": "hijack-dns"]]
        if decoderMode == "rule" {
            singRules.append(["ip_is_private": true, "outbound": "direct"])
            singRules.append(["domain_suffix": [".cn"], "outbound": "direct"])
        }
        route["rules"] = singRules
        root["route"] = route
        if root["dns"] == nil {
            root["dns"] = [
                "servers": [
                    ["tag": "remote", "address": "https://8.8.8.8/dns-query", "detour": "proxy-select"],
                    ["tag": "local", "address": "223.5.5.5", "detour": "direct"],
                ],
                "final": "local",
                "rules": [["outbound": "proxy-select", "server": "remote"]],
                "strategy": "prefer_ipv4",
            ]
        }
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
            var transport: [String: Any] = ["type": "ws", "path": ws["path"] as? String ?? "/"]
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

extension SingBoxNormalizer {
    /// sing-box >= 1.12 refuses to start with legacy special
    /// outbounds (type dns/block-as-dns-out) unless an env var is
    /// set; the extension cannot set it, so the core died and the
    /// tunnel black-holed. Rewrite to the hijack-dns rule action,
    /// which 1.11 and 1.12 both accept (verified offline).
    static func stripLegacyDNSOutbound(_ root: inout [String: Any]) {
        guard var outbounds = root["outbounds"] as? [[String: Any]] else { return }
        let dnsTags = Set(outbounds.filter { ($0["type"] as? String) == "dns" }
            .compactMap { $0["tag"] as? String })
        guard !dnsTags.isEmpty else { return }
        outbounds.removeAll { ($0["type"] as? String) == "dns" }
        root["outbounds"] = outbounds
        if var route = root["route"] as? [String: Any],
           var rules = route["rules"] as? [[String: Any]] {
            for idx in rules.indices {
                if let out = rules[idx]["outbound"] as? String, dnsTags.contains(out) {
                    rules[idx].removeValue(forKey: "outbound")
                    rules[idx]["action"] = "hijack-dns"
                }
            }
            route["rules"] = rules
            root["route"] = route
        }
    }
}

extension SingBoxNormalizer {
    /// Outbound server domains must resolve without the proxy:
    /// if dns.final detours through a proxy outbound, resolving the
    /// entry domain waits on the proxy that needs that resolution.
    /// Point final at a direct-detour server and keep proxied DNS
    /// for queries in proxy context (1.11/1.12 both accept).
    static func fixDNSBootstrap(_ root: inout [String: Any]) {
        guard var dns = root["dns"] as? [String: Any],
              let servers = dns["servers"] as? [[String: Any]],
              let finalTag = dns["final"] as? String,
              let finalServer = servers.first(where: { ($0["tag"] as? String) == finalTag }),
              let detour = finalServer["detour"] as? String, detour != "direct",
              let directServer = servers.first(where: {
                  (($0["detour"] as? String) ?? "direct") == "direct"
                      && ($0["tag"] as? String) != finalTag
              }),
              let directTag = directServer["tag"] as? String else { return }
        dns["final"] = directTag
        var rules = (dns["rules"] as? [[String: Any]]) ?? []
        if !rules.contains(where: { ($0["server"] as? String) == finalTag }) {
            rules.append(["outbound": detour, "server": finalTag])
            dns["rules"] = rules
        }
        root["dns"] = dns
    }
}
