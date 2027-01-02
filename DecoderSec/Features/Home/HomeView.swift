//
//  HomeView.swift
//  DecoderSec
//
//  代理首页 — Shadowrocket 式分组。白底黑字、透明玻璃卡、紧凑排版。
//  第一行开关+当前节点，第二行点进全局路由/内核，第三行链接测试，
//  下面按订阅/本地分组。左上扫码，右上 + 推入添加页（不弹窗菜单）。
//

import AVFoundation
import Network
import NetworkExtension
import SwiftUI
import UIKit
import Combine
import Darwin
import UniformTypeIdentifiers

// MARK: - Node / group model

private struct SRNode: Identifiable, Hashable {
    var configID: UUID
    var configName: String
    var storedCore: CoreType
    var isLocal: Bool
    var tag: String
    var name: String
    var proto: String?
    var transport: String?
    var udp: Bool
    var address: String?
    var port: Int?
    var displayNameText: String = ""
    var flagText: String? = nil

    var id: String { "\(configID.uuidString)|\(tag)" }

    var subtitle: String {
        var parts: [String] = []
        if let proto, !proto.isEmpty { parts.append(proto.uppercased()) }
        if let transport, !transport.isEmpty, transport.lowercased() != "tcp" {
            // Shadowrocket writes the full name.
            parts.append(transport.lowercased() == "ws" ? "WEBSOCKET" : transport.uppercased())
        }
        if udp { parts.append("UDP") }
        return parts.isEmpty ? "—" : parts.joined(separator: " / ")
    }
}

private struct SRGroup: Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String? = nil
    var configID: UUID?
    var isLocal: Bool
    var sourceHost: String?
    var nodes: [SRNode]
}

private enum LatencyState: Equatable {
    case testing
    case ms(Int)
    case timeout
}

private enum LatencyMethod: String {
    // Entry-TCP numbers are entry reachability, not node latency;
    // they are never shown as node delay anymore.
    case core = "核心测速"
    case unavailable = "未测速"
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var routing: RoutingProfileStore
    @ObservedObject private var modeStore = ProxyModeStore.shared

    @State private var groups: [SRGroup] = []
    @State private var collapsed: Set<String> = []
    @State private var latencies: [String: LatencyState] = [:]
    @State private var latencyMethod: LatencyMethod?
    @State private var testingAll = false
    @State private var switching = false
    @State private var refreshingGroups: Set<String> = []
    @State private var showAddPage = false
    @State private var showScanner = false
    @State private var showRouting = false
    @State private var importErrorMessage: String?
    @State private var infoNode: SRNode?
    @State private var infoGroup: SRGroup?
    @State private var editingNode: SRNode?
    @State private var deletingNode: SRNode?
    @State private var currentNodeID: String?
    @State private var displayedNodeIDs: Set<String> = []
    @State private var testTask: Task<Void, Never>?
    @State private var testGeneration = 0
    @State private var switchTask: Task<Void, Never>?
    @State private var rebuildTask: Task<Void, Never>?
    @State private var rebuildGeneration = 0
    @State private var lastRebuildSignature = ""

    private var allNodes: [SRNode] { groups.flatMap(\.nodes) }

    private var currentNode: SRNode? {
        if let currentNodeID {
            for group in groups {
                if let node = group.nodes.first(where: { $0.id == currentNodeID }) { return node }
            }
        }
        guard let active = store.active else { return nil }
        for group in groups where group.configID == active.id {
            let tag = XrayNodeSelection.selectedTag(for: active.id)
            return group.nodes.first(where: { $0.tag == tag || $0.name == tag }) ?? group.nodes.first
        }
        return nil
    }

    /// Kernel shown on page 1: the one actually handed to the tunnel
    /// while connected, otherwise the user's explicit choice.
    private var displayCore: CoreType {
        tunnel.status.isActive ? tunnel.runtimeCore : store.selectedCore
    }

    private var configSignature: String {
        store.configurations
            .map { "\($0.id.uuidString)|\($0.updatedAt.timeIntervalSince1970)" }
            .joined(separator: ";")
    }

    var body: some View {
        NavigationView {
            ZStack {
                Color.white.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            topCard
                            ForEach(groups) { group in
                                groupCard(group)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        // Floating tab bar must never cover the last row.
                        .padding(.bottom, 150)
                    }
                }
            }
            .navigationBarHidden(true)
            .alert("连接失败", isPresented: errorAlertBinding, presenting: tunnel.lastError) { _ in
                Button("好", role: .cancel) { tunnel.clearLastError() }
            } message: { message in
                Text(message)
            }
            .alert("导入失败", isPresented: importErrorBinding, presenting: importErrorMessage) { _ in
                Button("好", role: .cancel) { importErrorMessage = nil }
            } message: { message in
                Text(message)
            }
            .confirmationDialog(
                "删除本地节点？",
                isPresented: deleteBinding,
                presenting: deletingNode
            ) { node in
                Button("删除", role: .destructive) { deleteLocalNode(node) }
                Button("取消", role: .cancel) { deletingNode = nil }
            } message: { node in
                Text(displayName(of: node))
            }
            .fullScreenCover(isPresented: $showAddPage) {
                AddNodePage(onSaved: { rebuildGroups() })
                    .environmentObject(store)
                    .environmentObject(routing)
            }
            .fullScreenCover(isPresented: $showScanner) {
                QRScannerPage { scanned in
                    showScanner = false
                    handleScanned(scanned)
                }
            }
            .sheet(isPresented: $showRouting) { routingSheet }
            .sheet(item: $infoNode) { node in nodeInfoSheet(node) }
            .sheet(item: $infoGroup) { group in groupInfoSheet(group) }
            .sheet(item: $editingNode) { node in
                LocalNodeEditSheet(node: node) { rebuildGroups() }
                    .environmentObject(store)
            }
            .onAppear {
                collapsed = Set(UserDefaults.standard.stringArray(forKey: "decoder.home.collapsedGroups") ?? [])
                rebuildGroups()
            }
            .onChange(of: configSignature) { _ in rebuildGroups() }
            .onChange(of: tunnel.status) { newStatus in
                // System says connected/disconnected: the switch is
                // done transitioning, kill the spinner immediately
                // even if the start task is still unwinding.
                if newStatus == .connected || newStatus == .disconnected || newStatus == .invalid {
                    switching = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                tunnel.syncStatusFromSystem()
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: Header (scan / title / add page)

    private var header: some View {
        HStack(spacing: 12) {
            Button { showScanner = true } label: {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("扫码添加")

            Spacer()

            Text("代理")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Color.black)

            Spacer()

            Button { showAddPage = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("添加节点")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    // MARK: Top card

    private var topCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .frame(width: 24)
                Text(currentNode.map { displayName(of: $0) } ?? "未选择节点")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if tunnel.status.isTransitioning || switching {
                    ProgressView().tint(Brand.Color.neon)
                }
                Toggle("", isOn: connectionBinding)
                    .labelsHidden()
                    .tint(Brand.Color.neon)
                    .disabled(store.active == nil)
            }
            .frame(minHeight: 56)
            .padding(.horizontal, 14)

            rowDivider

            Button { showRouting = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(width: 24)
                    Text("全局路由")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.black)
                    Spacer()
                    Text("\(modeStore.mode.label) · \(displayCore.displayName)")
                        .font(.system(size: 15))
                        .foregroundStyle(Brand.Color.secondaryText)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
                .frame(minHeight: 54)
                .padding(.horizontal, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            rowDivider

            Button { testingAll ? cancelLatencyTest() : testAllNodes() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "speedometer")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(width: 24)
                    Text(testingAll ? "取消测试" : "链接测试")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.black)
                    Spacer()
                    if testingAll {
                        Text(testingProgress)
                            .font(.system(size: 13))
                            .foregroundStyle(Brand.Color.secondaryText)
                        ProgressView().tint(Brand.Color.neon)
                    } else if let summary = latencySummary {
                        Text(summary)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Brand.Color.secondaryText)
                    }
                    Text("T")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(Color.black.opacity(0.18), lineWidth: 1))
                }
                .frame(minHeight: 54)
                .padding(.horizontal, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(displayedNodeIDs.isEmpty)
        }
        .glassCard(cornerRadius: 20)
    }

    private var rowDivider: some View {
        Divider()
            .background(Color.black.opacity(0.08))
            .padding(.leading, 48)
            .padding(.trailing, 14)
    }

    /// Summary counts only nodes currently displayed (deduped), so it
    /// can never disagree with the rows.
    private var latencySummary: String? {
        let done = latencies.filter { displayedNodeIDs.contains($0.key) && $0.value != .testing }
        guard !done.isEmpty else { return nil }
        let ok = done.values.filter { if case .ms = $0 { return true }; return false }.count
        return "\(ok)/\(done.count) 通"
    }

    private var testingProgress: String {
        let done = latencies.filter { displayedNodeIDs.contains($0.key) && $0.value != .testing }.count
        return "\(done)/\(displayedNodeIDs.count)"
    }

    private var connectionBinding: Binding<Bool> {
        Binding(
            get: { tunnel.status.isActive || switching },
            set: { on in
                guard let active = store.active else {
                    if on { showAddPage = true }
                    return
                }
                // Tapping again while a start is in flight cancels it and
                // rolls back to disconnected instead of leaving a grey,
                // unresponsive switch.
                if switching, !on {
                    switchTask?.cancel()
                    switchTask = Task { @MainActor in
                        switching = true
                        defer { switching = false }
                        await tunnel.setEnabled(false, configuration: active, coreType: store.selectedCore)
                    }
                    return
                }
                guard !switching else { return }
                let core = store.selectedCore
                switchTask = Task { @MainActor in
                    switching = true
                    defer { switching = false }
                    await tunnel.setEnabled(on, configuration: active, coreType: core)
                    if Task.isCancelled, on {
                        await tunnel.setEnabled(false, configuration: active, coreType: core)
                    }
                }
            }
        )
    }

    // MARK: Groups

    private func groupCard(_ group: SRGroup) -> some View {
        let isCollapsed = collapsed.contains(group.id)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { toggleCollapsed(group.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Brand.Color.secondaryText)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(group.title)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Color.black)
                                .lineLimit(1)
                            if let subtitle = group.subtitle {
                                Text(subtitle)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Brand.Color.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 6)

                if !group.isLocal, let configID = group.configID {
                    if refreshingGroups.contains(group.id) {
                        ProgressView().tint(Brand.Color.neon).frame(width: 32, height: 32)
                    } else {
                        Button { refreshGroup(group, configID: configID) } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.black)
                                .frame(width: 32, height: 32)
                                .glassCircle()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("刷新订阅")
                    }
                }
                Button { infoGroup = group } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(Brand.Color.secondaryText)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("分组信息")
            }
            .frame(minHeight: 52)
            .padding(.horizontal, 12)

