//
//  XrayNormalizer.swift
//  DecoderSec
//

import Foundation

enum XrayNormalizer: JSONCoreNormalizer {
    private static let logFloor = "warning"
    private static let logOrder = ["debug", "info", "warning", "error", "none"]

    static func normalize(_ content: String, useZashboard: Bool) throws -> String {
        try normalize(content, useZashboard: useZashboard, stripGeoRules: false)
    }

    static func normalize(_ content: String, useZashboard _: Bool, stripGeoRules: Bool) throws -> String {
        var root = try parseJSONObject(content)
        root.removeValue(forKey: "decoderMode")
        root.removeValue(forKey: "burstObservatory")
        root.removeValue(forKey: "observatory")

        var inbounds = (root["inbounds"] as? [[String: Any]]) ?? []
        inbounds = inbounds.filter { isTunInbound($0, typeKey: "protocol") }

        if let first = inbounds.firstIndex(where: { isTunInbound($0, typeKey: "protocol") }) {
            var patched = inbounds[first]
            patched["protocol"] = "tun"
            patched["tag"] = decoderTunTag
            var settings = (patched["settings"] as? [String: Any]) ?? [:]
            settings["name"] = "utun"
            settings["MTU"] = tunnelMTU
            patched["settings"] = settings
            patched["sniffing"] = [
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": false,
            ]
            inbounds[first] = patched
            removeOtherTunInbounds(&inbounds, keep: first, typeKey: "protocol")
        } else {
            inbounds.append([
                "tag": decoderTunTag,
                "protocol": "tun",
                "settings": ["name": "utun", "MTU": tunnelMTU],
                "sniffing": [
                    "enabled": true,
                    "destOverride": ["http", "tls", "quic"],
                    "routeOnly": false,
                ],
            ])
        }
        root["inbounds"] = inbounds
        root["log"] = cappedLog(root["log"] as? [String: Any])
        root["dns"] = sanitizeDNS(root["dns"])
        let outbounds = sanitizeOutbounds(root["outbounds"] as? [[String: Any]] ?? [])
        root["outbounds"] = outbounds
        root["routing"] = sanitizeRouting(
            root["routing"] as? [String: Any],
            outbounds: outbounds,
            stripGeoRules: stripGeoRules
        )
        return try serializeJSON(root)
    }

