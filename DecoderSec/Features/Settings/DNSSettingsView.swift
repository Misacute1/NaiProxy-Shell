//
//  DNSSettingsView.swift
//  DecoderSec
//

import SwiftUI
import Network

private struct DNSServerDraft: Identifiable, Equatable {
    let id = UUID()
    var value: String
}

struct DNSSettingsView: View {
    @Environment(\.editMode) private var editMode

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var tunnel: TunnelManager

    @State private var serverDrafts: [DNSServerDraft] = []

    private var isEditing: Bool {
        if editMode?.wrappedValue.isEditing == true { return true }
        return false
    }

    var body: some View {
        Form {
            Section {
                ForEach($serverDrafts) { $draft in
                    HStack(spacing: 10) {
                        Image(systemName: draft.value.isEmpty
                              ? "plus.circle"
                              : isValid(draft.value)
                                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(draft.value.isEmpty ? Color.secondary
                                             : isValid(draft.value) ? Color.green : Color.orange)
                            .font(.footnote)
                        if isEditing == true {
                            TextField(String(localized: "Address"), text: $draft.value)
                                .keyboardType(.URL)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(isValid(draft.value) || draft.value.isEmpty
                                                 ? Color.primary : Color.orange)
                        } else {
                            Text(draft.value)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
                .onDelete { offsets in
                    serverDrafts.remove(atOffsets: offsets)
                    // Mid-edit: persist without rebuilding rows,
                    // or the empty add-row / half-typed address
                    // vanishes under the user's finger.
                    save(rebuildDrafts: false)
                }
                .onMove { source, destination in
                    serverDrafts.move(fromOffsets: source, toOffset: destination)
                    save(rebuildDrafts: false)
                }
            } header: {
                Text(String(localized: "DNS Servers"))
            } footer: {
                Text("只保存有效的 IP 地址，重复的会自动去掉；全部删空会恢复默认 1.1.1.1 / 8.8.8.8。")
            }

            Section {
                Button(String(localized: "Reset to default")) {
                    reset()
                }
            }
        }
        .navigationTitle(String(localized: "DNS"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                EditButton()
            }
        }
        .onAppear { loadInitial() }
        .onChange(of: isEditing) { newValue in
            if newValue {
                serverDrafts.append(DNSServerDraft(value: ""))
            } else {
                save()
            }
        }
    }

    private func loadInitial() {
        serverDrafts = appState.dnsServers.map { DNSServerDraft(value: $0) }
    }

    private func save(rebuildDrafts: Bool = true) {
        // isValid existed but was never called: anything typed
        // here (a hostname, "1.1.1.1:53", a DoH URL) was saved
        // verbatim and handed to NEDNSSettings, which only
        // accepts IP addresses — system DNS broke while the
        // tunnel was up. Keep only valid IPs, de-duplicated in
        // entry order; an all-invalid/empty list falls back to
        // the defaults instead of persisting an empty list the
        // UI then shows as blank while the tunnel silently
        // uses the defaults.
        var seen = Set<String>()
        let servers = serverDrafts
            .map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValid($0) && seen.insert($0).inserted }
        let effective = servers.isEmpty ? EVCore.defaultDNSServers : servers
        if rebuildDrafts {
            serverDrafts = effective.map { DNSServerDraft(value: $0) }
        }
        guard effective != appState.dnsServers else { return }
        appState.dnsServers = effective
        Task { await tunnel.reconnect() }
    }

    private func reset() {
        // Refresh the visible rows too: previously only the
        // stored value changed and the list kept showing the
        // old servers until the page was reopened.
        serverDrafts = EVCore.defaultDNSServers.map { DNSServerDraft(value: $0) }
        guard appState.dnsServers != EVCore.defaultDNSServers else { return }
        appState.dnsServers = EVCore.defaultDNSServers
        Task { await tunnel.reconnect() }
    }

    private func isValid(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return false }
        return IPv4Address(s) != nil || IPv6Address(s) != nil
    }
}
