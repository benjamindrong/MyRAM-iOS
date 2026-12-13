// PersistenceManager.swift
import Foundation
import SwiftData

@MainActor
final class PersistenceManager {
    static let shared = PersistenceManager()
    static let productionStoreName = "MyRAM_Main"

    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    private init() {
        do {
            let isUITestMode = ProcessInfo.processInfo.arguments.contains("UITEST_MODE")
            let isUnitTestMode = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            let schema = Schema(MyRAMModelRegistry.models)
            let configuration: ModelConfiguration
#if os(macOS)
            if !isUITestMode && !isUnitTestMode {
                let storeURL = try MacStorageAdmission.current.get()
                try FileManager.default.createDirectory(
                    at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                configuration = ModelConfiguration(
                    Self.productionStoreName, schema: schema, url: storeURL, cloudKitDatabase: .none
                )
            } else {
                configuration = ModelConfiguration(
                    isUITestMode ? "MyRAM_UITests" : Self.productionStoreName,
                    schema: schema, isStoredInMemoryOnly: true
                )
            }
#else
            configuration = ModelConfiguration(
                isUITestMode ? "MyRAM_UITests" : Self.productionStoreName,
                schema: schema, isStoredInMemoryOnly: isUITestMode || isUnitTestMode
            )
#endif
            
            container = try ModelContainer(
                for: schema,
                configurations: configuration
            )
            
            print("✅ SwiftData store initialized successfully")
        } catch {
            fatalError("❌ Failed to initialize SwiftData: \(error)")
        }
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
            MyRAMSyncDeviceIdentityStore.transportPeerIDKey
        ].contains { defaults.object(forKey: $0) != nil }
        return try resolve(
            groupURL: MyRAMWidgetRuntimeConfiguration()?.containerURL(),
            storeName: PersistenceManager.productionStoreName,
            hasPriorIdentity: hasPriorIdentity
        )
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
#endif