            if !isCollapsed {
                LazyVStack(spacing: 0) {
                    ForEach(group.nodes) { node in
                        Divider().background(Color.black.opacity(0.08))
                            .padding(.leading, 48).padding(.trailing, 12)
                        SRNodeRow(
                            node: node,
                            selected: currentNodeID == node.id,
                            latency: latencies[node.id],
                            onTap: { select(node) },
                            onInfo: { infoNode = node },
                            onEdit: { editingNode = node },
                            onDelete: { deletingNode = node }
                        )
                        .equatable()
                    }
                }
            }
        }
        .glassCard(cornerRadius: 20, lightweight: group.nodes.count > 12)
    }


    // MARK: Routing / kernel sheet (grouped list, compact)

    private var routingSheet: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sheetSection(title: "全局路由") {
                        ForEach(Array(ProxyMode.allCases.enumerated()), id: \.element.id) { index, mode in
                            if index > 0 { sheetDivider }
                            sheetRow(
                                title: mode.label,
                                selected: modeStore.mode == mode
                            ) { applyMode(mode) }
                        }
                    }
                    sheetSection(title: "内核") {
                        ForEach(Array(CoreType.allCases.enumerated()), id: \.element) { index, core in
                            if index > 0 { sheetDivider }
                            sheetRow(
                                title: core.displayName,
                                selected: store.selectedCore == core
                            ) { applyCore(core) }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .background(Color.white.ignoresSafeArea())
            .navigationTitle("全局路由与内核")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showRouting = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showRouting = false }
                }
            }
        }
        .navigationViewStyle(.stack)
        .presentationDetentsIfAvailable()
    }

    private func sheetSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.Color.secondaryText)
                .padding(.leading, 4)
            VStack(spacing: 0) { content() }
                .glassCard(cornerRadius: 16)
        }
    }

    private var sheetDivider: some View {
        Divider().background(Color.black.opacity(0.08)).padding(.leading, 14)
    }

    private func sheetRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 17))
                    .foregroundStyle(Color.black)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Brand.Color.neon)
                }
            }
            .frame(minHeight: 50)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func nodeInfoSheet(_ node: SRNode) -> some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 0) {
                infoRow("节点", displayName(of: node))
                infoRow("协议", node.subtitle)
                infoRow("地址", node.address ?? "—")
                infoRow("端口", node.port.map(String.init) ?? "—")
                infoRow("延迟", latencyText(node))
                Button {
                    infoNode = nil
                    select(node)
                } label: {
                    Text(currentNode?.id == node.id ? "当前节点" : "设为当前节点")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .glassCapsule()
                }
                .buttonStyle(.plain)
                .disabled(currentNode?.id == node.id)
                .padding(.top, 16)
                if node.isLocal {
                    HStack(spacing: 12) {
                        Button {
                            infoNode = nil
                            editingNode = node
                        } label: {
                            Text("编辑")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.black)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .glassCapsule()
                        }
                        .buttonStyle(.plain)
                        Button {
                            infoNode = nil
                            deletingNode = node
                        } label: {
                            Text("删除")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Brand.Color.danger)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .glassCapsule()
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 10)
                }
                Spacer()
            }
            .padding(16)
            .background(Color.white.ignoresSafeArea())
            .navigationTitle("节点信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { infoNode = nil }
                }
            }
        }
        .navigationViewStyle(.stack)
        .presentationDetentsIfAvailable()
    }

    private func groupInfoSheet(_ group: SRGroup) -> some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 0) {
                infoRow("分组", group.title)
                infoRow("节点数", "\(group.nodes.count)")
                if !group.isLocal, let configID = group.configID {
                    Button {
                        infoGroup = nil
                        refreshGroup(group, configID: configID)
                    } label: {
                        Text("刷新订阅")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.black)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .glassCapsule()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 16)
                }
                Spacer()
            }
            .padding(16)
            .background(Color.white.ignoresSafeArea())
            .navigationTitle("分组信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { infoGroup = nil }
                }
            }
        }
        .navigationViewStyle(.stack)
        .presentationDetentsIfAvailable()
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(title)
                .font(.system(size: 14))
                .foregroundStyle(Brand.Color.secondaryText)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.system(size: 15))
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
    }

    private func latencyText(_ node: SRNode) -> String {
        switch latencies[node.id] {
        case .ms(let v): return "\(v)ms"
        case .timeout: return "超时"
        case .testing: return "测试中…"
        case nil: return "未测试"
        }
    }

    // MARK: Actions

    private func toggleCollapsed(_ id: String) {
        if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
        UserDefaults.standard.set(Array(collapsed), forKey: "decoder.home.collapsedGroups")
    }

    private func select(_ node: SRNode) {
        guard !switching, currentNode?.id != node.id else { return }
        guard let config = store.configurations.first(where: { $0.id == node.configID }) else { return }
        // Picking a node never changes the user's chosen core.
        let core = store.selectedCore
        let wasActive = tunnel.status.isActive
        Task { @MainActor in
            switching = true
            defer { switching = false }
            if wasActive {
                await tunnel.setEnabled(false, configuration: store.active, coreType: core)
                await tunnel.waitForTerminalStatus()
            }
            store.setActive(config)
            XrayNodeSelection.setSelectedTag(node.tag, for: node.configID)
            currentNodeID = node.id
            if wasActive {
                await tunnel.setEnabled(true, configuration: config, coreType: core)
            }
        }
    }

    private func applyMode(_ mode: ProxyMode) {
        guard modeStore.mode != mode else { return }
        modeStore.mode = mode
        guard tunnel.status.isActive, let active = store.active else { return }
        Task { @MainActor in
            switching = true
            defer { switching = false }
            await tunnel.setEnabled(false, configuration: active, coreType: store.selectedCore)
            await tunnel.waitForTerminalStatus()
            await tunnel.setEnabled(true, configuration: active, coreType: store.selectedCore)
        }
    }

    private func applyCore(_ core: CoreType) {
        guard store.selectedCore != core else { return }
        let wasActive = tunnel.status.isActive
        Task { @MainActor in
            switching = true
            defer { switching = false }
            if wasActive {
                await tunnel.setEnabled(false, configuration: store.active, coreType: tunnel.runtimeCore)
                await tunnel.waitForTerminalStatus()
            }
            store.selectedCore = core
            if wasActive, let active = store.active {
                await tunnel.setEnabled(true, configuration: active, coreType: core)
            }
        }
    }

    private func deleteLocalNode(_ node: SRNode) {
        deletingNode = nil
        guard let config = store.configurations.first(where: { $0.id == node.configID }) else { return }
        let remaining = Self.removingNode(tag: node.tag, from: config.content)
        if let remaining {
            store.update(config, content: remaining)
        } else {
            store.delete(config)
        }
        latencies.removeValue(forKey: node.id)
        rebuildGroups()
    }

    static func removingNode(tag: String, from content: String) -> String? {
        guard let data = content.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var outbounds = root["outbounds"] as? [[String: Any]] else {
            return nil
        }
        outbounds.removeAll { ($0["tag"] as? String) == tag }
        let proxies = outbounds.filter { ob in
            let proto = ((ob["protocol"] as? String) ?? (ob["type"] as? String) ?? "").lowercased()
            return !["freedom", "blackhole", "direct", "block", "dns", "selector", "urltest"].contains(proto)
        }
        guard !proxies.isEmpty else { return nil }
        root["outbounds"] = outbounds
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: out, encoding: .utf8)
    }

    // MARK: Latency test
    //
    // Connected sing-box/mihomo: core Clash delay API, which sends a
    // real HTTP request through each outbound. Otherwise entry TCP
    // only, labelled as such, with VPN interfaces prohibited so the
    // test cannot loop into the current tunnel.

    private func cancelLatencyTest() {
        testGeneration += 1
        testTask?.cancel()
        testTask = nil
        testingAll = false
        // Drop in-flight markers in one state assignment; finished
        // results stay on their rows.
        latencies = latencies.filter { $0.value != .testing }
    }

    /// Shadowrocket caliber: per-node TCP connect latency to the
    /// node server. DNS is resolved once per host BEFORE timing and
    /// cached, the clock runs only from connection start to ready
    /// (no DNS, no TLS/WS handshake), concurrency is 3 so probes do
    /// not inflate each other, nodes sharing one entry host:port
    /// share one measurement, and each entry is probed twice taking
    /// the min for stability. build27 timed NWConnection to a
    /// hostname with 6-way concurrency, so DNS + queueing inflated
    /// 30ms entries to 51-185ms.
    @_optimize(none)
    private func testAllNodes() {
        let targets = allNodes
        guard !targets.isEmpty, !testingAll else { return }
        testGeneration += 1
        let generation = testGeneration
        testingAll = true
        latencyMethod = .core
        let prohibitVPN = tunnel.status.isActive
        tunnel.noteLatencyDiagnostic("TCP建连测速 DNS预解析缓存 并发3 同入口去重 两次取小")
        latencies = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, LatencyState.testing) })
        // Dedupe by entry host:port.
        var entryNodes: [String: [SRNode]] = [:]
        var entryOrder: [String] = []
        for node in targets {
            guard let address = node.address, let port = node.port else { continue }
            let key = "\(address.lowercased()):\(port)"
            if entryNodes[key] == nil { entryOrder.append(key) }
            entryNodes[key, default: []].append(node)
        }
        let entries: [LatencyEntry] = entryOrder.compactMap { key in
            guard let first = entryNodes[key]?.first,
                  let host = first.address, let port = first.port else { return nil }
            return LatencyEntry(key: key, host: host, port: port, ids: entryNodes[key]!.map(\.id))
        }
        testTask = Task { @MainActor in
            defer {
                if generation == testGeneration {
                    testingAll = false
                    testTask = nil
                }
            }
            // Pre-resolve every host off the clock.
            var resolved: [String: String] = [:]
            await withTaskGroup(of: (String, String?).self) { group in
                for entry in entries {
                    group.addTask { (entry.key, await Self.resolveHost(entry.host)) }
                }
                while let (key, ip) = await group.next() {
                    if let ip { resolved[key] = ip }
                }
            }
            guard generation == testGeneration, !Task.isCancelled else { return }
            let maxConcurrent = 3
            var nextIndex = 0
            var buffer: [String: LatencyState] = [:]
            await withTaskGroup(of: ([String], Int?).self) { group in
                func probe(_ entry: LatencyEntry) async -> ([String], Int?) {
                    guard let ip = resolved[entry.key] else { return (entry.ids, nil) }
                    var best: Int?
                    for _ in 0..<2 {
                        if Task.isCancelled { break }
                        if let ms = await Self.tcpConnectLatency(ip: ip, port: entry.port, prohibitVPN: prohibitVPN) {
                            best = min(best ?? ms, ms)
                        }
                    }
                    return (entry.ids, best)
                }
                while nextIndex < min(maxConcurrent, entries.count) {
                    let entry = entries[nextIndex]; nextIndex += 1
                    group.addTask { await probe(entry) }
                }
                while let (ids, ms) = await group.next() {
                    if Task.isCancelled || generation != testGeneration {
                        group.cancelAll()
                        break
                    }
                    for id in ids { buffer[id] = ms.map(LatencyState.ms) ?? .timeout }
                    if buffer.count >= 9 {
                        var merged = latencies
                        for (k, v) in buffer { merged[k] = v }
                        latencies = merged
                        buffer.removeAll(keepingCapacity: true)
                    }
                    if nextIndex < entries.count {
                        let entry = entries[nextIndex]; nextIndex += 1
                        group.addTask { await probe(entry) }
                    }
                }
            }
            if generation == testGeneration, !Task.isCancelled {
                var merged = latencies
                for (k, v) in buffer { merged[k] = v }
                // Nodes without address/port never got probed.
                for node in targets where merged[node.id] == .testing {
                    merged[node.id] = .timeout
                }
                latencies = merged
            }
        }
    }

    private static let resolveCacheLock = NSLock()
    private static var resolveCache: [String: String] = [:]

    @_optimize(none)
    private static func resolveHost(_ host: String) async -> String? {
        resolveCacheLock.lock()
        let cached = resolveCache[host]
        resolveCacheLock.unlock()
        if let cached { return cached }
        let ip = await Task.detached(priority: .userInitiated) { () -> String? in
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
            defer { freeaddrinfo(result) }
            var addr = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buf)
        }.value
        if let ip {
            resolveCacheLock.lock()
            resolveCache[host] = ip
            resolveCacheLock.unlock()
        }
        return ip
    }

    private static let latencyQueue = DispatchQueue(label: "decoder.latency", qos: .userInitiated, attributes: .concurrent)

    /// Clock starts immediately before connection.start and stops
    /// at .ready: pure TCP establishment to a pre-resolved IP.
    @_optimize(none)
    private static func tcpConnectLatency(ip: String, port: Int, prohibitVPN: Bool) async -> Int? {
        guard port > 0, port <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let connectionBox = LatencyConnectionBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let box = LatencyResumeBox(continuation)
                let parameters = NWParameters.tcp
                if prohibitVPN {
                    parameters.prohibitedInterfaceTypes = [.other]
                }
                let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: parameters)
                connectionBox.connection = connection
                let start = DispatchTime.now()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let ms = max(1, Int(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000))
                        connection.cancel()
                        box.resume(ms)
                    case .failed, .cancelled:
                        connection.cancel()
                        box.resume(nil)
                    case .waiting:
                        Self.latencyQueue.asyncAfter(deadline: .now() + 0.8) {
                            connection.cancel()
                            box.resume(nil)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: Self.latencyQueue)
                Self.latencyQueue.asyncAfter(deadline: .now() + 3) {
                    connection.cancel()
                    box.resume(nil)
                }
            }
        } onCancel: {
            connectionBox.connection?.cancel()
        }
    }


    private func refreshGroup(_ group: SRGroup, configID: UUID) {
        guard let config = store.configurations.first(where: { $0.id == configID }),
              let raw = config.sourceURL,
              !refreshingGroups.contains(group.id) else { return }
        refreshingGroups.insert(group.id)
        Task { @MainActor in
            defer { refreshingGroups.remove(group.id) }
            do {
                let url = try SubscriptionURLResolver.resolve(raw)
                let result = try await SubscriptionImporter.fetch(from: url)
                store.update(config, content: applyRoutingIfNeeded(content: result.content, core: config.coreType))
                syncAdditionalProfiles(from: result, base: config, resolvedURL: url.absoluteString)
                rebuildGroups()
            } catch {
                importErrorMessage = error.localizedDescription
            }
        }
    }

    private func syncAdditionalProfiles(from result: SubscriptionImporter.Result, base: Configuration, resolvedURL: String) {
        guard !result.additionalConfigs.isEmpty else { return }
        for extra in result.additionalConfigs {
            let content = applyRoutingIfNeeded(content: extra.content, core: base.coreType)
            if let existing = store.configurations.first(where: {
                $0.sourceURL == resolvedURL && $0.name == extra.name && $0.coreType == base.coreType
            }) {
                store.update(existing, content: content)
            } else {
                store.create(name: extra.name, type: base.coreType, content: content, sourceURL: resolvedURL)
            }
        }
    }

    private func applyRoutingIfNeeded(content: String, core: CoreType) -> String {
        guard core == .xray, routing.routingEnabled, let profile = routing.activeProfile else {
            return content
        }
        return (try? HappRoutingApplier.apply(profile: profile, toXrayJSON: content)) ?? content
    }

    private func handleScanned(_ scanned: String) {
        let trimmed = scanned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor in
            do {
                try await NodeImportService.importText(
                    trimmed,
                    store: store,
                    routing: routing
                )
                rebuildGroups()
            } catch {
                importErrorMessage = error.localizedDescription
            }
        }
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { tunnel.lastError != nil },
            set: { if !$0 { tunnel.clearLastError() } }
        )
    }

    private var importErrorBinding: Binding<Bool> {
        Binding(
            get: { importErrorMessage != nil },
            set: { if !$0 { importErrorMessage = nil } }
        )
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { deletingNode != nil },
            set: { if !$0 { deletingNode = nil } }
        )
    }

    // MARK: Group building
    //
    // Local nodes come from real stored configurations without a
    // subscription URL (added via + page / scan / import). The local
    // group is hidden entirely when empty. Duplicate subscriptions
    // (same URL + stored core) display and test only once; the stored
    // duplicates themselves are not deleted.

    private struct ConfigSnapshot {
        var id: UUID
        var name: String
        var coreType: CoreType
        var sourceURL: String?
        var content: String
        var updatedAt: Date
    }

    /// Parsing 51 nodes (JSON/YAML, flag lookup, name cleanup) used to
    /// run synchronously on the main thread on every appear and every
    /// config-signature change. Now snapshots are parsed off-main,
    /// cached by signature, and only the finished groups are assigned
    /// on the main actor in one state update.
    private func rebuildGroups() {
        let snapshots = store.configurations.map {
            ConfigSnapshot(id: $0.id, name: $0.name, coreType: $0.coreType,
                           sourceURL: $0.sourceURL, content: $0.content, updatedAt: $0.updatedAt)
        }
        let signature = snapshots
            .map { "\($0.id.uuidString)|\($0.updatedAt.timeIntervalSince1970)|\($0.content.count)" }
            .joined(separator: ";")
        guard signature != lastRebuildSignature || groups.isEmpty else {
            refreshCurrentNodeID()
            return
        }
        lastRebuildSignature = signature
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let activeID = store.active?.id
        rebuildTask?.cancel()
        rebuildTask = Task.detached(priority: .userInitiated) {
            let result = Self.makeGroups(snapshots: snapshots, activeID: activeID)
            if Task.isCancelled { return }
            await MainActor.run {
                guard generation == rebuildGeneration else { return }
                groups = result
                displayedNodeIDs = Set(result.flatMap { $0.nodes.map(\.id) })
                latencies = latencies.filter { displayedNodeIDs.contains($0.key) }
                refreshCurrentNodeID()
            }
        }
    }

    private func refreshCurrentNodeID() {
        guard let active = store.active else { currentNodeID = nil; return }
        let tag = XrayNodeSelection.selectedTag(for: active.id)
        for group in groups where group.configID == active.id {
            currentNodeID = (group.nodes.first(where: { $0.tag == tag || $0.name == tag }) ?? group.nodes.first)?.id
            return
        }
        // Duplicate subscription dedupe may display the twin profile;
        // keep the previously selected displayed row if it still exists.
        if let currentNodeID, displayedNodeIDs.contains(currentNodeID) { return }
        currentNodeID = groups.first?.nodes.first?.id
    }

    private static func makeGroups(snapshots: [ConfigSnapshot], activeID: UUID?) -> [SRGroup] {
        var localNodes: [SRNode] = []
        var subscriptionGroups: [SRGroup] = []
        var seenSubscriptionKeys: Set<String> = []
        let ordered = snapshots.sorted { a, b in
            if a.id == activeID { return true }
            if b.id == activeID { return false }
            return a.updatedAt > b.updatedAt
        }
        for config in ordered {
            let nodes = parseNodes(from: config).map(enrich)
            if let sourceURL = config.sourceURL, !sourceURL.isEmpty {
                let key = "\(sourceURL)|\(config.coreType.rawValue)"
                guard !seenSubscriptionKeys.contains(key) else { continue }
                seenSubscriptionKeys.insert(key)
                subscriptionGroups.append(SRGroup(
                    id: config.id.uuidString,
                    title: subscriptionTitle(config: config, nodes: nodes),
                    subtitle: subscriptionSubtitle(content: config.content),
                    configID: config.id,
                    isLocal: false,
                    sourceHost: URL(string: sourceURL)?.host,
                    nodes: nodes
                ))
            } else {
                localNodes.append(contentsOf: nodes)
            }
        }
        var result: [SRGroup] = []
        if !localNodes.isEmpty {
            result.append(SRGroup(
                id: "local",
                title: "本地节点",
                configID: nil,
                isLocal: true,
                sourceHost: nil,
                nodes: localNodes
            ))
        }
        result.append(contentsOf: subscriptionGroups)
        return result
    }

    private static func enrich(_ node: SRNode) -> SRNode {
        var node = node
        node.displayNameText = strippedFlagName(node.name)
        node.flagText = flagEmoji(for: node.name)
        return node
    }

    private static func normalizedTitle(_ text: String) -> String {
        strippedFlagName(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    @_optimize(none)
    private static func subscriptionTitle(config: ConfigSnapshot, nodes: [SRNode]) -> String {
        // Real subscription remark name (profile-title) wins; never
        // a domain when the remark is known.
        if let meta = metaValue(config.content, key: "decoderSubTitle"),
           !meta.trimmingCharacters(in: .whitespaces).isEmpty {
            return meta.trimmingCharacters(in: .whitespaces)
        }
        let name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = normalizedTitle(name)
        let looksLikeURL = name.contains("://") || name.contains("/")
        // Importers often name the profile after its first node (with
        // or without the flag prefix, sometimes a longer/shorter form).
        // Any of those must fall back to the subscription source name,
        // never show a node name as the group title.
        let matchesNode = nodes.contains { node in
            let nodeName = normalizedTitle(node.name)
            guard !nodeName.isEmpty, !normalizedName.isEmpty else { return false }
            if normalizedName == nodeName { return true }
            if normalizedName.hasPrefix(nodeName) || nodeName.hasPrefix(normalizedName) { return true }
            let common = zip(normalizedName, nodeName).prefix(while: { $0 == $1 }).count
            return common >= 12
        }
        if !name.isEmpty, !looksLikeURL, !matchesNode {
            return name
        }
        if let host = config.sourceURL.flatMap({ URL(string: $0)?.host }), !host.isEmpty {
            return "订阅 · \(host)"
        }
        return "订阅"
    }

    @_optimize(none)
    private static func metaValue(_ content: String, key: String) -> String? {
        guard let data = content.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root[key] as? String
    }

    /// Shadowrocket-style traffic line, only from real
    /// subscription-userinfo values; nothing invented when absent.
    @_optimize(none)
    private static func subscriptionSubtitle(content: String) -> String? {
        guard let info = metaValue(content, key: "decoderUserInfo") else { return nil }
        var fields: [String: Int64] = [:]
        for pair in info.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                fields[kv[0].trimmingCharacters(in: .whitespaces)] =
                    Int64(kv[1].trimmingCharacters(in: .whitespaces))
            }
        }
        let used = (fields["upload"] ?? 0) + (fields["download"] ?? 0)
        var parts: [String] = []
        if let total = fields["total"], total > 0 {
            let f = ByteCountFormatter(); f.countStyle = .binary
            parts.append("流量 \(f.string(fromByteCount: used)) / \(f.string(fromByteCount: total))")
        } else if used > 0 {
            let f = ByteCountFormatter(); f.countStyle = .binary
            parts.append("流量 \(f.string(fromByteCount: used))")
        }
        if let expire = fields["expire"], expire > 0 {
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
            parts.append("到期 \(df.string(from: Date(timeIntervalSince1970: TimeInterval(expire))))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func parseNodes(from config: ConfigSnapshot) -> [SRNode] {
        let isLocal = (config.sourceURL ?? "").isEmpty
        if config.coreType == .mihomo || config.content.contains("proxies:") {
            return parseMihomoNodes(from: config, isLocal: isLocal)
        }
        guard let data = config.content.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outbounds = root["outbounds"] as? [[String: Any]] else {
            return []
        }
        let filtered: Set<String> = ["freedom", "blackhole", "direct", "block", "dns", "selector", "urltest"]
        return outbounds.compactMap { item in
            let proto = ((item["protocol"] as? String) ?? (item["type"] as? String) ?? "").lowercased()
            let tag = (item["tag"] as? String) ?? (item["name"] as? String) ?? ""
            guard !tag.isEmpty, !filtered.contains(proto) else { return nil }
            let lowerTag = tag.lowercased()
            if ["direct", "block", "dns-out", "dns_out", "proxy-select"].contains(lowerTag) { return nil }

            let settings = item["settings"] as? [String: Any]
            let vnext = (settings?["vnext"] as? [[String: Any]])?.first
            let server = (settings?["servers"] as? [[String: Any]])?.first
            let address = (vnext?["address"] as? String)
                ?? (server?["address"] as? String)
                ?? (item["server"] as? String)
                ?? (item["address"] as? String)
            let port = intValue(vnext?["port"])
                ?? intValue(server?["port"])
                ?? intValue(item["server_port"])
                ?? intValue(item["port"])

            let remark = (item["remark"] as? String)
                ?? (item["remarks"] as? String)
                ?? (item["name"] as? String)
            let name = remark.flatMap { $0.isEmpty ? nil : $0 }
                ?? (lowerTag == "proxy" ? config.name : tag)

            let stream = item["streamSettings"] as? [String: Any]
            let transport = (stream?["network"] as? String)
                ?? ((item["transport"] as? [String: Any])?["type"] as? String)
            let user = (vnext?["users"] as? [[String: Any]])?.first
            let packetEncoding = ((user?["packetEncoding"] as? String)
                ?? (item["packet_encoding"] as? String) ?? "").lowercased()
            let udpProtos: Set<String> = ["hysteria2", "hy2", "hysteria", "tuic", "wireguard"]
            let udp = (item["udp"] as? Bool)
                ?? (udpProtos.contains(proto)
                    || ["vless", "vmess", "trojan"].contains(proto)
                    || ["xudp", "packetaddr"].contains(packetEncoding))

            return SRNode(
                configID: config.id,
                configName: config.name,
                storedCore: config.coreType,
                isLocal: isLocal,
                tag: tag,
                name: name,
                proto: proto.isEmpty ? nil : proto,
                transport: transport,
                udp: udp,
                address: address,
                port: port
            )
        }
    }

    private static func parseMihomoNodes(from config: ConfigSnapshot, isLocal: Bool) -> [SRNode] {
        var nodes: [SRNode] = []
        var inProxies = false
        var current: [String: String] = [:]

        func flush() {
            guard let name = current["name"], !name.isEmpty else { current = [:]; return }
            let proto = current["type"]?.lowercased()
            nodes.append(SRNode(
                configID: config.id,
                configName: config.name,
                storedCore: config.coreType,
                isLocal: isLocal,
                tag: name,
                name: name,
                proto: proto,
                transport: current["network"],
                udp: current["udp"] == "true" || ["hysteria2", "hy2", "tuic", "wireguard"].contains(proto ?? ""),
                address: current["server"],
                port: current["port"].flatMap(Int.init)
            ))
            current = [:]
        }

        for rawLine in config.content.components(separatedBy: .newlines) {
            let line = rawLine.replacingOccurrences(of: "\r", with: "")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") { continue }
            if !line.hasPrefix(" "), !line.hasPrefix("\t"), trimmed.hasSuffix(":") || trimmed.contains(": ") {
                if trimmed == "proxies:" {
                    inProxies = true
                    continue
                } else if inProxies {
                    flush()
                    inProxies = false
                }
            }
            guard inProxies else { continue }
            if trimmed == "[]" { continue }
            if trimmed.hasPrefix("- ") || trimmed == "-" {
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
                    addYAMLField(rest, into: &current)
                }
            } else if !trimmed.isEmpty {
                addYAMLField(trimmed, into: &current)
            }
        }
        if inProxies { flush() }
        return nodes
    }

    private static func addYAMLField(_ text: String, into dict: inout [String: String]) {
        let kv = text.split(separator: ":", maxSplits: 1)
        guard kv.count == 2 else { return }
        let key = kv[0].trimmingCharacters(in: .whitespaces)
        guard ["name", "type", "server", "port", "udp", "network"].contains(key) else { return }
        dict[key] = unquote(kv[1].trimmingCharacters(in: .whitespaces))
    }

    private static func unquote(_ value: String) -> String {
        var v = value
        if v.count >= 2,
           (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
            v = String(v.dropFirst().dropLast())
        }
        return v
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    // MARK: Flag / display name

    private func displayName(of node: SRNode) -> String {
        if !node.displayNameText.isEmpty { return node.displayNameText }
        return Self.strippedFlagName(node.name)
    }

    private static func strippedFlagName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        let scalars = Array(name.unicodeScalars)
        if scalars.count >= 2,
           (0x1F1E6...0x1F1FF).contains(scalars[0].value),
           (0x1F1E6...0x1F1FF).contains(scalars[1].value) {
            name = String(String.UnicodeScalarView(scalars.dropFirst(2)))
                .trimmingCharacters(in: .whitespaces)
        }
        return name.isEmpty ? raw : name
    }

    private static func flagEmoji(for name: String) -> String? {
        let scalars = Array(name.unicodeScalars)
        if scalars.count >= 2,
           (0x1F1E6...0x1F1FF).contains(scalars[0].value),
           (0x1F1E6...0x1F1FF).contains(scalars[1].value) {
            return String(String.UnicodeScalarView(scalars.prefix(2)))
        }
        let table: [(String, String)] = [
            ("日本", "JP"), ("香港", "HK"), ("台湾", "TW"), ("新加坡", "SG"),
            ("韩国", "KR"), ("美国", "US"), ("英国", "GB"), ("法国", "FR"),
            ("德国", "DE"), ("荷兰", "NL"), ("加拿大", "CA"), ("澳大利亚", "AU"),
            ("菲律宾", "PH"), ("越南", "VN"), ("泰国", "TH"), ("马来西亚", "MY"),
            ("印度尼西亚", "ID"), ("印尼", "ID"), ("印度", "IN"), ("俄罗斯", "RU"),
            ("西班牙", "ES"), ("意大利", "IT"), ("波兰", "PL"), ("土耳其", "TR"),
            ("巴西", "BR"), ("阿根廷", "AR"), ("墨西哥", "MX"), ("新西兰", "NZ"),
            ("瑞士", "CH"), ("瑞典", "SE"), ("挪威", "NO"), ("芬兰", "FI"),
            ("丹麦", "DK"), ("爱尔兰", "IE"), ("奥地利", "AT"), ("比利时", "BE"),
            ("葡萄牙", "PT"), ("希腊", "GR"), ("捷克", "CZ"), ("匈牙利", "HU"),
            ("罗马尼亚", "RO"), ("乌克兰", "UA"), ("以色列", "IL"), ("阿联酋", "AE"),
            ("南非", "ZA"), ("智利", "CL"), ("哥伦比亚", "CO"), ("秘鲁", "PE"),
            ("Japan", "JP"), ("Hong Kong", "HK"), ("Taiwan", "TW"), ("Singapore", "SG"),
            ("Korea", "KR"), ("United States", "US"), ("United Kingdom", "GB"),
            ("France", "FR"), ("Germany", "DE"), ("Netherlands", "NL"), ("Canada", "CA"),
            ("Australia", "AU"), ("Philippines", "PH"), ("Vietnam", "VN"),
        ]
        for (keyword, code) in table where name.localizedCaseInsensitiveContains(keyword) {
            return Self.flag(code)
        }
        return nil
    }

    private static func flag(_ code: String) -> String {
        var result = ""
        for scalar in code.uppercased().unicodeScalars {
            if let regional = UnicodeScalar(0x1F1E6 + scalar.value - 65) {
                result.unicodeScalars.append(regional)
            }
        }
        return result
    }
}


