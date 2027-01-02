//
//  HomeView.swift
//  DecoderSec
//
//  代理首页 — Shadowrocket 式分组：当前节点 + 开关 / 全局路由 /
//  连通性测试，节点按订阅与本地分组。旧仪表盘卡整页移除。
//

import Network
import NetworkExtension
import SwiftUI
import Combine
import UniformTypeIdentifiers

// MARK: - Node / group model (parsed from stored configurations)

private struct SRNode: Identifiable, Hashable {
    var configID: UUID
    var configName: String
    var core: CoreType
    var tag: String
    var name: String
    var proto: String?
    var transport: String?
    var udp: Bool
    var address: String?
    var port: Int?

    var id: String { "\(configID.uuidString)|\(tag)" }

    var subtitle: String {
        var parts: [String] = []
        if let proto, !proto.isEmpty { parts.append(proto.uppercased()) }
        if let transport, !transport.isEmpty { parts.append(transport.uppercased()) }
        if udp { parts.append("UDP") }
        return parts.isEmpty ? "—" : parts.joined(separator: " / ")
    }
}

private struct SRGroup: Identifiable, Hashable {
    var id: String
    var title: String
    var configID: UUID?
    var core: CoreType?
    var isLocal: Bool
    var sourceHost: String?
    var nodes: [SRNode]
}

private enum LatencyState: Equatable {
    case testing
    case ms(Int)
    case timeout
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var routing: RoutingProfileStore
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var paletteStore = PaletteStore.shared
    @ObservedObject private var modeStore = ProxyModeStore.shared

    @State private var groups: [SRGroup] = []
    @State private var collapsed: Set<String> = []
    @State private var latencies: [String: LatencyState] = [:]
    @State private var testingAll = false
    @State private var switching = false
    @State private var refreshingGroups: Set<String> = []
    @State private var showSubscribe = false
    @State private var showConfigurations = false
    @State private var showRouting = false
    @State private var fileImporting = false
    @State private var importErrorMessage: String?
    @State private var infoNode: SRNode?
    @State private var infoGroup: SRGroup?

    private var allNodes: [SRNode] { groups.flatMap(\.nodes) }

    private var currentNode: SRNode? {
        guard let active = store.active else { return nil }
        let nodes = allNodes.filter { $0.configID == active.id }
        guard !nodes.isEmpty else { return nil }
        let tag = XrayNodeSelection.selectedTag(for: active.id)
        return nodes.first(where: { $0.tag == tag }) ?? nodes.first
    }

    private var configSignature: String {
        store.configurations
            .map { "\($0.id.uuidString)|\($0.name)|\($0.type)|\($0.sourceURL ?? "")|\($0.updatedAt.timeIntervalSince1970)|\($0.content.count)" }
            .joined(separator: ";")
    }

