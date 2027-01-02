//
//  HomeView.swift
//  DecoderSec
//
//  decoder sec. home — one composition: brand, status, connect.
//

import NetworkExtension
import SwiftUI
import Combine
import UIKit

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
    @State private var heroAppeared = false
    @State private var metricsTick = 0
    @State private var dismissedError: String?

    var body: some View {
        NavigationView {
            ZStack {
                if let bg = backgroundStore.image {
                    Image(uiImage: bg)
                        .resizable()
                        .scaledToFill()
                        .ignoresSafeArea()
                } else {
                    Brand.Color.void.ignoresSafeArea()
                    ambientBackground
                }

                ScrollView {
                    VStack(spacing: 0) {
                        brandHero
                            // 64, not 16: the full-bleed background
                            // makes the scroll content start under
                            // the status bar, so 16 put the title
                            // on top of the clock (real-device
                            // screenshot). 64 clears it.
                            .padding(.top, 64)
                            .padding(.bottom, 18)
                            .opacity(heroAppeared ? 1 : 0)
                            .offset(y: heroAppeared ? 0 : 12)

                        VStack(spacing: 16) {
                            statusLine

                            dashboardSection

                            if store.active == nil {
                                emptyConfigCTA
                            } else {
                                connectControl
                            }

                            secondaryStrip

                        }
                        .padding(18)
                        .brandPanel(cornerRadius: 28)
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
                // Remember what was dismissed: diagnostics refresh
                // re-sets the same error every 10s and the alert
                // used to pop back up forever.
                Button("好", role: .cancel) {
                    dismissedError = tunnel.lastError
                    tunnel.clearLastError()
                }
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
            .onDisappear {
                withAnimation(.easeOut(duration: 0.2)) { pulse = false }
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
    }

    // MARK: - Sections

    private var dashboardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "chart.bar.fill")
                    .foregroundStyle(Brand.Color.neon)
                Text("仪表盘")
                    .font(Brand.Font.callout(14))
                    .foregroundStyle(Brand.Color.primaryText)
                Spacer()
                Text(statusText)
                    .font(Brand.Font.mono(11, weight: .semibold))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(SwiftUI.Color.white.opacity(0.38),
                                in: Capsule())
                    .overlay(Capsule()
                        .stroke(Brand.Color.neon.opacity(0.35), lineWidth: 0.8))
            }
            sessionMetrics
        }
    }

    private var sessionMetrics: some View {
        HStack(spacing: 16) {
            metricCell(
                icon: "clock.fill",
                title: "本次连接",
                value: sessionDurationText,
                sub: tunnel.status == .connected ? "已连接" : "未连接"
            )
            metricCell(
                icon: "arrow.down.circle.fill",
                title: "下载",
                value: speedOnlyText(tunnel.tunnelTraffic.downSpeed, available: tunnel.tunnelTraffic.available),
                sub: totalText(tunnel.tunnelTraffic.down, available: tunnel.tunnelTraffic.available)
            )
            metricCell(
                icon: "arrow.up.circle.fill",
                title: "上传",
                value: speedOnlyText(tunnel.tunnelTraffic.upSpeed, available: tunnel.tunnelTraffic.available),
                sub: totalText(tunnel.tunnelTraffic.up, available: tunnel.tunnelTraffic.available)
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .brandPanel(cornerRadius: 20)
        .onAppear { tunnel.refreshTraffic() }
    }

    private func metricCell(icon: String, title: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .frame(width: 20, height: 20)
                    .background(Brand.Color.neon.opacity(0.14), in: Circle())
                    .overlay(Circle()
                        .stroke(Brand.Color.neon.opacity(0.30), lineWidth: 0.7))
                Text(title)
                    .font(Brand.Font.mono(10))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            Text(value)
                .font(Brand.Font.mono(12, weight: .semibold))
                .animation(.easeOut(duration: 0.25), value: value)
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub)
                .font(Brand.Font.mono(10))
                .foregroundStyle(Brand.Color.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(SwiftUI.Color.white.opacity(0.38),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(SwiftUI.Color.white.opacity(0.55), lineWidth: 0.8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(value) \(sub)")
    }

    private var sessionDurationText: String {
        // Don't keep showing the last session's duration after disconnect.
        guard tunnel.status == .connected else { return "—" }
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

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        return f
    }()

    private func speedOnlyText(_ speed: Int64, available: Bool) -> String {
        guard available else { return "—" }
        return Self.byteFormatter.string(fromByteCount: speed) + "/s"
    }

    private func totalText(_ total: Int64, available: Bool) -> String {
        guard available else { return "总量暂无" }
        return "总量 " + Self.byteFormatter.string(fromByteCount: total)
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
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("代理")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .shadow(color: Brand.Color.neon.opacity(0.28), radius: 12, x: 0, y: 4)
                    .foregroundStyle(LinearGradient(
                        colors: [Brand.Color.primaryText, Brand.Color.neonDim],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "sparkles")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
            }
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
            ZStack {
                if tunnel.status == .connected {
                    Circle()
                        .stroke(Brand.Color.neon.opacity(pulse ? 0.0 : 0.45), lineWidth: 2)
                        .frame(width: pulse ? 22 : 10, height: pulse ? 22 : 10)
                }
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .neonGlow(radius: 5, opacity: tunnel.status == .connected ? 0.8 : 0.15)
            }
            .frame(width: 22, height: 22)

            Text(statusText)
                .font(Brand.Font.mono(12, weight: .semibold))
                .tracking(1.4)
                .foregroundStyle(Brand.Color.secondaryText)
            Text(store.selectedCore.displayName)
                .font(Brand.Font.mono(10, weight: .semibold))
                .foregroundStyle(Brand.Color.neon)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Brand.Color.neon.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .interactiveGlassCapsule()
        .overlay(Capsule().stroke(Brand.Color.hairline, lineWidth: 1))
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
                    .foregroundStyle(Brand.Color.neonDim)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .interactiveGlass(cornerRadius: 16)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Brand.Color.neon.opacity(0.55), lineWidth: 1))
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
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            guard let active = store.active else { return }
            Task { @MainActor in
                await tunnel.setEnabled(!tunnel.status.isActive, configuration: active)
            }
        } label: {
            HStack(spacing: 8) {
                if tunnel.status == .connecting || tunnel.status == .reasserting || tunnel.status == .disconnecting {
                    ProgressView().tint(Brand.Color.neon)
                } else {
                    Image(systemName: tunnel.status.isActive ? "power" : "bolt.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(width: 28, height: 28)
                        .interactiveGlassCapsule()
                        .overlay(Circle().stroke(Brand.Color.neon.opacity(0.45), lineWidth: 0.8))
                }
                Text(connectTitle)
                    .font(Brand.Font.display(17))
                    .tracking(0.6)
            }
                .foregroundStyle(Brand.Color.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .interactiveGlass(cornerRadius: 20)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(LinearGradient(colors: [Brand.Color.neon.opacity(0.75), SwiftUI.Color.white.opacity(0.25)],
                                               startPoint: .top, endPoint: .bottom), lineWidth: 1.2)
                )
        }
        .buttonStyle(PressScaleButtonStyle())
        .animation(.easeInOut(duration: 0.3), value: tunnel.status)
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
                    ZStack {
                        Circle().fill(Brand.Color.neon.opacity(0.16))
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(Brand.Color.neon)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前配置")
                            .font(Brand.Font.mono(11))
                            .foregroundStyle(Brand.Color.secondaryText)
                        Text(store.active?.name ?? "无")
                            .font(Brand.Font.body(16))
                            .foregroundStyle(Brand.Color.primaryText)
                            .lineLimit(1)
                        if let node = currentNodeName {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(tunnel.status.isActive ? Brand.Color.neon : Brand.Color.secondaryText.opacity(0.5))
                                    .frame(width: 6, height: 6)
                                Text(node)
                                    .font(Brand.Font.mono(11))
                                    .foregroundStyle(Brand.Color.secondaryText)
                                    .lineLimit(1)
                            }
                        }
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

            HStack(spacing: 8) {
                ForEach(CoreType.allCases) { core in
                    coreChip(core)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: store.selectedCore)

            proxyRulesSection

        }
    }



    /// 代理规则（夜夜定版放第一页）：规则/全局/直连醒目切换，
    /// 全透明 interactive 玻璃按钮，选中态霓虹描边。
    private var proxyRulesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                Text("代理规则")
                    .font(Brand.Font.display(15))
                    .foregroundStyle(Brand.Color.primaryText)
                Spacer()
                Text(modeStore.mode.label)
                    .font(Brand.Font.mono(11, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .interactiveGlassCapsule()
                    .overlay(Capsule().stroke(Brand.Color.neon.opacity(0.4), lineWidth: 0.8))
            }
            HStack(spacing: 8) {
                ForEach(ProxyMode.allCases) { m in
                    Button {
                        guard m != modeStore.mode else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        modeBinding.wrappedValue = m
                    } label: {
                        Text(m.label)
                            .font(Brand.Font.callout(14))
                            .foregroundStyle(modeStore.mode == m
                                             ? Brand.Color.neonDim : Brand.Color.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .interactiveGlass(cornerRadius: 12)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(modeStore.mode == m
                                            ? Brand.Color.neon.opacity(0.85) : Brand.Color.hairline,
                                            lineWidth: modeStore.mode == m ? 1.4 : 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(modeDescription)
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
        }
        .padding(16)
        .brandPanel(cornerRadius: 20)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: modeStore.mode)
    }

    private var modeDescription: String {
        switch modeStore.mode {
        case .rule: return "规则：国内与私网直连，其余走代理"
        case .global: return "全局：全部流量走代理"
        case .direct: return "直连：全部流量不走代理"
        }
    }

    private func coreChip(_ core: CoreType) -> some View {
        let selected = store.selectedCore == core
        return Button {
            guard !selected else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            if tunnel.status.isActive {
                coreSwitchBlocked = true
            } else {
                store.selectedCore = core
            }
        } label: {
            Text(core.displayName)
                .font(Brand.Font.mono(11, weight: .semibold))
                .foregroundStyle(selected ? Brand.Color.neonDim : Brand.Color.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .interactiveGlass(cornerRadius: 12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? Brand.Color.neon.opacity(0.85) : Brand.Color.hairline,
                                lineWidth: selected ? 1.4 : 1)
                )
        }
        .buttonStyle(.plain)
    }

    // Parsing a 100+ node subscription on every 1s metrics tick is
    // wasted work; cache by config identity + content + selection.
    private static var nodeNameCache: (key: String, name: String?)?
    private var currentNodeName: String? {
        guard let active = store.active else { return nil }
        let tag = XrayNodeSelection.selectedTag(for: active.id)
        let key = "\(active.id)|\(active.content.hashValue)|\(tag ?? "")"
        if let cached = Self.nodeNameCache, cached.key == key { return cached.name }
        let nodes = XrayNodeCatalog.nodes(from: active.content)
        let name = (nodes.first { $0.tag == tag } ?? nodes.first)?.displayName
        Self.nodeNameCache = (key, name)
        return name
    }

    private var modeBinding: Binding<ProxyMode> {
        Binding(
            get: { modeStore.mode },
            set: { newMode in
                guard newMode != modeStore.mode else { return }
                modeStore.mode = newMode
                if tunnel.status.isActive {
                    Task { await tunnel.reconnect() }
                }
            }
        )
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
            get: { tunnel.lastError != nil && tunnel.lastError != dismissedError },
            set: { if !$0 { dismissedError = tunnel.lastError; tunnel.clearLastError() } }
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
        if tunnel.status == .disconnecting { return true }
        return store.active == nil
    }
}


/// Gentle press-down scale for the big connect button.
private struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.75), value: configuration.isPressed)
    }
}