// MARK: - Equatable node row
//
// Latency results arrive in batches; with Equatable rows SwiftUI only
// re-renders rows whose node/selection/latency actually changed,
// instead of rebuilding all 51 rows (each previously recomputing the
// current node, flag lookup and display name) per result.

private struct SRNodeRow: View, Equatable {
    var node: SRNode
    var selected: Bool
    var latency: LatencyState?
    var onTap: () -> Void
    var onInfo: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void

    static func == (lhs: SRNodeRow, rhs: SRNodeRow) -> Bool {
        lhs.node == rhs.node && lhs.selected == rhs.selected && lhs.latency == rhs.latency
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(selected ? Brand.Color.neon : Color.clear)
                .frame(width: 7, height: 7)
            ZStack {
                Circle().fill(Color.clear)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.10), lineWidth: 0.8))
                if let flag = node.flagText {
                    Text(flag).font(.system(size: 17))
                } else {
                    Image(systemName: "globe")
                        .font(.system(size: 15))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
            }
            .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.displayNameText.isEmpty ? node.name : node.displayNameText)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .lineLimit(1)
                Text(node.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            latencyView
            Button(action: onInfo) {
                Image(systemName: "info.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .frame(width: 30, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("节点信息")
        }
        .frame(minHeight: 64)
        .padding(.horizontal, 12)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Brand.Color.neon.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Brand.Color.neon.opacity(0.45), lineWidth: 1)
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .contextMenu {
            if node.isLocal {
                Button(action: onEdit) {
                    Label("编辑本地节点", systemImage: "pencil")
                }
                Button(role: .destructive, action: onDelete) {
                    Label("删除本地节点", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private var latencyView: some View {
        switch latency {
        case .testing:
            // No per-row spinner: 51 simultaneous ProgressViews were
            // part of the freeze. One spinner lives in the top card.
            Text("···")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.Color.secondaryText)
                .frame(minWidth: 42, alignment: .trailing)
        case .ms(let value):
            Text("\(value)ms")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(value < 150 ? Color.green : (value < 400 ? Color.orange : Brand.Color.danger))
                .frame(minWidth: 42, alignment: .trailing)
        case .timeout:
            Text("超时")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.Color.danger)
                .frame(minWidth: 42, alignment: .trailing)
        case nil:
            Text("—")
                .font(.system(size: 13))
                .foregroundStyle(Brand.Color.secondaryText)
                .frame(minWidth: 42, alignment: .trailing)
        }
    }
}

// MARK: - Glass helpers (transparent on white, edge + light shadow)

private extension View {
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat, lightweight: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if lightweight {
            // A 51-row group card must not carry a live glassEffect +
            // shadow over its whole height: that offscreen pass is a
            // scroll/freeze cost. Translucent tint + hairline edge
            // keeps the transparent-glass look on white at no cost.
            self
                .background {
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.55), Brand.Color.neon.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
                .overlay(shape.strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
        } else if #available(iOS 26.0, *) {
            self
                .background { Color.clear.glassEffect(.clear, in: shape) }
                .overlay(shape.strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
                .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 2)
        } else {
            self
                .background { shape.fill(Color.white.opacity(0.35)) }
                .overlay(shape.strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
                .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 2)
        }
    }

    @ViewBuilder
    func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.background { Color.clear.glassEffect(.clear.interactive(), in: Circle()) }
                .overlay(Circle().strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
        } else {
            self.background { Circle().fill(Color.white.opacity(0.35)) }
                .overlay(Circle().strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
        }
    }

    @ViewBuilder
    func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.background { Color.clear.glassEffect(.clear.interactive(), in: Capsule()) }
                .overlay(Capsule().strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
        } else {
            self.background { Capsule().fill(Color.white.opacity(0.35)) }
                .overlay(Capsule().strokeBorder(Color.black.opacity(0.09), lineWidth: 0.8))
        }
    }

    @ViewBuilder
    func presentationDetentsIfAvailable() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
    }
}


