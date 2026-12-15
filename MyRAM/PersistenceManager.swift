// PersistenceManager.swift
import Foundation
import SwiftData
#if os(macOS)
import CryptoKit
#endif

@MainActor
final class PersistenceManager {
    static let shared = PersistenceManager()
    static let productionStoreName = "MyRAM_Main"

    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    private init() {
        do {
#if DEBUG || MYRAM_RAM22_SANDBOX_VERIFICATION
            let isUITestMode = ProcessInfo.processInfo.arguments.contains("UITEST_MODE")
            let isUnitTestMode = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
            let isUITestMode = false
            let isUnitTestMode = false
#endif
            let configuration: ModelConfiguration
#if DEBUG && targetEnvironment(simulator) && MYRAM_INSTALLED_VERIFICATION
            if let store = ProcessInfo.processInfo.environment["MYRAM_INSTALLED_STORE"] {
                guard isUnitTestMode, ["offline", "captured"].contains(store),
                      Bundle.main.bundleIdentifier?.hasPrefix("com.northsignalstudio.myram.automated.verification.s") == true else {
                    fatalError("Invalid installed verification identity")
                }
                let url = URL.applicationSupportDirectory.appending(path: store + ".store")
                configuration = ModelConfiguration(schema: Schema(MyRAMModelRegistry.models), url: url)
            } else {
                configuration = try Self.defaultConfiguration(isUITestMode: isUITestMode, isUnitTestMode: isUnitTestMode)
            }
#else
            configuration = try Self.defaultConfiguration(isUITestMode: isUITestMode, isUnitTestMode: isUnitTestMode)
#endif
            container = try ModelContainer(
                for: Schema(MyRAMModelRegistry.models),
                configurations: configuration
            )
        } catch {
            fatalError("SwiftData initialization failed: \(error)")
        }
    }

    private static func defaultConfiguration(isUITestMode: Bool, isUnitTestMode: Bool) throws -> ModelConfiguration {
        let schema = Schema(MyRAMModelRegistry.models)
#if os(macOS)
        if !isUITestMode && !isUnitTestMode {
            let storeURL = try MacStorageAdmission.current.get()
            try FileManager.default.createDirectory(
                at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            return ModelConfiguration(
                Self.productionStoreName, schema: schema, url: storeURL, cloudKitDatabase: .none
            )
        }
#endif
        return ModelConfiguration(
            isUITestMode ? "MyRAM_UITests" : Self.productionStoreName,
            schema: schema, isStoredInMemoryOnly: isUITestMode || isUnitTestMode
        )
    }
}

#if os(macOS)
/// Admit only the existing, configuration-specific app-group store. A denied or
/// ambiguous lookup must never fall back to a fresh store elsewhere.
struct MacStorageAdmission {
    enum Failure: LocalizedError {
        case groupUnavailable
        case invalidStorage
        case missingExistingStore

        var errorDescription: String? {
            switch self {
            case .groupUnavailable:
                return "MyRAM cannot access its existing storage container."
            case .invalidStorage:
                return "MyRAM could not verify its storage files."
            case .missingExistingStore:
                return "MyRAM found existing state but could not find its notes database."
            }
        }
    }

    @MainActor static let current: Result<URL, Error> = Result {
        let defaults = UserDefaults.standard
        let hasPriorIdentity = [
            MyRAMSyncDeviceIdentityStore.deviceIDKey,
            MyRAMSyncDeviceIdentityStore.transportPeerIDKey,
            "myram.sync.trustedPeers"
        ].contains { defaults.object(forKey: $0) != nil }
        let storeURL = try resolve(
            groupURL: MyRAMWidgetRuntimeConfiguration()?.containerURL(),
            storeName: PersistenceManager.productionStoreName,
            hasPriorIdentity: hasPriorIdentity
        )
        guard let bundleID = Bundle.main.bundleIdentifier,
              let syncRoot = SyncBatchQueueFileLocation.pendingIncoming(for: .nativeMac)?.deletingLastPathComponent() else {
            throw MacSandboxAdmission.Failure.unavailable
        }
        try MacSandboxAdmission.requirePrivateContainer(syncRoot: syncRoot, bundleID: bundleID)
        try MacSandboxAdmission.admit(
            root: syncRoot, storeURL: storeURL, bundleID: bundleID,
            identity: defaults.string(forKey: MyRAMSyncDeviceIdentityStore.deviceIDKey),
            peerArchive: defaults.data(forKey: MyRAMSyncDeviceIdentityStore.transportPeerIDKey),
            trustArchive: defaults.data(forKey: "myram.sync.trustedPeers"),
            hasPriorIdentity: hasPriorIdentity
        )
        return storeURL
    }

