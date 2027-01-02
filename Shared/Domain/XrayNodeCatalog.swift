//
//  XrayNodeCatalog.swift
//  Shared/Domain
//

import Foundation

struct XrayNode: Identifiable, Equatable {
    var tag: String
    var displayName: String
    var address: String?
    var proto: String?

    var id: String { tag }
}

enum XrayNodeCatalog {
    static func nodes(from json: String) -> [XrayNode] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outbounds = root["outbounds"] as? [[String: Any]] else {
            return []
        }
        return outbounds.compactMap { item in
            guard let tag = item["tag"] as? String, !tag.isEmpty else { return nil }
            let lower = tag.lowercased()
            if lower == "direct" || lower == "block" || lower == "dns_out" || lower == "dns-out" { return nil }
            let proto = (item["protocol"] as? String)?.lowercased() ?? ""
            if proto == "freedom" || proto == "blackhole" { return nil }
            let settings = item["settings"] as? [String: Any]
            let address = ((settings?["vnext"] as? [[String: Any]])?.first?["address"] as? String)
                ?? ((settings?["servers"] as? [[String: Any]])?.first?["address"] as? String)
                ?? (item["server"] as? String)
            // Original subscription name first; address is only a fallback
            // for configs imported before remarks were preserved.
            let remark = (item["remark"] as? String)
                ?? (item["remarks"] as? String)
                ?? (item["name"] as? String)
            let name = remark.flatMap { $0.isEmpty ? nil : $0 } ?? address ?? tag
            return XrayNode(tag: tag, displayName: name, address: address, proto: proto.isEmpty ? nil : proto)
        }
    }
}

enum XrayNodeSelection {
    private static func key(for configID: UUID) -> String { "decoder.node.\(configID.uuidString)" }

    static func selectedTag(for configID: UUID) -> String? {
        UserDefaults.standard.string(forKey: key(for: configID))
    }

    static func setSelectedTag(_ tag: String, for configID: UUID) {
        UserDefaults.standard.set(tag, forKey: key(for: configID))
    }

    /// Rewrites routing so the selected node is the real default exit.
    /// Existing split rules are preserved, but a catch-all rule for the
    /// selected tag is always appended (Xray evaluates rules in order and
    /// the first outbound is only a fallback when no rule matches).
    static func applySelection(to json: String, configID: UUID) -> String {
        let nodes = XrayNodeCatalog.nodes(from: json)
        guard var root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return json
        }
        let selected = selectedTag(for: configID)
        let tag = nodes.first(where: { $0.tag == selected })?.tag ?? nodes.first?.tag
        if let tag {
            root["decoderSelectedTag"] = tag
            var routing = (root["routing"] as? [String: Any]) ?? [:]
            var rules = (routing["rules"] as? [[String: Any]]) ?? []
            // Drop stale catch-alls pointing at another node; keep split
            // rules (domain/ip/protocol selectors) untouched.
            rules.removeAll { rule in
                guard let outbound = rule["outboundTag"] as? String,
                      outbound == "proxy" || nodes.contains(where: { $0.tag == outbound }) else { return false }
                let selectors = ["domain", "ip", "port", "sourcePort", "protocol", "inboundTag", "user", "process"]
                return !selectors.contains { rule[$0] != nil }
            }
            rules.append([
                "type": "field",
                "outboundTag": tag,
                "network": "tcp,udp",
            ])
            routing["rules"] = rules
            if routing["domainStrategy"] == nil { routing["domainStrategy"] = "IPIfNonMatch" }
            root["routing"] = routing
        }
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
              let out = String(data: data, encoding: .utf8) else {
            return json
        }
        return out
    }
}
