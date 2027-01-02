//
//  NodePickerView.swift
//  DecoderSec
//

import NetworkExtension
import SwiftUI
import UIKit

struct NodePickerView: View {
    let configuration: Configuration
    var isSheet: Bool = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var store: ConfigurationStore
    @State private var selectedTag: String
    @State private var searchText = ""
    // Parse once: body re-renders on every keystroke/selection and
    // re-hashing a 100+ node subscription each time is wasted work.
    @State private var allNodes: [XrayNode]

    init(configuration: Configuration, isSheet: Bool = false) {
        self.configuration = configuration
        self.isSheet = isSheet
        _selectedTag = State(initialValue: XrayNodeSelection.validTag(for: configuration.id, content: configuration.content)
            ?? "proxy")
        _allNodes = State(initialValue: XrayNodeCatalog.nodes(from: configuration.content))
    }

    private var nodes: [XrayNode] {
        let all = allNodes
        // Punctuation between words ("法国，orange" / "hk-01") must
        // not become part of a token; normalize both sides the same.
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ",，。、/|_-·:：;；()（）[]【】"))
        let tokens = searchText.lowercased()
            .components(separatedBy: separators).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return all }
        return all.filter { node in
            let haystack = [node.displayName, node.address ?? "", node.proto ?? "", Self.protoLabel(node.proto ?? "")]
                .joined(separator: " ").lowercased()
                .components(separatedBy: separators).joined(separator: " ")
            // Compact form lets "hk01" match "hk-01" / "HK 01".
            let compact = haystack.replacingOccurrences(of: " ", with: "")
            return tokens.allSatisfy { haystack.contains($0) || compact.contains($0) }
        }
    }

    /// Long protocol names overflow the capsule next to the
    /// address; show the spelling users actually search by.
    private static func protoLabel(_ proto: String) -> String {
        switch proto.lowercased() {
        case "shadowsocks": return "SS"
        case "shadowsocksr": return "SSR"
        case "wireguard": return "WG"
        case "hysteria2": return "HY2"
        case "hysteria": return "HY"
        case "anytls": return "ATLS"
        case "shadowtls": return "STLS"
        default: return proto.uppercased()
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
        List {
            ForEach(nodes) { node in
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    let changed = selectedTag != node.tag
                    selectedTag = node.tag
                    XrayNodeSelection.setSelectedTag(node.tag, for: configuration.id)
                    if changed, tunnel.status.isActive,
                       store.active?.id == configuration.id {
                        Task { await tunnel.reconnect() }
                    }
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().stroke(Brand.Color.neon.opacity(selectedTag == node.tag ? 0.55 : 0.25), lineWidth: 1.2)
                                .frame(width: 16, height: 16)
                            Circle().fill(selectedTag == node.tag ? Brand.Color.neon : Brand.Color.neon.opacity(0.25))
                                .frame(width: 8, height: 8)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(node.displayName)
                                .font(selectedTag == node.tag ? Brand.Font.callout(15) : Brand.Font.body(15))
                                .foregroundStyle(Brand.Color.primaryText)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                if let proto = node.proto {
                                    Text(Self.protoLabel(proto))
                                        .font(Brand.Font.mono(9, weight: .semibold))
                                        .foregroundStyle(Brand.Color.neon)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Brand.Color.neon.opacity(0.14), in: Capsule())
                                        .overlay(Capsule().stroke(Brand.Color.neon.opacity(0.35), lineWidth: 0.7))
                                }
                                if let address = node.address, address != node.displayName {
                                    Text(address)
                                        .font(Brand.Font.mono(11))
                                        .foregroundStyle(Brand.Color.secondaryText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        Spacer()
                        if selectedTag == node.tag {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Brand.Color.neon)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .id(node.tag)
                .accessibilityAddTraits(selectedTag == node.tag ? .isSelected : [])
                .accessibilityLabel(selectedTag == node.tag ? "\(node.displayName)，当前节点" : node.displayName)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: selectedTag)
                .listRowSeparatorTint(Brand.Color.hairline)
                .listRowBackground(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(selectedTag == node.tag
                            ? Brand.Color.neon.opacity(0.14)
                            : Brand.Color.surface.opacity(0.55))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(
                                    LinearGradient(
                                        colors: selectedTag == node.tag
                                            ? [Brand.Color.neon.opacity(0.65), Brand.Color.neon.opacity(0.25)]
                                            : [SwiftUI.Color.white.opacity(0.45), SwiftUI.Color.white.opacity(0.2)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing),
                                    lineWidth: 0.8)
                        )
                        .padding(.vertical, 2)
                        .padding(.horizontal, 4)
                )
            }
        }
        .overlay {
            if nodes.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .frame(width: 56, height: 56)
                        .background(Brand.Color.neon.opacity(0.12), in: Circle())
                        .overlay(Circle().stroke(Brand.Color.neon.opacity(0.35), lineWidth: 1))
                    Text(allNodes.isEmpty ? "这个配置里没有节点" : "没有匹配的节点")
                        .font(Brand.Font.callout(15))
                        .foregroundStyle(Brand.Color.primaryText)
                    if !allNodes.isEmpty {
                        Text("换个关键词试试")
                            .font(Brand.Font.mono(11))
                            .foregroundStyle(Brand.Color.secondaryText)
                        Button {
                            searchText = ""
                        } label: {
                            Text("清空搜索")
                                .font(Brand.Font.mono(11, weight: .semibold))
                                .foregroundStyle(Brand.Color.neon)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Brand.Color.neon.opacity(0.12), in: Capsule())
                                .overlay(Capsule().stroke(Brand.Color.neon.opacity(0.35), lineWidth: 0.8))
                        }
                    }
                }
                .padding(24)
                .brandPanel(cornerRadius: 24)
            }
        }
        .searchable(text: $searchText, prompt: "搜索节点")
        .scrollContentBackgroundIfAvailable()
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
                    .opacity(isSheet ? 1 : 0)
                    .disabled(!isSheet)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 7) {
                Circle()
                    .fill(tunnel.status.isActive ? Brand.Color.neon : Brand.Color.secondaryText.opacity(0.45))
                    .frame(width: 7, height: 7)
                    .shadow(color: Brand.Color.neon.opacity(tunnel.status.isActive ? 0.55 : 0), radius: 4)
                Text((nodes.count == allNodes.count
                        ? "\(nodes.count) 个节点 · "
                        : "找到 \(nodes.count) / 共 \(allNodes.count) 个节点 · ")
                     + (tunnel.status.isActive ? "点选后自动重连生效" : "点选后连接时生效"))
                    .font(Brand.Font.mono(11))
                    .foregroundStyle(Brand.Color.secondaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(SwiftUI.Color.white.opacity(0.62), in: Capsule())
            .overlay(
                Capsule().stroke(
                    LinearGradient(colors: [Brand.Color.neon.opacity(0.55), Brand.Color.hairline],
                                   startPoint: .leading, endPoint: .trailing),
                    lineWidth: 0.9)
            )
                .padding(.vertical, 8)
        }
        // With 100+ nodes the selected one is usually far below
        // the fold; land on it instead of making the user hunt.
        .onAppear {
            if allNodes.contains(where: { $0.tag == selectedTag }) {
                proxy.scrollTo(selectedTag, anchor: .center)
            }
        }
        }
    }
}
