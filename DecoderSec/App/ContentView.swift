//
//  ContentView.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/2/26.
//

import Combine
import NetworkExtension
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var deepLinks: DeepLinkCenter
    @State private var minimized: Bool = false

    var body: some View {
        ZStack {
            Brand.Color.void.ignoresSafeArea()

            // No full-screen takeover on connect: the proxy page
            // must stay reachable/scrollable in every state.
            if true {
                TabView {
                    HomeView()
                        .tabItem { Label("代理", systemImage: "shield.lefthalf.filled") }

                    DashboardTabView()
                        .tabItem { Label("仪表盘", systemImage: "chart.bar.fill") }

                    SettingsView()
                        .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
                }
            }

            if tunnel.coreRunning {
                FloatingMenuButton(
                    isMinimized: minimized,
                    onToggleMinimize: { minimized.toggle() },
                    onStop: stopTunnel
                )
            }
        }
        .brandTheme()
        .animation(.default, value: tunnel.coreRunning)
        .animation(.default, value: minimized)
        .onChange(of: tunnel.coreRunning) { running in
            if !running { minimized = false }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let storeError = store.storeError {
                    storageBanner(storeError)
                }
                if deepLinks.isBusy {
                    ProgressView("正在处理链接…")
                        .tint(Brand.Color.neon)
                        .padding(10)
                        .background(Brand.Color.surface.opacity(0.92), in: Capsule())
                        .overlay(Capsule().stroke(Brand.Color.hairline, lineWidth: 1))
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 16)
            .animation(.default, value: store.storeError)
        }
        .alert(
            Brand.displayName,
            isPresented: Binding(
                get: { deepLinks.banner != nil },
                set: { if !$0 { deepLinks.banner = nil } }
            )
        ) {
            Button("好", role: .cancel) { deepLinks.banner = nil }
        } message: {
            Text(deepLinks.banner ?? "")
        }
        .alert(
            "链接处理失败",
            isPresented: Binding(
                get: { deepLinks.lastError != nil },
                set: { if !$0 { deepLinks.lastError = nil } }
            )
        ) {
            Button("好", role: .cancel) { deepLinks.lastError = nil }
        } message: {
            Text(deepLinks.lastError ?? "")
        }
    }

    private func stopTunnel() {
        Task { await tunnel.setEnabled(false, configuration: store.active) }
    }

    private func storageBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("存储不可用")
                    .font(Brand.Font.mono(11, weight: .semibold))
                    .foregroundStyle(Brand.Color.primaryText)
                Text(message)
                    .font(Brand.Font.mono(10))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandPanel(cornerRadius: 12)
    }
}

private struct RunningRootView: View {
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var tunnel: TunnelManager
    @State private var pulse = false