// MARK: - Import service (scan / add page / file import share this)

enum NodeImportService {
    struct SubscriptionOptions {
        var udp: Bool = true
        var allowInsecure: Bool = false
        var tcpFastOpen: Bool = false
        var maxCount: Int? = nil
        var userAgent: String = ""
        var password: String = ""
        var filter: String = ""
        var remark: String = ""
    }

    @MainActor
    static func importText(_ raw: String, store: ConfigurationStore, routing: RoutingProfileStore) async throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw importError("内容为空") }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            if scheme == "http" || scheme == "https" {
                try await importSubscription(urlString: trimmed, options: SubscriptionOptions(), store: store, routing: routing)
                return
            }
            if HappDeepLink.aliasSchemes.contains(scheme),
               let action = HappDeepLink.parse(url) {
                switch action {
                case .addSubscription(let sub):
                    try await importSubscription(urlString: sub.absoluteString, options: SubscriptionOptions(), store: store, routing: routing)
                    return
                case .importShareLink(let link):
                    try importShareLinks([link], store: store, routing: routing)
                    return
                default:
                    throw importError("这个二维码不是节点或订阅")
                }
            }
            if HappDeepLink.shareSchemes.contains(scheme) || scheme == "anytls" || scheme == "hysteria" {
                try importShareLinks([trimmed], store: store, routing: routing)
                return
            }
        }

        // Pasted / file content: JSON, YAML, or share-link lines.
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.contains("proxies:") {
            let result = try SubscriptionImporter.parseBody(trimmed, fallbackName: "导入节点")
            save(result: result, sourceURL: nil, options: SubscriptionOptions(), store: store, routing: routing)
            return
        }
        let links = trimmed.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.contains("://") }
        if !links.isEmpty {
            try importShareLinks(links, store: store, routing: routing)
            return
        }
        throw importError("无法识别这个内容")
    }

    @MainActor
    static func importSubscription(urlString: String, options: SubscriptionOptions, store: ConfigurationStore, routing: RoutingProfileStore) async throws {
        let url = try SubscriptionURLResolver.resolve(urlString)
        let result = try await SubscriptionImporter.fetch(
            from: url,
            userAgent: options.userAgent.isEmpty ? nil : options.userAgent,
            password: options.password.isEmpty ? nil : options.password
        )
        save(result: result, sourceURL: url.absoluteString, options: options, store: store, routing: routing)
    }

    @MainActor
    private static func save(result: SubscriptionImporter.Result, sourceURL: String?, options: SubscriptionOptions, store: ConfigurationStore, routing: RoutingProfileStore) {
        let core: CoreType = result.content.contains("proxies:")
            ? .mihomo
            : (store.selectedCore == .xray ? .xray : .singbox)
        var content = applyOptions(options, to: result.content)
        if core == .xray, routing.routingEnabled, let profile = routing.activeProfile {
            content = (try? HappRoutingApplier.apply(profile: profile, toXrayJSON: content)) ?? content
        }
        let name = options.remark.isEmpty ? result.name : options.remark
        if let cfg = store.create(name: name, type: core, content: content, sourceURL: sourceURL) {
            store.setActive(cfg)
        }
        for extra in result.additionalConfigs {
            var extraContent = applyOptions(options, to: extra.content)
            if core == .xray, routing.routingEnabled, let profile = routing.activeProfile {
                extraContent = (try? HappRoutingApplier.apply(profile: profile, toXrayJSON: extraContent)) ?? extraContent
            }
            _ = store.create(name: extra.name, type: core, content: extraContent, sourceURL: sourceURL)
        }
    }

    @MainActor
    static func importShareLinks(_ links: [String], store: ConfigurationStore, routing: RoutingProfileStore) throws {
        let built = try ShareLinkToXray.xrayConfig(fromShareLinks: links)
        var content = built.json
        if routing.routingEnabled, let profile = routing.activeProfile {
            content = (try? HappRoutingApplier.apply(profile: profile, toXrayJSON: content)) ?? content
        }
        // Local node: no sourceURL, appears in the local group.
        if let cfg = store.create(name: built.name, type: .xray, content: content) {
            store.setActive(cfg)
        }
    }

    /// Apply add-page options to JSON configs: filter, cap, insecure,
    /// TCP fast open, UDP packet encoding.
    static func applyOptions(_ options: SubscriptionOptions, to content: String) -> String {
        guard let data = content.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var outbounds = root["outbounds"] as? [[String: Any]] else {
            return content
        }
        let keywords = options.filter
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " })
            .map { $0.lowercased() }
            .filter { !$0.isEmpty }
        let utility: Set<String> = ["freedom", "blackhole", "direct", "block", "dns", "selector", "urltest"]
        var keptProxyCount = 0
        outbounds = outbounds.compactMap { item in
            var item = item
            let proto = ((item["protocol"] as? String) ?? (item["type"] as? String) ?? "").lowercased()
            if utility.contains(proto) { return item }
            let name = ((item["remark"] as? String) ?? (item["tag"] as? String) ?? "").lowercased()
            if !keywords.isEmpty, !keywords.contains(where: { name.contains($0) }) {
                return nil
            }
            if let maxCount = options.maxCount, maxCount > 0, keptProxyCount >= maxCount {
                return nil
            }
            keptProxyCount += 1
            if options.allowInsecure {
                if var stream = item["streamSettings"] as? [String: Any],
                   var tls = stream["tlsSettings"] as? [String: Any] {
                    tls["allowInsecure"] = true
                    stream["tlsSettings"] = tls
                    item["streamSettings"] = stream
                }
                if var tls = item["tls"] as? [String: Any] {
                    tls["insecure"] = true
                    item["tls"] = tls
                }
            }
            if options.tcpFastOpen {
                var stream = (item["streamSettings"] as? [String: Any]) ?? [:]
                var sockopt = (stream["sockopt"] as? [String: Any]) ?? [:]
                sockopt["tcpFastOpen"] = true
                stream["sockopt"] = sockopt
                item["streamSettings"] = stream
            }
            if options.udp, proto == "vless",
               var settings = item["settings"] as? [String: Any],
               var vnext = settings["vnext"] as? [[String: Any]],
               var first = vnext.first,
               var users = first["users"] as? [[String: Any]],
               var user = users.first,
               user["packetEncoding"] == nil {
                user["packetEncoding"] = "xudp"
                users[0] = user
                first["users"] = users
                vnext[0] = first
                settings["vnext"] = vnext
                item["settings"] = settings
            }
            return item
        }
        root["outbounds"] = outbounds
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return content
        }
        return String(data: out, encoding: .utf8) ?? content
    }

    static func importError(_ message: String) -> NSError {
        NSError(domain: "NodeImport", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - Add node page (Shadowrocket layout, white/black glass)

private enum AddNodeType: String, CaseIterable, Identifiable {
    case subscribe = "Subscribe"
    case shadowsocks = "Shadowsocks"
    case shadowsocksR = "ShadowsocksR"
    case vmess = "Vmess"
    case vless = "VLESS"
    case relay = "Relay"
    case socks5 = "Socks5"
    case socks5TLS = "Socks5 Over TLS"
    case http = "HTTP"
    case https = "HTTPS"
    case http2 = "HTTP2"
    case http3 = "HTTP3"
    case trojan = "Trojan"
    case hysteria = "Hysteria"
    case anyTLS = "AnyTLS"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .subscribe: return "订阅 URL 或 Clash YAML URL"
        case .shadowsocks: return "Shadowsocks 节点"
        case .shadowsocksR: return "ShadowsocksR 节点"
        case .vmess: return "VMess 节点"
        case .vless: return "VLESS 节点"
        case .relay: return "中继节点"
        case .socks5: return "Socks5 代理"
        case .socks5TLS: return "Socks5 over TLS 代理"
        case .http: return "HTTP 代理"
        case .https: return "HTTPS 代理"
        case .http2: return "HTTP2 代理"
        case .http3: return "HTTP3 代理"
        case .trojan: return "Trojan 节点"
        case .hysteria: return "Hysteria 节点"
        case .anyTLS: return "AnyTLS 节点"
        }
    }
}

