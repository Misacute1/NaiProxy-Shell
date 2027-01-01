//
//  ContentView.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/2/26.
//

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

            if tunnel.coreRunning && !minimized {
                RunningRootView()
            } else {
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
            if appState.useZashboardEnabled && store.selectedCore != .xray {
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

                Text("\(store.selectedCore.displayName) 运行中")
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

    var body: some View {
        if tunnel.coreRunning && store.selectedCore != .xray {
            DashboardView()
        } else {
            ZStack {
                Brand.Color.void.ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "chart.bar.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(Brand.Color.neon)
                    Text("仪表盘")
                        .font(Brand.Font.display(20))
                        .foregroundStyle(Brand.Color.primaryText)
                    Text(tunnel.coreRunning ? "Xray 内核没有仪表盘，切 sing-box 或 mihomo 后连接查看。" : "连接后这里显示流量和节点。")
                        .font(Brand.Font.body(14))
                        .foregroundStyle(Brand.Color.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
        }
    }
}
