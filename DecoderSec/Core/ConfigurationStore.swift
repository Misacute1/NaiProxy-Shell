//
//  ConfigurationStore.swift
//  DecoderSec
//
//  Created by NodePassProject on 5/2/26.
//

import Combine
import CoreData
import Foundation

final class ConfigurationStore: ObservableObject {
    static let shared = ConfigurationStore()

    @Published private(set) var configurations: [Configuration] = []

    /// Non-nil when the Core Data store could not be opened (or the
    /// `Configuration` entity is missing from the loaded model). When set, the
    /// store operates in a degraded, read-only mode instead of crashing.
    @Published private(set) var storeError: String?

    /// The core the user is currently working with — drives what
    /// HomeView's picker reads/writes and what `ConfigurationsView`
    /// filters its list by.
    @Published var selectedCore: CoreType {
        didSet { EVCore.setSelectedCore(selectedCore) }
    }

    /// Each core type has its own "active" configuration so switching
    /// the core picker doesn't lose the user's pick for the other
    /// cores.
    @Published private(set) var activeIDByCoreType: [CoreType: UUID] = [:]

    /// The node-source profile the user picked, independent of the
    /// runtime core. A subscription filed as sing-box can still run on
    /// Xray (and vice versa); selecting a core must never lose the
    /// profile, and picking a node must never change the core.
    @Published private(set) var activeProfileID: UUID? {
        didSet {
            if let activeProfileID {
                UserDefaults.standard.set(activeProfileID.uuidString, forKey: "decoder.activeProfileID")
            } else {
                UserDefaults.standard.removeObject(forKey: "decoder.activeProfileID")
            }
        }
    }

    var active: Configuration? {
        if let id = activeProfileID,
           let cfg = configurations.first(where: { $0.id == id }) {
            return cfg
        }
        guard let id = activeIDByCoreType[selectedCore] else { return nil }
        return configurations.first { $0.id == id }
    }

    /// Configurations filtered to the selected core. ConfigurationsView
    /// renders this.
    var configurationsForSelectedCore: [Configuration] {
        configurations.filter { $0.coreType == selectedCore }
    }

    private let context: NSManagedObjectContext

    private init() {
        let persistence = PersistenceController.shared
        self.context = persistence.container.viewContext

        self.selectedCore = EVCore.getSelectedCore()
        self.activeProfileID = UserDefaults.standard.string(forKey: "decoder.activeProfileID")
            .flatMap(UUID.init(uuidString:))

        loadActiveMap()

        // Never touch the store when it failed to load, or when the loaded
        // model somehow lacks the Configuration entity. Reading/writing either
        // one raises an uncatchable ObjC exception that would kill the process
        // on launch. Surface a soft error instead.
        guard isStoreUsable else {
            storeError = persistence.storeLoadError?.localizedDescription
                ?? "Local storage is unavailable — configurations can't be saved this session."
            return
        }

        reload()
        seedIfEmpty()
        migrateXraySubscriptionsToSingBox()
    }

    /// One-time: copy Xray-filed subscriptions to sing-box and select it.
    private func migrateXraySubscriptionsToSingBox() {
        let key = "decoder.migratedXraySubsToSingBoxV2"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let xraySubs = configurations.filter { $0.coreType == .xray && $0.sourceURL != nil }
        guard !xraySubs.isEmpty else { return }
        var firstCopy: Configuration?
        for cfg in xraySubs {
            if let existing = configurations.first(where: { $0.coreType == .singbox && $0.sourceURL == cfg.sourceURL }) {
                if firstCopy == nil { firstCopy = existing }
                continue
            }
            if let copy = create(name: cfg.name, type: .singbox, content: cfg.content, sourceURL: cfg.sourceURL),
               firstCopy == nil {
                firstCopy = copy
            }
        }
        if let firstCopy {
            activeIDByCoreType[.singbox] = firstCopy.id
            persistActiveMap()
            if activeProfileID == nil { activeProfileID = firstCopy.id }
        }
        // Do not overwrite the user's chosen runtime core.
    }