struct AddNodePage: View {
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var routing: RoutingProfileStore
    @Environment(\.presentationMode) private var presentationMode
    var onSaved: () -> Void

    @State private var type: AddNodeType = .subscribe
    @State private var url = ""
    @State private var server = ""
    @State private var port = ""
    @State private var password = ""
    @State private var uuid = ""
    @State private var method = "aes-128-gcm"
    @State private var transport = "tcp"
    @State private var host = ""
    @State private var path = ""
    @State private var sni = ""
    @State private var udp = true
    @State private var allowInsecure = false
    @State private var tcpFastOpen = false
    @State private var maxCount = ""
    @State private var userAgent = ""
    @State private var filter = ""
    @State private var remark = ""
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var showScanner = false
    @State private var showImporter = false

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    typeCard
                    if type == .subscribe {
                        subscribeCard
                    } else {
                        nodeCard
                    }
                    actionCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(Color.white.ignoresSafeArea())
            .navigationTitle("添加节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.black)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("保存") { save() }
                            .foregroundStyle(Color.black)
                    }
                }
            }
            .alert("保存失败", isPresented: errorBinding, presenting: errorMessage) { _ in
                Button("好", role: .cancel) { errorMessage = nil }
            } message: { message in
                Text(message)
            }
            .fullScreenCover(isPresented: $showScanner) {
                QRScannerPage { scanned in
                    showScanner = false
                    handleScanned(scanned)
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.text, .json, .data],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
        }
        .navigationViewStyle(.stack)
    }

    private var typeCard: some View {
        NavigationLink {
            AddNodeTypePage(selected: $type)
        } label: {
            HStack(spacing: 10) {
                Text("类型")
                    .font(.system(size: 17))
                    .foregroundStyle(Color.black)
                Spacer()
                Text(type.rawValue)
                    .font(.system(size: 15))
                    .foregroundStyle(Brand.Color.secondaryText)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            .frame(minHeight: 52)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassCard(cornerRadius: 16)
    }

    private var subscribeCard: some View {
        VStack(spacing: 0) {
            fieldRow("URL", text: $url, placeholder: "必填", keyboard: .URL)
            divider
            toggleRow("UDP 转发", isOn: $udp)
            divider
            toggleRow("允许不安全", isOn: $allowInsecure)
            divider
            toggleRow("TCP 快速打开", isOn: $tcpFastOpen)
            divider
            fieldRow("最大值", text: $maxCount, placeholder: "不限", keyboard: .numberPad)
            divider
            fieldRow("用户代理", text: $userAgent, placeholder: "默认")
            divider
            secureRow("密码", text: $password, placeholder: "可选")
            divider
            fieldRow("过滤", text: $filter, placeholder: "关键词")
            divider
            fieldRow("备注", text: $remark, placeholder: "可选")
        }
        .glassCard(cornerRadius: 16)
    }

    private var nodeCard: some View {
        VStack(spacing: 0) {
            fieldRow("服务器", text: $server, placeholder: "必填", keyboard: .URL)
            divider
            fieldRow("端口", text: $port, placeholder: "必填", keyboard: .numberPad)
            if needsUUID {
                divider
                fieldRow("UUID", text: $uuid, placeholder: "必填")
            }
            if needsPassword {
                divider
                secureRow("密码", text: $password, placeholder: "必填")
            }
            if type == .shadowsocks || type == .shadowsocksR {
                divider
                fieldRow("加密方法", text: $method, placeholder: "aes-128-gcm")
            }
            if needsTransport {
                divider
                HStack(spacing: 10) {
                    Text("传输")
                        .font(.system(size: 17))
                        .foregroundStyle(Color.black)
                    Spacer()
                    Picker("", selection: $transport) {
                        Text("TCP").tag("tcp")
                        Text("WS").tag("ws")
                        Text("gRPC").tag("grpc")
                    }
                    .pickerStyle(.menu)
                    .tint(Color.black)
                }
                .frame(minHeight: 52)
                .padding(.horizontal, 14)
                divider
                fieldRow("Host", text: $host, placeholder: "可选", keyboard: .URL)
                divider
                fieldRow("Path", text: $path, placeholder: "可选")
                divider
                fieldRow("SNI", text: $sni, placeholder: "可选", keyboard: .URL)
            }
            divider
            toggleRow("UDP 转发", isOn: $udp)
            divider
            toggleRow("允许不安全", isOn: $allowInsecure)
            divider
            toggleRow("TCP 快速打开", isOn: $tcpFastOpen)
            divider
            fieldRow("备注", text: $remark, placeholder: "可选")
        }
        .glassCard(cornerRadius: 16)
    }

    private var actionCard: some View {
        VStack(spacing: 0) {
            Button { showScanner = true } label: {
                actionRow(icon: "qrcode.viewfinder", title: "扫描二维码")
            }
            .buttonStyle(.plain)
            divider
            Button { showImporter = true } label: {
                actionRow(icon: "square.and.arrow.down", title: "导入")
            }
            .buttonStyle(.plain)
        }
        .glassCard(cornerRadius: 16)
    }

    private func actionRow(icon: String, title: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.black)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 17))
                .foregroundStyle(Color.black)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.Color.secondaryText)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
    }

    private var divider: some View {
        Divider().background(Color.black.opacity(0.08)).padding(.leading, 14)
    }

    private func fieldRow(_ title: String, text: Binding<String>, placeholder: String, keyboard: UIKeyboardType = .default) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 17))
                .foregroundStyle(Color.black)
            Spacer(minLength: 12)
            TextField(placeholder, text: text)
                .font(.system(size: 15))
                .foregroundStyle(Color.black)
                .multilineTextAlignment(.trailing)
                .keyboardType(keyboard)
                .autocapitalization(.none)
                .disableAutocorrection(true)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
    }

    private func secureRow(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 17))
                .foregroundStyle(Color.black)
            Spacer(minLength: 12)
            SecureField(placeholder, text: text)
                .font(.system(size: 15))
                .foregroundStyle(Color.black)
                .multilineTextAlignment(.trailing)
                .autocapitalization(.none)
                .disableAutocorrection(true)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 17))
                .foregroundStyle(Color.black)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(Brand.Color.neon)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
    }

    private var needsUUID: Bool { type == .vmess || type == .vless }
    private var needsPassword: Bool {
        [.shadowsocks, .shadowsocksR, .socks5, .socks5TLS, .http, .https, .http2, .http3, .trojan, .hysteria, .anyTLS].contains(type)
    }
    private var needsTransport: Bool {
        [.vmess, .vless, .trojan].contains(type)
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                if type == .subscribe {
                    let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        throw NodeImportService.importError("URL 必填")
                    }
                    var options = NodeImportService.SubscriptionOptions()
                    options.udp = udp
                    options.allowInsecure = allowInsecure
                    options.tcpFastOpen = tcpFastOpen
                    options.maxCount = Int(maxCount)
                    options.userAgent = userAgent.trimmingCharacters(in: .whitespaces)
                    options.password = password
                    options.filter = filter
                    options.remark = remark.trimmingCharacters(in: .whitespaces)
                    try await NodeImportService.importSubscription(
                        urlString: trimmed, options: options, store: store, routing: routing
                    )
                } else {
                    try saveLocalNode()
                }
                onSaved()
                presentationMode.wrappedValue.dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func saveLocalNode() throws {
        let hostValue = server.trimmingCharacters(in: .whitespaces)
        guard !hostValue.isEmpty, let portValue = Int(port), (1...65535).contains(portValue) else {
            throw NodeImportService.importError("服务器和端口必填")
        }
        if needsUUID, uuid.trimmingCharacters(in: .whitespaces).isEmpty {
            throw NodeImportService.importError("UUID 必填")
        }
        if needsPassword, password.isEmpty, ![.socks5, .http, .https, .http2].contains(type) {
            throw NodeImportService.importError("密码必填")
        }
        let name = remark.trimmingCharacters(in: .whitespaces).isEmpty
            ? "\(type.rawValue) \(hostValue)"
            : remark.trimmingCharacters(in: .whitespaces)

        switch type {
        case .relay:
            throw NodeImportService.importError("Relay 中继当前内核不支持，已不保存假节点")
        case .http3:
            throw NodeImportService.importError("HTTP3 当前内核不支持，已不保存假节点")
        case .shadowsocksR:
            let yaml = """
            proxies:
              - name: "\(name)"
                type: ssr
                server: \(hostValue)
                port: \(portValue)
                cipher: \(method)
                password: "\(password)"
                protocol: origin
                obfs: plain
                udp: \(udp)
            """
            guard let cfg = store.create(name: name, type: .mihomo, content: yaml) else {
                throw NodeImportService.importError("保存失败")
            }
            store.setActive(cfg)
        case .hysteria, .anyTLS:
            let outbound: [String: Any] = type == .hysteria
                ? [
                    "type": "hysteria2", "tag": "proxy",
                    "server": hostValue, "server_port": portValue,
                    "password": password,
                    "tls": ["enabled": true, "server_name": sni.isEmpty ? hostValue : sni, "insecure": allowInsecure],
                ]
                : [
                    "type": "anytls", "tag": "proxy",
                    "server": hostValue, "server_port": portValue,
                    "password": password,
                    "tls": ["enabled": true, "server_name": sni.isEmpty ? hostValue : sni, "insecure": allowInsecure],
                ]
            let root: [String: Any] = ["outbounds": [outbound, ["type": "direct", "tag": "direct"]], "remarks": name]
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            guard let cfg = store.create(name: name, type: .singbox, content: String(data: data, encoding: .utf8) ?? "") else {
                throw NodeImportService.importError("保存失败")
            }
            store.setActive(cfg)
        default:
            let outbound = xrayOutbound(name: name, server: hostValue, port: portValue)
            let root: [String: Any] = [
                "remarks": name,
                "inbounds": [["tag": "socks-in", "port": 10808, "listen": "127.0.0.1", "protocol": "socks", "settings": ["udp": true]]],
                "outbounds": [outbound, ["tag": "direct", "protocol": "freedom"], ["tag": "block", "protocol": "blackhole"]],
                "routing": ["domainStrategy": "AsIs", "rules": [["type": "field", "network": "tcp,udp", "outboundTag": "proxy"]]],
            ]
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            guard let cfg = store.create(name: name, type: .xray, content: String(data: data, encoding: .utf8) ?? "") else {
                throw NodeImportService.importError("保存失败")
            }
            store.setActive(cfg)
        }
    }

    private func xrayOutbound(name: String, server: String, port: Int) -> [String: Any] {
        var stream: [String: Any] = [:]
        if needsTransport {
            stream["network"] = transport
            stream["security"] = "tls"
            stream["tlsSettings"] = [
                "serverName": sni.isEmpty ? (host.isEmpty ? server : host) : sni,
                "allowInsecure": allowInsecure,
            ]
            if transport == "ws" {
                stream["wsSettings"] = [
                    "path": path.isEmpty ? "/" : path,
                    "headers": ["Host": host.isEmpty ? server : host],
                ]
            } else if transport == "grpc" {
                stream["grpcSettings"] = ["serviceName": path]
            }
        }
        if type == .socks5TLS || type == .https || type == .http2 {
            stream["security"] = "tls"
            stream["tlsSettings"] = [
                "serverName": sni.isEmpty ? server : sni,
                "allowInsecure": allowInsecure,
            ]
        }
        if tcpFastOpen {
            stream["sockopt"] = ["tcpFastOpen": true]
        }

        var outbound: [String: Any] = ["tag": "proxy", "remark": name]
        switch type {
        case .shadowsocks:
            outbound["protocol"] = "shadowsocks"
            outbound["settings"] = ["servers": [[
                "address": server, "port": port, "method": method, "password": password,
                "uot": udp,
            ]]]
        case .vmess, .vless:
            outbound["protocol"] = type == .vmess ? "vmess" : "vless"
            var user: [String: Any] = ["id": uuid.trimmingCharacters(in: .whitespaces)]
            if type == .vless {
                user["encryption"] = "none"
                if udp { user["packetEncoding"] = "xudp" }
            } else {
                user["security"] = "auto"
            }
            outbound["settings"] = ["vnext": [["address": server, "port": port, "users": [user]]]]
        case .trojan:
            outbound["protocol"] = "trojan"
            outbound["settings"] = ["servers": [["address": server, "port": port, "password": password]]]
            if stream["security"] == nil {
                stream["security"] = "tls"
                stream["tlsSettings"] = [
                    "serverName": sni.isEmpty ? server : sni,
                    "allowInsecure": allowInsecure,
                ]
            }
        case .socks5, .socks5TLS:
            outbound["protocol"] = "socks"
            var entry: [String: Any] = ["address": server, "port": port]
            if !password.isEmpty {
                entry["users"] = [["user": "", "pass": password]]
            }
            outbound["settings"] = ["servers": [entry]]
        case .http, .https, .http2:
            outbound["protocol"] = "http"
            var entry: [String: Any] = ["address": server, "port": port]
            if !password.isEmpty {
                entry["users"] = [["user": "", "pass": password]]
            }
            outbound["settings"] = ["servers": [entry]]
        default:
            outbound["protocol"] = "freedom"
        }
        if !stream.isEmpty {
            outbound["streamSettings"] = stream
        }
        return outbound
    }

    private func handleScanned(_ scanned: String) {
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await NodeImportService.importText(scanned, store: store, routing: routing)
                onSaved()
                presentationMode.wrappedValue.dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let fileURL = urls.first else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                let accessed = fileURL.startAccessingSecurityScopedResource()
                defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                try await NodeImportService.importText(text, store: store, routing: routing)
                onSaved()
                presentationMode.wrappedValue.dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct AddNodeTypePage: View {
    @Binding var selected: AddNodeType
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section {
                    typeRow(.subscribe)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("选择类型")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Brand.Color.secondaryText)
                        .padding(.leading, 4)
                    section {
                        ForEach(Array(AddNodeType.allCases.dropFirst().enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Divider().background(Color.black.opacity(0.08)).padding(.leading, 14)
                            }
                            typeRow(item)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(Color.white.ignoresSafeArea())
        .navigationTitle("类型")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .glassCard(cornerRadius: 16)
    }

    private func typeRow(_ item: AddNodeType) -> some View {
        Button {
            selected = item
            presentationMode.wrappedValue.dismiss()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.rawValue)
                        .font(.system(size: 17))
                        .foregroundStyle(Color.black)
                    Text(item.subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
                Spacer()
                if selected == item {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Brand.Color.neon)
                }
            }
            .frame(minHeight: 54)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - QR scanner (shared by home left button and add page)

struct QRScannerPage: View {
    var onScanned: (String) -> Void
    @Environment(\.presentationMode) private var presentationMode
    @State private var authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @State private var denied = AVCaptureDevice.authorizationStatus(for: .video) == .denied
        || AVCaptureDevice.authorizationStatus(for: .video) == .restricted

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if authorized {
                QRScannerView { value in
                    onScanned(value)
                }
                .ignoresSafeArea()
            } else if denied {
                VStack(spacing: 14) {
                    Text("相机权限未开启")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.white)
                    Text("去设置里允许相机后回来扫码")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.white.opacity(0.7))
                    Button("去设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.white))
                }
                .padding(24)
            } else {
                ProgressView().tint(Color.white)
            }
            VStack {
                HStack {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .frame(width: 44, height: 44)
                    }
                    Spacer()
                    Text("扫描二维码")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                Spacer()
            }
        }
        .onAppear {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    DispatchQueue.main.async {
                        authorized = granted
                        denied = !granted
                    }
                }
            }
        }
    }
}

