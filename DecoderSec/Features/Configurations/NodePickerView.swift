//
//  NodePickerView.swift
//  DecoderSec
//

import SwiftUI

struct NodePickerView: View {
    let configuration: Configuration
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTag: String

    init(configuration: Configuration) {
        self.configuration = configuration
        _selectedTag = State(initialValue: XrayNodeSelection.selectedTag(for: configuration.id)
            ?? XrayNodeCatalog.nodes(from: configuration.content).first?.tag
            ?? "proxy")
    }

    private var nodes: [XrayNode] {
        XrayNodeCatalog.nodes(from: configuration.content)
    }

    private func subtitle(for node: XrayNode) -> String {
        var parts: [String] = []
        if let proto = node.proto { parts.append(proto.uppercased()) }
        if let address = node.address, address != node.displayName { parts.append(address) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(nodes) { node in
                    Button {
                        selectedTag = node.tag
                        XrayNodeSelection.setSelectedTag(node.tag, for: configuration.id)
                    } label: {
                        HStack(spacing: 12) {
                            BrandGlyph(symbol: "point.3.connected.trianglepath.dotted", size: 38)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(node.displayName)
                                    .foregroundStyle(Brand.Color.primaryText)
                                Text(subtitle(for: node))
                                    .font(Brand.Font.mono(10))
                                    .foregroundStyle(Brand.Color.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if selectedTag == node.tag {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Brand.Color.neon)
                            }
                        }
                        .padding(14)
                        .brandPanel(cornerRadius: 18)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        .scrollContentBackground(.hidden)
        .background(Brand.Color.void)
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
            Text("点选节点后，断开重连生效。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
    }
}
