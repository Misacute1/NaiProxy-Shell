//
//  TunnelManager.swift
//  DecoderSec
//
//  Starts the Network Extension with the full config body.
//  No App Groups — NE never reads Core Data.
//

import Combine
import Foundation
import NetworkExtension

struct TunnelDiagnosticsSnapshot: Equatable {
    var coreRunning: Bool
    var coreError: String?
    var resourcesPath: String?
    var resourcesPathError: String?
    var geoNeedsGeoip: Bool
    var geoNeedsGeosite: Bool
    var geoHasGeoip: Bool
    var geoHasGeosite: Bool
    var geoStripped: Bool
    var sessionSeconds: Int?

    static let empty = TunnelDiagnosticsSnapshot(
        coreRunning: false,
        coreError: nil,
        resourcesPath: nil,
        resourcesPathError: nil,
        geoNeedsGeoip: false,
        geoNeedsGeosite: false,
        geoHasGeoip: false,
        geoHasGeosite: false,
        geoStripped: false,
        sessionSeconds: nil
    )
}

struct TunnelTrafficSnapshot: Equatable {
    var available: Bool
    var up: Int64
    var down: Int64
    var upSpeed: Int64 = 0
    var downSpeed: Int64 = 0
    var reason: String?

    static let unavailable = TunnelTrafficSnapshot(available: false, up: 0, down: 0, reason: nil)
}

final class TunnelManager: ObservableObject {
    static let shared = TunnelManager()

    @Published private(set) var status: NEVPNStatus = .disconnected
    @Published private(set) var isReady: Bool = false
    @Published private(set) var coreRunning: Bool = false
    @Published private(set) var lastError: String?
    @Published private(set) var tunnelDiagnostics: TunnelDiagnosticsSnapshot = .empty
    @Published private(set) var tunnelLogs: [String] = []
    @Published private(set) var tunnelTraffic: TunnelTrafficSnapshot = .unavailable
    @Published private(set) var pendingReconnect: Bool = false
    @Published private(set) var connectedAt: Date?
    private var manager: NETunnelProviderManager?
    private var lastTrafficAt: Date?
    private var lastTrafficRequestAt: Date?
    private var statusObserver: AnyCancellable?

    private var didConnect: Bool = false

    private var transitionTimeoutTask: Task<Void, Never>?
    private static let transitionTimeoutNanos: UInt64 = 35 * 1_000_000_000

    private init() {
        setupStatusObserver()
        Task { await reload() }
    }