private struct QRScannerView: UIViewControllerRepresentable {
    var onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onScanned = onScanned
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.startRunning()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            session.stopRunning()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !didScan,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue, !value.isEmpty else { return }
        didScan = true
        session.stopRunning()
        onScanned?(value)
    }
}

// MARK: - Local node edit

private struct LocalNodeEditSheet: View {
    var node: SRNode
    var onSaved: () -> Void
    @EnvironmentObject private var store: ConfigurationStore
    @Environment(\.presentationMode) private var presentationMode
    @State private var name: String
    @State private var link = ""
    @State private var errorMessage: String?

    init(node: SRNode, onSaved: @escaping () -> Void) {
        self.node = node
        self.onSaved = onSaved
        _name = State(initialValue: node.name)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text("备注")
                            .font(.system(size: 17))
                            .foregroundStyle(Color.black)
                        Spacer(minLength: 12)
                        TextField("节点名", text: $name)
                            .font(.system(size: 15))
                            .multilineTextAlignment(.trailing)
                    }
                    .frame(minHeight: 52)
                    .padding(.horizontal, 14)
                    Divider().background(Color.black.opacity(0.08)).padding(.leading, 14)
                    HStack(spacing: 10) {
                        Text("链接")
                            .font(.system(size: 17))
                            .foregroundStyle(Color.black)
                        Spacer(minLength: 12)
                        TextField("替换链接 可选", text: $link)
                            .font(.system(size: 15))
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                    .frame(minHeight: 52)
                    .padding(.horizontal, 14)
                }
                .glassCard(cornerRadius: 16)
                Spacer()
            }
            .padding(16)
            .background(Color.white.ignoresSafeArea())
            .navigationTitle("编辑本地节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .alert("保存失败", isPresented: errorBinding, presenting: errorMessage) { _ in
                Button("好", role: .cancel) { errorMessage = nil }
            } message: { message in
                Text(message)
            }
        }
        .navigationViewStyle(.stack)
        .presentationDetentsIfAvailable()
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    private func save() {
        guard let config = store.configurations.first(where: { $0.id == node.configID }) else {
            presentationMode.wrappedValue.dismiss()
            return
        }
        let trimmedLink = link.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmedLink.isEmpty {
                // Rename remark/tag display name in place.
                store.update(config, name: name, content: renamedContent(config.content))
            } else {
                let built = try ShareLinkToXray.xrayConfig(fromShareLinks: [trimmedLink])
                if let remaining = HomeView.removingNode(tag: node.tag, from: config.content) {
                    // Multi-node local config: keep the rest, add replaced node separately.
                    store.update(config, content: remaining)
                    if let cfg = store.create(name: name.isEmpty ? built.name : name, type: .xray, content: built.json) {
                        store.setActive(cfg)
                    }
                } else {
                    store.update(config, name: name.isEmpty ? built.name : name, type: .xray, content: built.json)
                    store.setActive(config)
                }
            }
            onSaved()
            presentationMode.wrappedValue.dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func renamedContent(_ content: String) -> String {
        guard let data = content.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var outbounds = root["outbounds"] as? [[String: Any]] else {
            return content
        }
        for index in outbounds.indices where (outbounds[index]["tag"] as? String) == node.tag {
            outbounds[index]["remark"] = name
        }
        root["outbounds"] = outbounds
        root["remarks"] = name
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return content
        }
        return String(data: out, encoding: .utf8) ?? content
    }
}

private final class LatencyConnectionBox {
    var connection: NWConnection?
}

private final class LatencyResumeBox {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int?, Never>?
    init(_ continuation: CheckedContinuation<Int?, Never>) { self.continuation = continuation }
    func resume(_ value: Int?) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

private struct LatencyEntry {
    var key: String
    var host: String
    var port: Int
    var ids: [String]
}
