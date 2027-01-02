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
    // build29 shim: display/pass-through only. The tunnel always runs
    // the build24 path with the configuration's stored core type.
    @Published private(set) var runtimeCore: CoreType = .singbox
    @Published private(set) var latencyDiagnostic: String = "未测速"
    private var manager: NETunnelProviderManager?
    private var lastTrafficAt: Date?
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

    func noteLatencyDiagnostic(_ text: String) { latencyDiagnostic = text }

    func syncStatusFromSystem() {
        if let manager {
            status = manager.connection.status
        } else {
            Task { await reload() }
        }
    }

    func setEnabled(_ on: Bool, configuration: Configuration?, coreType: CoreType) async {
        // Xray-format JSON runs on either Xray (native) or sing-box
        // (normalizer converts); YAML only on mihomo. Honor the
        // user's kernel choice instead of the stored format tag —
        // picking Xray used to silently run sing-box.
        var effective = configuration?.coreType ?? coreType
        if let configuration, configuration.coreType != .mihomo, coreType != .mihomo {
            effective = coreType
        }
        runtimeCore = effective
        await setEnabled(on, configuration: configuration, coreOverride: effective)
    }

    func setEnabled(_ on: Bool, configuration: Configuration?, coreOverride: CoreType? = nil) async {
        guard let configuration else {
            lastError = "No configuration is active."
            return
        }
        do {
            if on {
                didConnect = false
                coreRunning = false
                lastError = nil
                // Building the effective config parses/serializes
                // the full 51-node profile; never on the main actor
                // (switch tap froze the UI).
                let content = await Task.detached(priority: .userInitiated) { [self] in
                    effectiveContent(for: configuration)
                }.value
                let m = try await ensureManager(configuration: configuration, content: content, coreOverride: coreOverride)
                if (coreOverride ?? configuration.coreType) == .xray || (coreOverride ?? configuration.coreType) == .singbox {
                    let geoDir = EVCore.resourcesURL(for: .xray)
                    Task.detached(priority: .utility) {
                        GeoResourceBootstrap.tryEnsurePresent(forConfig: content, in: geoDir)
                    }
                }
                let payload = TunnelConfigPayload(
                    configContent: content,
                    configID: configuration.id.uuidString,
                    coreType: coreOverride ?? configuration.coreType,
                    dnsServers: AppState.shared.dnsServers,
                    useZashboard: true
                )
                try m.connection.startVPNTunnel(options: payload.asStartOptions)
            } else {
                pendingReconnect = false
                coreRunning = false
                try await disableTunnel()
            }
        } catch {
            lastError = Self.userFacingError(error)
            coreRunning = false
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
        let storedContent = Self.strippingInjectedMeta(configuration.content)
        if configuration.coreType == .mihomo {
            var lines = storedContent.components(separatedBy: .newlines)
            lines.removeAll { $0.hasPrefix("mode:") }
            lines.insert("mode: \(mode.rawValue)", at: 0)
            return lines.joined(separator: "\n")
        }
        var content = XrayNodeSelection.applySelection(to: storedContent, configID: configuration.id)
        if mode != .rule,
           var root = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] {
            root["decoderMode"] = mode.rawValue
            if configuration.coreType == .xray {
                var routing = (root["routing"] as? [String: Any]) ?? [:]
                routing["rules"] = [[
                    "type": "field",
                    "outboundTag": mode == .direct ? "direct" : (XrayNodeSelection.selectedTag(for: configuration.id) ?? "proxy"),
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

    private static func strippingInjectedMeta(_ content: String) -> String {
        let keys = ["decoderSubTitle", "decoderUserInfo", "decoderSelectedTag"]
        guard keys.contains(where: { content.contains($0) }),
              let data = content.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return content
        }
        keys.forEach { root.removeValue(forKey: $0) }
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
              let text = String(data: out, encoding: .utf8) else { return content }
        return text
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

    private func ensureManager(configuration: Configuration, content: String? = nil, coreOverride: CoreType? = nil) async throws -> NETunnelProviderManager {
        let m = manager ?? NETunnelProviderManager()
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = EVCore.Identifier.networkExtension
        proto.serverAddress = BrandIdentity.displayName
        proto.providerConfiguration = TunnelConfigPayload(
            configContent: content ?? effectiveContent(for: configuration),
            configID: configuration.id.uuidString,
            coreType: coreOverride ?? configuration.coreType,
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
        m.connection.stopVPNTunnel()
        if m.isOnDemandEnabled {
            m.isOnDemandEnabled = false
            try? await m.saveToPreferences()
        }
    }

    private func setupStatusObserver() {
        statusObserver = NotificationCenter.default
            .publisher(for: .NEVPNStatusDidChange)
            .compactMap { $0.object as? NEVPNConnection }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connection in
                guard let self else { return }
                // loadFromPreferences swaps the connection object;
                // identity filtering silently dropped .connected.
                let previous = self.status
                self.status = self.manager?.connection.status ?? connection.status
                self.scheduleTransitionTimeout(for: self.status)
                self.trackConnectFailures(previous: previous, current: self.status)
                if self.status == .connected {
                    self.didConnect = true
                    if self.connectedAt == nil { self.connectedAt = Date() }
                    self.refreshCoreStatus(retries: 5)
                    self.refreshTraffic()
                } else {
                    self.coreRunning = false
                    if self.status == .disconnected || self.status == .invalid {
                        self.connectedAt = nil
                        self.tunnelTraffic = .unavailable
                    }
                    // Do not wipe tunnelDiagnostics / lastError on disconnect — user needs them.
                    if (self.status == .disconnected || self.status == .invalid)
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
                if dt > 0.2 {
                    upSpeed = max(0, Int64(Double(up - self.tunnelTraffic.up) / dt))
                    downSpeed = max(0, Int64(Double(down - self.tunnelTraffic.down) / dt))
                }
            }
            if available { self.lastTrafficAt = now }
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
                try? session.sendProviderMessage(data) { response in
                    if let response,
                       let json = try? JSONSerialization.jsonObject(with: response) as? [String: Any] {
                        DispatchQueue.main.async { handler(json) }
                        return
                    }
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
