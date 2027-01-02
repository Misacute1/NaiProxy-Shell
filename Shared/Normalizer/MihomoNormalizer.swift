//
//  MihomoNormalizer.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/24/26.
//

import Foundation

enum MihomoNormalizer: CoreNormalizer {
    private static let logFloor = "warning"
    private static let logOrder = ["debug", "info", "warning", "error", "silent"]
    
    private static let tunForcedKeys: Set<String> = [
        "enable",
        "stack",
        "mtu",
        "inet4-address",
        "inet6-address",
    ]
    
    private static let tunStrippedKeys: Set<String> = [
        "device",
        "file-descriptor",
    ]
    
    private static let strippedTopLevelKeys: [String] = [
        "external-controller",
        "external-controller-tls",
        "external-controller-unix",
        "external-controller-pipe",
        "external-controller-cors",
        "external-ui",
        "external-ui-url",
        "external-ui-name",
        "external-doh-server",
        "secret",
    ]
    
    static func normalize(_ content: String, useZashboard: Bool) throws -> String {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var output: [String] = []
        var i = 0
        var sawTunBlock = false
        var sawLogLevel = false
        // Index in output where the first tun block's forced lines
        // start, so a second tun: block (duplicate YAML key, which
        // mihomo rejects) can merge its extra subkeys into the
        // first block instead of emitting a second tun:.
        var tunForcedIndex: Int? = nil
        // YAML parsers reject duplicate mapping keys outright, so a
        // panel body repeating a top-level key (dns:/rules:/mode:
        // twice, or a quoted "mode": next to the mode: line we
        // inject) made mihomo refuse the whole config. Keep the
        // first occurrence, drop later blocks. tun:/log-level:
        // keep their dedicated merge/cap handling below.
        var seenTopLevelKeys: Set<String> = []

        while i < lines.count {
            let line = lines[i]

            if useZashboard && matchesStrippedTopLevelKey(line) {
                i += 1
                while i < lines.count {
                    if isColumnZeroContent(lines[i]) { break }
                    i += 1
                }
                continue
            }

            if let topKey = topLevelKey(line),
               topKey != "tun", topKey != "log-level" {
                if seenTopLevelKeys.contains(topKey) {
                    i += 1
                    while i < lines.count, !isColumnZeroContent(lines[i]) { i += 1 }
                    continue
                }
                seenTopLevelKeys.insert(topKey)
            }

            if matchesTopLevelKey(line, key: "tun") {
                let isFirstTun = !sawTunBlock
                sawTunBlock = true
                if isFirstTun { output.append("tun:") }
                // Flow style: tun: {enable: false, auto-route: true}
                // Keep non-forced pairs as block lines; dropping the
                // whole inline map silently lost auto-route etc.
                var flowLines: [String] = []
                if let brace = line.firstIndex(of: "{") {
                    flowLines = flowTunLines(String(line[brace...]))
                }
                i += 1
                var subIndent: Int? = nil
                while i < lines.count {
                    let sub = lines[i]
                    if isColumnZeroContent(sub) { break }
                    if let key = extractSubKey(sub) {
                        let indent = leadingWhitespaceCount(sub)
                        if subIndent == nil { subIndent = indent }
                        if tunForcedKeys.contains(key) || tunStrippedKeys.contains(key) {
                            i += 1
                            while i < lines.count {
                                let next = lines[i]
                                if isColumnZeroContent(next) { break }
                                let trimmed = next.trimmingCharacters(in: .whitespaces)
                                if trimmed.isEmpty || leadingWhitespaceCount(next) > indent {
                                    i += 1
                                    continue
                                }
                                break
                            }
                            continue
                        }
                    }
                    if isFirstTun {
                        output.append(sub)
                    } else if let at = tunForcedIndex {
                        output.insert(sub, at: at)
                        tunForcedIndex = at + 1
                    }
                    i += 1
                }
                let indent = subIndent ?? 2
                let pad = String(repeating: " ", count: max(indent, 1))
                let extra = flowLines.map { pad + $0 }
                if isFirstTun {
                    output.append(contentsOf: extra)
                    tunForcedIndex = output.count
                    output.append(contentsOf: tunForcedLines(indent: indent))
                } else if let at = tunForcedIndex {
                    output.insert(contentsOf: extra, at: at)
                    tunForcedIndex = at + extra.count
                }
                continue
            }

            if matchesTopLevelKey(line, key: "log-level") {
                if sawLogLevel { i += 1; continue } // duplicate key
                sawLogLevel = true
                let level = inlineScalarValue(line, key: "log-level")
                output.append("log-level: \(cappedLevel(level, order: logOrder, floor: logFloor))")
                i += 1
                continue
            }

            output.append(line)
            i += 1
        }

        if !sawTunBlock {
            if let last = output.last, !last.isEmpty {
                output.append("")
            }
            output.append("tun:")
            output.append(contentsOf: tunForcedLines(indent: 2))
        }

        if !sawLogLevel {
            if let last = output.last, !last.isEmpty {
                output.append("")
            }
            output.append("log-level: \(logFloor)")
        }
        
        if useZashboard {
            if let last = output.last, !last.isEmpty {
                output.append("")
            }
            output.append("external-controller: \(clashAPIAddress)")
        }

        return output.joined(separator: "\n")
    }