    @MainActor static func recover(from selected: URL) throws {
        let defaults = UserDefaults.standard
        let storeURL = try resolve(groupURL: MyRAMWidgetRuntimeConfiguration()?.containerURL(),
                                   storeName: PersistenceManager.productionStoreName, hasPriorIdentity: true)
        guard let bundleID = Bundle.main.bundleIdentifier,
              let root = SyncBatchQueueFileLocation.pendingIncoming(for: .nativeMac)?.deletingLastPathComponent() else {
            throw MacSandboxAdmission.Failure.unavailable
        }
        try MacSandboxAdmission.requirePrivateContainer(syncRoot: root, bundleID: bundleID)
        try MacSandboxAdmission.importPackage(selected, root: root, storeURL: storeURL, bundleID: bundleID,
            identity: defaults.string(forKey: MyRAMSyncDeviceIdentityStore.deviceIDKey),
            peerArchive: defaults.data(forKey: MyRAMSyncDeviceIdentityStore.transportPeerIDKey),
            trustArchive: defaults.data(forKey: "myram.sync.trustedPeers"))
    }

    /// A read-only admission decision, also used by synthetic predecessor tests.
    static func resolve(
        groupURL: URL?, storeName: String, hasPriorIdentity: Bool,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard let groupURL, groupURL.isFileURL else { throw Failure.groupUnavailable }
        let library = groupURL.appendingPathComponent("Library", isDirectory: true)
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        let store = support.appendingPathComponent(storeName + ".store")
        func contents(_ directory: URL) throws -> [String] {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw Failure.invalidStorage
            }
            return try fileManager.contentsOfDirectory(atPath: directory.path)
        }
        let groupEntries = try contents(groupURL)
        let libraryEntries = groupEntries.contains("Library") ? try contents(library) : []
        let entries = libraryEntries.contains("Application Support") ? try contents(support) : []
        let storeNameOnDisk = store.lastPathComponent
        let companions = [storeNameOnDisk + "-wal", storeNameOnDisk + "-shm", "." + storeName + "_SUPPORT"]
        if !entries.contains(storeNameOnDisk) {
            guard !hasPriorIdentity, !companions.contains(where: { entries.contains($0) }) else {
                throw Failure.missingExistingStore
            }
            return store
        }
        let values = try store.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0 else { throw Failure.invalidStorage }
        for name in companions where entries.contains(name) {
            let companion = support.appendingPathComponent(name)
            let values = try companion.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            let correctType = name.hasSuffix("_SUPPORT") ? values.isDirectory : values.isRegularFile
            guard values.isSymbolicLink == false, correctType == true else { throw Failure.invalidStorage }
        }
        return store
    }
}
/// The first sandbox launch either admits the exact predecessor package or
/// initializes an unambiguously new installation. Never clone the shared root
/// into another bundle or construct a sync owner before this gate succeeds.
struct MacSandboxAdmission {
    static let migrationName = "MyRAMMigration"
    static let receiptName = ".myram-migration-receipt.json"
    static let markerName = ".myram-sandbox-admission.json"

    enum Failure: LocalizedError {
        case unavailable, recoveryRequired, invalidPackage
        var errorDescription: String? {
            switch self {
            case .unavailable: return "MyRAM could not establish its private synchronization container."
            case .recoveryRequired: return "Existing synchronization state requires a verified migration package before MyRAM can open this database."
            case .invalidPackage: return "The migration package does not match the existing database or synchronization identity."
            }
        }
    }

    struct Entry: Codable, Equatable {
        let path: String
        let kind: String
        let size_bytes: UInt64?
        let sha256: String?
    }
    struct Receipt: Codable {
        let version: Int
        let bundle_identifier: String
        let device_id: String
        let peer_archive_sha256: String
        let trust_archive_sha256: String?
        let entries: [Entry]
        let store_entries: [Entry]
    }
    struct Marker: Codable {
        let version: Int
        let bundleIdentifier: String
        let migratedDeviceID: String?
    }

