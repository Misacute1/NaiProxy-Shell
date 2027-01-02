//
//  ShareLinkToXray.swift
//  DecoderSec
//
//  Convert Happ/INCY-style share links into a minimal Xray JSON config.
//

import Foundation

enum ShareLinkToXray {
    struct ParsedNode: Equatable {
        var name: String
        var outbound: [String: Any]

        static func == (lhs: ParsedNode, rhs: ParsedNode) -> Bool {
            lhs.name == rhs.name
        }
    }

    static func xrayConfig(fromShareLinks links: [String]) throws -> (name: String, json: String) {
        var outbounds: [[String: Any]] = []
        var names: [String] = []
        var firstError: Error?
        for link in links {
            let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            // One unsupported / malformed node (tuic, anytls, a
            // truncated line) must not fail the whole subscription:
            // skip it and keep every node we can parse. Only when
            // nothing parses do we surface the first error.
            let node: ParsedNode
            do {
                node = try parseNode(trimmed)
            } catch {
                if firstError == nil { firstError = error }
                continue
            }
            var outbound = node.outbound
            // Keep the subscription's original node name (fragment / ps)
            // so the node picker can show it instead of the server address.
            outbound["remark"] = node.name
            if outbounds.isEmpty {
                outbound["tag"] = "proxy"
            } else {
                outbound["tag"] = "proxy-\(outbounds.count)"
            }
            outbounds.append(outbound)
            names.append(node.name)
        }
        guard !outbounds.isEmpty else {
            throw firstError ?? ShareLinkError.empty
        }
        outbounds.append(["tag": "direct", "protocol": "freedom"])
        outbounds.append(["tag": "block", "protocol": "blackhole"])

        let root: [String: Any] = [
            "log": ["loglevel": "warning"],
            "inbounds": [],
            "outbounds": outbounds,
            "routing": [
                "domainStrategy": "IPIfNonMatch",
                "rules": [
                    [
                        "type": "field",
                        "outboundTag": "proxy",
                        "network": "tcp,udp",
                    ]
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else { throw ShareLinkError.encode }
        let name = names.first.map { names.count > 1 ? "\($0) +\(names.count - 1)" : $0 } ?? "Imported"
        return (name, json)
    }

    static func parseNode(_ link: String) throws -> ParsedNode {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased() else {
            throw ShareLinkError.invalidURI
        }
        switch scheme {
        case "vless":
            return try parseVLESS(url, raw: link)
        case "vmess":
            // Newer panels emit URL-style VMess
            // (vmess://uuid@host:port?encryption=auto&type=ws#name)
            // instead of the legacy base64 JSON body; feeding that
            // to the base64 parser dropped the node entirely.
            if url.host != nil, url.user != nil {
                return try parseVMessURL(url)
            }
            return try parseVMESS(link)
        case "trojan":
            return try parseTrojan(url)
        case "ss":
            return try parseShadowsocks(url, raw: link)
        case "ssr":
            return try parseShadowsocksR(link)
        case "socks", "socks5", "socks5h":
            return try parseSocks(url)
        case "hysteria2", "hy2":
            return try parseHysteria2(url)
        case "hysteria":
            return try parseHysteria(url)
        case "tuic":
            return try parseTuic(url)
        case "wireguard", "wg":
            return try parseWireGuard(url)
        case "ssh":
            return try parseSSH(url)
        case "anytls":
            return try parseAnyTLS(url)
        case "http", "https":
            return try parseHTTPProxy(url, tls: scheme == "https")
        case "snell":
            return try parseSnell(url)
        case "shadowtls", "shadow-tls":
            return try parseShadowTLS(url)
        case "naive", "naive+https", "naive+quic":
            return try parseNaive(url, quic: scheme == "naive+quic")
        default:
            throw ShareLinkError.unsupportedScheme(scheme)
        }
    }

    // MARK: - Protocols

    private static func parseVLESS(_ url: URL, raw: String) throws -> ParsedNode {
        let uuid = decodedCredential(url.user) ?? ""
        // Port-less VLESS links (panel default 443) were dropped
        // while every other protocol defaulted its port.
        guard !uuid.isEmpty, let host = url.host, let port = validPort(url.port ?? 443) else {
            throw ShareLinkError.invalidURI
        }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        // encryption= carries the VLESS-encryption payload, not the
        // transport security; using it as the security fallback
        // misclassified plain links. Old panels spell TLS "xtls".
        var security = (q["security"] ?? "none").lowercased()
        if security == "xtls" { security = "tls" }
        var stream: [String: Any] = [
            "network": (q["type"] ?? q["network"] ?? "tcp").lowercased(),
        ]
        var reality: [String: Any] = [:]
        var tls: [String: Any] = [:]

        if security == "reality" {
            stream["security"] = "reality"
            reality["serverName"] = q["sni"] ?? q["servername"] ?? ""
            reality["fingerprint"] = q["fp"] ?? "chrome"
            reality["publicKey"] = q["pbk"] ?? ""
            reality["shortId"] = q["sid"] ?? ""
            reality["spiderX"] = q["spx"] ?? ""
            // pqv is the post-quantum verification key; dropping
            // it fails REALITY handshake at pqv-enforcing servers.
            if let pqv = q["pqv"], !pqv.isEmpty { reality["pqv"] = pqv }
            stream["realitySettings"] = reality
        } else if security == "tls" {
            stream["security"] = "tls"
            tls["serverName"] = q["sni"] ?? host
            tls["fingerprint"] = q["fp"] ?? "chrome"
            // Self-signed nodes carry insecure=1; dropping it made
            // VLESS+TLS nodes fail cert verification and never connect.
            tls["allowInsecure"] = truthy(q["insecure"]) || truthy(q["allowinsecure"])
            if let alpn = q["alpn"] { tls["alpn"] = alpn.split(separator: ",").map(String.init) }
            stream["tlsSettings"] = tls
        } else {
            stream["security"] = "none"
        }

        let network = (stream["network"] as? String) ?? "tcp"
        switch network {
        case "ws":
            stream["wsSettings"] = [
                "path": q["path"] ?? "/",
                "headers": ["Host": q["host"] ?? host],
            ]
        case "grpc":
            stream["grpcSettings"] = grpcSettings(q)
        case "httpupgrade":
            stream["httpupgradeSettings"] = [
                "path": q["path"] ?? "/",
                "host": q["host"] ?? host,
            ]
        case "http", "h2":
            // type=http is the HTTP/2 transport (httpSettings, host
            // array), not httpupgrade; conflating them dialed the
            // wrong transport at CDN-fronted nodes.
            stream["network"] = "http"
            stream["httpSettings"] = [
                "path": q["path"] ?? "/",
                "host": (q["host"] ?? host).split(separator: ",").map(String.init),
            ]
        case "xhttp", "splithttp":
            stream["xhttpSettings"] = xhttpSettings(q, hostFallback: host)
        case "kcp", "mkcp":
            // KCP header camouflage + seed must match the server;
            // bare network=kcp dials with no header and is dropped.
            stream["kcpSettings"] = [
                "header": ["type": q["headertype"] ?? "none"],
                "seed": q["seed"] ?? q["path"] ?? "",
            ]
        case "tcp", "raw":
            // headerType=http is HTTP camouflage over TCP; without
            // tcpSettings the core dials bare TCP and the server
            // (expecting an HTTP request head) drops it.
            if (q["headertype"] ?? "").lowercased() == "http" {
                let hosts = (q["host"] ?? host).split(separator: ",").map(String.init)
                stream["tcpSettings"] = [
                    "header": [
                        "type": "http",
                        "request": [
                            "version": "1.1",
                            "method": "GET",
                            "path": [(q["path"] ?? "/")],
                            "headers": ["Host": hosts],
                        ],
                    ],
                ]
            }
        default:
            break
        }

        var user: [String: Any] = [
            "id": uuid,
            "encryption": q["encryption"] ?? "none",
            "flow": q["flow"] ?? "",
        ]
        // packetEncoding=xudp/packetaddr selects UDP packet
        // framing; dropping it silently broke UDP (games/DNS)
        // on panels that require XUDP.
        let packetEncoding = (q["packetencoding"] ?? "").lowercased()
        if ["xudp", "packetaddr"].contains(packetEncoding) {
            user["packetEncoding"] = packetEncoding
        }
        var outbound: [String: Any] = [
            "protocol": "vless",
            "settings": [
                "vnext": [[
                    "address": host,
                    "port": port,
                    "users": [user],
                ]]
            ],
            "streamSettings": stream,
        ]
        _ = raw
        return ParsedNode(name: name, outbound: outbound)
    }


    private static func parseVMessURL(_ url: URL) throws -> ParsedNode {
        let uuid = decodedCredential(url.user) ?? ""
        guard !uuid.isEmpty, let host = url.host,
              let port = validPort(url.port ?? 443) else {
            throw ShareLinkError.invalidURI
        }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        var security = (q["security"] ?? "none").lowercased()
        if security == "xtls" { security = "tls" }
        var stream: [String: Any] = [
            "network": (q["type"] ?? q["network"] ?? "tcp").lowercased(),
        ]
        if security == "tls" {
            stream["security"] = "tls"
            var tls: [String: Any] = [
                "serverName": q["sni"] ?? q["peer"] ?? host,
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]),
            ]
            if let fp = q["fp"], !fp.isEmpty { tls["fingerprint"] = fp }
            if let alpn = q["alpn"], !alpn.isEmpty {
                tls["alpn"] = alpn.split(separator: ",").map(String.init)
            }
            stream["tlsSettings"] = tls
        } else {
            stream["security"] = "none"
        }
        let network = (stream["network"] as? String) ?? "tcp"
        switch network {
        case "ws":
            stream["wsSettings"] = [
                "path": q["path"] ?? "/",
                "headers": ["Host": q["host"] ?? host],
            ]
        case "grpc":
            stream["grpcSettings"] = grpcSettings(q)
        case "httpupgrade":
            stream["httpupgradeSettings"] = [
                "path": q["path"] ?? "/",
                "host": q["host"] ?? host,
            ]
        case "http", "h2":
            stream["network"] = "http"
            stream["httpSettings"] = [
                "path": q["path"] ?? "/",
                "host": (q["host"] ?? host).split(separator: ",").map(String.init),
            ]
        case "xhttp", "splithttp":
            stream["xhttpSettings"] = xhttpSettings(q, hostFallback: host)
        case "kcp", "mkcp":
            stream["kcpSettings"] = [
                "header": ["type": q["headertype"] ?? "none"],
                "seed": q["seed"] ?? q["path"] ?? "",
            ]
        case "tcp", "raw":
            if (q["headertype"] ?? "").lowercased() == "http" {
                let hosts = (q["host"] ?? host).split(separator: ",").map(String.init)
                stream["tcpSettings"] = [
                    "header": [
                        "type": "http",
                        "request": [
                            "version": "1.1",
                            "method": "GET",
                            "path": [(q["path"] ?? "/")],
                            "headers": ["Host": hosts],
                        ],
                    ],
                ]
            }
        default:
            break
        }
        let outbound: [String: Any] = [
            "protocol": "vmess",
            "settings": [
                "vnext": [[
                    "address": host,
                    "port": port,
                    "users": [[
                        "id": uuid,
                        "alterId": Int(q["alterid"] ?? q["aid"] ?? "") ?? 0,
                        "security": q["encryption"] ?? "auto",
                    ]],
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseVMESS(_ raw: String) throws -> ParsedNode {
        guard let schemeRange = raw.range(of: "://") else { throw ShareLinkError.invalidURI }
        var payload = String(raw[schemeRange.upperBound...])
        if let hash = payload.firstIndex(of: "#") {
            payload = String(payload[..<hash])
        }
        guard let data = HappDeepLink.decodeBase64(payload),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ShareLinkError.invalidURI
        }
        let host = (obj["add"] as? String) ?? ""
        guard !host.isEmpty, let port = validPort(intValue(obj["port"]) ?? 443) else {
            throw ShareLinkError.invalidURI
        }
        let uuid = (obj["id"] as? String) ?? ""
        guard !uuid.isEmpty else { throw ShareLinkError.invalidURI }
        let name = (obj["ps"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? host
        let network = ((obj["net"] as? String) ?? "tcp").lowercased()
        let tls = ((obj["tls"] as? String) ?? "").lowercased()

        var stream: [String: Any] = ["network": network]
        if tls == "tls" {
            stream["security"] = "tls"
            var tlsSettings: [String: Any] = [
                "serverName": (obj["sni"] as? String) ?? (obj["host"] as? String) ?? host,
            ]
            // VMess JSON spells these allowInsecure / fp / alpn;
            // dropping them broke self-signed and CDN-fronted nodes.
            let insecure = obj["allowInsecure"] ?? obj["allowinsecure"] ?? obj["insecure"]
            tlsSettings["allowInsecure"] = (insecure as? Bool)
                ?? truthy(insecure as? String)
                || (intValue(insecure) ?? 0) != 0
            if let fp = obj["fp"] as? String, !fp.isEmpty { tlsSettings["fingerprint"] = fp }
            if let alpn = obj["alpn"] as? String, !alpn.isEmpty {
                tlsSettings["alpn"] = alpn.split(separator: ",").map(String.init)
            }
            stream["tlsSettings"] = tlsSettings
        } else {
            stream["security"] = "none"
        }
        switch network {
        case "ws":
            stream["wsSettings"] = [
                "path": (obj["path"] as? String) ?? "/",
                "headers": ["Host": (obj["host"] as? String) ?? host],
            ]
        case "grpc":
            // VMess JSON puts the gRPC authority in "host"; dropping
            // it dialed with the wrong :authority and CDN-fronted
            // gRPC nodes were rejected.
            var grpc: [String: Any] = ["serviceName": (obj["path"] as? String) ?? ""]
            if let authority = obj["host"] as? String, !authority.isEmpty {
                grpc["authority"] = authority
            }
            stream["grpcSettings"] = grpc
        case "xhttp", "splithttp":
            // VMess xhttp was missing entirely (VLESS/Trojan had it):
            // the core dialed bare TCP at an xhttp server.
            stream["xhttpSettings"] = [
                "path": (obj["path"] as? String) ?? "/",
                "host": (obj["host"] as? String) ?? host,
                "mode": (obj["mode"] as? String) ?? "auto",
            ]
        case "httpupgrade":
            stream["httpupgradeSettings"] = [
                "path": (obj["path"] as? String) ?? "/",
                "host": (obj["host"] as? String) ?? host,
            ]
        case "http", "h2":
            // VMess h2 options live in httpSettings with host as an
            // array; httpupgradeSettings made Xray dial wrong transport.
            stream["network"] = "http"
            let hosts = ((obj["host"] as? String) ?? host)
                .split(separator: ",").map(String.init)
            stream["httpSettings"] = [
                "path": (obj["path"] as? String) ?? "/",
                "host": hosts,
            ]
        case "kcp", "mkcp":
            stream["kcpSettings"] = [
                "header": ["type": (obj["type"] as? String) ?? "none"],
                "seed": (obj["path"] as? String) ?? "",
            ]
        case "tcp", "raw":
            if ((obj["type"] as? String) ?? "").lowercased() == "http" {
                let hosts = ((obj["host"] as? String) ?? host)
                    .split(separator: ",").map(String.init)
                stream["tcpSettings"] = [
                    "header": [
                        "type": "http",
                        "request": [
                            "version": "1.1",
                            "method": "GET",
                            "path": [(obj["path"] as? String) ?? "/"],
                            "headers": ["Host": hosts],
                        ],
                    ],
                ]
            }
        default:
            break
        }

        let outbound: [String: Any] = [
            "protocol": "vmess",
            "settings": [
                "vnext": [[
                    "address": host,
                    "port": port,
                    "users": [[
                        "id": uuid,
                        "alterId": intValue(obj["aid"]) ?? 0,
                        "security": (obj["scy"] as? String) ?? "auto",
                    ]],
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseTrojan(_ url: URL) throws -> ParsedNode {
        // Passwords containing ":" split into user+password in the
        // URL; taking only url.user truncated them and auth failed.
        let trojanUser = decodedCredential(url.user) ?? ""
        let password = decodedCredential(url.password).map { "\(trojanUser):\($0)" } ?? trojanUser
        guard !password.isEmpty, let host = url.host,
              let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        let network = (q["type"] ?? q["network"] ?? "tcp").lowercased()
        var stream: [String: Any] = [
            "network": network,
            "security": (q["security"] ?? "tls").lowercased(),
        ]
        if (stream["security"] as? String) == "tls" {
            var tls: [String: Any] = [
                "serverName": q["sni"] ?? q["peer"] ?? host,
                "fingerprint": q["fp"] ?? "chrome",
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]),
            ]
            if let alpn = q["alpn"] { tls["alpn"] = alpn.split(separator: ",").map(String.init) }
            stream["tlsSettings"] = tls
        } else if (stream["security"] as? String) == "reality" {
            // Trojan+REALITY links carry pbk/sid like VLESS; without
            // realitySettings the core dials plain TLS and fails.
            stream["realitySettings"] = [
                "serverName": q["sni"] ?? q["peer"] ?? "",
                "fingerprint": q["fp"] ?? "chrome",
                "publicKey": q["pbk"] ?? "",
                "shortId": q["sid"] ?? "",
                "spiderX": q["spx"] ?? "",
            ]
            if let pqv = q["pqv"], !pqv.isEmpty {
                var reality = stream["realitySettings"] as? [String: Any] ?? [:]
                reality["pqv"] = pqv
                stream["realitySettings"] = reality
            }
        }
        // Trojan over ws/grpc/httpupgrade needs its transport settings,
        // otherwise the core dials plain TCP and the node never connects.
        switch network {
        case "ws":
            stream["wsSettings"] = [
                "path": q["path"] ?? "/",
                "headers": ["Host": q["host"] ?? q["sni"] ?? host],
            ]
        case "grpc":
            stream["grpcSettings"] = grpcSettings(q)
        case "httpupgrade":
            stream["httpupgradeSettings"] = [
                "path": q["path"] ?? "/",
                "host": q["host"] ?? q["sni"] ?? host,
            ]
        case "http", "h2":
            stream["network"] = "http"
            stream["httpSettings"] = [
                "path": q["path"] ?? "/",
                "host": (q["host"] ?? q["sni"] ?? host).split(separator: ",").map(String.init),
            ]
        case "xhttp", "splithttp":
            stream["xhttpSettings"] = xhttpSettings(q, hostFallback: q["sni"] ?? host)
        case "kcp", "mkcp":
            stream["kcpSettings"] = [
                "header": ["type": q["headertype"] ?? "none"],
                "seed": q["seed"] ?? q["path"] ?? "",
            ]
        case "tcp", "raw":
            // Trojan headerType=http camouflage (VLESS/VMess already
            // handled): without tcpSettings the server expecting an
            // HTTP request head drops the bare TCP dial.
            if (q["headertype"] ?? "").lowercased() == "http" {
                let hosts = (q["host"] ?? q["sni"] ?? host).split(separator: ",").map(String.init)
                stream["tcpSettings"] = [
                    "header": [
                        "type": "http",
                        "request": [
                            "version": "1.1",
                            "method": "GET",
                            "path": [(q["path"] ?? "/")],
                            "headers": ["Host": hosts],
                        ],
                    ],
                ]
            }
        default:
            break
        }
        let outbound: [String: Any] = [
            "protocol": "trojan",
            "settings": [
                "servers": [[
                    "address": host,
                    "port": port,
                    "password": password,
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseShadowsocks(_ url: URL, raw: String) throws -> ParsedNode {
        // SIP002 ss://base64(method:pass)@host:port#name  OR ss://base64(method:pass@host:port)
        let name = fragmentName(url) ?? url.host ?? "Shadowsocks"
        if let host = url.host, let user = url.user {
            guard let port = validPort(url.port ?? 8388) else { throw ShareLinkError.invalidURI }
            let plainUser = user.removingPercentEncoding ?? user
            // Plain method:password userinfo contains a colon; SIP002
            // base64 userinfo never does. Prefer plain so a password
            // that happens to base64-decode is not mangled.
            let decodedUser = plainUser.contains(":") ? plainUser
                : (HappDeepLink.decodeBase64(plainUser).flatMap { String(data: $0, encoding: .utf8) } ?? plainUser)
            let parts = decodedUser.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { throw ShareLinkError.invalidURI }
            return shadowsocksNode(method: parts[0], password: parts[1], host: host, port: port, name: name, plugin: queryDict(url)["plugin"])
        }
        // legacy full-body base64
        guard let schemeRange = raw.range(of: "://") else { throw ShareLinkError.invalidURI }
        var payload = String(raw[schemeRange.upperBound...])
        if let hash = payload.firstIndex(of: "#") {
            payload = String(payload[..<hash])
        }
        guard let data = HappDeepLink.decodeBase64(payload),
              let decoded = String(data: data, encoding: .utf8) else {
            throw ShareLinkError.invalidURI
        }
        // method:pass@host:port
        // Password may itself contain "@": split on the last one.
        guard let at = decoded.lastIndex(of: "@") else { throw ShareLinkError.invalidURI }
        let userinfo = String(decoded[..<at])
        let hostport = String(decoded[decoded.index(after: at)...])
        let up = userinfo.split(separator: ":", maxSplits: 1).map(String.init)
        // Host may be a bracketed IPv6 literal: split on the last colon.
        guard let lastColon = hostport.lastIndex(of: ":"),
              let port = validPort(Int(hostport[hostport.index(after: lastColon)...])) else {
            throw ShareLinkError.invalidURI
        }
        var legacyHost = String(hostport[..<lastColon])
        if legacyHost.hasPrefix("[") && legacyHost.hasSuffix("]") {
            legacyHost = String(legacyHost.dropFirst().dropLast())
        }
        guard up.count == 2, !up[0].isEmpty, !up[1].isEmpty, !legacyHost.isEmpty else { throw ShareLinkError.invalidURI }
        return shadowsocksNode(method: up[0], password: up[1], host: legacyHost, port: port, name: name)
    }

    private static func shadowsocksNode(method: String, password: String, host: String, port: Int, name: String, plugin: String? = nil) -> ParsedNode {
        var server: [String: Any] = [
            "address": host,
            "port": port,
            "method": method,
            "password": password,
        ]
        // SIP002 plugin (obfs-local / v2ray-plugin): dropping it
        // dialed bare SS at a plugin-fronted server and never
        // connected. Keep it for sing-box/mihomo conversion.
        if let plugin, !plugin.isEmpty {
            // SIP002 escapes ; = and \ inside plugin opts with a
            // backslash; splitting naively cut opts at an escaped
            // semicolon and passed the backslashes to the core.
            let parts = splitEscaped(plugin)
            server["plugin"] = unescapePlugin(parts[0])
            if parts.count > 1 { server["plugin_opts"] = unescapePlugin(parts[1]) }
        }
        let outbound: [String: Any] = [
            "protocol": "shadowsocks",
            "settings": ["servers": [server]],
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseShadowsocksR(_ raw: String) throws -> ParsedNode {
        // ssr://base64url(host:port:protocol:method:obfs:
        // base64url(password)/?obfsparam=…&protoparam=…&remarks=…)
        // shareSchemes already accepted ssr deep links, but there
        // was no parser: every SSR node in a subscription was
        // silently dropped. Xray has no ShadowsocksR; carried in
        // Xray shape and mapped by SingBoxNormalizer (sing-box core).
        guard let schemeRange = raw.range(of: "://") else { throw ShareLinkError.invalidURI }
        var payload = String(raw[schemeRange.upperBound...])
        var fragment: String?
        if let hash = payload.firstIndex(of: "#") {
            fragment = String(payload[payload.index(after: hash)...])
                .removingPercentEncoding
            payload = String(payload[..<hash])
        }
        guard let data = HappDeepLink.decodeBase64(payload),
              let decoded = String(data: data, encoding: .utf8) else {
            throw ShareLinkError.invalidURI
        }
        let mainAndParams = decoded.split(separator: "?", maxSplits: 1)
            .map(String.init)
        var main = mainAndParams[0]
        if main.hasSuffix("/") { main.removeLast() }
        // Host may be an IPv6 literal full of colons; the last
        // five colon-separated fields are fixed, host is the rest.
        let parts = main.split(separator: ":", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 6 else { throw ShareLinkError.invalidURI }
        var host = parts.dropLast(5).joined(separator: ":")
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        let tail = Array(parts.suffix(5))
        guard !host.isEmpty, let port = validPort(Int(tail[0])),
              !tail[1].isEmpty, !tail[2].isEmpty, !tail[3].isEmpty,
              let password = decodeSSRParam(tail[4]), !password.isEmpty else {
            throw ShareLinkError.invalidURI
        }
        var params: [String: String] = [:]
        if mainAndParams.count > 1 {
            for pair in mainAndParams[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 {
                    params[kv[0].lowercased()] = decodeSSRParam(kv[1]) ?? kv[1]
                }
            }
        }
        var ssr: [String: Any] = [
            "protocol": tail[1],
            "obfs": tail[3],
        ]
        if let v = params["protoparam"], !v.isEmpty { ssr["protocolParam"] = v }
        if let v = params["obfsparam"], !v.isEmpty { ssr["obfsParam"] = v }
        let name = params["remarks"].flatMap { $0.isEmpty ? nil : $0 }
            ?? fragment.flatMap { $0.isEmpty ? nil : $0 } ?? host
        let outbound: [String: Any] = [
            "protocol": "shadowsocksr",
            "settings": ["servers": [[
                "address": host, "port": port,
                "method": tail[2], "password": password,
            ]]],
            "streamSettings": ["network": "tcp", "ssrSettings": ssr],
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    /// SSR inner fields are base64url; some panels leave remarks
    /// plain. Decode when possible, else percent-decode as-is.
    private static func decodeSSRParam(_ raw: String) -> String? {
        if let data = HappDeepLink.decodeBase64(raw),
           let s = String(data: data, encoding: .utf8), !s.isEmpty {
            return s
        }
        let plain = raw.removingPercentEncoding ?? raw
        return plain.isEmpty ? nil : plain
    }

    private static func parseSocks(_ url: URL) throws -> ParsedNode {
        guard let host = url.host, let port = validPort(url.port ?? 1080) else { throw ShareLinkError.invalidURI }
        let name = fragmentName(url) ?? host
        var users: [[String: Any]] = []
        if var user = decodedCredential(url.user), !user.isEmpty {
            var pass = decodedCredential(url.password) ?? ""
            // v2rayN-style socks://base64(user:pass)@host: the whole
            // credential pair is one base64 userinfo blob. Taking it
            // as the username made auth always fail.
            if pass.isEmpty, !user.contains(":"),
               let data = HappDeepLink.decodeBase64(user),
               let decoded = String(data: data, encoding: .utf8),
               let colon = decoded.firstIndex(of: ":") {
                user = String(decoded[..<colon])
                pass = String(decoded[decoded.index(after: colon)...])
            }
            if !user.isEmpty {
                users.append(["user": user, "pass": pass])
            }
        }
        var server: [String: Any] = [
            "address": host,
            "port": port,
        ]
        if !users.isEmpty { server["users"] = users }
        let outbound: [String: Any] = [
            "protocol": "socks",
            "settings": ["servers": [server]],
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseHysteria2(_ url: URL) throws -> ParsedNode {
        // Xray outbound uses protocol "hysteria2" on recent cores.
        // Panels often emit hy2://user:pass@host — the auth string
        // is the whole userinfo; taking only url.user dropped the
        // password half and the node could never authenticate.
        let authUser = decodedCredential(url.user) ?? ""
        let auth = decodedCredential(url.password).map { "\(authUser):\($0)" } ?? authUser
        guard let host = url.host, let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        var stream: [String: Any] = [
            "network": "hysteria2",
            "security": "tls",
            "tlsSettings": [
                "serverName": q["sni"] ?? q["peer"] ?? host,
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]),
                "alpn": (q["alpn"] ?? "h3").split(separator: ",").map(String.init),
            ],
        ]
        var hy2: [String: Any] = [:]
        if let obfs = q["obfs"], !obfs.isEmpty {
            hy2["obfs"] = ["type": obfs, "password": q["obfs-password"] ?? q["obfs_password"] ?? q["obfspassword"] ?? ""]
        }
        // Port hopping (mport=20000-30000): server only answers on
        // the hopping range, the single port in the link is dead.
        if let mport = q["mport"] ?? q["ports"], !mport.isEmpty {
            hy2["ports"] = mport
        }
        if let pin = q["pinsha256"], !pin.isEmpty {
            hy2["pinSHA256"] = pin
        }
        // Bandwidth caps (upmbps/downmbps) were dropped; without
        // them the core cannot pace brutal congestion control.
        if let up = q["upmbps"] ?? q["up_mbps"], let v = Int(up), v > 0 { hy2["upMbps"] = v }
        if let down = q["downmbps"] ?? q["down_mbps"], let v = Int(down), v > 0 { hy2["downMbps"] = v }
        // hopInterval paces port hopping; without it the core
        // hops at its own default and hopping servers that
        // expect the panel interval drop the session.
        if let v = durationString(q["hopinterval"] ?? q["hop_interval"]) {
            hy2["hopInterval"] = v
        }
        if !hy2.isEmpty { stream["hy2Settings"] = hy2 }
        let outbound: [String: Any] = [
            "protocol": "hysteria2",
            "settings": [
                "servers": [[
                    "address": host,
                    "port": port,
                    "password": auth,
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseHysteria(_ url: URL) throws -> ParsedNode {
        // hysteria://host:port?protocol=udp&auth=…&peer=sni
        // &insecure=1&upmbps=100&downmbps=100&alpn=h3#name
        // Hysteria v1 nodes were dropped as unsupportedScheme.
        // Xray has no hysteria v1; carried in Xray shape and
        // mapped by SingBoxNormalizer (use the sing-box core).
        guard let host = url.host,
              let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        let authUser = decodedCredential(url.user) ?? ""
        let auth = q["auth"] ?? q["auth_str"] ?? q["authstr"]
            ?? (decodedCredential(url.password).map { "\(authUser):\($0)" } ?? authUser)
        var hy: [String: Any] = [:]
        if let up = q["upmbps"] ?? q["up_mbps"], let v = Int(up), v > 0 { hy["upMbps"] = v }
        if let down = q["downmbps"] ?? q["down_mbps"], let v = Int(down), v > 0 { hy["downMbps"] = v }
        if let obfs = q["obfs"], !obfs.isEmpty { hy["obfs"] = obfs }
        var stream: [String: Any] = [
            "network": "hysteria",
            "security": "tls",
            "tlsSettings": [
                "serverName": q["peer"] ?? q["sni"] ?? host,
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]) || truthy(q["allow_insecure"]),
                "alpn": (q["alpn"] ?? "h3").split(separator: ",").map(String.init),
            ],
        ]
        if !hy.isEmpty { stream["hysteriaSettings"] = hy }
        let outbound: [String: Any] = [
            "protocol": "hysteria",
            "settings": [
                "servers": [[
                    "address": host,
                    "port": port,
                    "password": auth,
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseTuic(_ url: URL) throws -> ParsedNode {
        // tuic://uuid:password@host:port?congestion_control=bbr
        // &udp_relay_mode=native&alpn=h3&sni=…&allow_insecure=1#name
        // Xray has no TUIC; the outbound is carried in Xray shape
        // and SingBoxNormalizer maps it to a sing-box tuic outbound
        // (use the sing-box core for TUIC nodes).
        let uuid = decodedCredential(url.user) ?? ""
        guard !uuid.isEmpty, let host = url.host,
              let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        var tuic: [String: Any] = [:]
        if let cc = q["congestion_control"] ?? q["congestioncontrol"], !cc.isEmpty {
            tuic["congestionControl"] = cc
        }
        if let mode = q["udp_relay_mode"] ?? q["udprelaymode"], !mode.isEmpty {
            tuic["udpRelayMode"] = mode
        }
        // reduce_rtt is the spelling several panels use for the
        // same 0-RTT handshake; heartbeat keeps NAT mappings
        // alive on long-lived TUIC sessions. Both were dropped.
        if truthy(q["zero_rtt_handshake"]) || truthy(q["zero-rtt-handshake"])
            || truthy(q["reduce_rtt"]) || truthy(q["reduce-rtt"]) {
            tuic["zeroRttHandshake"] = true
        }
        if let v = durationString(q["heartbeat"]) {
            tuic["heartbeat"] = v
        }
        if truthy(q["disable_sni"]) || truthy(q["disable-sni"]) {
            tuic["disableSNI"] = true
        }
        var stream: [String: Any] = [
            "network": "tuic",
            "security": "tls",
            "tlsSettings": [
                "serverName": q["sni"] ?? host,
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]) || truthy(q["allow_insecure"]),
                "alpn": (q["alpn"] ?? "h3").split(separator: ",").map(String.init),
            ],
        ]
        if !tuic.isEmpty { stream["tuicSettings"] = tuic }
        let outbound: [String: Any] = [
            "protocol": "tuic",
            "settings": [
                "servers": [[
                    "address": host,
                    "port": port,
                    "uuid": uuid,
                    "password": decodedCredential(url.password) ?? "",
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseAnyTLS(_ url: URL) throws -> ParsedNode {
        // (password colon handling below, same as trojan)
        // anytls://password@host:port?sni=…&insecure=1&alpn=h2#name
        // Xray has no AnyTLS; carried in Xray shape and mapped by
        // SingBoxNormalizer (use the sing-box core for these nodes).
        // AnyTLS links were previously dropped as unsupported.
        let anyUser = decodedCredential(url.user) ?? ""
        let password = decodedCredential(url.password).map { "\(anyUser):\($0)" } ?? anyUser
        guard !password.isEmpty, let host = url.host,
              let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        var tls: [String: Any] = [
            "serverName": q["sni"] ?? q["peer"] ?? host,
            "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]) || truthy(q["allow_insecure"]),
        ]
        if let alpn = q["alpn"], !alpn.isEmpty {
            tls["alpn"] = alpn.split(separator: ",").map(String.init)
        }
        // Idle-session tuning (idle_session_check_interval /
        // idle_session_timeout / min_idle_session) was dropped;
        // servers that expect the client to keep idle sessions
        // warm churned connections instead.
        var anytls: [String: Any] = [:]
        if let v = durationString(q["idle_session_check_interval"] ?? q["idle-session-check-interval"]) {
            anytls["idleSessionCheckInterval"] = v
        }
        if let v = durationString(q["idle_session_timeout"] ?? q["idle-session-timeout"]) {
            anytls["idleSessionTimeout"] = v
        }
        if let raw = q["min_idle_session"] ?? q["min-idle-session"],
           let v = Int(raw), v >= 0 {
            anytls["minIdleSession"] = v
        }
        var stream: [String: Any] = [
            "network": "tcp",
            "security": "tls",
            "tlsSettings": tls,
        ]
        if !anytls.isEmpty { stream["anytlsSettings"] = anytls }
        let outbound: [String: Any] = [
            "protocol": "anytls",
            "settings": [
                "servers": [[
                    "address": host,
                    "port": port,
                    "password": password,
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func parseWireGuard(_ url: URL) throws -> ParsedNode {
        // wireguard://privateKey@host:port?publickey=…&address=
        // 172.16.0.2/32&mtu=1280&reserved=1,2,3#name (v2rayN form).
        // WireGuard nodes were dropped as unsupportedScheme.
        // Xray shape carried; SingBoxNormalizer maps to a sing-box
        // wireguard outbound (use the sing-box core).
        let privateKey = decodedCredential(url.user) ?? ""
        guard !privateKey.isEmpty, let host = url.host,
              let port = validPort(url.port ?? 51820) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        guard let publicKey = q["publickey"] ?? q["public_key"], !publicKey.isEmpty else {
            throw ShareLinkError.invalidURI
        }
        var wg: [String: Any] = ["publicKey": publicKey]
        if let addr = q["address"] ?? q["localaddress"] ?? q["local_address"], !addr.isEmpty {
            wg["localAddress"] = addr.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        // sing-box rejects a wireguard outbound without
        // local_address, which would poison the whole config;
        // a link without address is unusable anyway.
        guard (wg["localAddress"] as? [String])?.isEmpty == false else {
            throw ShareLinkError.invalidURI
        }
        if let psk = q["presharedkey"] ?? q["pre_shared_key"] ?? q["psk"], !psk.isEmpty {
            wg["preSharedKey"] = psk
        }
        if let mtu = q["mtu"], let v = Int(mtu), v > 0 { wg["mtu"] = v }
        // Persistent keepalive (NAT traversal) was dropped, so
        // tunnels behind NAT went silent until re-handshake.
        if let raw = q["keepalive"] ?? q["persistent_keepalive"] ?? q["persistent-keepalive"],
           let v = Int(raw), v > 0 {
            wg["persistentKeepalive"] = v
        }
        if let reserved = q["reserved"], !reserved.isEmpty {
            let bytes = reserved.split(separator: ",")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                .filter { (0...255).contains($0) }
            if bytes.count == 3 { wg["reserved"] = bytes }
        }
        let outbound: [String: Any] = [
            "protocol": "wireguard",
            "settings": ["servers": [[
                "address": host, "port": port, "password": privateKey,
            ]]],
            "streamSettings": ["network": "wireguard", "wireguardSettings": wg],
        ]
        return ParsedNode(name: fragmentName(url) ?? host, outbound: outbound)
    }

    private static func parseSSH(_ url: URL) throws -> ParsedNode {
        // ssh://user:password@host:port#name — dropped before.
        // SingBoxNormalizer maps to a sing-box ssh outbound.
        guard let host = url.host,
              let port = validPort(url.port ?? 22) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        // Key-auth SSH links carry private_key (percent-encoded
        // PEM) instead of a password; dropping it left only an
        // empty password and auth always failed.
        var ssh: [String: Any] = [:]
        if let key = q["private_key"] ?? q["privatekey"], !key.isEmpty {
            ssh["privateKey"] = key
        }
        if let pass = q["private_key_passphrase"] ?? q["passphrase"], !pass.isEmpty {
            ssh["privateKeyPassphrase"] = pass
        }
        if let hostKey = q["host_key"] ?? q["hostkey"], !hostKey.isEmpty {
            ssh["hostKey"] = hostKey.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        var stream: [String: Any] = ["network": "tcp"]
        if !ssh.isEmpty { stream["sshSettings"] = ssh }
        let outbound: [String: Any] = [
            "protocol": "ssh",
            "settings": ["servers": [[
                "address": host, "port": port,
                "user": decodedCredential(url.user) ?? "",
                "password": decodedCredential(url.password) ?? "",
            ]]],
            "streamSettings": stream,
        ]
        return ParsedNode(name: fragmentName(url) ?? host, outbound: outbound)
    }

    private static func parseHTTPProxy(_ url: URL, tls: Bool) throws -> ParsedNode {
        // http://user:pass@host:port#name / https://… — plain HTTP
        // proxy nodes were dropped as unsupportedScheme. Xray speaks
        // protocol "http"; SingBoxNormalizer maps to sing-box http.
        guard let host = url.host,
              let port = validPort(url.port ?? (tls ? 443 : 8080)) else { throw ShareLinkError.invalidURI }
        var server: [String: Any] = ["address": host, "port": port]
        if let user = decodedCredential(url.user), !user.isEmpty {
            server["users"] = [["user": user, "pass": decodedCredential(url.password) ?? ""]]
        }
        var outbound: [String: Any] = [
            "protocol": "http",
            "settings": ["servers": [server]],
        ]
        if tls {
            let q = queryDict(url)
            outbound["streamSettings"] = [
                "network": "tcp", "security": "tls",
                "tlsSettings": [
                    "serverName": q["sni"] ?? host,
                    "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]),
                ] as [String: Any],
            ]
        }
        return ParsedNode(name: fragmentName(url) ?? host, outbound: outbound)
    }

    private static func parseNaive(_ url: URL, quic: Bool) throws -> ParsedNode {
        // naive+https://user:pass@host:443#name (NaiveProxy).
        // Xray has no naive; carried in Xray shape and mapped by
        // SingBoxNormalizer (use the sing-box core). Previously
        // dropped as unsupportedScheme.
        guard let host = url.host,
              let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        var server: [String: Any] = ["address": host, "port": port]
        if let user = decodedCredential(url.user), !user.isEmpty {
            server["users"] = [["user": user, "pass": decodedCredential(url.password) ?? ""]]
        }
        var naive: [String: Any] = [:]
        if quic || truthy(q["quic"]) { naive["quic"] = true }
        if let cc = q["quic_congestion_control"] ?? q["congestion_control"], !cc.isEmpty {
            naive["quicCongestionControl"] = cc
        }
        var stream: [String: Any] = [
            "network": "tcp", "security": "tls",
            "tlsSettings": [
                "serverName": q["sni"] ?? host,
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]),
            ] as [String: Any],
        ]
        if !naive.isEmpty { stream["naiveSettings"] = naive }
        let outbound: [String: Any] = [
            "protocol": "naive",
            "settings": ["servers": [server]],
            "streamSettings": stream,
        ]
        return ParsedNode(name: fragmentName(url) ?? host, outbound: outbound)
    }

    private static func parseSnell(_ url: URL) throws -> ParsedNode {
        // snell://psk@host:port?version=4&obfs=http&obfs-host=…#name
        // Snell nodes were dropped as unsupportedScheme. Xray has
        // no Snell; carried in Xray shape and mapped by
        // SingBoxNormalizer (use the sing-box core).
        let pskUser = decodedCredential(url.user) ?? ""
        let psk = decodedCredential(url.password).map { "\(pskUser):\($0)" } ?? pskUser
        guard !psk.isEmpty, let host = url.host,
              let port = validPort(url.port) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        var snell: [String: Any] = [:]
        if let v = q["version"].flatMap(Int.init), (1...6).contains(v) {
            snell["version"] = v
        }
        if let obfs = q["obfs"] ?? q["obfs-mode"] ?? q["obfs_mode"],
           !obfs.isEmpty, obfs.lowercased() != "none" {
            snell["obfsMode"] = obfs.lowercased()
            if let h = q["obfs-host"] ?? q["obfs_host"] ?? q["obfshost"], !h.isEmpty {
                snell["obfsHost"] = h
            }
        }
        if truthy(q["reuse"]) { snell["reuse"] = true }
        var stream: [String: Any] = ["network": "tcp", "security": "none"]
        if !snell.isEmpty { stream["snellSettings"] = snell }
        let outbound: [String: Any] = [
            "protocol": "snell",
            "settings": ["servers": [[
                "address": host, "port": port, "password": psk,
            ]]],
            "streamSettings": stream,
        ]
        return ParsedNode(name: fragmentName(url) ?? host, outbound: outbound)
    }

    // MARK: - Utils

    /// gRPC share links carry mode=gun|multi and authority=…;
    /// dropping them dialed gun mode with the dial host as
    /// :authority, which multi-mode / CDN-fronted servers reject.
    /// Panels emit durations as bare seconds ("30") or with a
    /// unit ("30s" / "1m"); sing-box wants a unit string.
    private static func durationString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let v = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !v.isEmpty else { return nil }
        if Int(v) != nil { return "\(v)s" }
        let units = ["ms", "s", "m", "h"]
        if units.contains(where: { v.hasSuffix($0) }),
           Double(v.dropLast(v.hasSuffix("ms") ? 2 : 1)) != nil {
            return v
        }
        return nil
    }

    /// xhttp share links carry extra={…} (xmux, padding, …) as a
    /// percent-encoded JSON object; dropping it dialed default
    /// mux settings the server may not accept.
    private static func xhttpSettings(_ q: [String: String], hostFallback: String) -> [String: Any] {
        var settings: [String: Any] = [
            "path": q["path"] ?? "/",
            "host": q["host"] ?? hostFallback,
            "mode": q["mode"] ?? "auto",
        ]
        if let extra = q["extra"], !extra.isEmpty,
           let data = extra.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings["extra"] = obj
        }
        return settings
    }

    private static func parseShadowTLS(_ url: URL) throws -> ParsedNode {
        // shadowtls://password@host:port?version=3&sni=…#name
        // ShadowTLS nodes were dropped as unsupportedScheme.
        // Xray has no ShadowTLS; carried in Xray shape and
        // mapped by SingBoxNormalizer (use the sing-box core).
        let stUser = decodedCredential(url.user) ?? ""
        let password = decodedCredential(url.password).map { "\(stUser):\($0)" } ?? stUser
        guard let host = url.host,
              let port = validPort(url.port ?? 443) else { throw ShareLinkError.invalidURI }
        let q = queryDict(url)
        let name = fragmentName(url) ?? host
        var st: [String: Any] = [:]
        if let v = Int(q["version"] ?? ""), (1...3).contains(v) {
            st["version"] = v
        }
        var stream: [String: Any] = [
            "network": "tcp",
            "security": "tls",
            "tlsSettings": [
                "serverName": q["sni"] ?? q["peer"] ?? host,
                "allowInsecure": truthy(q["insecure"]) || truthy(q["allowinsecure"]) || truthy(q["allow_insecure"]),
            ],
        ]
        if !st.isEmpty { stream["shadowtlsSettings"] = st }
        let outbound: [String: Any] = [
            "protocol": "shadowtls",
            "settings": [
                "servers": [[
                    "address": host,
                    "port": port,
                    "password": password,
                ]]
            ],
            "streamSettings": stream,
        ]
        return ParsedNode(name: name, outbound: outbound)
    }

    private static func grpcSettings(_ q: [String: String]) -> [String: Any] {
        var grpc: [String: Any] = [
            "serviceName": q["servicename"] ?? q["path"] ?? "",
        ]
        if (q["mode"] ?? "").lowercased() == "multi" { grpc["multiMode"] = true }
        if let authority = q["authority"] ?? q["host"], !authority.isEmpty {
            grpc["authority"] = authority
        }
        return grpc
    }

    private static func splitEscaped(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var escaped = false
        for ch in value {
            if escaped {
                current.append("\\")
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == ";" && parts.isEmpty {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        parts.append(current)
        return parts
    }

    private static func unescapePlugin(_ value: String) -> String {
        var out = ""
        var escaped = false
        for ch in value {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped { out.append("\\") }
        return out
    }

    private static func queryDict(_ url: URL) -> [String: String] {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [:] }
        var dict: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            // Panels spell keys SNI / sni / allowInsecure /
            // allowinsecure interchangeably; normalize to lowercase
            // (all lookups above use lowercase keys).
            dict[item.name.lowercased()] = item.value ?? ""
        }
        return dict
    }

    private static func fragmentName(_ url: URL) -> String? {
        guard let f = url.fragment?.removingPercentEncoding, !f.isEmpty else { return nil }
        // Happ: Title?serverDescription=…
        return f.split(separator: "?", maxSplits: 1).first.map(String.init)
    }

    /// URL.user/password stay percent-encoded; credentials with
    /// special characters must be decoded before handing to the core.
    private static func decodedCredential(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return raw.removingPercentEncoding ?? raw
    }

    /// Panels spell booleans 1 / true / yes interchangeably.
    private static func truthy(_ raw: String?) -> Bool {
        guard let v = raw?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return v == "1" || v == "true" || v == "yes" || v == "on"
    }

    private static func validPort(_ port: Int?) -> Int? {
        guard let port, (1...65535).contains(port) else { return nil }
        return port
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s) }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }
}

enum ShareLinkError: LocalizedError {
    case empty
    case encode
    case invalidURI
    case unsupportedScheme(String)

    var errorDescription: String? {
        switch self {
        case .empty: return "No share links found."
        case .encode: return "Could not encode Xray JSON."
        case .invalidURI: return "Invalid share link."
        case .unsupportedScheme(let s): return "Unsupported scheme: \(s)"
        }
    }
}
