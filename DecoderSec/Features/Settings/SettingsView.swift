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
    @ObservedObject private var paletteStore = PaletteStore.shared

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
                    // 莫奈配色：当前三色预览
                    HStack(spacing: 10) {
                        Text("莫奈配色")
                        Spacer()
                        ForEach(Array([paletteStore.palette.primary, paletteStore.palette.secondary, paletteStore.palette.accent].enumerated()), id: \.offset) { _, c in
                            Circle().fill(c.color).frame(width: 22, height: 22)
                                .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1))
                        }
                        Text(paletteStore.mode == .auto ? "自动取色" : (paletteStore.mode == .preset ? "预设" : "手动"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    // 四套预设
                    HStack(spacing: 8) {
                        ForEach(PalettePreset.all) { preset in
                            Button {
                                paletteStore.applyPreset(preset)
                            } label: {
                                VStack(spacing: 5) {
                                    HStack(spacing: 3) {
                                        Circle().fill(preset.palette.primary.color).frame(width: 14, height: 14)
                                        Circle().fill(preset.palette.accent.color).frame(width: 14, height: 14)
                                    }
                                    Text(preset.label).font(.caption2)
                                }
                                .padding(.vertical, 7).padding(.horizontal, 6)
                                .frame(maxWidth: .infinity)
                                .background(paletteStore.presetID == preset.id ? preset.palette.accent.color.opacity(0.18) : Color.gray.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(paletteStore.presetID == preset.id ? preset.palette.accent.color : Color.clear, lineWidth: 1.5))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("莫奈预设 \(preset.label)")
                            .accessibilityAddTraits(paletteStore.presetID == preset.id ? .isSelected : [])
                        }
                    }
                    // 手动微调强调色，实时预览
                    ColorPicker("手动微调按钮颜色", selection: Binding(
                        get: { paletteStore.palette.accent.color },
                        set: { paletteStore.setAccent($0) }
                    ), supportsOpacity: false)
                    if paletteStore.mode != .auto {
                        Button {
                            paletteStore.restoreAuto()
                        } label: {
                            Label("恢复自动取色", systemImage: "wand.and.stars")
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("全局透明度")
                            Spacer()
                            Text("\(Int(themeStore.glassOpacity * 100))%")
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $themeStore.glassOpacity, in: 0.15...1.0, step: 0.01)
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
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { hwidCopied = false }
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
                        Text("\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"))")
                            .font(Brand.Font.mono(12))
                            .foregroundStyle(Brand.Color.secondaryText)
                    }
                    Text("decoder-sec · GPLv3")
                        .font(Brand.Font.mono(11))
                        .foregroundStyle(Brand.Color.secondaryText)
                }
            }
            .background(Brand.Color.void)
            .tint(Brand.Color.neon)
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
