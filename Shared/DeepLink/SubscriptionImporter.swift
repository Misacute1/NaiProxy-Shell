//
//  SubscriptionImporter.swift
//  DecoderSec
//
//  Fetch Happ-style subscription bodies and turn them into Xray configs.
//

import Foundation

enum SubscriptionImporter {
    struct Result {
        var name: String
        var content: String
        var sourceURL: String?
        var embeddedRoutingDeepLink: String?
        /// Extra full Xray JSON configs from a multi-profile subscription body.
        var additionalConfigs: [(name: String, content: String)] = []
    }

    static func fetch(from url: URL) async throws -> Result {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        DeviceIdentity.applySubscriptionHeaders(to: &request)

        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse

        if let http, !(200...299).contains(http.statusCode) {
            throw NSError(
                domain: "SubscriptionImporter",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Server returned HTTP \(http.statusCode).")]
            )
        }

        if let http, let hwidError = hwidPanelError(http: http, body: data) {
            throw hwidError
        }

        var routingHeader: String?
        if let http {
            routingHeader = http.value(forHTTPHeaderField: "routing")
                ?? http.value(forHTTPHeaderField: "Routing")
        }

        guard var text = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "SubscriptionImporter",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Response is not valid UTF-8 text.")]
            )
        }
        // Panels / Windows editors prepend a UTF-8 BOM; it breaks
        // hasPrefix("{") / "[" checks and JSON parsing downstream.
        // Strip BOM before trimming too: BOM + newline + "{" left a
        // leading newline after the old order, so hasPrefix("{")
        // failed and a valid JSON body was rejected as unrecognized.
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if text.isEmpty, let http, let announce = panelAnnounce(http: http) {
            throw NSError(
                domain: "SubscriptionImporter",
                code: -13,
                userInfo: [NSLocalizedDescriptionKey: announce]
            )
        }

        // Whole body may be base64 of the real body.
        if !text.contains("://"), !text.hasPrefix("{"), !text.hasPrefix("["),
           let decoded = HappDeepLink.decodeBase64(text),
           let asString = String(data: decoded, encoding: .utf8) {
            text = asString.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if looksLikeUnsupportedDummy(text) {
            throw NSError(
                domain: "SubscriptionImporter",
                code: -12,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Provider returned “App not supported”. Send X-HWID (device id) is required — update the app, or ask the panel admin to allow this client.")]
            )
        }

        // Panels name the subscription in profile-title (plain or
        // base64:…); ignoring it left the config named after the
        // host / token segment.
        let title = http.flatMap { profileTitle(http: $0) }
        let parsed = try parseBody(text, fallbackName: title ?? derivedName(from: url))
        var result = parsed
        result.sourceURL = url.absoluteString
        if result.embeddedRoutingDeepLink == nil {
            result.embeddedRoutingDeepLink = routingHeader
        }
        return result
    }

    static func parseBody(_ rawText: String, fallbackName: String) throws -> Result {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Full Xray / sing-box JSON object
        if text.hasPrefix("{"),
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let name = nonEmpty(obj["remarks"] as? String)
                ?? nonEmpty(obj["name"] as? String)
                ?? fallbackName
            let pretty = try prettyJSON(obj)
            return Result(name: name, content: pretty, sourceURL: nil, embeddedRoutingDeepLink: nil)
        }

        // JSON array: share-link strings and/or full Xray config objects (Happ / Remnawave).
        if text.hasPrefix("["),
           let data = text.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            var links: [String] = []
            var configs: [(name: String, content: String)] = []
            for item in arr {
                if let s = item as? String {
                    links.append(s)
                    continue
                }
                if let obj = item as? [String: Any],
                   obj["outbounds"] != nil || obj["inbounds"] != nil {
                    let name = nonEmpty(obj["remarks"] as? String)
                        ?? nonEmpty(obj["name"] as? String)
                        ?? fallbackName
                    let pretty = try prettyJSON(obj)
                    configs.append((name, pretty))
                }
            }
            if !configs.isEmpty {
                // Mixed bodies carry both full configs and share
                // links; the links used to be silently dropped.
                if !links.isEmpty,
                   let built = try? ShareLinkToXray.xrayConfig(fromShareLinks: links) {
                    configs.append((built.name, built.json))
                }
                let first = configs[0]
                let rest = Array(configs.dropFirst())
                return Result(
                    name: first.name,
                    content: first.content,
                    sourceURL: nil,
                    embeddedRoutingDeepLink: nil,
                    additionalConfigs: rest
                )
            }
            if !links.isEmpty {
                let built = try ShareLinkToXray.xrayConfig(fromShareLinks: links)
                return Result(name: built.name, content: built.json, sourceURL: nil, embeddedRoutingDeepLink: nil)
            }
        }

        // YAML (mihomo) first: its lines contain "://" (proxy
        // server URLs), so link-line parsing below would shred it
        // into bogus share links and never reach the YAML branch.
        // Provider-only mihomo bodies have no proxies: key; they
        // used to fall through to share-link shredding. Match
        // top-level YAML keys at line starts so a node name that
        // merely contains the word cannot trigger this branch.
        let isYAML = looksLikeMihomoYAML(text)
        if isYAML {
            var routing: String?
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().hasPrefix("happ://routing/") { routing = trimmed }
            }
            return Result(name: fallbackName, content: text, sourceURL: nil, embeddedRoutingDeepLink: routing)
        }

        // Line-oriented body: share links and optional happ://routing embedded lines
        var links: [String] = []
        var routing: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.lowercased().hasPrefix("happ://routing/") {
                routing = trimmed
                continue
            }
            if trimmed.contains("://") {
                // Some bodies bullet-list links ("- vless://…") or
                // pack several links on one space-separated line;
                // appending the whole line made every node on it
                // unparseable. Split into link tokens.
                for token in trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                    var t = String(token)
                    while t.hasPrefix("-") || t.hasPrefix("*") { t.removeFirst() }
                    if t.contains("://") { links.append(t) }
                }
            }
        }
        if !links.isEmpty {
            let built = try ShareLinkToXray.xrayConfig(fromShareLinks: links)
            return Result(name: built.name, content: built.json, sourceURL: nil, embeddedRoutingDeepLink: routing)
        }

        throw NSError(
            domain: "SubscriptionImporter",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Unrecognized subscription body.")]
        )
    }

    /// Line-start top-level mihomo keys. Shared with import-site
    /// core detection: checking only contains("proxies:")
    /// misclassified provider-only YAML (no proxies: key) as
    /// sing-box JSON, and a JSON node named with "proxies:" in
    /// it as mihomo.
    static func looksLikeMihomoYAML(_ text: String) -> Bool {
        let yamlKeys = ["proxies:", "proxy-groups:", "proxy-providers:",
                        "rule-providers:", "mixed-port:", "redir-port:",
                        "tproxy-port:", "allow-lan:", "external-controller:",
                        "port:", "socks-port:", "mode:", "log-level:",
                        "ipv6:", "tun:", "dns:", "rules:", "sniffer:"]
        return text.components(separatedBy: .newlines).contains { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return yamlKeys.contains { t.hasPrefix($0) || t.hasPrefix("\"" + String($0.dropLast()) + "\":") }
        }
    }

    /// Panels emit "remarks": "" — an empty name left the config
    /// row blank and unsearchable; treat blank as absent.
    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty else { return nil }
        return t
    }

    private static func hwidPanelError(http: HTTPURLResponse, body: Data) -> NSError? {
        if headerTruthy(http, "x-hwid-not-supported") || headerTruthy(http, "X-Hwid-Not-Supported") {
            return NSError(
                domain: "SubscriptionImporter",
                code: -11,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "This subscription requires a device ID (HWID). The panel rejected the request — ask your provider to allow this app, or import the config in Happ once so the device is registered.")]
            )
        }
        if headerTruthy(http, "x-hwid-max-devices-reached")
            || headerTruthy(http, "X-Hwid-Max-Devices-Reached")
            || headerTruthy(http, "x-hwid-limit")
            || headerTruthy(http, "X-Hwid-Limit") {
            let announce = panelAnnounce(http: http)
            return NSError(
                domain: "SubscriptionImporter",
                code: -14,
                userInfo: [NSLocalizedDescriptionKey: announce ?? String(localized: "Device limit reached on the subscription panel. Remove an old device in your provider dashboard.")]
            )
        }
        return nil
    }

    private static func headerTruthy(_ http: HTTPURLResponse, _ name: String) -> Bool {
        guard let raw = http.value(forHTTPHeaderField: name) else { return false }
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return v == "true" || v == "1" || v == "yes" || v == "on"
    }

    private static func panelAnnounce(http: HTTPURLResponse) -> String? {
        for name in ["announce", "Announce"] {
            if let a = http.value(forHTTPHeaderField: name), !a.isEmpty {
                return decodeHeaderValue(a)
            }
        }
        return nil
    }

    private static func profileTitle(http: HTTPURLResponse) -> String? {
        for name in ["profile-title", "Profile-Title"] {
            if let a = http.value(forHTTPHeaderField: name), !a.isEmpty {
                let v = decodeHeaderValue(a).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { return v }
            }
        }
        return nil
    }

    /// Happ-style headers carry non-ASCII text as "base64:<b64>".
    private static func decodeHeaderValue(_ raw: String) -> String {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.lowercased().hasPrefix("base64:"),
           let data = HappDeepLink.decodeBase64(String(v.dropFirst(7))),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return v
    }

    private static func looksLikeUnsupportedDummy(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("app%20not%20supported")
            || lower.contains("app not supported")
            || lower.contains("#app not supported")
            || (lower.contains("not supported") && lower.contains("vless://") && !lower.contains("\n"))
    }

    private static func prettyJSON(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        guard let s = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "SubscriptionImporter", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "JSON encode failed.")])
        }
        return s
    }

    private static func derivedName(from url: URL) -> String {
        let stripped = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Last path segment is usually the subscription token
        // itself; using it as the display name leaks it onto the
        // home screen and into screenshots. Generic endpoints too.
        let generic: Set<String> = ["sub", "subscribe", "subscription", "api", "link", "token", "clash", "singbox", "v2ray"]
        let looksLikeToken = stripped.count >= 16
            && stripped.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).contains($0)
            }
        if !stripped.isEmpty, stripped != "/",
           !generic.contains(stripped.lowercased()), !looksLikeToken {
            return stripped
        }
        return url.host ?? "Subscription"
    }
}
