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
    // Home/dashboard re-render every second; parsing a 100+ node
    // subscription JSON each tick is wasted work. Cache by content hash.
    private static var cache: [String: [XrayNode]] = [:]
    private static let cacheLock = NSLock()

    static func nodes(from json: String) -> [XrayNode] {
        // Key by hash+length: using the whole subscription JSON as the
        // key kept up to 5 full copies of it alive in memory.
        var hasher = Hasher()
        hasher.combine(json)
        let key = "\(json.count)-\(hasher.finalize())"
        cacheLock.lock()
        if let hit = cache[key] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let result = parseNodes(from: json)
        cacheLock.lock()
        if cache.count > 4 { cache.removeAll() }
        cache[key] = result
        cacheLock.unlock()
        return result
    }

    private static func parseNodes(from json: String) -> [XrayNode] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outbounds = root["outbounds"] as? [[String: Any]] else {
            return []
        }
        var seenTags = Set<String>()
        return outbounds.compactMap { item in
            guard let tag = item["tag"] as? String, !tag.isEmpty else { return nil }
            // Duplicate tags break SwiftUI Identifiable diffing in node lists.
            guard seenTags.insert(tag).inserted else { return nil }
            let lower = tag.lowercased()
            if lower == "direct" || lower == "block" || lower == "dns_out" || lower == "dns-out" { return nil }
            // Xray uses "protocol", native sing-box uses "type". Selector /
            // urltest groups and direct/block/dns are not selectable nodes.
            let proto = ((item["protocol"] as? String) ?? (item["type"] as? String))?.lowercased() ?? ""
            if ["freedom", "blackhole", "selector", "urltest", "direct", "block", "dns"].contains(proto) { return nil }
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

    static func clearSelection(for configID: UUID) {
        UserDefaults.standard.removeObject(forKey: key(for: configID))
    }

    /// Saved tag validated against the current node list. After a
    /// subscription refresh the old tag may no longer exist; routing
    /// to a missing outbound silently kills all traffic, so fall
    /// back to the first node instead.
    static func validTag(for configID: UUID, content: String) -> String? {
        let nodes = XrayNodeCatalog.nodes(from: content)
        if let saved = selectedTag(for: configID),
           nodes.contains(where: { $0.tag == saved }) {
            return saved
        }
        return nodes.first?.tag
    }

    /// Rewrites routing catch-all / proxy rules to use the chosen outbound tag.
    static func applySelection(to json: String, configID: UUID) -> String {
        let nodes = XrayNodeCatalog.nodes(from: json)
        guard nodes.count > 1 else { return json }
        let tag = validTag(for: configID, content: json) ?? "proxy"
        guard var root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return json
        }
        // Native sing-box configs have no Xray "routing" object.
        // Adding one here left an unknown top-level field in the
        // JSON handed to sing-box (strict decoder), and the
        // selector default / route.final never moved, so picking
        // a node in a native sing-box config did nothing.
        if var outbounds = root["outbounds"] as? [[String: Any]] {
            for idx in outbounds.indices {
                let type = ((outbounds[idx]["type"] as? String) ?? "").lowercased()
                guard type == "selector" || type == "urltest" else { continue }
                if let members = outbounds[idx]["outbounds"] as? [String],
                   members.contains(tag) {
                    outbounds[idx]["default"] = tag
                }
            }
            root["outbounds"] = outbounds
        }
        if var route = root["route"] as? [String: Any] {
            if let final = route["final"] as? String,
               nodes.contains(where: { $0.tag == final }) {
                route["final"] = tag
            }
            if var rules = route["rules"] as? [[String: Any]] {
                for idx in rules.indices {
                    if let outbound = rules[idx]["outbound"] as? String,
                       nodes.contains(where: { $0.tag == outbound }) {
                        rules[idx]["outbound"] = tag
                    }
                }
                route["rules"] = rules
            }
            root["route"] = route
        }
        // Only touch Xray routing when the config actually has it;
        // never invent it for native sing-box configs. An Xray
        // config with no routing at all gets a catch-all to the
        // selected node, otherwise the normalizer fallback picks
        // the first node and the selection is ignored.
        let isXrayStyle = (root["outbounds"] as? [[String: Any]])?
            .contains { $0["protocol"] != nil } ?? false
        if root["routing"] == nil, isXrayStyle {
            root["routing"] = ["rules": [[
                "type": "field", "outboundTag": tag, "network": "tcp,udp",
            ]]]
        } else if var routing = root["routing"] as? [String: Any] {
            var rules = (routing["rules"] as? [[String: Any]]) ?? []
            for idx in rules.indices {
                var rule = rules[idx]
                if let outbound = rule["outboundTag"] as? String,
                   outbound == "proxy" || nodes.contains(where: { $0.tag == outbound }) {
                    rule["outboundTag"] = tag
                    rules[idx] = rule
                }
            }
            routing["rules"] = rules
            root["routing"] = routing
        }
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
              let out = String(data: data, encoding: .utf8) else {
            return json
        }
        return out
    }
}