    var body: some View {
        NavigationView {
            ZStack {
                background
                VStack(spacing: 0) {
                    header
                    ScrollView {
                        VStack(spacing: 18) {
                            topCard
                            ForEach(groups) { group in
                                groupCard(group)
                            }
                            if allNodes.isEmpty {
                                emptyGuide
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 6)
                        .padding(.bottom, 110)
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
            .sheet(isPresented: $showSubscribe) { SubscribeSheet() }
            .sheet(isPresented: $showConfigurations) {
                NavigationView { ConfigurationsView() }
                    .navigationViewStyle(.stack)
            }
            .sheet(isPresented: $showRouting) { routingSheet }
            .sheet(item: $infoNode) { node in nodeInfoSheet(node) }
            .sheet(item: $infoGroup) { group in groupInfoSheet(group) }
            .fileImporter(
                isPresented: $fileImporting,
                allowedContentTypes: [.json, .yaml, .text, .data, .item],
                allowsMultipleSelection: false
            ) { result in
                handleFileImport(result)
            }
            .onAppear {
                collapsed = Set(UserDefaults.standard.stringArray(forKey: "decoder.home.collapsedGroups") ?? [])
                rebuildGroups()
            }
            .onChange(of: configSignature) { _ in rebuildGroups() }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: Background / header

    private var background: some View {
        ZStack {
            if let bg = backgroundStore.image {
                Image(uiImage: bg)
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .opacity(themeStore.glassOpacity)
                    .ignoresSafeArea()
            } else {
                Brand.Color.void.ignoresSafeArea()
            }
        }
    }

    private var header: some View {
        // 正常安全区内排版：标题与按钮和状态栏/灵动岛留出空隙，
        // 滚动内容在 header 下方，不顶状态栏。
        HStack(spacing: 12) {
            Button {
                fileImporting = true
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Brand.Color.primaryText)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("导入文件")

            Spacer()

            Text("代理")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(Brand.Color.primaryText)

            Spacer()

            Menu {
                Button { showSubscribe = true } label: {
                    Label("添加订阅", systemImage: "link")
                }
                Button { fileImporting = true } label: {
                    Label("导入文件", systemImage: "doc")
                }
                Button { showConfigurations = true } label: {
                    Label("配置管理", systemImage: "folder")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Brand.Color.primaryText)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .accessibilityLabel("添加")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    // MARK: Top card (current node / routing / latency test)

    private var topCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentNode.map { displayName(of: $0) } ?? store.active?.name ?? "未选择节点")
                        .font(Brand.Font.callout(16))
                        .foregroundStyle(Brand.Color.primaryText)
                        .lineLimit(1)
                    Text(statusText)
                        .font(Brand.Font.mono(11))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
                Spacer(minLength: 8)
                if tunnel.status.isTransitioning || switching {
                    ProgressView().tint(Brand.Color.neon)
                }
                Toggle("", isOn: connectionBinding)
                    .labelsHidden()
                    .tint(Brand.Color.neon)
                    .disabled(!tunnel.isReady || store.active == nil || switching)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)

            rowDivider

            Button { showRouting = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(width: 28)
                    Text("全局路由")
                        .font(Brand.Font.callout(16))
                        .foregroundStyle(Brand.Color.primaryText)
                    Spacer()
                    Text("\(modeStore.mode.label) · \(store.selectedCore.displayName)")
                        .font(Brand.Font.callout(14))
                        .foregroundStyle(Brand.Color.secondaryText)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            rowDivider

            Button { testAllNodes() } label: {
                HStack(spacing: 12) {
                    Image(systemName: "speedometer")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(width: 28)
                    Text("连通性测试")
                        .font(Brand.Font.callout(16))
                        .foregroundStyle(Brand.Color.primaryText)
                    Spacer()
                    if testingAll {
                        ProgressView().tint(Brand.Color.neon)
                    } else if let summary = latencySummary {
                        Text(summary)
                            .font(Brand.Font.mono(12, weight: .semibold))
                            .foregroundStyle(Brand.Color.secondaryText)
                    }
                    Text("T")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Brand.Color.primaryText)
                        .frame(width: 28, height: 28)
                        .overlay(Circle().stroke(Brand.Color.hairline, lineWidth: 1.2))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(testingAll || allNodes.isEmpty)
        }
        .brandPanel(cornerRadius: 28)
    }

    private var rowDivider: some View {
        Divider()
            .background(Brand.Color.hairline.opacity(0.5))
            .padding(.leading, 56)
            .padding(.trailing, 16)
    }

    private var latencySummary: String? {
        let done = latencies.values.filter { $0 != .testing }
        guard !done.isEmpty else { return nil }
        let ok = done.filter { if case .ms = $0 { return true }; return false }.count
        return "\(ok)/\(done.count) 通"
    }

    private var connectionBinding: Binding<Bool> {
        Binding(
            get: { tunnel.status.isActive },
            set: { on in
                guard let active = store.active else {
                    if on { showSubscribe = true }
                    return
                }
                Task { @MainActor in
                    await tunnel.setEnabled(on, configuration: active)
                }
            }
        )
    }

    private var statusText: String {
        if !tunnel.isReady { return "加载中" }
        switch tunnel.status {
        case .connected: return "已连接"
        case .connecting: return "连接中…"
        case .disconnecting: return "断开中…"
        case .reasserting: return "重连中…"
        case .disconnected: return "未连接"
        case .invalid: return "未配置"
        @unknown default: return "未知"
        }
    }

    // MARK: Groups

    private func groupCard(_ group: SRGroup) -> some View {
        let isCollapsed = collapsed.contains(group.id)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    toggleCollapsed(group.id)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Brand.Color.secondaryText)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title)
                                .font(Brand.Font.callout(17))
                                .foregroundStyle(Brand.Color.primaryText)
                                .lineLimit(1)
                            Text(groupSubtitle(group))
                                .font(Brand.Font.mono(10))
                                .foregroundStyle(Brand.Color.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if !group.isLocal, let configID = group.configID {
                    if refreshingGroups.contains(group.id) {
                        ProgressView().tint(Brand.Color.neon).frame(width: 36, height: 36)
                    } else {
                        Button { refreshGroup(group, configID: configID) } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Brand.Color.primaryText)
                                .frame(width: 36, height: 36)
                                .glassCircle()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("刷新订阅")
                    }
                }
                Button { infoGroup = group } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 19))
                        .foregroundStyle(Brand.Color.secondaryText)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("分组信息")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)

            if !isCollapsed {
                if group.nodes.isEmpty {
                    Divider().background(Brand.Color.hairline.opacity(0.5))
                        .padding(.leading, 44).padding(.trailing, 16)
                    HStack(spacing: 10) {
                        Text(group.isLocal ? "暂无本地节点" : "暂无节点，点刷新更新订阅")
                            .font(Brand.Font.callout(14))
                            .foregroundStyle(Brand.Color.secondaryText)
                        Spacer()
                        if group.isLocal {
                            Button("添加订阅") { showSubscribe = true }
                                .font(Brand.Font.callout(14))
                                .foregroundStyle(Brand.Color.neon)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 15)
                } else {
                    ForEach(group.nodes) { node in
                        Divider().background(Brand.Color.hairline.opacity(0.5))
                            .padding(.leading, 44).padding(.trailing, 16)
                        nodeRow(node)
                    }
                }
            }
        }
        .brandPanel(cornerRadius: 28)
        .animation(.easeInOut(duration: 0.22), value: isCollapsed)
    }

    private func groupSubtitle(_ group: SRGroup) -> String {
        var parts: [String] = []
        if let core = group.core { parts.append(core.displayName) }
        parts.append("\(group.nodes.count) 个节点")
        if let host = group.sourceHost { parts.append(host) }
        return parts.joined(separator: " · ")
    }

    private func nodeRow(_ node: SRNode) -> some View {
        let selected = currentNode?.id == node.id
        return HStack(spacing: 10) {
            Circle()
                .fill(selected ? Brand.Color.neon : Color.clear)
                .frame(width: 8, height: 8)
            flagView(for: node)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(of: node))
                    .font(Brand.Font.callout(15))
                    .foregroundStyle(Brand.Color.primaryText)
                    .lineLimit(1)
                Text(node.subtitle)
                    .font(Brand.Font.mono(10))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            latencyView(node)
            Button { infoNode = node } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 18))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .frame(width: 34, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("节点信息")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            selected ? Brand.Color.neon.opacity(0.13) : Color.clear,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { select(node) }
    }

    @ViewBuilder
    private func latencyView(_ node: SRNode) -> some View {
        switch latencies[node.id] {
        case .testing:
            ProgressView().tint(Brand.Color.neon).frame(width: 44)
        case .ms(let value):
            Text("\(value)ms")
                .font(Brand.Font.mono(12, weight: .semibold))
                .foregroundStyle(value < 150 ? Color.green : (value < 400 ? Color.orange : Brand.Color.danger))
                .frame(minWidth: 44, alignment: .trailing)
        case .timeout:
            Text("超时")
                .font(Brand.Font.callout(12))
                .foregroundStyle(Brand.Color.danger)
                .frame(minWidth: 44, alignment: .trailing)
        case nil:
            Text("—")
                .font(Brand.Font.mono(12))
                .foregroundStyle(Brand.Color.secondaryText)
                .frame(minWidth: 44, alignment: .trailing)
        }
    }

    private func flagView(for node: SRNode) -> some View {
        ZStack {
            Circle().fill(.ultraThinMaterial)
            Circle().strokeBorder(.white.opacity(0.55), lineWidth: 0.8)
            if let flag = flagEmoji(for: node.name) {
                Text(flag).font(.system(size: 19))
            } else {
                Image(systemName: "globe")
                    .font(.system(size: 16))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
        }
        .frame(width: 36, height: 36)
    }

    private var emptyGuide: some View {
        VStack(spacing: 12) {
            Text("还没有节点")
                .font(Brand.Font.callout(16))
                .foregroundStyle(Brand.Color.primaryText)
            Text("导入订阅链接后，节点会按分组显示在这里。")
                .font(Brand.Font.body(14))
                .foregroundStyle(Brand.Color.secondaryText)
                .multilineTextAlignment(.center)
            Button { showSubscribe = true } label: {
                Text("添加订阅")
                    .font(Brand.Font.callout(15))
                    .foregroundStyle(Brand.Color.primaryText)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .glassCapsule()
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .brandPanel(cornerRadius: 28)
    }

    // MARK: Sheets

    private var routingSheet: some View {
        NavigationView {
            VStack(spacing: 10) {
                ForEach(ProxyMode.allCases) { mode in
                    Button {
                        applyMode(mode)
                    } label: {
                        HStack {
                            Text(mode.label)
                                .font(Brand.Font.callout(16))
                                .foregroundStyle(Brand.Color.primaryText)
                            Spacer()
                            if modeStore.mode == mode {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(Brand.Color.neon)
                            }
                        }
                        .padding(16)
                        .brandPanel(cornerRadius: 18)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Text("内核")
                    .font(Brand.Font.callout(14))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10)
                ForEach(CoreType.allCases) { core in
                    Button {
                        applyCore(core)
                    } label: {
                        HStack {
                            Text(core.displayName)
                                .font(Brand.Font.callout(16))
                                .foregroundStyle(Brand.Color.primaryText)
                            Spacer()
                            if store.selectedCore == core {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(Brand.Color.neon)
                            }
                        }
                        .padding(16)
                        .brandPanel(cornerRadius: 18)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Text("规则走分流，全局全部走节点，直连全部直连。已连接时切换路由或内核会自动重连生效。")
                    .font(Brand.Font.body(13))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                Spacer()
            }
            .padding(20)
            .background(Brand.Color.void.ignoresSafeArea())
            .navigationTitle("全局路由与内核")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showRouting = false }
                }
            }
        }
        .navigationViewStyle(.stack)
        .presentationDetentsIfAvailable()
    }

    private func nodeInfoSheet(_ node: SRNode) -> some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 0) {
                infoRow("节点", displayName(of: node))
                infoRow("协议", node.subtitle)
                infoRow("地址", node.address ?? "—")
                infoRow("端口", node.port.map(String.init) ?? "—")
                infoRow("所属配置", node.configName)
                infoRow("内核", node.core.displayName)
                infoRow("延迟", latencyText(node))
                Button {
                    infoNode = nil
                    select(node)
                } label: {
                    Text(currentNode?.id == node.id ? "当前节点" : "设为当前节点")
                        .font(Brand.Font.callout(15))
                        .foregroundStyle(Brand.Color.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .glassCapsule()
                }
                .buttonStyle(.plain)
                .disabled(currentNode?.id == node.id)
                .padding(.top, 18)
                Spacer()
            }
            .padding(20)
            .background(Brand.Color.void.ignoresSafeArea())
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
                infoRow("类型", group.isLocal ? "本地节点" : "订阅")
                if let core = group.core { infoRow("内核", core.displayName) }
                infoRow("节点数", "\(group.nodes.count)")
                if let host = group.sourceHost { infoRow("订阅来源", host) }
                if !group.isLocal, let configID = group.configID {
                    Button {
                        infoGroup = nil
                        refreshGroup(group, configID: configID)
                    } label: {
                        Text("刷新订阅")
                            .font(Brand.Font.callout(15))
                            .foregroundStyle(Brand.Color.primaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .glassCapsule()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 18)
                }
                Button {
                    infoGroup = nil
                    showConfigurations = true
                } label: {
                    Text("配置管理")
                        .font(Brand.Font.callout(15))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(20)
            .background(Brand.Color.void.ignoresSafeArea())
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
        HStack(alignment: .top, spacing: 16) {
            Text(title)
                .font(Brand.Font.callout(14))
                .foregroundStyle(Brand.Color.secondaryText)
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(Brand.Font.callout(14))
                .foregroundStyle(Brand.Color.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 10)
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
        let wasActive = tunnel.status.isActive
        Task { @MainActor in
            switching = true
            defer { switching = false }
            if wasActive {
                await tunnel.setEnabled(false, configuration: store.active)
                await tunnel.waitForTerminalStatus()
            }
            store.selectedCore = node.core
            store.setActive(config)
            XrayNodeSelection.setSelectedTag(node.tag, for: node.configID)
            if wasActive {
                await tunnel.setEnabled(true, configuration: config)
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
            await tunnel.setEnabled(false, configuration: active)
            await tunnel.waitForTerminalStatus()
            await tunnel.setEnabled(true, configuration: active)
        }
    }

    private func applyCore(_ core: CoreType) {
        guard store.selectedCore != core else { return }
        let wasActive = tunnel.status.isActive
        Task { @MainActor in
            switching = true
            defer { switching = false }
            if wasActive {
                await tunnel.setEnabled(false, configuration: store.active)
                await tunnel.waitForTerminalStatus()
            }
            store.selectedCore = core
            if wasActive, let active = store.active {
                await tunnel.setEnabled(true, configuration: active)
            }
        }
    }

    private func testAllNodes() {
        let targets = allNodes.filter { $0.address != nil && $0.port != nil }
        guard !targets.isEmpty, !testingAll else { return }
        testingAll = true
        for node in targets { latencies[node.id] = .testing }
        Task { @MainActor in
            defer { testingAll = false }
            let chunkSize = 12
            var index = 0
            while index < targets.count {
                let chunk = Array(targets[index..<min(index + chunkSize, targets.count)])
                await withTaskGroup(of: (String, Int?).self) { group in
                    for node in chunk {
                        group.addTask {
                            let ms = await Self.tcpLatency(host: node.address ?? "", port: node.port ?? 0)
                            return (node.id, ms)
                        }
                    }
                    for await (id, ms) in group {
                        latencies[id] = ms.map(LatencyState.ms) ?? .timeout
                    }
                }
                index += chunkSize
            }
        }
    }

    private static func tcpLatency(host: String, port: Int) async -> Int? {
        guard !host.isEmpty, port > 0, port <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let start = Date()
        return await withCheckedContinuation { continuation in
            let box = ResumeBox(continuation)
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let queue = DispatchQueue(label: "decoder.latency", qos: .userInitiated)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
                    connection.cancel()
                    box.resume(ms)
                case .failed, .waiting:
                    connection.cancel()
                    box.resume(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) {
                connection.cancel()
                box.resume(nil)
            }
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

    private func handleFileImport(_ result: Result<[URL], Error>) {
        let core = store.selectedCore
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let content = try String(contentsOf: url, encoding: .utf8)
                let name = url.deletingPathExtension().lastPathComponent
                store.create(name: name.isEmpty ? "导入配置" : name, type: core, content: content)
                rebuildGroups()
            } catch {
                importErrorMessage = "读取失败：\(error.localizedDescription)"
            }
        case .failure(let err):
            importErrorMessage = err.localizedDescription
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

    // MARK: Group building / parsing

    private func rebuildGroups() {
        var localNodes: [SRNode] = []
        var subscriptionGroups: [SRGroup] = []
        for config in store.configurations {
            let nodes = Self.parseNodes(from: config)
            if config.sourceURL != nil {
                subscriptionGroups.append(SRGroup(
                    id: config.id.uuidString,
                    title: config.name,
                    configID: config.id,
                    core: config.coreType,
                    isLocal: false,
                    sourceHost: config.sourceURL.flatMap { URL(string: $0)?.host },
                    nodes: nodes
                ))
            } else {
                localNodes.append(contentsOf: nodes)
            }
        }
        groups = [SRGroup(
            id: "local",
            title: "本地节点",
            configID: nil,
            core: nil,
            isLocal: true,
            sourceHost: nil,
            nodes: localNodes
        )] + subscriptionGroups
    }

    private static func parseNodes(from config: Configuration) -> [SRNode] {
        if config.coreType == .mihomo {
            return parseMihomoNodes(from: config)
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
            let udpProtos: Set<String> = ["hysteria2", "hy2", "hysteria", "tuic", "wireguard"]
            let udp = (item["udp"] as? Bool) ?? udpProtos.contains(proto)

            return SRNode(
                configID: config.id,
                configName: config.name,
                core: config.coreType,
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

    private static func parseMihomoNodes(from config: Configuration) -> [SRNode] {
        var nodes: [SRNode] = []
        var inProxies = false
        var current: [String: String] = [:]

        func flush() {
            guard let name = current["name"], !name.isEmpty else { current = [:]; return }
            let proto = current["type"]?.lowercased()
            nodes.append(SRNode(
                configID: config.id,
                configName: config.name,
                core: config.coreType,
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
        var name = node.name.trimmingCharacters(in: .whitespaces)
        // 名字自带国旗时，行首圆圈已显示国旗，正文去掉重复旗帜。
        let scalars = Array(name.unicodeScalars)
        if scalars.count >= 2,
           (0x1F1E6...0x1F1FF).contains(scalars[0].value),
           (0x1F1E6...0x1F1FF).contains(scalars[1].value) {
            name = String(String.UnicodeScalarView(scalars.dropFirst(2)))
                .trimmingCharacters(in: .whitespaces)
        }
        return name.isEmpty ? node.name : name
    }

    private func flagEmoji(for name: String) -> String? {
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

// MARK: - Helpers

private final class ResumeBox {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int?, Never>?

    init(_ continuation: CheckedContinuation<Int?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Int?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

private extension View {
    /// 全透明液态玻璃圆按钮（iOS 26 用系统 glassEffect interactive，
    /// 旧系统退回 ultraThinMaterial）。
    @ViewBuilder
    func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.background {
                Color.clear.glassEffect(.clear.interactive(), in: Circle())
            }
        } else {
            self.background {
                Circle().fill(.ultraThinMaterial)
                    .overlay(Circle().strokeBorder(.white.opacity(0.55), lineWidth: 0.8))
            }
        }
    }

    @ViewBuilder
    func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.background {
                Color.clear.glassEffect(.clear.interactive(), in: Capsule())
            }
        } else {
            self.background {
                Capsule().fill(.ultraThinMaterial)
                    .overlay(Capsule().strokeBorder(.white.opacity(0.55), lineWidth: 0.8))
            }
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