    /// True only when persistence loaded a store AND the model actually contains
    /// the `Configuration` entity. Both are required before any fetch/insert.
    private var isStoreUsable: Bool {
        guard PersistenceController.shared.isStoreLoaded else { return false }
        let model = context.persistentStoreCoordinator?.managedObjectModel
        return model?.entitiesByName["Configuration"] != nil
    }

    func reload() {
        guard isStoreUsable else { return }
        let request = NSFetchRequest<Configuration>(entityName: "Configuration")
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \Configuration.createdAt, ascending: true)
        ]
        configurations = (try? context.fetch(request)) ?? []
        // Drop dangling active pointers (e.g. row deleted out of band).
        var changed = false
        for (core, id) in activeIDByCoreType {
            if !configurations.contains(where: { $0.id == id }) {
                activeIDByCoreType[core] = nil
                changed = true
            }
        }
        if changed { persistActiveMap() }
        if let pid = activeProfileID, !configurations.contains(where: { $0.id == pid }) {
            activeProfileID = configurations.first(where: { $0.sourceURL != nil })?.id
                ?? configurations.first?.id
        }
    }

    @discardableResult
    func create(name: String, type: CoreType, content: String, sourceURL: String? = nil) -> Configuration? {
        guard isStoreUsable else { return nil }
        let cfg = Configuration(context: context)
        cfg.id = UUID()
        cfg.name = name
        cfg.type = type.rawValue
        cfg.content = content
        cfg.sourceURL = sourceURL
        cfg.createdAt = Date()
        cfg.updatedAt = Date()
        save()
        reload()
        if activeIDByCoreType[type] == nil {
            activeIDByCoreType[type] = cfg.id
            persistActiveMap()
        }
        return cfg
    }

    func update(_ cfg: Configuration, name: String? = nil, type: CoreType? = nil, content: String? = nil) {
        let oldType = cfg.coreType
        if let name { cfg.name = name }
        if let newType = type, newType != oldType {
            cfg.coreType = newType
            // Re-balance the per-core active map across the move.
            if activeIDByCoreType[oldType] == cfg.id {
                activeIDByCoreType[oldType] = configurations.first {
                    $0.coreType == oldType && $0.id != cfg.id
                }?.id
            }
            if activeIDByCoreType[newType] == nil {
                activeIDByCoreType[newType] = cfg.id
            }
            persistActiveMap()
        }
        if let content { cfg.content = content }
        cfg.updatedAt = Date()
        save()
        objectWillChange.send()
    }

    func delete(_ cfg: Configuration) {
        let type = cfg.coreType
        let id = cfg.id
        let wasActive = (activeIDByCoreType[type] == id)
        context.delete(cfg)
        save()
        reload()
        if wasActive {
            activeIDByCoreType[type] = configurations.first { $0.coreType == type }?.id
            persistActiveMap()
        }
        if activeProfileID == id {
            activeProfileID = configurations.first(where: { $0.sourceURL != nil })?.id
                ?? configurations.first?.id
        }
    }

    func setActive(_ cfg: Configuration) {
        activeProfileID = cfg.id
        activeIDByCoreType[cfg.coreType] = cfg.id
        persistActiveMap()
    }

    // MARK: - Persistence helpers

    private func save() {
        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            NSLog("ConfigurationStore: save failed: \(error)")
        }
    }

    private func persistActiveMap() {
        let dict = activeIDByCoreType.reduce(into: [String: String]()) { acc, kv in
            acc[kv.key.rawValue] = kv.value.uuidString
        }
        EVCore.setActiveByCoreType(dict)
    }

    private func loadActiveMap() {
        let raw = EVCore.getActiveByCoreType()
        activeIDByCoreType = raw.reduce(into: [CoreType: UUID]()) { acc, kv in
            if let core = CoreType(rawValue: kv.key), let id = UUID(uuidString: kv.value) {
                acc[core] = id
            }
        }
    }

    // MARK: - First-run seeding

    private func seedIfEmpty() {
        guard configurations.isEmpty else { return }
        create(name: "Xray", type: .xray, content: ExampleConfigs.xray)
        create(name: "sing-box", type: .singbox, content: ExampleConfigs.singbox)
        create(name: "mihomo", type: .mihomo, content: ExampleConfigs.mihomo)
        // create() already populated activeIDByCoreType for each type.
    }
}
