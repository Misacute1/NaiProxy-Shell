//
//  ConfigurationsView.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/2/26.
//

import SwiftUI
import UniformTypeIdentifiers

extension View {
    @ViewBuilder
    func scrollContentBackgroundIfAvailable() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}

struct ConfigurationsView: View {
    @EnvironmentObject private var store: ConfigurationStore
    @EnvironmentObject private var tunnel: TunnelManager
    @EnvironmentObject private var routing: RoutingProfileStore
    @State private var pendingDelete: Configuration?
    @State private var blockedAlert = false
    @State private var fileImporting = false
    @State private var isDownloading = false
    @State private var importErrorMessage: String?
    @State private var showSubscribe = false
    @State private var isRefreshingAll = false
    @State private var pendingNodeConfig: Configuration?
    @State private var quickConnecting = false
    @State private var searchText = ""

    private var activeID: UUID? { store.activeIDByCoreType[store.selectedCore] }

    @ViewBuilder
    private func configRow(_ config: Configuration) -> some View {
            NavigationLink {
                if XrayNodeCatalog.nodes(from: config.content).count > 1 {
                    NodePickerView(configuration: config)
                } else {
                    ConfigEditorScreen(configuration: config)
                }
            } label: {
                row(for: config)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button {
                    quickConnect(config)
                } label: {
                    Label("连接", systemImage: "bolt.fill")
                }
                .tint(.mint)
                if XrayNodeCatalog.nodes(from: config.content).count > 1 {
                    Button {
                        pendingNodeConfig = config
                    } label: {
                        Label("节点", systemImage: "list.bullet")
                    }
                    .tint(.blue)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if config.sourceURL != nil {
                    Button {
                        updateSubscription(config)
                    } label: {
                        Label("更新", systemImage: "arrow.clockwise")
                    }
                    .tint(.green)
                }
                Button {
                    promptRename(config)
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                .tint(.blue)
                Button(role: .destructive) {
                    pendingDelete = config
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private var emptyOverlay: some View {
        if store.configurationsForSelectedCore.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: 26))
                    .foregroundStyle(.secondary)
                Text("还没有配置")
                    .font(.headline)
                Text("新建一个、导入文件，或添加订阅。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("添加订阅") { showSubscribe = true }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
            .padding(20)
        }
    }

    @ToolbarContentBuilder
    private var addToolbar: some ToolbarContent {
            ToolbarItem(placement: .navigationBarTrailing) {
                if isDownloading {
                    ProgressView()
                } else {
                    Menu {
                        Button {
                            promptCreate()
                        } label: {
                            Label("新建", systemImage: "plus")
                        }
                        Button {
                            fileImporting = true
                        } label: {
                            Label("从文件导入", systemImage: "doc")
                        }
                        Button {
                            showSubscribe = true
                        } label: {
                            Label("添加订阅", systemImage: "link")
                        }
                        if store.configurationsForSelectedCore.contains(where: { $0.sourceURL != nil }) {
                            Button {
                                Task { await refreshSubscriptions() }
                            } label: {
                                Label(String(localized: "Refresh subscriptions"), systemImage: "arrow.clockwise")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
    }

    private var filteredConfigurations: [Configuration] {
        let all = store.configurationsForSelectedCore
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var mainList: some View {
        List {
            ForEach(filteredConfigurations) { config in
                configRow(config)
            }
        }
        .searchable(text: $searchText, prompt: "搜索配置")
        .overlay {
            if filteredConfigurations.isEmpty && !searchText.isEmpty
                && !store.configurationsForSelectedCore.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(Brand.Color.neon)
                    Text("没有找到配置")
                        .font(.headline)
                    Text("换个名字试试，或清空搜索。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("清空搜索") { searchText = "" }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Brand.Color.neon)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Brand.Color.neon.opacity(0.45), lineWidth: 1))
                }
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
            } else {
                emptyOverlay
            }
        }

        .scrollContentBackgroundIfAvailable()
        .background(Brand.Color.void.ignoresSafeArea())
        .refreshable {
            await refreshSubscriptions()
        }
        .navigationTitle("\(store.selectedCore.displayName) 配置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { addToolbar }
    }

    var body: some View {
        mainList
        .sheet(isPresented: $showSubscribe) {
            SubscribeSheet()
        }
        .sheet(item: $pendingNodeConfig) { config in
            NavigationView {
                NodePickerView(configuration: config, isSheet: true)
            }
        }
        .fileImporter(
            isPresented: $fileImporting,
            allowedContentTypes: [.json, .yaml, .text, .data, .item],
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
        .alert(String(localized: "Import error"), isPresented: importErrorBinding, presenting: importErrorMessage) { _ in
            Button(String(localized: "OK"), role: .cancel) {}
        } message: { msg in
            Text(msg)
        }
        .alert(String(localized: "Tunnel is running"), isPresented: $blockedAlert) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(String(localized: "Stop the tunnel before switching the active configuration or deleting the active one."))
        }
        .confirmationDialog(
            String(localized: "Delete configuration?"),
            isPresented: deleteDialogBinding,
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { config in
            Button(String(format: String(localized: "Delete %@"), config.name), role: .destructive) {
                delete(config)
            }
            Button(String(localized: "Cancel"), role: .cancel) { pendingDelete = nil }
        }
    }

    private func row(for config: Configuration) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(activeID == config.id ? Brand.Color.neon.opacity(0.18) : Brand.Color.surface)
                Image(systemName: activeID == config.id ? "checkmark" : "doc.text")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(activeID == config.id ? Brand.Color.neon : Brand.Color.secondaryText)
            }
            .frame(width: 36, height: 36)
            .contentShape(Circle())
            .onTapGesture {
                activate(config)
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(activeID == config.id ? "当前配置" : "设为当前配置")
            VStack(alignment: .leading) {
                Text(config.name)
                    .fontWeight(activeID == config.id ? .semibold : .regular)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    // Never show the raw subscription URL (it can carry
                    // a token) in the list.
                    Text(config.sourceURL != nil ? "订阅" : String(localized: "Local"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Brand.Color.neon)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Brand.Color.neon.opacity(0.12), in: Capsule())
                        .lineLimit(1)
                    if config.coreType != .mihomo {
                        let count = XrayNodeCatalog.nodes(from: config.content).count
                        if count >= 1 {
                            Text(String(format: String(localized: "%lld servers"), count))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer()
            Button {
                quickConnect(config)
            } label: {
                Image(systemName: activeID == config.id && tunnel.status.isActive
                      ? "power.circle.fill" : "bolt.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(activeID == config.id && tunnel.status.isActive ? Brand.Color.neon : Brand.Color.neon.opacity(0.75))
            .accessibilityLabel(activeID == config.id && tunnel.status.isActive ? "断开" : "连接")
        }
        .contentShape(Rectangle())
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }

    private var importErrorBinding: Binding<Bool> {
        Binding(
            get: { importErrorMessage != nil },
            set: { if !$0 { importErrorMessage = nil } }
        )
    }

    private func activate(_ config: Configuration) {
        // Tapping the already-active row is not a switch; it used to
        // pop the "tunnel is running" alert anyway.
        guard activeID != config.id else { return }
        if tunnel.status.isActive {
            blockedAlert = true
            return
        }
        store.setActive(config)
    }

    private func delete(_ config: Configuration) {
        defer { pendingDelete = nil }
        if tunnel.status.isActive, activeID == config.id {
            blockedAlert = true
            return
        }
        store.delete(config)
    }

    private func promptCreate() {
        let core = store.selectedCore
        NameInputAlert.present(
            title: String(localized: "New \(core.displayName) configuration"),
            message: String(localized: "Enter a name for the new configuration."),
            placeholder: String(localized: "Name")
        ) { name in
            store.create(name: name, type: core, content: core.defaultConfig)
        }
    }

    private func promptRename(_ config: Configuration) {
        NameInputAlert.present(
            title: String(localized: "Rename configuration"),
            initialValue: config.name
        ) { name in
            store.update(config, name: name)
        }
    }

    private func extractRemarks(from content: String, fallbackUrl: URL) -> String {
        // JSON
        if let data = content.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let remarks = json["remarks"] as? String,
            !remarks.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return remarks.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return derivedName(from: fallbackUrl)
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        let core = store.selectedCore
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let content = try String(contentsOf: url, encoding: .utf8)
                store.create(name: extractRemarks(from: content, fallbackUrl: url), type: core, content: content)
            } catch {
                importErrorMessage = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
            }
        case .failure(let err):
            importErrorMessage = err.localizedDescription
        }
    }

    private func updateSubscription(_ config: Configuration) {
        guard let raw = config.sourceURL else { return }
        isDownloading = true
        Task { @MainActor in
            defer { isDownloading = false }
            do {
                let url = try SubscriptionURLResolver.resolve(raw)
                let result = try await SubscriptionImporter.fetch(from: url)
                let content = applyRoutingIfNeeded(content: result.content, core: config.coreType)
                store.update(config, content: content)
                syncAdditionalProfiles(from: result, base: config, resolvedURL: url.absoluteString)
                // Tunnel keeps running the old content until reconnect;
                // refreshed nodes must actually take effect.
                if tunnel.status.isActive, activeID == config.id {
                    await tunnel.reconnect()
                }
            } catch {
                importErrorMessage = error.localizedDescription
            }
        }
    }


    private func quickConnect(_ config: Configuration) {
        guard !quickConnecting else { return }
        // Already running this config: the bolt is a disconnect toggle,
        // not a disconnect+reconnect cycle.
        if tunnel.status.isActive, activeID == config.id {
            Task { await tunnel.disconnect() }
            return
        }
        quickConnecting = true
        Task { @MainActor in
            defer { quickConnecting = false }
            if tunnel.status.isActive {
                await tunnel.disconnect()
                await tunnel.waitForTerminalStatus()
            }
            store.setActive(config)
            await tunnel.setEnabled(true, configuration: config)
            if let err = tunnel.lastError { importErrorMessage = err }
        }
    }

    private func refreshSubscriptions() async {
        guard !isRefreshingAll else { return }
        let targets = store.configurationsForSelectedCore.filter { $0.sourceURL != nil }
        guard !targets.isEmpty else { return }

        isRefreshingAll = true
        isDownloading = true
        defer {
            isRefreshingAll = false
            isDownloading = false
        }

        var failures: [(name: String, reason: String)] = []
        var failedIDs = Set<UUID>()
        for config in targets {
            do {
                guard let raw = config.sourceURL else { continue }
                let url = try SubscriptionURLResolver.resolve(raw)
                let result = try await SubscriptionImporter.fetch(from: url)
                let content = applyRoutingIfNeeded(content: result.content, core: config.coreType)
                store.update(config, content: content)
                syncAdditionalProfiles(from: result, base: config, resolvedURL: url.absoluteString)
            } catch {
                failures.append((config.name, error.localizedDescription))
                failedIDs.insert(config.id)
            }
        }

        // Same as single update: apply refreshed active config live.
        if tunnel.status.isActive,
           let active = store.active,
           targets.contains(where: { $0.id == active.id }),
           !failedIDs.contains(active.id) {
            await tunnel.reconnect()
        }
        if !failures.isEmpty {
            let grouped = Dictionary(grouping: failures, by: \.reason)
            let summary = grouped.map { reason, items in
                "\(items.count)× \(reason)"
            }.joined(separator: "\n")
            importErrorMessage = String(localized: "Some subscriptions failed to refresh (\(failures.count)).\n\(summary)")
        }
    }

    private func syncAdditionalProfiles(from result: SubscriptionImporter.Result, base: Configuration, resolvedURL: String) {
        guard !result.additionalConfigs.isEmpty else { return }
        for extra in result.additionalConfigs {
            let content = applyRoutingIfNeeded(content: extra.content, core: base.coreType)
            if let existing = store.configurations.first(where: {
                $0.sourceURL == resolvedURL && $0.name == extra.name && $0.coreType == base.coreType
            }) {
                store.update(existing, content: content)
            } else {
                store.create(name: extra.name, type: base.coreType, content: content, sourceURL: resolvedURL)
            }
        }
    }


    private func applyRoutingIfNeeded(content: String, core: CoreType) -> String {
        guard core == .xray, routing.routingEnabled, let profile = routing.activeProfile else {
            return content
        }
        return (try? HappRoutingApplier.apply(profile: profile, toXrayJSON: content)) ?? content
    }

    private func derivedName(from url: URL) -> String {
        let stripped = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty, stripped != "/" {
            return stripped
        }
        if let host = url.host, !host.isEmpty {
            return host
        }
        return String(localized: "Imported Configuration")
    }
}
