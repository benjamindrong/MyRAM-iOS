// PersistenceManager.swift
import Foundation
import SwiftData

@MainActor
final class PersistenceManager {
    static let shared = PersistenceManager()

    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    private init() {
        do {
#if DEBUG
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
                configuration = Self.defaultConfiguration(isUITestMode: isUITestMode, isUnitTestMode: isUnitTestMode)
            }
#else
            configuration = Self.defaultConfiguration(isUITestMode: isUITestMode, isUnitTestMode: isUnitTestMode)
#endif
            container = try ModelContainer(
                for: Schema(MyRAMModelRegistry.models),
                configurations: configuration
            )
        } catch {
            fatalError("SwiftData initialization failed: \(error)")
        }
    }

    private static func defaultConfiguration(isUITestMode: Bool, isUnitTestMode: Bool) -> ModelConfiguration {
        ModelConfiguration(
            isUITestMode ? "MyRAM_UITests" : "MyRAM_Main",
            schema: Schema(MyRAMModelRegistry.models),
            isStoredInMemoryOnly: isUITestMode || isUnitTestMode
        )
    }
}
