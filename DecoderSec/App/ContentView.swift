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

                NodeTabView()
                    .tabItem { Label("节点选取", systemImage: "list.bullet") }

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

/// 第二页：只放节点选取（夜夜定版），别的什么都不放。
private struct NodeTabView: View {
    @EnvironmentObject private var store: ConfigurationStore
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    @ObservedObject private var paletteStore = PaletteStore.shared

    var body: some View {
        ZStack {
            if let bg = backgroundStore.image {
                Image(uiImage: bg)
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
            } else {
                Brand.Color.void.ignoresSafeArea()
                Circle().fill(paletteStore.palette.primary.color.opacity(0.45))
                    .frame(width: 320, height: 320).blur(radius: 80)
                    .offset(x: 140, y: -320).allowsHitTesting(false)
                Circle().fill(paletteStore.palette.secondary.color.opacity(0.4))
                    .frame(width: 300, height: 300).blur(radius: 85)
                    .offset(x: -150, y: 300).allowsHitTesting(false)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("节点选取")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(Brand.Color.primaryText)
                    Image(systemName: "list.bullet")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                }
                .padding(.horizontal, 24)
                // Clear of the status bar / clock, same as Home.
                .padding(.top, 64)

                if let active = store.active {
                    NodePickerView(configuration: active, embedded: true)
                        .id(active.id)
                } else {
                    Spacer()
                    Text("还没有配置，先去第一页添加订阅")
                        .font(Brand.Font.callout(15))
                        .foregroundStyle(Brand.Color.secondaryText)
                        .frame(maxWidth: .infinity)
                    Spacer()
                }
            }
        }
    }
}