    private static func sanitizeOutbounds(_ outbounds: [[String: Any]]) -> [[String: Any]] {
        // Protocols Xray does not implement (carried in Xray shape
        // for the sing-box core: tuic/anytls/wireguard/ssh/
        // hysteria v1/naive) make Xray reject the WHOLE config,
        // so one such node in a mixed subscription killed every
        // node on the Xray core. Drop just those outbounds;
        // routing rules pointing at them remap to the fallback.
        let singOnly: Set<String> = ["tuic", "anytls", "wireguard", "ssh", "hysteria", "naive", "shadowsocksr", "snell", "shadowtls"]
        let kept = outbounds.filter {
            !singOnly.contains((($0["protocol"] as? String) ?? "").lowercased())
        }
        // Duplicate outbound tags make Xray reject the whole
        // config. Keep the first (routing references resolve to
        // it) and rename later duplicates out of the way.
        var seen: Set<String> = []
        return kept.map { outbound in
            var outbound = outbound
            // Our sing-box carrier keys are unknown fields to Xray.
            if var stream = outbound["streamSettings"] as? [String: Any] {
                for key in ["hy2Settings", "tuicSettings", "hysteriaSettings",
                            "wireguardSettings", "naiveSettings", "ssrSettings",
                            "anytlsSettings", "sshSettings", "snellSettings",
                            "shadowtlsSettings"] {
                    stream.removeValue(forKey: key)
                }
                outbound["streamSettings"] = stream
            }
            var copy = outbound
            copy.removeValue(forKey: "remark")
            copy.removeValue(forKey: "burstObservatory")
            copy.removeValue(forKey: "observatory")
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
    }

    private static func isLocalDNSAddress(_ raw: String) -> Bool {
        var v = raw.trimmingCharacters(in: .whitespaces).lowercased()
        // DoH form: https://localhost/dns-query loops just the same.
        for scheme in ["https://", "http://", "quic://", "h3://", "tcp://", "udp://"] {
            if v.hasPrefix(scheme) { v = String(v.dropFirst(scheme.count)); break }
        }
        if let slash = v.firstIndex(of: "/") { v = String(v[..<slash]) }
        if v.hasPrefix("[") {
            if let close = v.firstIndex(of: "]") { v = String(v[v.index(after: v.startIndex)..<close]) }
        } else if let colon = v.lastIndex(of: ":"),
                  v[..<colon].contains(":") == false {
            v = String(v[..<colon]) // strip :port on host / IPv4
        }
        return v == "localhost" || v == "::1" || v == "0.0.0.0"
            || v.hasPrefix("127.")
    }

    private static func sanitizeDNS(_ dns: Any?) -> Any? {
        guard var dnsObj = dns as? [String: Any] else { return dns }
        guard var servers = dnsObj["servers"] as? [Any] else {
            // No servers: Xray falls back to the system resolver,
            // which inside the tunnel points back at the tunnel.
            dnsObj["servers"] = ["1.1.1.1", "8.8.8.8"]
            return dnsObj
        }

        servers = servers.compactMap { entry -> Any? in
            if let s = entry as? String {
                if isLocalDNSAddress(s) { return nil }
                return s
            }
            if let obj = entry as? [String: Any] {
                if let address = obj["address"] as? String {
                    if isLocalDNSAddress(address) { return nil }
                }
                return obj
            }
            return entry
        }

        if servers.isEmpty { servers = ["1.1.1.1", "8.8.8.8"] }
        dnsObj["servers"] = servers
        return dnsObj
    }

    private static func sanitizeRouting(
        _ routing: [String: Any]?,
        outbounds: [[String: Any]],
        stripGeoRules: Bool
    ) -> [String: Any]? {
        var routing = routing ?? [:]
        var rules = (routing["rules"] as? [[String: Any]]) ?? []
        routing.removeValue(forKey: "balancers")
        let fallbackOutbound = resolveProxyTag(from: outbounds) ?? "direct"

        rules = rules.compactMap { rule -> [String: Any]? in
            var copy = rule
            copy.removeValue(forKey: "inboundTag")

            if let balancerTag = copy["balancerTag"] as? String, !balancerTag.isEmpty {
                copy.removeValue(forKey: "balancerTag")
                copy["outboundTag"] = fallbackOutbound
            }

            if stripGeoRules {
                if var domains = copy["domain"] as? [Any] {
                    domains = domains.filter { ($0 as? String)?.lowercased().hasPrefix("geosite:") != true }
                    if domains.isEmpty { copy.removeValue(forKey: "domain") } else { copy["domain"] = domains }
                }
                if var ips = copy["ip"] as? [Any] {
                    ips = ips.filter { ($0 as? String)?.lowercased().hasPrefix("geoip:") != true }
                    if ips.isEmpty { copy.removeValue(forKey: "ip") } else { copy["ip"] = ips }
                }
            }

            guard ruleHasSelectors(copy) || copy["outboundTag"] != nil else { return nil }
            if copy["outboundTag"] != nil && !ruleHasSelectors(copy) { return nil }
            // A rule pointing at a tag no outbound defines makes
            // Xray reject the whole config; remap to the fallback.
            if let tag = copy["outboundTag"] as? String,
               !outbounds.contains(where: { ($0["tag"] as? String) == tag }) {
                copy["outboundTag"] = fallbackOutbound
            }
            return copy
        }

        if !rules.contains(where: looksLikeCatchAll) {
            rules.append([
                "type": "field",
                "outboundTag": fallbackOutbound,
                "network": "tcp,udp",
            ])
        }

        routing["rules"] = rules
        // An unknown domainStrategy (panel typo / other core's
        // value) makes Xray reject the whole config.
        let strategies: Set<String> = ["AsIs", "IPIfNonMatch", "IPOnDemand"]
        if let ds = routing["domainStrategy"] as? String, strategies.contains(ds) {
            // keep
        } else {
            routing["domainStrategy"] = "IPIfNonMatch"
        }
        return routing
    }

    private static func ruleHasSelectors(_ rule: [String: Any]) -> Bool {
        let hasDomain = (rule["domain"] as? [Any])?.isEmpty == false
        let hasIP = (rule["ip"] as? [Any])?.isEmpty == false
        let hasPort = rule["port"] != nil
        let hasProtocol = rule["protocol"] != nil
        let hasNetwork = rule["network"] != nil
        let hasProcess = rule["process"] != nil
        let hasUser = rule["user"] != nil
        return hasDomain || hasIP || hasPort || hasProtocol || hasNetwork || hasProcess || hasUser
    }

    private static func looksLikeCatchAll(_ rule: [String: Any]) -> Bool {
        guard (rule["type"] as? String) == "field" else { return false }
        let hasForward = rule["outboundTag"] != nil || rule["balancerTag"] != nil
        return hasForward && !ruleHasSelectors(rule)
    }

    private static func resolveProxyTag(from outbounds: [[String: Any]]) -> String? {
        if outbounds.contains(where: { ($0["tag"] as? String) == "proxy" }) { return "proxy" }
        for item in outbounds {
            guard let tag = item["tag"] as? String, !tag.isEmpty else { continue }
            let lower = tag.lowercased()
            if lower == "direct" || lower == "block" || lower == "dns_out" || lower == "dns-out" { continue }
            let proto = (item["protocol"] as? String)?.lowercased() ?? ""
            if proto == "freedom" || proto == "blackhole" { continue }
            return tag
        }
        return nil
    }

    private static func cappedLog(_ existing: [String: Any]?) -> [String: Any] {
        var log = existing ?? [:]
        log["loglevel"] = cappedLevel(log["loglevel"] as? String, order: logOrder, floor: logFloor)
        if let access = log["access"] as? String, isLogFilePath(access) { log["access"] = "" }
        if let error = log["error"] as? String, isLogFilePath(error) { log["error"] = "" }
        return log
    }
}