    static func requirePrivateContainer(syncRoot: URL, bundleID: String) throws {
        // Standard Foundation Application Support resolution is the same one
        // used by every durable sync owner. Reject an unsandboxed or redirected
        // path before any of those owners can be constructed.
        let components = syncRoot.resolvingSymlinksInPath().pathComponents
        let suffix = ["Library", "Containers", bundleID, "Data", "Library", "Application Support", syncRoot.lastPathComponent]
        guard components.suffix(suffix.count).elementsEqual(suffix) else { throw Failure.unavailable }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func regularData(_ url: URL) throws -> Data {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard v.isRegularFile == true, v.isSymbolicLink == false else { throw Failure.invalidPackage }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    static func inventory(_ directory: URL, excluding: Set<String> = [],
                          only: Set<String>? = nil, fileManager: FileManager = .default) throws -> [Entry] {
        var records: [Entry] = []
        func walk(_ dir: URL, prefix: String) throws {
            let v = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard v.isDirectory == true, v.isSymbolicLink == false else { throw Failure.invalidPackage }
            for name in try fileManager.contentsOfDirectory(atPath: dir.path) {
                if prefix.isEmpty && (excluding.contains(name) || only.map { !$0.contains(name) } == true) { continue }
                let child = dir.appendingPathComponent(name)
                let path = prefix + name
                let attributes = try child.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                guard attributes.isSymbolicLink == false else { throw Failure.invalidPackage }
                if attributes.isDirectory == true {
                    records.append(Entry(path: path, kind: "directory", size_bytes: nil, sha256: nil))
                    try walk(child, prefix: path + "/")
                } else if attributes.isRegularFile == true {
                    let data = try regularData(child)
                    records.append(Entry(path: path, kind: "file", size_bytes: UInt64(data.count), sha256: hash(data)))
                } else { throw Failure.invalidPackage }
            }
        }
        try walk(directory, prefix: "")
        return records.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    private static func validatePackage(_ package: URL, storeURL: URL, bundleID: String,
                                        identity: String?, peerArchive: Data?, trustArchive: Data?,
                                        fileManager fm: FileManager) throws -> UUID {
        let values = try package.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw Failure.invalidPackage }
        let receipt = try JSONDecoder().decode(Receipt.self, from: regularData(package.appendingPathComponent(receiptName)))
        guard receipt.version == 1, receipt.bundle_identifier == bundleID,
              let identity, let expectedID = UUID(uuidString: receipt.device_id), UUID(uuidString: identity) == expectedID,
              let peerArchive, hash(peerArchive) == receipt.peer_archive_sha256,
              trustArchive.map(hash) == receipt.trust_archive_sha256,
              !receipt.entries.isEmpty,
              try inventory(package, excluding: [receiptName], fileManager: fm) == receipt.entries else { throw Failure.invalidPackage }
        let name = storeURL.lastPathComponent
        let stem = String(name.dropLast(".store".count))
        let family: Set<String> = [name, name + "-wal", name + "-shm", "." + stem + "_SUPPORT"]
        guard try inventory(storeURL.deletingLastPathComponent(), only: family, fileManager: fm) == receipt.store_entries else { throw Failure.invalidPackage }
        return expectedID
    }

    /// Recovery after a container was created without its first-launch package.
    /// The panel-selected folder stays unchanged; only a verified copy is
    /// published inside this bundle. Never replace an existing active root.
    static func importPackage(_ selected: URL, root: URL, storeURL: URL, bundleID: String,
                              identity: String?, peerArchive: Data?, trustArchive: Data?,
                              fileManager fm: FileManager = .default) throws {
        guard fm.fileExists(atPath: storeURL.path) else { throw Failure.recoveryRequired }
        _ = try validatePackage(selected, storeURL: storeURL, bundleID: bundleID,
                                identity: identity, peerArchive: peerArchive, trustArchive: trustArchive, fileManager: fm)
        let parent = root.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(migrationName)
        let names = try fm.contentsOfDirectory(atPath: parent.path)
        let conflicts = [root, stage].filter { names.contains($0.lastPathComponent) }
        for conflict in conflicts {
            let attributes = try conflict.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isDirectory == true, attributes.isSymbolicLink == false,
                  !(try fm.contentsOfDirectory(atPath: conflict.path)).contains(markerName) else {
                throw Failure.recoveryRequired
            }
        }
        let scratch = parent.appendingPathComponent(".myram-import-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("payload")
        try fm.copyItem(at: selected, to: copy)
        _ = try validatePackage(copy, storeURL: storeURL, bundleID: bundleID,
                                identity: identity, peerArchive: peerArchive, trustArchive: trustArchive, fileManager: fm)
        // Preserve any unadmitted interrupted copy under a distinct quarantine
        // name only after the replacement has passed the full verification.
        for conflict in conflicts {
            let quarantine = parent.appendingPathComponent(".myram-quarantine-" + UUID().uuidString, isDirectory: true)
            try fm.moveItem(at: conflict, to: quarantine)
        }
        try fm.moveItem(at: copy, to: stage)
        try admit(root: root, storeURL: storeURL, bundleID: bundleID, identity: identity,
                  peerArchive: peerArchive, trustArchive: trustArchive, hasPriorIdentity: true, fileManager: fm)
    }

    static func admit(root: URL, storeURL: URL, bundleID: String, identity: String?,
                      peerArchive: Data?, trustArchive: Data?, hasPriorIdentity: Bool,
                      fileManager fm: FileManager = .default) throws {
        let parent = root.deletingLastPathComponent()
        // The parent is the platform-owned Application Support directory, not
        // a user-selected external directory. Never follow links into old state.
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let parentValues = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard parentValues.isDirectory == true, parentValues.isSymbolicLink == false else { throw Failure.unavailable }
        let staged = parent.appendingPathComponent(migrationName, isDirectory: true)
        let entries = try fm.contentsOfDirectory(atPath: parent.path)
        let hasRoot = entries.contains(root.lastPathComponent)
        let hasStage = entries.contains(migrationName)
        let existingStore = fm.fileExists(atPath: storeURL.path)
        var rootNames: [String] = []
        if hasRoot {
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw Failure.invalidPackage }
            rootNames = try fm.contentsOfDirectory(atPath: root.path)
            if rootNames.contains(markerName) {
                let marker = try JSONDecoder().decode(Marker.self, from: regularData(root.appendingPathComponent(markerName)))
                guard marker.version == 1, marker.bundleIdentifier == bundleID, !hasStage else { throw Failure.invalidPackage }
                if let expected = marker.migratedDeviceID {
                    guard existingStore, let identity, let expectedID = UUID(uuidString: expected), UUID(uuidString: identity) == expectedID else { throw Failure.invalidPackage }
                }
                if rootNames.contains(where: { $0 != markerName && $0 != receiptName }) {
                    guard existingStore, let identity, UUID(uuidString: identity) != nil,
                          let peerArchive, !peerArchive.isEmpty else { throw Failure.invalidPackage }
                }
                return
            }
        }
        if hasStage || rootNames.contains(receiptName) {
            guard !(hasRoot && hasStage), existingStore else { throw Failure.invalidPackage }
            let package = hasStage ? staged : root
            let expectedID = try validatePackage(package, storeURL: storeURL, bundleID: bundleID,
                                                 identity: identity, peerArchive: peerArchive,
                                                 trustArchive: trustArchive, fileManager: fm)
            // Both locations are in this app's sandbox. Rename, not a recursive
            // live copy. A crash between rename and marker publication resumes
            // validation of the unchanged package at its final location.
            if hasStage { try fm.moveItem(at: staged, to: root) }
            try JSONEncoder().encode(Marker(version: 1, bundleIdentifier: bundleID, migratedDeviceID: expectedID.uuidString))
                .write(to: root.appendingPathComponent(markerName), options: .atomic)
            return
        }
        guard !existingStore, !hasPriorIdentity, identity == nil, peerArchive == nil, trustArchive == nil,
              rootNames.isEmpty else { throw Failure.recoveryRequired }
        if !hasRoot { try fm.createDirectory(at: root, withIntermediateDirectories: false) }
        try JSONEncoder().encode(Marker(version: 1, bundleIdentifier: bundleID, migratedDeviceID: nil))
            .write(to: root.appendingPathComponent(markerName), options: .atomic)
    }
}
#endif