    func reload() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let m = managers.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == EVCore.Identifier.networkExtension
            }) ?? managers.first ?? NETunnelProviderManager()
            self.manager = m
            self.status = m.connection.status
            self.isReady = true
            if m.connection.status == .connected {
                self.didConnect = true
                if self.connectedAt == nil { self.connectedAt = Date() }
                refreshCoreStatus(retries: 3)
            }
        } catch {
            self.lastError = Self.userFacingError(error)
            self.isReady = true
        }
    }

    func setEnabled(_ on: Bool, configuration: Configuration?) async {
        // Turning off never needs a configuration: deep-link /
        // diagnostics disconnect used to bail here when the active
        // config had been deleted, leaving the tunnel running.
        if !on {
            await disconnect()
            return
        }
        guard let configuration else {
            lastError = "No configuration is active."
            return
        }
        do {
            if on {
                didConnect = false
                coreRunning = false
                lastError = nil
                // effectiveContent parses + re-serializes the whole
                // subscription JSON; compute it once per connect
                // instead of three times (manager, geo, payload).
                let content = effectiveContent(for: configuration)
                let m = try await ensureManager(configuration: configuration, content: content)
                if configuration.coreType == .xray || configuration.coreType == .singbox {
                    let configJSON = content
                    let geoDir = EVCore.resourcesURL(for: .xray)
                    Task.detached(priority: .utility) {
                        GeoResourceBootstrap.tryEnsurePresent(forConfig: configJSON, in: geoDir)
                    }
                }
                let payload = TunnelConfigPayload(
                    configContent: content,
                    configID: configuration.id.uuidString,
                    coreType: configuration.coreType,
                    dnsServers: AppState.shared.dnsServers,
                    useZashboard: true
                )
                try m.connection.startVPNTunnel(options: payload.asStartOptions)
            }
        } catch {
            lastError = Self.userFacingError(error)
            coreRunning = false
        }
    }

    /// Disconnect without needing an active configuration.
    /// setEnabled(false, configuration: nil) used to bail out with an
    /// error and leave the tunnel running.
    func disconnect() async {
        pendingReconnect = false
        coreRunning = false
        do {
            try await disableTunnel()
        } catch {
            lastError = Self.userFacingError(error)
        }
    }

    func reconnect() async {
        guard manager != nil, status.isActive else { return }
        do {
            pendingReconnect = true
            try await disableTunnel()
        } catch {
            pendingReconnect = false
            lastError = Self.userFacingError(error)
        }
    }

    func applyAlwaysOn(_ enabled: Bool) async {
        if status.isActive {
            await reconnect()
            return
        }

        guard !enabled else { return }

        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            guard let m = managers.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == EVCore.Identifier.networkExtension
            }), m.isOnDemandEnabled else { return }
            m.isOnDemandEnabled = false
            m.onDemandRules = nil
            try await m.saveToPreferences()
            manager = m
        } catch {
            lastError = Self.userFacingError(error)
        }
    }

    func clearLastError() {
        lastError = nil
    }

    func waitForTerminalStatus(timeoutSeconds: Double = 30) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while status.isTransitioning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    func effectiveContent(for configuration: Configuration) -> String {
        let mode = ProxyModeStore.shared.mode
        if configuration.coreType == .mihomo {
            var lines = configuration.content.components(separatedBy: .newlines)
            // Only strip the top-level mode: key. Trimming first also
            // deleted nested mode: lines (dns / proxy-group options),
            // silently corrupting the user's mihomo config.
            lines.removeAll { line in
                guard let first = line.first, !first.isWhitespace else { return false }
                return line.hasPrefix("mode:") || line.hasPrefix("mode :")
            }
            lines.insert("mode: \(mode.rawValue)", at: 0)
            if mode == .rule, let conf = RuleConfigStore.shared.active {
                lines = Self.applyConfRulesToMihomo(lines, conf: conf)
            }
            return lines.joined(separator: "\n")
        }
        var content = XrayNodeSelection.applySelection(to: configuration.content, configID: configuration.id)
        if var root = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] {
            root["decoderMode"] = mode.rawValue
            if mode == .rule, let conf = RuleConfigStore.shared.active {
                let confRules = ConfRuleParser.parseRules(conf.content)
                if !confRules.isEmpty {
                    // sing-box path translates these in its normalizer.
                    root["decoderRules"] = confRules.map { [$0.type, $0.value, $0.policy] }
                    if configuration.coreType == .xray {
                        root = Self.applyConfRulesToXray(root, confRules: confRules,
                                                         configuration: configuration)
                    }
                }
            }
            if configuration.coreType == .xray, mode != .rule {
                var routing = (root["routing"] as? [String: Any]) ?? [:]
                let targetTag: String
                if mode == .direct {
                    // Full-JSON subscriptions may have no freedom
                    // outbound tagged "direct" (or none at all);
                    // routing to a missing tag makes Xray reject /
                    // blackhole everything in direct mode. Resolve
                    // the real freedom tag, injecting one if absent.
                    var outbounds = (root["outbounds"] as? [[String: Any]]) ?? []
                    if let freedom = outbounds.first(where: {
                        (($0["protocol"] as? String)?.lowercased() == "freedom")
                    }), let tag = freedom["tag"] as? String, !tag.isEmpty {
                        targetTag = tag
                    } else {
                        var tag = "direct"
                        var n = 2
                        while outbounds.contains(where: { ($0["tag"] as? String) == tag }) {
                            tag = "direct-\(n)"; n += 1
                        }
                        outbounds.append(["tag": tag, "protocol": "freedom"])
                        root["outbounds"] = outbounds
                        targetTag = tag
                    }
                } else {
                    targetTag = XrayNodeSelection.validTag(for: configuration.id, content: configuration.content) ?? "proxy"
                }
                routing["rules"] = [[
                    "type": "field",
                    "outboundTag": targetTag,
                    "network": "tcp,udp",
                ]]
                root["routing"] = routing
            }
            if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
               let out = String(data: data, encoding: .utf8) {
                content = out
            }
        }
        return content
    }

    /// Build Xray routing.rules from .conf [Rule] lines.
    private static func applyConfRulesToXray(_ rootIn: [String: Any], confRules: [ConfRule],
                                             configuration: Configuration) -> [String: Any] {
        var root = rootIn
        var outbounds = (root["outbounds"] as? [[String: Any]]) ?? []
        func ensureTag(protocol proto: String, preferred: String) -> String {
            if let found = outbounds.first(where: {
                (($0["protocol"] as? String)?.lowercased() == proto)
            }), let tag = found["tag"] as? String, !tag.isEmpty {
                return tag
            }
            var tag = preferred
            var n = 2
            while outbounds.contains(where: { ($0["tag"] as? String) == tag }) {
                tag = "\(preferred)-\(n)"; n += 1
            }
            outbounds.append(["tag": tag, "protocol": proto])
            return tag
        }
        let directTag = ensureTag(protocol: "freedom", preferred: "direct")
        let blockTag = ensureTag(protocol: "blackhole", preferred: "block")
        root["outbounds"] = outbounds
        let proxyTag = XrayNodeSelection.validTag(for: configuration.id,
                                                  content: configuration.content) ?? "proxy"
        func outbound(_ policy: String) -> String {
            switch policy.uppercased() {
            case "DIRECT": return directTag
            case "REJECT", "REJECT-DROP": return blockTag
            default: return proxyTag
            }
        }
        var rules: [[String: Any]] = []
        for rule in confRules {
            let out = outbound(rule.policy)
            switch rule.type {
            case "DOMAIN":
                rules.append(["type": "field", "outboundTag": out,
                              "domain": ["full:\(rule.value.lowercased())"]])
            case "DOMAIN-SUFFIX":
                rules.append(["type": "field", "outboundTag": out,
                              "domain": ["domain:\(rule.value.lowercased())"]])
            case "DOMAIN-KEYWORD":
                rules.append(["type": "field", "outboundTag": out,
                              "domain": ["keyword:\(rule.value.lowercased())"]])
            case "IP-CIDR", "IP-CIDR6":
                rules.append(["type": "field", "outboundTag": out, "ip": [rule.value]])
            case "GEOIP":
                rules.append(["type": "field", "outboundTag": out,
                              "ip": ["geoip:\(rule.value.lowercased())"]])
            case "FINAL":
                rules.append(["type": "field", "outboundTag": out, "network": "tcp,udp"])
            default:
                continue
            }
        }
        var routing = (root["routing"] as? [String: Any]) ?? [:]
        routing["rules"] = rules
        root["routing"] = routing
        return root
    }

    /// Replace the top-level rules: block in a mihomo YAML with
    /// the .conf rules (FINAL becomes MATCH; PROXY maps to the
    /// first proxy-group name, since mihomo has no built-in
    /// PROXY group). No group found: leave the config untouched
    /// rather than emit rules pointing nowhere.
    private static func applyConfRulesToMihomo(_ linesIn: [String], conf: RuleConfigFile) -> [String] {
        let confRules = ConfRuleParser.parseRules(conf.content)
        guard !confRules.isEmpty else { return linesIn }
        var groupName: String?
        var inGroups = false
        for line in linesIn {
            if let first = line.first, !first.isWhitespace {
                inGroups = line.hasPrefix("proxy-groups:")
                continue
            }
            if inGroups {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("- name:") {
                    groupName = t.dropFirst("- name:".count)
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    break
                }
            }
        }
        guard let groupName, !groupName.isEmpty else { return linesIn }
        var lines: [String] = []
        var skippingRules = false
        for line in linesIn {
            if let first = line.first, !first.isWhitespace {
                skippingRules = line.hasPrefix("rules:")
                if skippingRules { continue }
            }
            if skippingRules { continue }
            lines.append(line)
        }
        lines.append("rules:")
        for rule in confRules {
            let policy: String
            switch rule.policy.uppercased() {
            case "DIRECT": policy = "DIRECT"
            case "REJECT", "REJECT-DROP": policy = "REJECT"
            default: policy = groupName
            }
            if rule.type == "FINAL" {
                lines.append("  - MATCH,\(policy)")
            } else if ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD",
                       "IP-CIDR", "IP-CIDR6", "GEOIP"].contains(rule.type) {
                lines.append("  - \(rule.type),\(rule.value),\(policy)")
            }
        }
        return lines
    }

    func refreshCoreStatus(retries: Int = 1) {
        queryTunnelMessage(type: "diagnostics", retries: retries) { [weak self] json in
            guard let self else { return }
            let running = json["running"] as? Bool ?? false
            let error = (json["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.coreRunning = running
            if let error, !error.isEmpty {
                self.lastError = error
            } else if running {
                self.lastError = nil
            }
            self.tunnelDiagnostics = TunnelDiagnosticsSnapshot(
                coreRunning: running,
                coreError: error,
                resourcesPath: json["resourcesPath"] as? String,
                resourcesPathError: json["resourcesPathError"] as? String,
                geoNeedsGeoip: json["geoNeedsGeoip"] as? Bool ?? false,
                geoNeedsGeosite: json["geoNeedsGeosite"] as? Bool ?? false,
                geoHasGeoip: json["geoHasGeoip"] as? Bool ?? false,
                geoHasGeosite: json["geoHasGeosite"] as? Bool ?? false,
                geoStripped: json["geoStripped"] as? Bool ?? false,
                sessionSeconds: json["sessionSeconds"] as? Int
            )
        }
    }

    private func ensureManager(configuration: Configuration, content: String) async throws -> NETunnelProviderManager {
        let m = manager ?? NETunnelProviderManager()
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = EVCore.Identifier.networkExtension
        proto.serverAddress = BrandIdentity.displayName
        proto.providerConfiguration = TunnelConfigPayload(
            configContent: content,
            configID: configuration.id.uuidString,
            coreType: configuration.coreType,
            dnsServers: AppState.shared.dnsServers,
            useZashboard: true
        ).asProviderConfiguration
        proto.includeAllNetworks = AppState.shared.tunnelIncludeAllNetworks
        proto.excludeLocalNetworks = !AppState.shared.tunnelIncludeLocalNetworks
        if #available(iOS 16.4, *) {
            proto.excludeCellularServices = !AppState.shared.tunnelIncludeCellularServices
        }
        if #available(iOS 17.0, *) {
            proto.excludeAPNs = !AppState.shared.tunnelIncludeAPNs
        }
        m.protocolConfiguration = proto
        m.localizedDescription = EVCore.Identifier.tunnelDescription
        m.isEnabled = true

        if AppState.shared.alwaysOnEnabled {
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .any
            m.onDemandRules = [rule]
            m.isOnDemandEnabled = true
        } else {
            m.onDemandRules = nil
            m.isOnDemandEnabled = false
        }

        try await m.saveToPreferences()
        try await m.loadFromPreferences()
        manager = m
        return m
    }

    private func disableTunnel() async throws {
        guard let m = manager else { return }
        if m.isOnDemandEnabled {
            m.isOnDemandEnabled = false
            try await m.saveToPreferences()
        }
        m.connection.stopVPNTunnel()
    }

    private func setupStatusObserver() {
        statusObserver = NotificationCenter.default
            .publisher(for: .NEVPNStatusDidChange)
            .compactMap { $0.object as? NEVPNConnection }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connection in
                guard let self else { return }
                guard connection === self.manager?.connection else { return }
                let previous = self.status
                self.status = connection.status
                self.scheduleTransitionTimeout(for: connection.status)
                self.trackConnectFailures(previous: previous, current: connection.status)
                if connection.status == .connected {
                    self.didConnect = true
                    if self.connectedAt == nil { self.connectedAt = Date() }
                    self.refreshCoreStatus(retries: 5)
                    self.refreshTraffic()
                } else {
                    self.coreRunning = false
                    if connection.status == .disconnected || connection.status == .invalid {
                        self.connectedAt = nil
                        self.tunnelTraffic = .unavailable
                        self.lastTrafficAt = nil
                        self.lastTrafficRequestAt = nil
                    }
                    // Do not wipe tunnelDiagnostics / lastError on disconnect — user needs them.
                    if (connection.status == .disconnected || connection.status == .invalid)
                        && self.pendingReconnect {
                        self.pendingReconnect = false
                        if let active = ConfigurationStore.shared.active {
                            Task { await self.setEnabled(true, configuration: active) }
                        }
                    }
                }
            }
    }

    private func trackConnectFailures(previous: NEVPNStatus, current: NEVPNStatus) {
        guard !didConnect,
              previous == .connecting,
              current == .disconnected || current == .disconnecting else { return }

        if let m = manager, m.isOnDemandEnabled {
            Task { try? await self.disableTunnel() }
            if lastError == nil {
                lastError = "Connection failed. On-demand was disabled — re-enable the tunnel to retry."
            }
            return
        }

        captureStartupFailureReason()
    }

    /// startVPNTunnel returns before the extension finishes startTunnel — surface NE logs/errors here.
    private func captureStartupFailureReason() {
        refreshLogs()
        refreshCoreStatus(retries: 3)

        func resolve(from attempt: Int) {
            guard lastError == nil else { return }
            if let coreError = tunnelDiagnostics.coreError, !coreError.isEmpty {
                lastError = coreError
                return
            }
            if let line = tunnelLogs.last(where: { logLineLooksLikeFailure($0) }) {
                lastError = line
                return
            }
            if attempt >= 4 {
                lastError = String(localized: "Connection failed before the tunnel came up. Open Log console in Settings for details.")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                self.refreshLogs()
                self.refreshCoreStatus(retries: 2)
                resolve(from: attempt + 1)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            resolve(from: 0)
        }
    }

    private func logLineLooksLikeFailure(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("failed")
            || lower.contains("missing")
            || lower.contains("error")
            || lower.contains("could not")
    }

    private func scheduleTransitionTimeout(for status: NEVPNStatus) {
        transitionTimeoutTask?.cancel()
        transitionTimeoutTask = nil
        guard status.isTransitioning else { return }
        transitionTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.transitionTimeoutNanos)
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                guard self.status.isTransitioning else { return }
                Task { await self.forceReset() }
            }
        }
    }

    private func forceReset() async {
        pendingReconnect = false
        do {
            try await disableTunnel()
            if lastError == nil {
                lastError = "Tunnel reset after timing out. Open Diagnostics and tap Refresh core status for details."
            }
        } catch {
            lastError = Self.userFacingError(error)
        }
    }

    func refreshLogs() {
        queryTunnelMessage(type: "logs", retries: 3) { [weak self] json in
            guard let self else { return }
            if let lines = json["lines"] as? [String] {
                self.tunnelLogs = lines
            }
        }
    }

    func clearLogs() {
        queryTunnelMessage(type: "clear-logs", retries: 1) { [weak self] _ in
            self?.tunnelLogs = []
            self?.refreshLogs()
        }
    }

    func refreshTraffic() {
        // Home and Dashboard tabs both tick every 2s and TabView keeps
        // both alive: duplicate queries landed <0.2s apart, the second
        // snapshot overwrote the speed with 0 and spammed the provider.
        // Coalesce requests closer than 1.2s.
        let now = Date()
        if let last = lastTrafficRequestAt, now.timeIntervalSince(last) < 1.2 { return }
        lastTrafficRequestAt = now
        queryTunnelMessage(type: "traffic", retries: 1) { [weak self] json in
            guard let self else { return }
            let available = json["available"] as? Bool ?? false
            let up = (json["up"] as? NSNumber)?.int64Value
                ?? (json["up"] as? Int).map(Int64.init)
                ?? 0
            let down = (json["down"] as? NSNumber)?.int64Value
                ?? (json["down"] as? Int).map(Int64.init)
                ?? 0
            let now = Date()
            var upSpeed: Int64 = 0
            var downSpeed: Int64 = 0
            if available, self.tunnelTraffic.available, let last = self.lastTrafficAt {
                let dt = now.timeIntervalSince(last)
                // dt > 5 means the app was backgrounded; averaging over
                // that gap shows a fake near-zero speed. Counter resets
                // (new utun) are clamped by max(0, ...) below.
                if dt > 0.2, dt <= 5, up >= self.tunnelTraffic.up, down >= self.tunnelTraffic.down {
                    upSpeed = Int64(Double(up - self.tunnelTraffic.up) / dt)
                    downSpeed = Int64(Double(down - self.tunnelTraffic.down) / dt)
                }
            }
            // Unavailable must clear the sample clock: keeping it made
            // the first sample after reconnect divide by a stale dt
            // and flash a fake speed spike.
            self.lastTrafficAt = available ? now : nil
            self.tunnelTraffic = TunnelTrafficSnapshot(
                available: available,
                up: up,
                down: down,
                upSpeed: upSpeed,
                downSpeed: downSpeed,
                reason: json["reason"] as? String
            )
        }
    }

    private func queryTunnelMessage(type: String, retries: Int, handler: @escaping ([String: Any]) -> Void) {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        let message: [String: Any] = ["type": type]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }

        func attempt(remaining: Int, delaySeconds: Double) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) {
                do {
                    try session.sendProviderMessage(data) { response in
                        if let response,
                           let json = try? JSONSerialization.jsonObject(with: response) as? [String: Any] {
                            DispatchQueue.main.async { handler(json) }
                            return
                        }
                        if remaining > 1 {
                            attempt(remaining: remaining - 1, delaySeconds: 0.6)
                        }
                    }
                } catch {
                    // Session not ready yet (extension still starting):
                    // previously try? swallowed this and retries never ran.
                    if remaining > 1 {
                        attempt(remaining: remaining - 1, delaySeconds: 0.6)
                    }
                }
            }
        }

        attempt(remaining: max(1, retries), delaySeconds: 0.35)
    }

    private static func userFacingError(_ error: Error) -> String {
        let nsError = error as NSError
        let text = nsError.localizedDescription
        let haystack = "\(nsError.domain) \(text)".lowercased()
        if haystack.contains("neconfiguration")
            || haystack.contains("nevpn")
            || haystack.contains("entitlement")
            || haystack.contains("permission")
            || haystack.contains("not authorized") {
            return "VPN is not available for this install. Resign the full IPA with a provisioning profile that includes Network Extension packet-tunnel, or use a Lite IPA for config browsing."
        }
        return text
    }
}

extension NEVPNStatus {
    var isTransitioning: Bool {
        self == .connecting || self == .disconnecting || self == .reasserting
    }

    var isActive: Bool {
        self == .connected || isTransitioning
    }
}
