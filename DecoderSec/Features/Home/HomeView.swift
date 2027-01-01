//
//  HomeView.swift
//  DecoderSec
//
//  decoder sec. home — one composition: brand, status, connect.
//

import NetworkExtension
import SwiftUI
import Combine

struct HomeView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var paletteStore = PaletteStore.shared
    @ObservedObject private var modeStore = ProxyModeStore.shared
    @State private var coreSwitchBlocked = false
    @State private var pulse = false
    @State private var showSubscribe = false
    @State private var showNodeDrawer = false
    @State private var heroAppeared = false
    @State private var metricsTick = 0

    var body: some View {
        NavigationView {
            ZStack {
                if let bg = backgroundStore.image {
                    Image(uiImage: bg)
                        .resizable()
                        .scaledToFill()
                        .ignoresSafeArea()
                    Rectangle().fill(.ultraThinMaterial).opacity(themeStore.glassOpacity).ignoresSafeArea()
                } else {
                    Brand.Color.void.ignoresSafeArea()
                    ambientBackground
                }

                ScrollView {
                    VStack(spacing: 0) {
                        brandHero
                            .padding(.top, 22)
                            .padding(.bottom, 12)
                            .opacity(heroAppeared ? 1 : 0)
                            .offset(y: heroAppeared ? 0 : 12)

                        VStack(spacing: 12) {
                            statusLine
                            if store.active == nil {
                                emptyConfigCTA
                            } else {
                                connectControl
                            }
                            dashboardSection
                            secondaryStrip
                        }
                        .padding(.horizontal, 2)
                        .padding(.bottom, 20)
                    }
                    .padding(.horizontal, 24)
                }
            }
            .navigationBarHidden(true)
            .alert("隧道正在运行", isPresented: $coreSwitchBlocked) {
                Button("好", role: .cancel) {}
            } message: {
                Text("切换内核前请先断开连接。")
            }
            .alert(
                "连接失败",
                isPresented: errorAlertBinding,
                presenting: tunnel.lastError
            ) { _ in
                Button("好", role: .cancel) { tunnel.clearLastError() }
            } message: { message in
                Text(message)
            }
            .sheet(isPresented: $showSubscribe) {
                SubscribeSheet()
            }
            .onAppear {
                withAnimation(.easeOut(duration: 0.55)) { heroAppeared = true }
                withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                    pulse = true
                }
                if tunnel.status == .connected {
                    tunnel.refreshCoreStatus(retries: 2)
                    tunnel.refreshTraffic()
                }
            }
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                guard tunnel.status == .connected else { return }
                metricsTick &+= 1
                if metricsTick % 2 == 0 {
                    tunnel.refreshTraffic()
                }
                if metricsTick % 10 == 0 {
                    tunnel.refreshCoreStatus(retries: 1)
                }
            }
            .onChange(of: tunnel.status) { newStatus in
                if newStatus == .connected {
                    tunnel.refreshTraffic()
                }
            }
        }
        .navigationViewStyle(.stack)
        .overlay {
            if showNodeDrawer { nodeDrawer }
        }
    }

    // MARK: - Sections

    private var dashboardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                BrandGlyph(symbol: "chart.bar.xaxis", size: 28)
                Text("仪表盘")
                    .font(Brand.Font.callout(14))
                    .foregroundStyle(Brand.Color.primaryText)
                Spacer()
                Text(tunnel.status == .connected ? "已连接" : "未连接")
                    .font(Brand.Font.mono(11, weight: .semibold))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            sessionMetrics
        }
        .padding(.top, 4)
    }

    private var sessionMetrics: some View {
        HStack(spacing: 16) {
            metricCell(
                title: "本次连接",
                value: sessionDurationText
            )
            metricCell(
                title: "↓ 下载",
                value: speedText(tunnel.tunnelTraffic.downSpeed, total: tunnel.tunnelTraffic.down, available: tunnel.tunnelTraffic.available)
            )
            metricCell(
                title: "↑ 上传",
                value: speedText(tunnel.tunnelTraffic.upSpeed, total: tunnel.tunnelTraffic.up, available: tunnel.tunnelTraffic.available)
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .brandPanel(cornerRadius: 18)
        .onAppear { tunnel.refreshTraffic() }
    }

    private func metricCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(Brand.Font.mono(10))
                .foregroundStyle(Brand.Color.secondaryText)
            Text(value)
                .font(Brand.Font.mono(12, weight: .semibold))
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sessionDurationText: String {
        let seconds: Int
        if let connectedAt = tunnel.connectedAt {
            seconds = max(0, Int(Date().timeIntervalSince(connectedAt)))
        } else if let s = tunnel.tunnelDiagnostics.sessionSeconds {
            seconds = s
        } else {
            return "—"
        }
        _ = metricsTick // refresh label each tick
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    private func trafficText(_ bytes: Int64, available: Bool) -> String {
        guard available else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    private func speedText(_ speed: Int64, total: Int64, available: Bool) -> String {
        guard available else { return "—" }
        let s = ByteCountFormatter.string(fromByteCount: speed, countStyle: .binary)
        let t = ByteCountFormatter.string(fromByteCount: total, countStyle: .binary)
        return "\(s)/s · \(t)"
    }

    private var ambientBackground: some View {
        ZStack {
            RadialGradient(
                colors: [
                    Brand.Color.neon.opacity(tunnel.status == .connected ? 0.16 : 0.06),
                    .clear,
                ],
                center: .center,
                startRadius: 20,
                endRadius: 360
            )
            .scaleEffect(pulse ? 1.06 : 0.94)
            .blur(radius: 10)
            .animation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true), value: pulse)

            LinearGradient(
                colors: [
                    Brand.Color.void,
                    Brand.Color.surface.opacity(0.28),
                    Brand.Color.void,
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(0.85)
        }
        .allowsHitTesting(false)
    }

    private var brandHero: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("代理")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(Brand.Color.primaryText)
            Text(Brand.displayName)
                .font(Brand.Font.callout(15))
                .foregroundStyle(Brand.Color.secondaryText)
            Text(Brand.tagline)
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusLine: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .neonGlow(radius: 5, opacity: tunnel.status == .connected ? 0.8 : 0.15)

            Text(statusText)
                .font(Brand.Font.mono(12, weight: .semibold))
                .tracking(1.4)
                .foregroundStyle(Brand.Color.secondaryText)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(Brand.Color.surface.opacity(0.72)))
        .overlay(Capsule().stroke(Brand.Color.hairline.opacity(0.65), lineWidth: 1))
    }

    private var emptyConfigCTA: some View {
        VStack(spacing: 14) {
            Text("还没有配置")
                .font(Brand.Font.display(18))
                .foregroundStyle(Brand.Color.primaryText)

            Text("导入订阅链接后就能连接。")
                .font(Brand.Font.body(14))
                .foregroundStyle(Brand.Color.secondaryText)
                .multilineTextAlignment(.center)

            Button {
                showSubscribe = true
            } label: {
                Text("添加订阅")
                    .font(Brand.Font.display(16))
                    .foregroundStyle(Brand.Color.void)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(
                        LinearGradient(
                            colors: [Brand.Color.neon, Brand.Color.neonDim],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .neonGlow(radius: 14, opacity: 0.4)
            }
            .buttonStyle(.plain)

            NavigationLink {
                ConfigurationsView()
            } label: {
                Text("查看配置")
                    .font(Brand.Font.callout(14))
                    .foregroundStyle(Brand.Color.neon)
            }
        }
        .padding(20)
        .brandPanel(cornerRadius: 18)
    }

    private var connectControl: some View {
        Button {
            guard let active = store.active else { return }
            Task { @MainActor in
                await tunnel.setEnabled(!tunnel.status.isActive, configuration: active)
            }
        } label: {
            Text(connectTitle)
                .font(Brand.Font.display(17))
                .tracking(0.6)
                .foregroundStyle(Brand.Color.void)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(
                    LinearGradient(
                        colors: [Brand.Color.neon, Brand.Color.neonDim],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .neonGlow(radius: 14, opacity: isToggleDisabled ? 0.12 : 0.42)
        }
        .buttonStyle(.plain)
        .disabled(isToggleDisabled)
        .opacity(isToggleDisabled ? 0.45 : 1)
        .accessibilityLabel(connectTitle)
    }

    private var secondaryStrip: some View {
        VStack(spacing: 12) {
            NavigationLink {
                ConfigurationsView()
            } label: {
                HStack(spacing: 14) {
                    BrandGlyph(symbol: "doc.text", size: 42)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前配置")
                            .font(Brand.Font.mono(11))
                            .foregroundStyle(Brand.Color.secondaryText)
                        Text(store.active?.name ?? "无")
                            .font(Brand.Font.body(16))
                            .foregroundStyle(Brand.Color.primaryText)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
                .padding(16)
                .brandPanel(cornerRadius: 20)
            }
            .buttonStyle(.plain)

            if let active = store.active {
                let nodes = XrayNodeCatalog.nodes(from: active.content)
                if nodes.count > 1 {
                    Button { showNodeDrawer = true } label: {
                        HStack(spacing: 12) {
                            BrandGlyph(symbol: "point.3.connected.trianglepath.dotted", size: 36)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("当前节点").font(Brand.Font.mono(11)).foregroundStyle(Brand.Color.secondaryText)
                                Text(nodes.first(where: { $0.tag == (XrayNodeSelection.selectedTag(for: active.id) ?? nodes[0].tag) })?.displayName ?? nodes[0].displayName)
                                    .font(Brand.Font.callout(15)).foregroundStyle(Brand.Color.primaryText).lineLimit(1)
                            }
                            Spacer()
                            Text("切换").font(Brand.Font.callout(13)).foregroundStyle(Brand.Color.neon)
                            Image(systemName: "chevron.right").foregroundStyle(Brand.Color.secondaryText)
                        }
                        .padding(15)
                        .brandPanel(cornerRadius: 20)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                ForEach(CoreType.allCases) { core in
                    coreChip(core)
                }
            }

            Picker("代理模式", selection: $modeStore.mode) {
                ForEach(ProxyMode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)

        }
    }

    private var nodeDrawer: some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea().onTapGesture { showNodeDrawer = false }
            if let active = store.active {
                let nodes = XrayNodeCatalog.nodes(from: active.content)
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("选择节点").font(Brand.Font.display(21)).foregroundStyle(Brand.Color.primaryText)
                            Text("\(nodes.count) 个可用节点").font(Brand.Font.mono(11)).foregroundStyle(Brand.Color.secondaryText)
                        }
                        Spacer()
                        Button { showNodeDrawer = false } label: {
                            Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Brand.Color.secondaryText).padding(10)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(nodes) { node in
                                let selected = XrayNodeSelection.selectedTag(for: active.id) == node.tag ||
                                    (XrayNodeSelection.selectedTag(for: active.id) == nil && node.id == nodes.first?.id)
                                Button {
                                    XrayNodeSelection.setSelectedTag(node.tag, for: active.id)
                                    showNodeDrawer = false
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected ? Brand.Color.neon : Brand.Color.secondaryText)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(node.displayName).font(Brand.Font.callout(15)).foregroundStyle(Brand.Color.primaryText).lineLimit(1)
                                            Text([node.proto?.uppercased(), node.address].compactMap { $0 }.joined(separator: " · "))
                                                .font(Brand.Font.mono(10)).foregroundStyle(Brand.Color.secondaryText).lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(12)
                                    .background(selected ? Brand.Color.neon.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: 420)
                .frame(maxHeight: 520)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).stroke(.white.opacity(0.55), lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 30, y: 16)
                .padding(24)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: showNodeDrawer)
    }



    private func coreChip(_ core: CoreType) -> some View {
        let selected = store.selectedCore == core
        return Button {
            if tunnel.status.isActive {
                coreSwitchBlocked = true
            } else {
                store.selectedCore = core
            }
        } label: {
            Text(core.displayName)
                .font(Brand.Font.mono(11, weight: .semibold))
                .foregroundStyle(selected ? Brand.Color.void : Brand.Color.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(
                    selected ? Brand.Color.neon : Brand.Color.surface,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? Brand.Color.neon : Brand.Color.hairline, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - State

    private var connectTitle: String {
        switch tunnel.status {
        case .connected, .connecting, .reasserting: return "断开"
        case .disconnecting: return "断开中…"
        default: return "连接"
        }
    }

    private var statusColor: Color {
        switch tunnel.status {
        case .connected: return Brand.Color.neon
        case .connecting, .reasserting: return Brand.Color.neon.opacity(0.55)
        case .disconnecting: return .orange
        default: return Brand.Color.secondaryText
        }
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { tunnel.lastError != nil },
            set: { if !$0 { tunnel.clearLastError() } }
        )
    }

    private var statusText: String {
        if !tunnel.isReady { return "加载中" }
        switch tunnel.status {
        case .connected:
            return "已连接"
        case .connecting: return "连接中…"
        case .disconnecting: return "断开中…"
        case .reasserting: return "重连中…"
        case .disconnected: return "未连接"
        case .invalid: return "未配置"
        @unknown default: return "未知"
        }
    }

    private var isToggleDisabled: Bool {
        if !tunnel.isReady { return true }
        return store.active == nil
    }
}
