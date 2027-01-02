//
//  NodePickerView.swift
//  DecoderSec
//

import NetworkExtension
import SwiftUI

struct NodePickerView: View {
    let configuration: Configuration
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @State private var selectedTag: String
    @State private var searchText = ""

    init(configuration: Configuration) {
        self.configuration = configuration
        _selectedTag = State(initialValue: XrayNodeSelection.selectedTag(for: configuration.id)
            ?? XrayNodeCatalog.nodes(from: configuration.content).first?.tag
            ?? "proxy")
    }

    private var nodes: [XrayNode] {
        let all = XrayNodeCatalog.nodes(from: configuration.content)
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.displayName.lowercased().contains(q)
                || ($0.address?.lowercased().contains(q) ?? false)
        }
    }

    private func subtitle(for node: XrayNode) -> String {
        var parts: [String] = []
        if let proto = node.proto { parts.append(proto.uppercased()) }
        if let address = node.address, address != node.displayName { parts.append(address) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        List {
            ForEach(nodes) { node in
                Button {
                    let changed = selectedTag != node.tag
                    selectedTag = node.tag
                    XrayNodeSelection.setSelectedTag(node.tag, for: configuration.id)
                    if changed, tunnel.status == .connected,
                       store.active?.id == configuration.id {
                        Task { await tunnel.reconnect() }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Circle().fill(selectedTag == node.tag ? Brand.Color.neon : Brand.Color.neon.opacity(0.25))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(node.displayName)
                                .foregroundStyle(.primary)
                            Text(subtitle(for: node))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if selectedTag == node.tag {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Brand.Color.neon)
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: "搜索节点")
        .background(Brand.Color.void.ignoresSafeArea())
        .navigationTitle("选择节点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    NavigationLink {
                        ConfigEditorScreen(configuration: configuration)
                    } label: {
                        Label("编辑 JSON", systemImage: "doc.text")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(tunnel.status == .connected ? "点选节点后自动重连生效。" : "点选节点后，连接时生效。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
    }
}
