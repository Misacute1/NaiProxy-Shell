//
//  ContentView.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/2/26.
//

import Combine
import NetworkExtension
import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var deepLinks: DeepLinkCenter
    @ObservedObject private var paletteStore = PaletteStore.shared

    var body: some View {
        ZStack {
            Brand.Color.void.ignoresSafeArea()

            TabView {
                HomeView()
                    .tabItem { Label("代理", systemImage: "shield.lefthalf.filled") }

                DashboardTabView()
                    .tabItem { Label("仪表盘", systemImage: "chart.bar.fill") }

                SettingsView()
                    .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
            }
            // Appearance proxy only styles bars created after it is
            // set; tint makes the selected tab follow Monet changes
            // on the already-visible bar immediately.
            .tint(paletteStore.palette.accent.color)

        }
        .onAppear { Self.applyGlassTabBar() }
        .onChange(of: paletteStore.palette.accent) { _ in Self.applyGlassTabBar() }
        .brandTheme()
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

    /// Frosted-glass tab bar so the wallpaper/palette shows through
    /// instead of the default opaque bar.
    private static func applyGlassTabBar() {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterialLight)
        appearance.backgroundColor = UIColor.white.withAlphaComponent(0.45)
        appearance.shadowColor = UIColor.white.withAlphaComponent(0.5)
        let accent = UIColor(PaletteStore.shared.palette.accent.color)
        let item = UITabBarItemAppearance()
        item.selected.iconColor = accent
        item.selected.titleTextAttributes = [.foregroundColor: accent]
        item.normal.iconColor = UIColor.secondaryLabel
        item.normal.titleTextAttributes = [.foregroundColor: UIColor.secondaryLabel]
        appearance.stackedLayoutAppearance = item
        appearance.inlineLayoutAppearance = item
        appearance.compactInlineLayoutAppearance = item
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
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

private struct DashboardTabView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var paletteStore = PaletteStore.shared
    @State private var tick = 0

    var body: some View {
        ZStack {
            if let bg = backgroundStore.image {
                Image(uiImage: bg)
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
                Rectangle().fill(.ultraThinMaterial).opacity(themeStore.glassOpacity).ignoresSafeArea()
            } else {
                Brand.Color.void.ignoresSafeArea()
                Circle().fill(paletteStore.palette.primary.color.opacity(0.45))
                    .frame(width: 320, height: 320).blur(radius: 80)
                    .offset(x: 140, y: -320).allowsHitTesting(false)
                Circle().fill(paletteStore.palette.secondary.color.opacity(0.4))
                    .frame(width: 300, height: 300).blur(radius: 85)
                    .offset(x: -150, y: 300).allowsHitTesting(false)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("仪表盘")
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundStyle(Brand.Color.primaryText)
                        Image(systemName: "chart.bar.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Brand.Color.neon)
                    }
                    // Same status-bar clearance as Home: the
                    // full-bleed background lets scroll content
                    // start under the clock.
                    .padding(.top, 64)

                    statusCard
                    speedCard
                    nodeCard
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .onAppear { if tunnel.status == .connected { tunnel.refreshTraffic() } }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            guard tunnel.status == .connected else { return }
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
                    .neonGlow(radius: 5, opacity: tunnel.status == .connected ? 0.8 : 0.1)
                    .animation(.easeInOut(duration: 0.3), value: tunnel.status)
                Text(statusText)
                    .font(Brand.Font.display(18))
                    .foregroundStyle(Brand.Color.primaryText)
                Spacer()
                Text(store.selectedCore.displayName)
                    .font(Brand.Font.mono(11, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Brand.Color.neon.opacity(0.14), in: Capsule())
                    .overlay(Capsule().stroke(Brand.Color.neon.opacity(0.35), lineWidth: 0.8))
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
            metric("arrow.down.circle.fill", "下载速度", speedText(tunnel.tunnelTraffic.downSpeed), tunnel.tunnelTraffic.available ? "总量 " + bytesText(tunnel.tunnelTraffic.down) : "总量暂无")
            Divider().frame(height: 52).overlay(Brand.Color.hairline)
            metric("arrow.up.circle.fill", "上传速度", speedText(tunnel.tunnelTraffic.upSpeed), tunnel.tunnelTraffic.available ? "总量 " + bytesText(tunnel.tunnelTraffic.up) : "总量暂无")
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandPanel(cornerRadius: 24)
    }

    private var nodeCard: some View {
        // Resolve once per render; currentNode was evaluated twice.
        let node = currentNode
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "globe.asia.australia.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .frame(width: 22, height: 22)
                    .background(Brand.Color.neon.opacity(0.14), in: Circle())
                Text("当前节点")
                    .font(Brand.Font.mono(11))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            HStack(spacing: 8) {
                if let proto = node?.proto {
                    Text(proto.uppercased())
                        .font(Brand.Font.mono(9, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Brand.Color.neon.opacity(0.14), in: Capsule())
                        .overlay(Capsule().stroke(Brand.Color.neon.opacity(0.35), lineWidth: 0.8))
                }
                if tunnel.status == .connected {
                    Text("已连接")
                        .font(Brand.Font.mono(9, weight: .semibold))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
            }
            Text(node?.displayName ?? "未选择")
                .font(Brand.Font.body(17))
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(2)
            if let address = node?.address, address != node?.displayName {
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

    // Parsing a 100+ node subscription on every 1s tick is wasted
    // work (Home already caches this; dashboard did not).
    private static var nodeCache: (key: String, node: XrayNode?)?
    private var currentNode: XrayNode? {
        guard let active = store.active else { return nil }
        let tag = XrayNodeSelection.selectedTag(for: active.id)
        let key = "\(active.id)|\(active.content.count)|\(active.content.hashValue)|\(tag ?? "")"
        if let cached = Self.nodeCache, cached.key == key { return cached.node }
        let nodes = XrayNodeCatalog.nodes(from: active.content)
        let node = nodes.first { $0.tag == tag } ?? nodes.first
        Self.nodeCache = (key, node)
        return node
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

    private func metric(_ icon: String, _ title: String, _ value: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Brand.Color.neon)
                    .frame(width: 22, height: 22)
                    .background(Brand.Color.neon.opacity(0.14), in: Circle())
                Text(title)
                    .font(Brand.Font.mono(11))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            Text(value)
                .font(Brand.Font.mono(16, weight: .semibold))
                .monospacedDigit()
                .animation(.easeOut(duration: 0.25), value: value)
                .foregroundStyle(Brand.Color.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub)
                .font(Brand.Font.mono(11))
                .foregroundStyle(Brand.Color.secondaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(SwiftUI.Color.white.opacity(0.38),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(SwiftUI.Color.white.opacity(0.55), lineWidth: 0.8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(value) \(sub)")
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

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        return f
    }()

    private func bytesText(_ bytes: Int64) -> String {
        // Unavailable is not zero: showing "0 B/s" while disconnected
        // or before the first sample reads as a live zero speed.
        guard tunnel.tunnelTraffic.available else { return "—" }
        return Self.byteFormatter.string(fromByteCount: bytes)
    }

    private func speedText(_ speed: Int64) -> String {
        guard tunnel.tunnelTraffic.available else { return "—" }
        return bytesText(speed) + "/s"
    }
}
