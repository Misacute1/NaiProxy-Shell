//
//  LogConsoleView.swift
//  DecoderSec
//
//  In-app console for Packet Tunnel lifecycle logs (IPC).
//  EverywhereCore does not expose full core stdout — these are provider events.
//

import SwiftUI
import UIKit

struct LogConsoleView: View {
    @EnvironmentObject private var tunnel: TunnelManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var autoRefresh = true
    @State private var timer: Timer?

    var body: some View {
        VStack(spacing: 0) {
            if tunnel.tunnelLogs.isEmpty {
                ContentUnavailableCompat(
                    title: String(localized: "No logs yet"),
                    subtitle: String(localized: "Connect once to capture tunnel lifecycle events.")
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(tunnel.tunnelLogs.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(Brand.Color.primaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: tunnel.tunnelLogs.count) { _ in
                        // Don't yank the scroll position while the user
                        // is reading older lines with auto-refresh off.
                        guard autoRefresh else { return }
                        if let last = tunnel.tunnelLogs.indices.last {
                            withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .background(Brand.Color.void.ignoresSafeArea())
        .navigationTitle(String(localized: "Log console"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Toggle(String(localized: "Auto-refresh"), isOn: $autoRefresh)
                    Button(String(localized: "Refresh")) { tunnel.refreshLogs() }
                    Button(String(localized: "Clear"), role: .destructive) { tunnel.clearLogs() }
                    if !tunnel.tunnelLogs.isEmpty {
                        Button(String(localized: "Copy all")) {
                            UIPasteboard.general.string = tunnel.tunnelLogs.joined(separator: "\n")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            tunnel.refreshLogs()
            restartTimer()
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
        .onChange(of: autoRefresh) { _ in
            restartTimer()
        }
        .onChange(of: scenePhase) { phase in
            // Don't keep polling the tunnel IPC every 1.5s in background.
            if phase == .active { restartTimer() } else { timer?.invalidate(); timer = nil }
        }
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        guard autoRefresh else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            tunnel.refreshLogs()
        }
    }
}

/// Lightweight empty state that works on iOS 15 (no ContentUnavailableView).
private struct ContentUnavailableCompat: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "text.alignleft")
                .font(.largeTitle)
                .foregroundStyle(Brand.Color.neon)
            Text(title).font(.headline)
                .foregroundStyle(Brand.Color.primaryText)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(Brand.Color.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
