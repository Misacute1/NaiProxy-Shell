//
//  SettingsView.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/2/26.
//

import PhotosUI
import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var tunnel: TunnelManager
    @State private var hwidCopied = false
    @ObservedObject private var backgroundStore = BackgroundStore.shared
    @ObservedObject private var themeStore = ThemeStore.shared

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Image("BrandLogo")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .neonGlow(radius: 8, opacity: 0.28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Brand.displayName)
                                .font(Brand.Font.display(18))
                            Text(Brand.tagline)
                                .font(Brand.Font.mono(11))
                                .foregroundStyle(Brand.Color.secondaryText)
                        }
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(Brand.Color.surface)
                }

                Section("外观") {
                    Picker("主题", selection: $themeStore.theme) {
                        ForEach(AppTheme.allCases) { t in
                            Text(t.label).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("全局透明度")
                            Spacer()
                            Text("\(Int(themeStore.glassOpacity * 100))%")
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $themeStore.glassOpacity, in: 0.15...1.0)
                    }
                    if #available(iOS 16.0, *) {
                        BackgroundPickerButton()
                    }
                    if backgroundStore.image != nil {
                        Button(role: .destructive) {
                            backgroundStore.clear()
                        } label: {
                            Label("恢复默认背景", systemImage: "arrow.counterclockwise")
                        }
                    }
                }

                Section(String(localized: "VPN")) {
                    Toggle(isOn: $appState.alwaysOnEnabled) {
                        Label(String(localized: "Always On"), systemImage: "bolt")
                    }
                    .disabled(tunnel.pendingReconnect)
                    NavigationLink {
                        TunnelSettingsView()
                    } label: {
                        Label(String(localized: "Tunnel"), systemImage: "shield")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Device ID (HWID)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(DeviceIdentity.hwid)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Button {
                        UIPasteboard.general.string = DeviceIdentity.hwid
                        hwidCopied = true
                    } label: {
                        Label(
                            hwidCopied ? String(localized: "Copied") : String(localized: "Copy device ID"),
                            systemImage: hwidCopied ? "checkmark" : "doc.on.doc"
                        )
                    }
                } header: {
                    Text(String(localized: "Device"))
                } footer: {
                    Text(String(localized: "Sent with every subscription request. Share this ID with your provider if you see HWID or “App not supported” errors."))
                }

                Section(String(localized: "Network")) {
                    NavigationLink {
                        DNSSettingsView()
                    } label: {
                        Label(String(localized: "DNS"), systemImage: "network")
                    }
                    NavigationLink {
                        RoutingSettingsView()
                    } label: {
                        Label(String(localized: "Happ routing"), systemImage: "arrow.triangle.branch")
                    }
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Label(String(localized: "Diagnostics"), systemImage: "stethoscope")
                    }
                    NavigationLink {
                        LogConsoleView()
                    } label: {
                        Label(String(localized: "Log console"), systemImage: "text.alignleft")
                    }
                }

                Section(String(localized: "IO")) {
                    NavigationLink {
                        ResourcesView()
                    } label: {
                        Label(String(localized: "Resources"), systemImage: "folder")
                    }
                }

                Section(String(localized: "About")) {
                    NavigationLink {
                        AcknowledgementView()
                    } label: {
                        Label(String(localized: "Acknowledgements"), systemImage: "heart")
                    }
                    HStack {
                        Text(String(localized: "Version"))
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                            .font(Brand.Font.mono(12))
                            .foregroundStyle(Brand.Color.secondaryText)
                    }
                    Text("decoder-sec · GPLv3")
                        .font(Brand.Font.mono(11))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
            }
            .background(Brand.Color.void)
            .navigationTitle(String(localized: "Settings"))
            .modifier(HideScrollBackgroundIfAvailable())
            .onChange(of: appState.alwaysOnEnabled) { newValue in
                Task { await tunnel.applyAlwaysOn(newValue) }
            }
        }
        .navigationViewStyle(.stack)
    }
}


private struct HideScrollBackgroundIfAvailable: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content
        }
    }
}


@available(iOS 16.0, *)
private struct BackgroundPickerButton: View {
    @State private var item: PhotosPickerItem?

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) {
            Label("更换背景", systemImage: "photo.on.rectangle")
        }
        .onChange(of: item) { newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    await MainActor.run { BackgroundStore.shared.setImage(from: data) }
                }
            }
        }
    }
}