    var body: some View {
        ZStack {
            Brand.Color.void.ignoresSafeArea()
            if appState.useZashboardEnabled && tunnel.runtimeCore != .xray {
                DashboardView()
            } else {
                sessionChrome
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    private var sessionChrome: some View {
        ZStack {
            RadialGradient(
                colors: [Brand.Color.neon.opacity(0.14), .clear],
                center: .center,
                startRadius: 10,
                endRadius: 280
            )
            .scaleEffect(pulse ? 1.05 : 0.95)
            .allowsHitTesting(false)

            VStack(spacing: 18) {
                Image("BrandLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(SwiftUI.Color.white.opacity(0.9), lineWidth: 1.5)
                    )
                    .neonGlow(radius: 16, opacity: 0.5)

                Text(Brand.displayName)
                    .font(Brand.Font.display(24))
                    .foregroundStyle(Brand.Color.primaryText)

                Text("\(tunnel.runtimeCore.displayName) 运行中")
                    .font(Brand.Font.mono(13))
                    .foregroundStyle(Brand.Color.secondaryText)

                if let name = store.active?.name {
                    Text(name)
                        .font(Brand.Font.body(15))
                        .foregroundStyle(Brand.Color.primaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .brandPanel(cornerRadius: 12)
                        .padding(.top, 8)
                }

                Text(sessionStatus)
                    .font(Brand.Font.mono(11, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Brand.Color.neon)
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sessionStatus: String {
        switch tunnel.status {
        case .connected: return "已连接"
        case .connecting: return "连接中…"
        case .reasserting: return "重连中…"
        default: return "运行中"
        }
    }
}


private struct DashboardTabView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var paletteStore = PaletteStore.shared
    @State private var tick = 0
    @State private var isVisible = false
    @State private var cachedNodeName: String?
    @State private var cachedNodeAddress: String?

    var body: some View {
        ZStack {
            SwiftUI.Color.white.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("仪表盘")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(Brand.Color.primaryText)
                        .padding(.top, 56)

                    statusCard
                    speedCard
                    nodeCard
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .onAppear {
            isVisible = true
            refreshCachedNode()
            if tunnel.status == .connected { tunnel.refreshTraffic() }
        }
        .onDisappear { isVisible = false }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            // Hidden tab must not re-render / re-parse the node list
            // every second while the user is on the proxy page.
            guard isVisible, tunnel.status == .connected else { return }
            tick &+= 1
            if tick % 2 == 0 {
                tunnel.refreshTraffic()
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(tunnel.status == .connected ? Brand.Color.neon : Brand.Color.secondaryText)
                    .frame(width: 10, height: 10)
                Text(statusText)
                    .font(Brand.Font.display(18))
                    .foregroundStyle(Brand.Color.primaryText)
                Spacer()
                Text(tunnel.status.isActive ? tunnel.runtimeCore.displayName : store.selectedCore.displayName)
                    .font(Brand.Font.mono(12, weight: .semibold))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            row("连接时长", durationText)
            row("当前配置", store.active?.name ?? "无")
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandPanel(cornerRadius: 24)
    }

    private var speedCard: some View {
        HStack(spacing: 16) {
            metric("↓ 下载速度", speedText(tunnel.tunnelTraffic.downSpeed), "总量 " + bytesText(tunnel.tunnelTraffic.down))
            metric("↑ 上传速度", speedText(tunnel.tunnelTraffic.upSpeed), "总量 " + bytesText(tunnel.tunnelTraffic.up))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandPanel(cornerRadius: 24)
    }

    private var nodeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前节点")
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
            Text(cachedNodeName ?? "未选择")
                .font(Brand.Font.body(17))
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(2)
            if let address = cachedNodeAddress, address != cachedNodeName {
                Text(address)
                    .font(Brand.Font.mono(11))
                    .foregroundStyle(Brand.Color.secondaryText)
                    .lineLimit(1)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandPanel(cornerRadius: 24)
    }

    // Parsed once on appear, not on every body evaluation: parsing
    // a 51-node profile inside a computed property re-ran on every
    // 1s tick and every @Published change.
    @_optimize(none)
    private func refreshCachedNode() {
        guard let active = store.active else {
            cachedNodeName = nil; cachedNodeAddress = nil; return
        }
        let content = active.content
        let tag = XrayNodeSelection.selectedTag(for: active.id)
        Task.detached(priority: .utility) {
            let nodes = XrayNodeCatalog.nodes(from: content)
            let node = nodes.first { $0.tag == tag } ?? nodes.first
            await MainActor.run {
                cachedNodeName = node?.displayName
                cachedNodeAddress = node?.address
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
            Spacer()
            Text(value)
                .font(Brand.Font.body(14))
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(1)
        }
    }

    private func metric(_ title: String, _ value: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
            Text(value)
                .font(Brand.Font.mono(16, weight: .semibold))
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub)
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusText: String {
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

    private var durationText: String {
        _ = tick
        guard tunnel.status == .connected, let connectedAt = tunnel.connectedAt else {
            return "00:00"
        }
        let seconds = max(0, Int(Date().timeIntervalSince(connectedAt)))
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    private func bytesText(_ bytes: Int64) -> String {
        guard tunnel.tunnelTraffic.available else { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    private func speedText(_ speed: Int64) -> String {
        bytesText(speed) + "/s"
    }
}