    private static func tunForcedLines(indent: Int) -> [String] {
        let pad = String(repeating: " ", count: max(indent, 1))
        let listPad = pad + "  "
        return [
            "\(pad)enable: true",
            "\(pad)stack: \(tunStack)",
            "\(pad)mtu: \(tunnelMTU)",
            "\(pad)inet4-address:",
            "\(listPad)- \(tunnelPrefix)",
            "\(pad)inet6-address:",
            "\(listPad)- \(tunnelPrefix6)",
        ]
    }

    private static func matchesStrippedTopLevelKey(_ line: String) -> Bool {
        for key in strippedTopLevelKeys {
            if matchesTopLevelKey(line, key: key) { return true }
        }
        return false
    }
    
    private static func matchesTopLevelKey(_ line: String, key: String) -> Bool {
        // YAML allows quoted keys: "tun": / 'log-level': — missing
        // those appended a second tun:/log-level: (duplicate key).
        for prefix in [key + ":", "\"" + key + "\":", "'" + key + "':"] {
            guard line.hasPrefix(prefix) else { continue }
            let rest = line.dropFirst(prefix.count)
            guard let next = rest.first else { return true }
            return next == " " || next == "\t" || next == "#" || next == "{"
        }
        return false
    }

    /// Split a flow mapping {k: v, k2: [a, b]} into block lines,
    /// dropping forced/stripped tun keys we re-emit ourselves.
    private static func flowTunLines(_ flow: String) -> [String] {
        var body = flow.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("{") { body.removeFirst() }
        if let close = body.lastIndex(of: "}") { body = String(body[..<close]) }
        var pairs: [String] = []
        var depth = 0
        var current = ""
        var inSingle = false
        var inDouble = false
        for c in body {
            if c == "'" && !inDouble { inSingle.toggle() }
            if c == "\"" && !inSingle { inDouble.toggle() }
            if !inSingle && !inDouble {
                if c == "[" || c == "{" { depth += 1 }
                if c == "]" || c == "}" { depth -= 1 }
                if c == "," && depth == 0 {
                    pairs.append(current); current = ""; continue
                }
            }
            current.append(c)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { pairs.append(current) }
        return pairs.compactMap { pair in
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { return nil }
            var key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            key = key.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if tunForcedKeys.contains(key) || tunStrippedKeys.contains(key) { return nil }
            let value = trimmed[trimmed.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? "\(key):" : "\(key): \(value)"
        }
    }
    
    /// Plain/quoted top-level mapping key of a column-zero line,
    /// nil for list items, comments, document markers, flow maps.
    private static func topLevelKey(_ line: String) -> String? {
        guard let first = line.first, !first.isWhitespace,
              first != "#", first != "-", first != "{" else { return nil }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let raw = String(line[..<colon])
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        guard !raw.isEmpty,
              raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        let rest = line[line.index(after: colon)...]
        if let next = rest.first, next != " ", next != "\t", next != "#" { return nil }
        return raw
    }

    private static func isColumnZeroContent(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if first == " " || first == "\t" { return false }
        if first == "#" { return false }
        return true
    }
    
    private static func extractSubKey(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first else { return nil }
        if first == "#" || first == "-" { return nil }
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        // "enable": false is the same YAML key as enable: — without
        // unquoting it survived next to our forced enable: true.
        let key = String(trimmed[..<colon])
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return key.isEmpty ? nil : key
    }

    private static func leadingWhitespaceCount(_ line: String) -> Int {
        var count = 0
        for c in line {
            if c == " " || c == "\t" { count += 1 } else { break }
        }
        return count
    }
    
    private static func inlineScalarValue(_ line: String, key: String) -> String {
        // Skip a quoted key ("log-level": "debug") as well as the
        // plain form, and unquote the value: cappedLevel used to
        // see \"debug\" (with quotes), miss the order table, and
        // pass debug straight through the floor.
        var rest: Substring
        if line.hasPrefix("\"" + key + "\":") || line.hasPrefix("'" + key + "':") {
            rest = line.dropFirst(key.count + 3)
        } else {
            rest = line.dropFirst(key.count + 1)
        }
        if let hash = rest.firstIndex(of: "#") { rest = rest[..<hash] }
        return rest.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
}
