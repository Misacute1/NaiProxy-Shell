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
import UIKit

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
    /// Core actually handed to the tunnel on the last start. Display
    /// surfaces must use this while connected, not the stored format
    /// of the active profile.
    @Published private(set) var runtimeCore: CoreType = .singbox
    @Published private(set) var connectedAt: Date?
    /// Last latency-test path taken (core delay API vs refused), shown
    /// in Diagnostics so a wrong path is visible, never silent.
    @Published private(set) var latencyDiagnostic: String = "尚未测速"
    private var inFlightQueries: Set<String> = []
    private var foregroundObserver: AnyCancellable?
    private var manager: NETunnelProviderManager?
    private var lastTrafficAt: Date?
    private var statusObserver: AnyCancellable?

    private var didConnect: Bool = false

    private var transitionTimeoutTask: Task<Void, Never>?
    private static let transitionTimeoutNanos: UInt64 = 15 * 1_000_000_000
    /// Incremented on every start/stop request. A slow config build
    /// or preference save from a superseded request must never start
    /// the tunnel after the user already cancelled / toggled back.
    private var operationGeneration = 0

    private init() {
        setupStatusObserver()
        // Returning to the app must re-read the system status: the
        // extension may have connected while we were backgrounded and
        // the notification may have been missed / filtered.
        foregroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncStatusFromSystem() }
        Task { await reload() }
    }

    /// Re-read NEVPNStatus straight from the system manager and apply
    /// it immediately. Connected stops every spinner; this is the
    /// single funnel for notification, foreground and post-start sync.
    func syncStatusFromSystem() {
        guard let m = manager else {
            Task { await reload() }
            return
        }
        applyStatus(m.connection.status)
    }

    private func applyStatus(_ newStatus: NEVPNStatus) {
        let previous = status
        if status != newStatus { status = newStatus }
        scheduleTransitionTimeout(for: newStatus)
        trackConnectFailures(previous: previous, current: newStatus)
        if newStatus == .connected {
            didConnect = true
            if connectedAt == nil { connectedAt = Date() }
            refreshCoreStatus(retries: 3)
        } else {
            coreRunning = false
            if newStatus == .disconnected || newStatus == .invalid {
                connectedAt = nil
                tunnelTraffic = .unavailable
            }
            if (newStatus == .disconnected || newStatus == .invalid) && pendingReconnect {
                pendingReconnect = false
                if let active = ConfigurationStore.shared.active {
                    Task { await self.setEnabled(true, configuration: active) }
                }
            }
        }
    }

    func noteLatencyDiagnostic(_ text: String) {
        latencyDiagnostic = text
    }

    func reload() async {
        // loadAllFromPreferences can hang on a wedged NE daemon; the
        // switch stayed grey/disabled forever because isReady only
        // flipped after it returned. Race it with a timeout and mark
        // ready either way — ensureManager re-saves before any start.
        let managers = await Self.withTimeout(seconds: 5) {
            try? await NETunnelProviderManager.loadAllFromPreferences()
        } ?? nil
        await MainActor.run {
            if let managers {
                let m = managers.first(where: {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == EVCore.Identifier.networkExtension
                }) ?? managers.first ?? NETunnelProviderManager()
                self.manager = m
                self.status = m.connection.status
                if m.connection.status == .connected {
                    self.didConnect = true
                    if self.connectedAt == nil { self.connectedAt = Date() }
                }
            } else if self.manager == nil {
                self.manager = NETunnelProviderManager()
            }
            self.isReady = true
        }
        if status == .connected {
            refreshCoreStatus(retries: 3)
        }
    }

    /// Runs an async operation with a hard timeout. The underlying
    /// NE call may still finish later; callers guard with
    /// operationGeneration so a late completion cannot take effect.
    @_optimize(none)
    private static func withTimeout<T>(seconds: Double, operation: @escaping () async -> T?) async -> T? {
        // NOT a task group: a task group waits for every child even
        // after cancelAll(), and NE preference calls ignore
        // cancellation — the old "timeout" therefore hung forever,
        // the switch task never finished and the spinner never
        // stopped. Race two unstructured tasks through a one-shot
        // continuation instead; the loser finishes whenever it likes.
        await withCheckedContinuation { continuation in
            let box = TimeoutResumeBox(continuation)
            Task { box.resume(await operation()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                box.resume(nil)
            }
        }
    }

    func setEnabled(_ on: Bool, configuration: Configuration?, coreType: CoreType? = nil) async {
        guard let configuration else {
            await MainActor.run { lastError = "No configuration is active." }
            return
        }
        // Runtime core is the user's explicit choice. The profile's
        // stored coreType is only its import format and must never
        // override that choice (the build25 "picked Xray, ran sing-box" bug).
        let runtime = coreType ?? ConfigurationStore.shared.selectedCore
        operationGeneration += 1
        let generation = operationGeneration
        do {
            if on {
                await MainActor.run {
                    didConnect = false
                    coreRunning = false
                    lastError = nil
                    runtimeCore = runtime
                }
                // Config generation (JSON/YAML conversion for 51 nodes)
                // runs detached, never on the main thread, and the
                // switch stays responsive while it builds.
                let contentSnapshot = configuration.content
                let configID = configuration.id
                let mode = ProxyModeStore.shared.mode
                let selectedTag = XrayNodeSelection.selectedTag(for: configID)
                let content = try await Task.detached(priority: .userInitiated) {
                    try CoreConfigBuilder.build(
                        content: contentSnapshot,
                        coreType: runtime,
                        mode: mode,
                        selectedTag: selectedTag
                    )
                }.value
                guard generation == operationGeneration, !Task.isCancelled else {
                    // Superseded / cancelled while building: roll back.
                    try? await disableTunnel()
                    return
                }
                let m = try await ensureManager(configuration: configuration, coreType: runtime, content: content)
                guard generation == operationGeneration, !Task.isCancelled else {
                    try? await disableTunnel()
                    return
                }
                if runtime == .xray || runtime == .singbox {
                    let geoDir = EVCore.resourcesURL(for: .xray)
                    Task.detached(priority: .utility) {
                        GeoResourceBootstrap.tryEnsurePresent(forConfig: content, in: geoDir)
                    }
                }
                let payload = TunnelConfigPayload(
                    configContent: content,
                    configID: configuration.id.uuidString,
                    coreType: runtime,
                    dnsServers: AppState.shared.dnsServers,
                    useZashboard: true
                )
                try m.connection.startVPNTunnel(options: payload.asStartOptions)
                // If the extension never reports a status change, the
                // transition timeout still forces a reset; schedule it
                // here too in case no NEVPNStatusDidChange arrives.
                await MainActor.run { scheduleTransitionTimeout(for: .connecting) }
            } else {
                await MainActor.run {
                    pendingReconnect = false
                    coreRunning = false
                }
                try await disableTunnel()
            }
        } catch {
            await MainActor.run {
                lastError = Self.userFacingError(error)
                coreRunning = false
            }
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

    func waitForTerminalStatus(timeoutSeconds: Double = 8) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while status.isTransitioning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Builds the exact config handed to the tunnel for the chosen
    /// runtime core. Global mode's final exit is the selected node,
    /// rule mode defaults to it, direct mode exits direct. Throws a
    /// user-facing error instead of silently switching cores when the
    /// selected node cannot run on the chosen core.
    func effectiveContent(for configuration: Configuration, coreType: CoreType) throws -> String {
        let mode = ProxyModeStore.shared.mode
        let selectedTag = XrayNodeSelection.selectedTag(for: configuration.id)
        return try CoreConfigBuilder.build(
            content: configuration.content,
            coreType: coreType,
            mode: mode,
            selectedTag: selectedTag
        )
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

    private func ensureManager(configuration: Configuration, coreType: CoreType, content: String) async throws -> NETunnelProviderManager {
        let m = manager ?? NETunnelProviderManager()
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = EVCore.Identifier.networkExtension
        proto.serverAddress = BrandIdentity.displayName
        proto.providerConfiguration = TunnelConfigPayload(
            configContent: content,
            configID: configuration.id.uuidString,
            coreType: coreType,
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

        // Preference save/load can hang waiting on the NE daemon or a
        // permission prompt. Bound both: a save timeout aborts the
        // start with a visible error; a load timeout after a good
        // save must not block starting with the in-memory manager.
        let saved = await Self.withTimeout(seconds: 8) { () -> Bool? in
            do { try await m.saveToPreferences(); return true } catch { return nil }
        }
        guard saved == true else {
            throw NSError(domain: "DecoderSec", code: -30, userInfo: [
                NSLocalizedDescriptionKey: "保存 VPN 配置超时，请再点一次开关重试",
            ])
        }
        _ = await Self.withTimeout(seconds: 5) { () -> Bool? in
            do { try await m.loadFromPreferences(); return true } catch { return nil }
        }
        await MainActor.run { manager = m }
        return m
    }

    private func disableTunnel() async throws {
        guard let m = manager else { return }
        // Stop first: the old order awaited saveToPreferences before
        // stopping, so a hung save left the tunnel up and the switch
        // unresponsive.
        m.connection.stopVPNTunnel()
        if m.isOnDemandEnabled {
            m.isOnDemandEnabled = false
            _ = await Self.withTimeout(seconds: 5) { () -> Bool? in
                do { try await m.saveToPreferences(); return true } catch { return nil }
            }
        }
    }

    private func setupStatusObserver() {
        statusObserver = NotificationCenter.default
            .publisher(for: .NEVPNStatusDidChange)
            .compactMap { $0.object as? NEVPNConnection }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // Do NOT identity-filter on the connection object:
                // after loadFromPreferences the manager hands out a
                // different NEVPNConnection instance, so the old
                // `===` guard silently dropped the .connected
                // notification and the UI spun forever while the
                // system VPN page already showed connected.
                self.syncStatusFromSystem()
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
        // One in-flight query per type: the 1s dashboard tick plus
        // status callbacks used to stack provider messages whose
        // replies then churned @Published state on the main thread.
        guard !inFlightQueries.contains(type) else { return }
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        inFlightQueries.insert(type)
        let message: [String: Any] = ["type": type]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }

        func attempt(remaining: Int, delaySeconds: Double) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) {
                do {
                    try session.sendProviderMessage(data) { [weak self] response in
                        if let response,
                           let json = try? JSONSerialization.jsonObject(with: response) as? [String: Any] {
                            DispatchQueue.main.async {
                                self?.inFlightQueries.remove(type)
                                handler(json)
                            }
                            return
                        }
                        if remaining > 1 {
                            attempt(remaining: remaining - 1, delaySeconds: 0.6)
                        } else {
                            DispatchQueue.main.async { self?.inFlightQueries.remove(type) }
                        }
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in self?.inFlightQueries.remove(type) }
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

/// One-shot resume for the timeout race; the losing task's late
/// result is dropped instead of double-resuming the continuation.
private final class TimeoutResumeBox<T> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
    func resume(_ value: T?) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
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

// MARK: - Runtime core config builder
//
// A stored profile is only a node source. This builder renders it for
// the core the user actually picked, so Xray/sing-box/mihomo selection
// is real and the selected node is the final exit in global mode.

enum CoreConfigBuilder {
    static func build(content: String, coreType: CoreType, mode: ProxyMode, selectedTag: String?) throws -> String {
        if coreType == .mihomo {
            if jsonRoot(content) == nil, content.contains("proxies:") {
                return try mihomoYAMLFromYAML(content, mode: mode, selectedTag: selectedTag)
            }
            if let original = jsonRoot(content), isSingNative(original) {
                try validateSelected(root: original, coreType: coreType, selectedTag: selectedTag)
            }
            let root = try xrayRoot(from: content)
            return try mihomoYAML(from: root, mode: mode, selectedTag: selectedTag)
        }
        // Native sing-box JSON stays native for sing-box.
        if coreType == .singbox, let root = jsonRoot(content), isSingNative(root) {
            var copy = root
            copy["decoderMode"] = mode.rawValue
            if let selectedTag { copy["decoderSelectedTag"] = selectedTag }
            try validateSelected(root: copy, coreType: coreType, selectedTag: selectedTag)
            return try serialize(copy)
        }
        if let original = jsonRoot(content), isSingNative(original) {
            try validateSelected(root: original, coreType: coreType, selectedTag: selectedTag)
        }
        var root = try xrayRoot(from: content)
        try validateSelected(root: root, coreType: coreType, selectedTag: selectedTag)
        let selected = selectedOutbound(root: root, selectedTag: selectedTag)
        let tag = (selected?["tag"] as? String) ?? "proxy"
        root["decoderMode"] = mode.rawValue
        root["decoderSelectedTag"] = tag
        var routing = (root["routing"] as? [String: Any]) ?? [:]
        switch mode {
        case .global:
            routing["rules"] = [[
                "type": "field", "outboundTag": tag, "network": "tcp,udp",
            ]]
        case .direct:
            routing["rules"] = [[
                "type": "field", "outboundTag": "direct", "network": "tcp,udp",
            ]]
        case .rule:
            var rules = (routing["rules"] as? [[String: Any]]) ?? []
            // Keep split rules, drop stale catch-alls, default to selected.
            let proxyTags = Set(proxyOutbounds(root).compactMap { $0["tag"] as? String })
            rules.removeAll { rule in
                guard let outbound = rule["outboundTag"] as? String,
                      outbound == "proxy" || proxyTags.contains(outbound) else { return false }
                let selectors = ["domain", "ip", "port", "sourcePort", "protocol", "inboundTag", "user", "process"]
                return !selectors.contains { rule[$0] != nil }
            }
            if !rules.contains(where: { ($0["ip"] as? [String])?.contains("geoip:private") == true }) {
                rules.insert(["type": "field", "ip": ["geoip:private"], "outboundTag": "direct"], at: 0)
            }
            rules.append(["type": "field", "outboundTag": tag, "network": "tcp,udp"])
            routing["rules"] = rules
        }
        if routing["domainStrategy"] == nil { routing["domainStrategy"] = "IPIfNonMatch" }
        root["routing"] = routing
        return try serialize(root)
    }

    // MARK: Validation

    private static func validateSelected(root: [String: Any], coreType: CoreType, selectedTag: String?) throws {
        guard let selected = selectedOutbound(root: root, selectedTag: selectedTag) else {
            throw failure("当前配置里没有可用节点")
        }
        let proto = ((selected["protocol"] as? String) ?? (selected["type"] as? String) ?? "").lowercased()
        let stream = (selected["streamSettings"] as? [String: Any]) ?? [:]
        let transport = ((stream["network"] as? String)
            ?? ((selected["transport"] as? [String: Any])?["type"] as? String)
            ?? "tcp").lowercased()
        let unsupported: Bool
        switch coreType {
        case .xray:
            unsupported = ["tuic", "anytls", "hysteria", "hysteria2", "hy2", "naive", "snell", "shadowtls", "ssh", "wireguard"].contains(proto)
        case .singbox:
            unsupported = ["xhttp", "splithttp", "kcp", "mkcp", "quic", "domainsocket"].contains(transport)
        case .mihomo:
            unsupported = ["kcp", "mkcp", "quic", "domainsocket"].contains(transport)
                || ["anytls", "naive", "snell", "shadowtls", "ssh", "wireguard", "tuic"].contains(proto)
        }
        if unsupported {
            throw failure("当前节点（\(proto)/\(transport)）不支持 \(coreType.displayName) 内核，请换节点或换内核")
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "DecoderSec", code: -20, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: Root conversion

    private static func jsonRoot(_ content: String) -> [String: Any]? {
        guard let data = content.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func isSingNative(_ root: [String: Any]) -> Bool {
        let outbounds = (root["outbounds"] as? [[String: Any]]) ?? []
        return !outbounds.isEmpty && outbounds.allSatisfy { $0["protocol"] == nil }
    }

    private static func xrayRoot(from content: String) throws -> [String: Any] {
        if let root = jsonRoot(content) {
            if isSingNative(root) { return singNativeToXray(root) }
            return root
        }
        if content.contains("proxies:") {
            let proxies = parseYAMLProxies(content)
            guard !proxies.isEmpty else { throw failure("Clash YAML 里没有可解析的节点") }
            var outbounds: [[String: Any]] = []
            for (index, proxy) in proxies.enumerated() {
                if var ob = yamlProxyToXray(proxy) {
                    ob["tag"] = index == 0 ? "proxy" : "proxy-\(index)"
                    ob["remark"] = proxy["name"] ?? ob["tag"]
                    outbounds.append(ob)
                }
            }
            guard !outbounds.isEmpty else { throw failure("Clash YAML 节点协议暂不支持转换") }
            outbounds.append(["tag": "direct", "protocol": "freedom"])
            outbounds.append(["tag": "block", "protocol": "blackhole"])
            return [
                "log": ["loglevel": "warning"],
                "inbounds": [],
                "outbounds": outbounds,
                "routing": ["domainStrategy": "IPIfNonMatch", "rules": [[
                    "type": "field", "outboundTag": "proxy", "network": "tcp,udp",
                ]]],
            ]
        }
        throw failure("配置格式无法识别")
    }

    private static func proxyOutbounds(_ root: [String: Any]) -> [[String: Any]] {
        ((root["outbounds"] as? [[String: Any]]) ?? []).filter { ob in
            let proto = ((ob["protocol"] as? String) ?? (ob["type"] as? String) ?? "").lowercased()
            let tag = ((ob["tag"] as? String) ?? "").lowercased()
            return !["freedom", "blackhole", "direct", "block", "dns", "selector", "urltest"].contains(proto)
                && !["direct", "block", "dns-out", "dns_out", "proxy-select"].contains(tag)
        }
    }

    private static func selectedOutbound(root: [String: Any], selectedTag: String?) -> [String: Any]? {
        let proxies = proxyOutbounds(root)
        if let selectedTag, let hit = proxies.first(where: { ($0["tag"] as? String) == selectedTag }) {
            return hit
        }
        // YAML-sourced configs select by node name.
        if let selectedTag, let hit = proxies.first(where: { ($0["remark"] as? String) == selectedTag }) {
            return hit
        }
        return proxies.first
    }

    private static func serialize(_ root: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        guard let out = String(data: data, encoding: .utf8) else { throw failure("配置生成失败") }
        return out
    }

    // MARK: sing-box native -> Xray

    private static func singNativeToXray(_ root: [String: Any]) -> [String: Any] {
        var outbounds: [[String: Any]] = []
        for ob in proxyOutbounds(root) {
            let type = ((ob["type"] as? String) ?? "").lowercased()
            let tag = (ob["tag"] as? String) ?? type
            let server = (ob["server"] as? String) ?? ""
            let port = intVal(ob["server_port"]) ?? 443
            var stream: [String: Any] = ["network": "tcp", "security": "none"]
            if let transport = ob["transport"] as? [String: Any] {
                let t = ((transport["type"] as? String) ?? "tcp").lowercased()
                stream["network"] = t
                switch t {
                case "ws":
                    stream["wsSettings"] = [
                        "path": transport["path"] as? String ?? "/",
                        "headers": transport["headers"] as? [String: Any] ?? ["Host": server],
                    ]
                case "grpc":
                    stream["grpcSettings"] = ["serviceName": transport["service_name"] as? String ?? ""]
                case "http":
                    stream["httpSettings"] = [
                        "path": transport["path"] as? String ?? "/",
                        "host": transport["host"] as? [String] ?? [server],
                    ]
                case "httpupgrade":
                    stream["httpupgradeSettings"] = [
                        "path": transport["path"] as? String ?? "/",
                        "host": transport["host"] as? String ?? server,
                    ]
                default: break
                }
            }
            if let tls = ob["tls"] as? [String: Any], (tls["enabled"] as? Bool) == true {
                if let reality = tls["reality"] as? [String: Any], (reality["enabled"] as? Bool) == true {
                    stream["security"] = "reality"
                    stream["realitySettings"] = [
                        "serverName": tls["server_name"] as? String ?? "",
                        "fingerprint": ((tls["utls"] as? [String: Any])?["fingerprint"] as? String) ?? "chrome",
                        "publicKey": reality["public_key"] as? String ?? "",
                        "shortId": reality["short_id"] as? String ?? "",
                    ]
                } else {
                    stream["security"] = "tls"
                    stream["tlsSettings"] = [
                        "serverName": tls["server_name"] as? String ?? server,
                        "allowInsecure": (tls["insecure"] as? Bool) ?? false,
                    ]
                }
            }
            var converted: [String: Any] = ["tag": tag, "remark": tag, "streamSettings": stream]
            switch type {
            case "vless", "vmess":
                converted["protocol"] = type
                var user: [String: Any] = ["id": ob["uuid"] as? String ?? ""]
                if type == "vless" {
                    user["encryption"] = "none"
                    if let flow = ob["flow"] as? String { user["flow"] = flow }
                    if let pe = ob["packet_encoding"] as? String { user["packetEncoding"] = pe }
                } else {
                    user["alterId"] = intVal(ob["alter_id"]) ?? 0
                    user["security"] = ob["security"] as? String ?? "auto"
                }
                converted["settings"] = ["vnext": [[
                    "address": server, "port": port, "users": [user],
                ]]]
            case "trojan", "shadowsocks", "socks":
                converted["protocol"] = type
                var serverDict: [String: Any] = ["address": server, "port": port]
                if type == "shadowsocks" {
                    serverDict["method"] = ob["method"] as? String ?? ""
                    serverDict["password"] = ob["password"] as? String ?? ""
                } else if type == "socks" {
                    if let u = ob["username"] as? String {
                        serverDict["users"] = [["user": u, "pass": ob["password"] as? String ?? ""]]
                    }
                } else {
                    serverDict["password"] = ob["password"] as? String ?? ""
                }
                converted["settings"] = ["servers": [serverDict]]
            default:
                continue
            }
            outbounds.append(converted)
        }
        outbounds.append(["tag": "direct", "protocol": "freedom"])
        outbounds.append(["tag": "block", "protocol": "blackhole"])
        return [
            "log": ["loglevel": "warning"],
            "inbounds": [],
            "outbounds": outbounds,
            "routing": ["domainStrategy": "IPIfNonMatch", "rules": [[
                "type": "field", "outboundTag": (outbounds.first?["tag"] as? String) ?? "proxy",
                "network": "tcp,udp",
            ]]],
        ]
    }

    // MARK: Mihomo YAML generation

    private static func mihomoYAML(from root: [String: Any], mode: ProxyMode, selectedTag: String?) throws -> String {
        let proxies = proxyOutbounds(root)
        guard !proxies.isEmpty else { throw failure("当前配置里没有可用节点") }
        try validateSelected(root: root, coreType: .mihomo, selectedTag: selectedTag)
        var names: [String] = []
        var lines: [String] = []
        var selectedName: String?
        let selected = selectedOutbound(root: root, selectedTag: selectedTag)
        for ob in proxies {
            var name = ((ob["remark"] as? String) ?? (ob["tag"] as? String) ?? "node")
                .trimmingCharacters(in: .whitespaces)
            if name.isEmpty { name = (ob["tag"] as? String) ?? "node" }
            var unique = name
            var n = 2
            while names.contains(unique) { unique = "\(name)-\(n)"; n += 1 }
            name = unique
            names.append(name)
            if (ob["tag"] as? String) == (selected?["tag"] as? String) { selectedName = name }
            lines.append(contentsOf: yamlLines(for: ob, name: name))
        }
        let ordered = ([selectedName].compactMap { $0 } + names.filter { $0 != selectedName })
        var out: [String] = [
            "mode: rule",
            "log-level: warning",
            "ipv6: true",
            "dns:",
            "  enable: true",
            "  enhanced-mode: fake-ip",
            "  fake-ip-range: 198.18.0.1/16",
            "  nameserver:",
            "    - 223.5.5.5",
            "  fallback:",
            "    - https://8.8.8.8/dns-query",
            "  proxy-server-nameserver:",
            "    - 223.5.5.5",
            "proxies:",
        ]
        out.append(contentsOf: lines)
        out.append("proxy-groups:")
        out.append("  - name: Proxy")
        out.append("    type: select")
        out.append("    proxies:")
        for name in ordered { out.append("      - \(yamlScalar(name))") }
        out.append("rules:")
        switch mode {
        case .direct:
            out.append("  - MATCH,DIRECT")
        case .global:
            out.append("  - MATCH,Proxy")
        case .rule:
            out.append("  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve")
            out.append("  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve")
            out.append("  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve")
            out.append("  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve")
            out.append("  - DOMAIN-SUFFIX,cn,DIRECT")
            out.append("  - MATCH,Proxy")
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// Render a Clash YAML source for mihomo without round-tripping
    /// through Xray JSON, so ssr/anytls/hysteria2 proxies survive.
    private static func mihomoYAMLFromYAML(_ content: String, mode: ProxyMode, selectedTag: String?) throws -> String {
        let proxies = parseYAMLProxies(content)
        let names = proxies.compactMap { $0["name"] }.filter { !$0.isEmpty }
        guard !names.isEmpty else { throw failure("Clash YAML 里没有可解析的节点") }
        let selectedName = selectedTag.flatMap { tag in names.first(where: { $0 == tag }) } ?? names.first
        let ordered = ([selectedName].compactMap { $0 } + names.filter { $0 != selectedName })

        var block: [String] = []
        var inProxies = false
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.replacingOccurrences(of: "\r", with: "")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "proxies:" {
                inProxies = true
                block.append("proxies:")
                continue
            }
            if inProxies {
                if !line.hasPrefix(" "), !line.hasPrefix("\t"), !trimmed.isEmpty, trimmed.contains(":") {
                    break
                }
                block.append(line)
            }
        }
        guard block.count > 1 else { throw failure("Clash YAML 里没有可解析的节点") }

        var out: [String] = [
            "mode: rule",
            "log-level: warning",
            "ipv6: true",
            "dns:",
            "  enable: true",
            "  enhanced-mode: fake-ip",
            "  fake-ip-range: 198.18.0.1/16",
            "  nameserver:",
            "    - 223.5.5.5",
            "  fallback:",
            "    - https://8.8.8.8/dns-query",
            "  proxy-server-nameserver:",
            "    - 223.5.5.5",
        ]
        out.append(contentsOf: block)
        out.append("proxy-groups:")
        out.append("  - name: Proxy")
        out.append("    type: select")
        out.append("    proxies:")
        for name in ordered { out.append("      - \(yamlScalar(name))") }
        out.append("rules:")
        switch mode {
        case .direct:
            out.append("  - MATCH,DIRECT")
        case .global:
            out.append("  - MATCH,Proxy")
        case .rule:
            out.append("  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve")
            out.append("  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve")
            out.append("  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve")
            out.append("  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve")
            out.append("  - DOMAIN-SUFFIX,cn,DIRECT")
            out.append("  - MATCH,Proxy")
        }
        return out.joined(separator: "\n") + "\n"
    }

    private static func yamlLines(for ob: [String: Any], name: String) -> [String] {
        let proto = ((ob["protocol"] as? String) ?? "").lowercased()
        let settings = (ob["settings"] as? [String: Any]) ?? [:]
        let stream = (ob["streamSettings"] as? [String: Any]) ?? [:]
        let vnext = (settings["vnext"] as? [[String: Any]])?.first
        let serverDict = (settings["servers"] as? [[String: Any]])?.first
        let server = (vnext?["address"] as? String) ?? (serverDict?["address"] as? String) ?? ""
        let port = intVal(vnext?["port"]) ?? intVal(serverDict?["port"]) ?? 443
        var lines = [
            "  - name: \(yamlScalar(name))",
            "    type: \(proto == "shadowsocks" ? "ss" : proto)",
            "    server: \(yamlScalar(server))",
            "    port: \(port)",
            "    udp: true",
        ]
        let user = (vnext?["users"] as? [[String: Any]])?.first
        switch proto {
        case "vless", "vmess":
            lines.append("    uuid: \(yamlScalar(user?["id"] as? String ?? ""))")
            if proto == "vmess" {
                lines.append("    alterId: \(intVal(user?["alterId"]) ?? 0)")
                lines.append("    cipher: \(yamlScalar(user?["security"] as? String ?? "auto"))")
            } else {
                if let flow = user?["flow"] as? String, !flow.isEmpty {
                    lines.append("    flow: \(yamlScalar(flow))")
                }
                if let pe = user?["packetEncoding"] as? String, !pe.isEmpty {
                    lines.append("    packet-encoding: \(yamlScalar(pe))")
                }
            }
        case "trojan", "hysteria2":
            lines.append("    password: \(yamlScalar(serverDict?["password"] as? String ?? ""))")
        case "shadowsocks":
            lines.append("    cipher: \(yamlScalar(serverDict?["method"] as? String ?? ""))")
            lines.append("    password: \(yamlScalar(serverDict?["password"] as? String ?? ""))")
        case "socks":
            if let u = (serverDict?["users"] as? [[String: Any]])?.first {
                lines.append("    username: \(yamlScalar(u["user"] as? String ?? ""))")
                lines.append("    password: \(yamlScalar(u["pass"] as? String ?? ""))")
            }
        default:
            break
        }
        let network = ((stream["network"] as? String) ?? "tcp").lowercased()
        let security = ((stream["security"] as? String) ?? "none").lowercased()
        if security == "tls" || security == "reality" {
            let tls = (stream["tlsSettings"] as? [String: Any]) ?? [:]
            let reality = (stream["realitySettings"] as? [String: Any]) ?? [:]
            lines.append("    tls: true")
            let sni = (tls["serverName"] as? String) ?? (reality["serverName"] as? String) ?? ""
            if !sni.isEmpty { lines.append("    servername: \(yamlScalar(sni))") }
            if (tls["allowInsecure"] as? Bool) == true {
                lines.append("    skip-cert-verify: true")
            }
            let fp = (tls["fingerprint"] as? String) ?? (reality["fingerprint"] as? String) ?? ""
            if !fp.isEmpty { lines.append("    client-fingerprint: \(yamlScalar(fp))") }
            if security == "reality" {
                lines.append("    reality-opts:")
                lines.append("      public-key: \(yamlScalar(reality["publicKey"] as? String ?? ""))")
                lines.append("      short-id: \(yamlScalar(reality["shortId"] as? String ?? ""))")
            }
        }
        switch network {
        case "ws":
            let ws = (stream["wsSettings"] as? [String: Any]) ?? [:]
            let headers = (ws["headers"] as? [String: Any]) ?? [:]
            lines.append("    network: ws")
            lines.append("    ws-opts:")
            lines.append("      path: \(yamlScalar(ws["path"] as? String ?? "/"))")
            if let host = (headers["Host"] as? String) ?? (headers["host"] as? String) {
                lines.append("      headers:")
                lines.append("        Host: \(yamlScalar(host))")
            }
        case "grpc":
            let grpc = (stream["grpcSettings"] as? [String: Any]) ?? [:]
            lines.append("    network: grpc")
            lines.append("    grpc-opts:")
            lines.append("      grpc-service-name: \(yamlScalar(grpc["serviceName"] as? String ?? ""))")
        case "http", "h2":
            let http = (stream["httpSettings"] as? [String: Any]) ?? [:]
            lines.append("    network: h2")
            lines.append("    h2-opts:")
            lines.append("      path: \(yamlScalar(http["path"] as? String ?? "/"))")
            if let hosts = http["host"] as? [String], let host = hosts.first {
                lines.append("      host:")
                lines.append("        - \(yamlScalar(host))")
            }
        case "httpupgrade":
            let hu = (stream["httpupgradeSettings"] as? [String: Any]) ?? [:]
            lines.append("    network: ws")
            lines.append("    ws-opts:")
            lines.append("      path: \(yamlScalar(hu["path"] as? String ?? "/"))")
            lines.append("      headers:")
            lines.append("        Host: \(yamlScalar(hu["host"] as? String ?? server))")
            lines.append("      v2ray-http-upgrade: true")
        case "xhttp", "splithttp":
            let xh = (stream["xhttpSettings"] as? [String: Any]) ?? [:]
            lines.append("    network: xhttp")
            lines.append("    xhttp-opts:")
            lines.append("      path: \(yamlScalar(xh["path"] as? String ?? "/"))")
            lines.append("      host: \(yamlScalar(xh["host"] as? String ?? server))")
            if let mode = xh["mode"] as? String, !mode.isEmpty {
                lines.append("      mode: \(yamlScalar(mode))")
            }
        default:
            break
        }
        return lines
    }

    private static func yamlScalar(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    // MARK: YAML proxies -> Xray

    private static func parseYAMLProxies(_ content: String) -> [[String: String]] {
        var proxies: [[String: String]] = []
        var inProxies = false
        var current: [String: String] = [:]
        var section = ""
        func flush() {
            if current["name"] != nil { proxies.append(current) }
            current = [:]
            section = ""
        }
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.replacingOccurrences(of: "\r", with: "")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            if indent == 0 {
                if trimmed == "proxies:" { inProxies = true; continue }
                if inProxies { flush(); inProxies = false }
                continue
            }
            guard inProxies else { continue }
            if trimmed.hasPrefix("- ") || trimmed == "-" {
                // List items under h2-opts host: are values, not proxies.
                if section == "h2-opts.host" {
                    current["h2-host"] = unquote(String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                    continue
                }
                flush()
                let rest = String(trimmed.dropFirst(trimmed.hasPrefix("- ") ? 2 : 1))
                    .trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("{"), rest.hasSuffix("}") {
                    for pair in rest.dropFirst().dropLast().split(separator: ",") {
                        let kv = pair.split(separator: ":", maxSplits: 1)
                        if kv.count == 2 {
                            current[kv[0].trimmingCharacters(in: .whitespaces)] =
                                unquote(kv[1].trimmingCharacters(in: .whitespaces))
                        }
                    }
                    flush()
                } else if !rest.isEmpty {
                    addField(rest, section: "", into: &current)
                }
                continue
            }
            let kv = trimmed.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespaces)
            let value = kv[1].trimmingCharacters(in: .whitespaces)
            if value.isEmpty, ["ws-opts", "grpc-opts", "h2-opts", "reality-opts", "xhttp-opts"].contains(key) {
                section = key
                continue
            }
            if value.isEmpty, key == "headers" {
                section = "ws-opts.headers"
                continue
            }
            if value.isEmpty, key == "host", section == "h2-opts" {
                section = "h2-opts.host"
                continue
            }
            if indent <= 4 { section = "" }
            addField(trimmed, section: section, into: &current)
        }
        if inProxies { flush() }
        return proxies
    }

    private static func addField(_ text: String, section: String, into dict: inout [String: String]) {
        let kv = text.split(separator: ":", maxSplits: 1)
        guard kv.count == 2 else { return }
        let key = kv[0].trimmingCharacters(in: .whitespaces)
        let value = unquote(kv[1].trimmingCharacters(in: .whitespaces))
        let fullKey = section.isEmpty ? key : "\(section).\(key)"
        dict[fullKey] = value
    }

    private static func unquote(_ value: String) -> String {
        var v = value
        if v.count >= 2,
           (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
            v = String(v.dropFirst().dropLast())
        }
        return v
    }

    private static func yamlProxyToXray(_ p: [String: String]) -> [String: Any]? {
        let rawType = (p["type"] ?? "").lowercased()
        let proto: String
        switch rawType {
        case "ss": proto = "shadowsocks"
        case "socks5": proto = "socks"
        case "vless", "vmess", "trojan", "shadowsocks", "socks", "hysteria2": proto = rawType
        default: return nil
        }
        let server = p["server"] ?? ""
        let port = Int(p["port"] ?? "") ?? 443
        var stream: [String: Any] = ["network": "tcp", "security": "none"]
        let network = (p["network"] ?? "tcp").lowercased()
        stream["network"] = network
        switch network {
        case "ws":
            stream["wsSettings"] = [
                "path": p["ws-opts.path"] ?? "/",
                "headers": ["Host": p["ws-opts.headers.Host"] ?? p["ws-opts.headers.host"] ?? server],
            ]
        case "grpc":
            stream["grpcSettings"] = ["serviceName": p["grpc-opts.grpc-service-name"] ?? ""]
        case "h2", "http":
            stream["network"] = "http"
            stream["httpSettings"] = [
                "path": p["h2-opts.path"] ?? "/",
                "host": [p["h2-host"] ?? p["servername"] ?? server],
            ]
        case "xhttp":
            stream["xhttpSettings"] = [
                "path": p["xhttp-opts.path"] ?? "/",
                "host": p["xhttp-opts.host"] ?? server,
                "mode": p["xhttp-opts.mode"] ?? "auto",
            ]
        default:
            break
        }
        if p["reality-opts.public-key"] != nil {
            stream["security"] = "reality"
            stream["realitySettings"] = [
                "serverName": p["servername"] ?? p["sni"] ?? "",
                "fingerprint": p["client-fingerprint"] ?? "chrome",
                "publicKey": p["reality-opts.public-key"] ?? "",
                "shortId": p["reality-opts.short-id"] ?? "",
            ]
        } else if p["tls"] == "true" || proto == "trojan" || proto == "hysteria2" {
            stream["security"] = "tls"
            stream["tlsSettings"] = [
                "serverName": p["servername"] ?? p["sni"] ?? server,
                "allowInsecure": p["skip-cert-verify"] == "true",
                "fingerprint": p["client-fingerprint"] ?? "chrome",
            ]
        }
        var ob: [String: Any] = ["protocol": proto, "streamSettings": stream]
        switch proto {
        case "vless", "vmess":
            var user: [String: Any] = ["id": p["uuid"] ?? ""]
            if proto == "vless" {
                user["encryption"] = "none"
                if let flow = p["flow"] { user["flow"] = flow }
                if let pe = p["packet-encoding"] { user["packetEncoding"] = pe }
            } else {
                user["alterId"] = Int(p["alterId"] ?? "") ?? 0
                user["security"] = p["cipher"] ?? "auto"
            }
            ob["settings"] = ["vnext": [[
                "address": server, "port": port, "users": [user],
            ]]]
        case "trojan", "hysteria2":
            ob["settings"] = ["servers": [[
                "address": server, "port": port, "password": p["password"] ?? "",
            ]]]
        case "shadowsocks":
            ob["settings"] = ["servers": [[
                "address": server, "port": port,
                "method": p["cipher"] ?? "", "password": p["password"] ?? "",
            ]]]
        case "socks":
            var serverDict: [String: Any] = ["address": server, "port": port]
            if let u = p["username"] {
                serverDict["users"] = [["user": u, "pass": p["password"] ?? ""]]
            }
            ob["settings"] = ["servers": [serverDict]]
        default:
            return nil
        }
        return ob
    }

    private static func intVal(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }
}
