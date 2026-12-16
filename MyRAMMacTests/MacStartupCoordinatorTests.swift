import SwiftData
import SwiftUI
import XCTest
@testable import MyRAMMac

@MainActor
final class MacStartupCoordinatorTests: XCTestCase {
    func testPrivacyPolicyUsesPublishedHTTPSDestination() {
        XCTAssertEqual(MyRAMPublicLinks.privacyPolicy.absoluteString,
                       "https://northsignalstudio.com/privacy.html")
    }

    private func requireSandboxCandidate() throws {
        let candidate = try XCTUnwrap(MyRAMSyncRuntimeConfiguration.current().testHostCandidate())
        let expected = try XCTUnwrap(ProcessInfo.processInfo.environment["MYRAM_CANDIDATE_SHA"])
        let config = MyRAMSyncRuntimeConfiguration.current()
        guard expected.count == 40, candidate == expected, config.applicationSyncEnabled,
              config.verificationServiceType == "ram22-sandbox",
              MyRAMWidgetRuntimeConfiguration()?.appGroupIdentifier == "group.com.northsignalstudio.myram.mac.ram22.sandbox.verification.widget"
        else { throw CocoaError(.fileReadCorruptFile) }
        print("Signed RAM-22 host \(candidate) pid=\(ProcessInfo.processInfo.processIdentifier)")
    }

    func testSignedSandboxFreshStoreAdmission() throws {
        let bundle = try XCTUnwrap(Bundle.main.bundleIdentifier)
        guard bundle == "com.northsignalstudio.myram.mac.ram22.sandbox.verification" else {
            throw XCTSkip("Requires the signed isolated host")
        }
        try requireSandboxCandidate()
        let fm = FileManager.default
        let group = try XCTUnwrap(MyRAMWidgetRuntimeConfiguration()?.containerURL())
        let sync = try XCTUnwrap(SyncBatchQueueFileLocation.pendingIncoming(for: .nativeMac)?.deletingLastPathComponent())
        try MacSandboxAdmission.requirePrivateContainer(syncRoot: sync, bundleID: bundle)
        let name = "NewInstall-" + UUID().uuidString
        let shared = group.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: sync.deletingLastPathComponent(), withIntermediateDirectories: true)
        let local = sync.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: false)
        defer { XCTAssertNoThrow(try fm.removeItem(at: shared)) }
        try fm.createDirectory(at: local, withIntermediateDirectories: false)
        defer { XCTAssertNoThrow(try fm.removeItem(at: local)) }
        let store = try MacStorageAdmission.resolve(groupURL: shared, storeName: name, hasPriorIdentity: false)
        XCTAssertFalse(fm.fileExists(atPath: store.path))
        let root = local.appendingPathComponent("Sync")
        try MacSandboxAdmission.admit(root: root, storeURL: store, bundleID: bundle,
                                      identity: nil, peerArchive: nil, trustArchive: nil, hasPriorIdentity: false)
        let marker = try JSONDecoder().decode(MacSandboxAdmission.Marker.self, from:
            Data(contentsOf: root.appendingPathComponent(MacSandboxAdmission.markerName)))
        XCTAssertEqual(marker.bundleIdentifier, bundle)
        XCTAssertNil(marker.migratedDeviceID)
        try fm.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        let schema = Schema(MyRAMModelRegistry.models)
        let config = ModelConfiguration(name, schema: schema, url: store, cloudKitDatabase: .none)
        let noteID = try autoreleasepool {
            let db = try ModelContainer(for: schema, configurations: config)
            let adapter = MacNotePersistenceAdapter(context: db.mainContext)
            XCTAssertTrue(try adapter.loadNotes().isEmpty)
            return try adapter.createNote(title: name, body: "First saved entry").id
        }
        XCTAssertEqual(try MacStorageAdmission.resolve(groupURL: shared, storeName: name, hasPriorIdentity: true), store)
        let reopened = try ModelContainer(for: schema, configurations: config)
        let adapter = MacNotePersistenceAdapter(context: reopened.mainContext)
        XCTAssertEqual(try adapter.loadNote(id: noteID)?.content, "First saved entry")
    }

    /// Explicit, interactive acceptance only. A second launch must obtain its own
    /// open-panel grant, independent of the writer's save-panel grant.
    func testSignedSandboxMarkdownPanels() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let token = environment["MYRAM_MARKDOWN_PANEL_RUN"] else {
            throw XCTSkip("Requires interactive signed verification")
        }
        let id = try XCTUnwrap(UUID(uuidString: token))
        guard Bundle.main.bundleIdentifier == "com.northsignalstudio.myram.mac.ram22.sandbox.verification" else {
            return XCTFail("Requires the isolated host")
        }
        try requireSandboxCandidate()
        let title = "MyRAM-" + id.uuidString
        let source = "# " + title + "\n\nSandbox round trip — **edited**\n"
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(title, isDirectory: true)
        func isFixture(_ url: URL) -> Bool {
            print("Panel selected \(url.path)")
            return url.isFileURL && url.lastPathComponent == title + ".md" &&
                url.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
        }
        let coordinator = MacMarkdownFileOperationCoordinator()
        NSApplication.shared.activate()
        switch environment["MYRAM_MARKDOWN_PANEL_PHASE"] {
        case "export":
            let exported = try await coordinator.performExport(
                flush: { true },
                loadSource: { .init(title: title, source: source) },
                selectDestination: { filename in
                    let panel = NSSavePanel()
                    panel.title = "Export Markdown"
                    panel.allowedContentTypes = [MarkdownFileClassifier.markdownContentType]
                    panel.directoryURL = directory
                    panel.nameFieldStringValue = filename
                    return panel.runModal() == .OK ? panel.url : nil
                },
                write: { body, url in
                    guard isFixture(url) else {
                        return XCTFail("Unexpected export path")
                    }
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    guard !FileManager.default.fileExists(atPath: url.path) else {
                        return XCTFail("Never replace an existing file")
                    }
                    try MarkdownFileWriter().write(source: body, to: url)
                    XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
                }
            )
            XCTAssertTrue(exported)
        case "import":
            let result = try await coordinator.performImport(
                flush: { true },
                selectSource: {
                    let panel = NSOpenPanel()
                    panel.title = "Import Markdown"
                    panel.directoryURL = directory
                    panel.allowedContentTypes = [MarkdownFileClassifier.markdownContentType]
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    return panel.runModal() == .OK ? panel.url : nil
                },
                consume: { url in
                    guard isFixture(url) else {
                        throw MarkdownFileIOError.fileUnavailable
                    }
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    XCTAssertEqual(MarkdownFileClassifier().kind(for: url), .markdown)
                    let document = try MarkdownFileReader().read(from: url)
                    return Note(title: document.suggestedTitle, content: document.source)
                },
                publish: { _ in }, present: { _ in }
            )
            guard case .importedAndPresented(let note) = result else { return XCTFail("Import cancelled") }
            XCTAssertEqual(note.title, title)
            XCTAssertEqual(note.content, source)
        default:
            XCTFail("Expected export or import")
        }
    }

    /// The signed verification host owns both UUID-scoped directories. Pass the same
    /// MYRAM_MIGRATION_RUN UUID on separate "prepare" and "reopen" host launches.
    func testSignedSandboxMigrationAcrossLaunches() async throws {
        let process = ProcessInfo.processInfo
        guard let token = process.environment["MYRAM_MIGRATION_RUN"] else {
            throw XCTSkip("Requires a signed isolated verification host and two launches")
        }
        let id = try XCTUnwrap(UUID(uuidString: token))
        let phase = try XCTUnwrap(process.environment["MYRAM_MIGRATION_PHASE"])
        let bundle = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let runtime = try XCTUnwrap(MyRAMWidgetRuntimeConfiguration())
        guard bundle == "com.northsignalstudio.myram.mac.ram22.sandbox.verification",
              runtime.appGroupIdentifier == "group." + bundle + ".widget",
              ["prepare", "reopen"].contains(phase) else {
            return XCTFail("Refusing an unregistered fixture host or phase")
        }
        try requireSandboxCandidate()
        let fm = FileManager.default
        let group = try XCTUnwrap(runtime.containerURL())
        let sync = try XCTUnwrap(SyncBatchQueueFileLocation.pendingIncoming(for: .nativeMac)?.deletingLastPathComponent())
        try MacSandboxAdmission.requirePrivateContainer(syncRoot: sync, bundleID: bundle)
        let name = "MigrationFixture-" + id.uuidString
        let privateRoot = sync.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        let sharedRoot = group.appendingPathComponent(name, isDirectory: true)
        let roots = [privateRoot, sharedRoot]
        var owned: [URL] = []
        var handoff = false
        defer {
            if !handoff {
                for url in owned {
                    XCTAssertNoThrow(try fm.removeItem(at: url))
                    XCTAssertFalse(fm.fileExists(atPath: url.path))
                }
            }
        }
        for url in roots {
            let owner = url.appendingPathComponent("owner")
            if phase == "prepare" {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                owned.append(url)
                try Data(name.utf8).write(to: owner, options: .withoutOverwriting)
            } else {
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isDirectory == true, values.isSymbolicLink == false,
                      try MacSandboxAdmission.regularData(owner) == Data(name.utf8) else {
                    return XCTFail("Unknown fixture ownership")
                }
            }
        }
        if phase == "reopen" { owned = roots }
        let store = try MacStorageAdmission.resolve(
            groupURL: sharedRoot, storeName: "Fixture", hasPriorIdentity: phase == "reopen"
        )
        let schema = Schema(MyRAMModelRegistry.models)
        let config = ModelConfiguration("Fixture", schema: schema, url: store, cloudKitDatabase: .none)
        let root = privateRoot.appendingPathComponent("Sync")
        let package = privateRoot.appendingPathComponent("Backup")
        let peer = Data(id.uuidString.utf8)
        let payload = Data(repeating: 0x3c, count: 2_000_000)
        let pending = Data("unclassified pending bytes \(id.uuidString)".utf8)
        let original = "Predecessor body"
        let edited = original + " — edited"
        let widget = MyRAMWidgetSnapshotStore(containerURLProvider: { sharedRoot })
        let output = privateRoot.appendingPathComponent("Export.md")
        let pidFile = privateRoot.appendingPathComponent("writer")
        if phase == "prepare" {
            try fm.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
            try autoreleasepool {
                let container = try ModelContainer(for: schema, configurations: config)
                let context = container.mainContext
                let note = try MacNotePersistenceAdapter(context: context).createNote(title: name, body: original)
                context.insert(NotePhotoAttachment(imageData: payload, note: note))
                try context.save()
            }
            try fm.createDirectory(at: package, withIntermediateDirectories: false)
            try pending.write(to: package.appendingPathComponent("pending.bin"))
            // A migration receipt covers the SQLite family and external blobs,
            // not unrelated metadata SwiftData can add beside the store.
            let family: Set<String> = ["Fixture.store", "Fixture.store-wal", "Fixture.store-shm", ".Fixture_SUPPORT"]
            let files = try MacSandboxAdmission.inventory(store.deletingLastPathComponent())
            let database = files.filter { family.contains(String($0.path.prefix { $0 != "/" })) }
            print("Fixture store entries=\(files.map(\.path))")
            XCTAssertTrue(database.contains { $0.path == "Fixture.store" })
            XCTAssertTrue(database.contains { $0.sha256 == MacSandboxAdmission.hash(payload) })
            let receipt = MacSandboxAdmission.Receipt(
                version: 1, bundle_identifier: bundle, device_id: id.uuidString,
                peer_archive_sha256: MacSandboxAdmission.hash(peer), trust_archive_sha256: nil,
                entries: try MacSandboxAdmission.inventory(package),
                store_entries: database
            )
            try JSONEncoder().encode(receipt).write(to: package.appendingPathComponent(MacSandboxAdmission.receiptName))
            try MacSandboxAdmission.importPackage(package, root: root, storeURL: store, bundleID: bundle,
                                                  identity: id.uuidString, peerArchive: peer, trustArchive: nil)
        } else {
            let writer = try String(contentsOf: pidFile, encoding: .utf8)
            XCTAssertNotEqual(writer, String(process.processIdentifier))
        }
        try MacSandboxAdmission.admit(root: root, storeURL: store, bundleID: bundle, identity: id.uuidString,
                                      peerArchive: peer, trustArchive: nil, hasPriorIdentity: true)
        for folder in [root, package] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("pending.bin")), pending)
        }
        let container = try ModelContainer(for: schema, configurations: config)
        let adapter = MacNotePersistenceAdapter(context: container.mainContext)
        let notes = try adapter.loadNotes()
        XCTAssertEqual(notes.count, 1)
        let note = try XCTUnwrap(notes.first)
        XCTAssertEqual(note.title, name)
        XCTAssertEqual(note.photoAttachments.first?.imageData, payload)
        let snapshot = MyRAMWidgetSnapshotBounds.makeNoteSnapshot(
            id: note.id, title: name, orderedPinnedTexts: [], bodyPreviewSource: edited
        )
        if phase == "prepare" {
            XCTAssertEqual(note.content, original)
            let allocator = MyRAMSyncOperationIDAllocator(transactionStore:
                FileBackedSyncOperationIDReservationStore(applicationSupportDirectoryProvider: { privateRoot }))
            let edit = try await adapter.prepareLocalNoteEditCore(
                noteID: note.id, proposedAttributedContent: NSAttributedString(string: edited),
                activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled, operationIDReserver: allocator
            )
            try adapter.persistPreparedLocalNoteEdit(edit)
            XCTAssertEqual(note.content, edited)
            try MarkdownFileWriter().write(source: note.content, to: output)
            XCTAssertEqual(widget.publish(.init(generatedAt: .now, note: snapshot)), .published)
            try String(process.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)
            handoff = testRun?.failureCount == 0
        } else {
            XCTAssertEqual(note.content, edited)
            guard case .snapshot(let envelope) = widget.read() else { return XCTFail("Missing shared snapshot") }
            XCTAssertEqual(envelope.note, snapshot)
            let document = try MarkdownFileReader().read(from: output)
            XCTAssertEqual(document.source, edited)
            let imported = try adapter.createNote(title: document.suggestedTitle, body: document.source)
            XCTAssertNotEqual(imported.id, note.id)
            XCTAssertEqual(try adapter.loadNote(id: imported.id)?.content, edited)
        }
    }

    func testMacStartupMigrationPrecedesLoadCreationConvergenceNetworkingAndEditorExposure() async {
        let coordinator = MacStartupCoordinator(startsNetworking: true)
        var events: [String] = []

        coordinator.startIfNeeded(actions: .init(
            migrateNoteSequenceStates: { events.append("migration") },
            loadNotesCreatingFirstIfNeeded: { events.append("load-or-create") },
            configureConvergenceIfNeeded: { events.append("configure-convergence") },
            startNetworkingIfNeeded: { events.append("networking") },
            resumePendingConvergence: { events.append("resume-convergence") }
        ))
        await waitUntil { coordinator.state == .ready }

        XCTAssertEqual(
            events,
            [
                "migration",
                "load-or-create",
                "configure-convergence",
                "networking",
                "resume-convergence"
            ]
        )
        XCTAssertEqual(coordinator.state, .ready)
    }

    func testMacStartupHostedTestDefaultKeepsPeerDiscoveryUnavailable() async {
        let coordinator = MacStartupCoordinator()
        var events: [String] = []

        coordinator.startIfNeeded(actions: .init(
            migrateNoteSequenceStates: { events.append("migration") },
            loadNotesCreatingFirstIfNeeded: { events.append("load-or-create") },
            configureConvergenceIfNeeded: { events.append("configure-convergence") },
            startNetworkingIfNeeded: { events.append("networking") },
            resumePendingConvergence: { events.append("resume-convergence") }
        ))
        await waitUntil { coordinator.state == .ready }

        XCTAssertEqual(
            events,
            [
                "migration",
                "load-or-create",
                "configure-convergence",
                "resume-convergence"
            ]
        )
        XCTAssertEqual(coordinator.state, .ready)
    }

    func testMacStartupNetworkingPolicyDisablesNetworkingForXCTestEnvironment() {
        XCTAssertFalse(
            MacStartupNetworkingPolicy.shouldStartNetworking(
                environment: ["XCTestConfigurationFilePath": "/tmp/MyRAMMacTests.xctestconfiguration"],
                isXCTestRuntimeLoaded: false
            )
        )
    }

    func testMacStartupNetworkingPolicyDisablesNetworkingForDeterministicHostedTestFlag() {
        XCTAssertFalse(
            MacStartupNetworkingPolicy.shouldStartNetworking(
                environment: [MacStartupNetworkingPolicy.hostedTestModeEnvironmentKey: "1"],
                isXCTestRuntimeLoaded: false
            )
        )
    }

    func testMacStartupNetworkingPolicyExplicitDisablePreventsNetworking() {
        XCTAssertFalse(
            MacStartupNetworkingPolicy.shouldStartNetworking(
                environment: [MacStartupNetworkingPolicy.disablePeerDiscoveryEnvironmentKey: "1"],
                isXCTestRuntimeLoaded: false
            )
        )
    }

    func testMacStartupNetworkingPolicyLoadedXCTestRuntimePreventsNetworking() {
        XCTAssertFalse(
            MacStartupNetworkingPolicy.shouldStartNetworking(
                environment: [:],
                isXCTestRuntimeLoaded: true
            )
        )
    }

    func testMacStartupNetworkingPolicyKeepsNetworkingEnabledOutsideXCTest() {
        XCTAssertTrue(
            MacStartupNetworkingPolicy.shouldStartNetworking(
                environment: [:],
                isXCTestRuntimeLoaded: false
            )
        )
    }

    func testHostedAppRootDoesNotConstructProductionRoot() {
        var constructedHostedRoot = false
        var constructedProductionRoot = false

        _ = MyRAMMacAppRootFactory.makeRoot(
            environment: [MacStartupNetworkingPolicy.hostedTestModeEnvironmentKey: "1"],
            isXCTestRuntimeLoaded: false,
            hostedRoot: {
                constructedHostedRoot = true
                return AnyView(EmptyView())
            },
            productionRoot: {
                constructedProductionRoot = true
                return AnyView(EmptyView())
            }
        )

        XCTAssertTrue(constructedHostedRoot)
        XCTAssertFalse(
            constructedProductionRoot,
            "Hosted root selection must happen before production persistence or App Group state can be resolved"
        )
    }

    func testProductionAppRootConstructsProductionRootOutsideXCTest() {
        var constructedProductionRoot = false

        _ = MyRAMMacAppRootFactory.makeRoot(
            environment: [:],
            isXCTestRuntimeLoaded: false,
            hostedRoot: { AnyView(EmptyView()) },
            storageAdmission: { .success(URL(fileURLWithPath: "/unused-fixture.store")) },
            productionRoot: {
                constructedProductionRoot = true
                return AnyView(EmptyView())
            }
        )

        XCTAssertTrue(constructedProductionRoot)
    }

    func testStorageAdmissionRejectsMissingDatabaseWithoutConstructingProductionRoot() throws {
        let group = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = group.appendingPathComponent("Library/Application Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: group) }
        let wal = support.appendingPathComponent("fixture.store-wal")
        let data = Data([1, 2, 3])
        try data.write(to: wal)
        var constructed = false
        _ = MyRAMMacAppRootFactory.makeRoot(
            environment: [:],
            isXCTestRuntimeLoaded: false,
            storageAdmission: {
                Result { try MacStorageAdmission.resolve(
                    groupURL: group, storeName: "fixture", hasPriorIdentity: false
                ) }
            },
            productionRoot: {
                constructed = true
                return AnyView(EmptyView())
            }
        )
        XCTAssertFalse(constructed)
        XCTAssertEqual(try Data(contentsOf: wal), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("fixture.store").path))
    }

    func testStorageAdmissionPreservesExistingStoreAndRejectsAmbiguousFreshStart() throws {
        let group = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = group.appendingPathComponent("Library/Application Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: group) }
        let store = support.appendingPathComponent("fixture.store")
        XCTAssertEqual(try MacStorageAdmission.resolve(
            groupURL: group, storeName: "fixture", hasPriorIdentity: false
        ).path, store.path)
        XCTAssertThrowsError(try MacStorageAdmission.resolve(
            groupURL: group, storeName: "fixture", hasPriorIdentity: true
        ))
        XCTAssertThrowsError(try MacStorageAdmission.resolve(
            groupURL: nil, storeName: "fixture", hasPriorIdentity: false
        ))
        let bytes = Data([9, 8, 7])
        try bytes.write(to: store)
        XCTAssertEqual(try MacStorageAdmission.resolve(
            groupURL: group, storeName: "fixture", hasPriorIdentity: true
        ).path, store.path)
        XCTAssertEqual(try Data(contentsOf: store), bytes)
    }

    func testMacStartupNetworkingPolicyExplicitDisableWinsWithUnrelatedEnvironment() {
        XCTAssertFalse(
            MacStartupNetworkingPolicy.shouldStartNetworking(
                environment: [
                    MacStartupNetworkingPolicy.disablePeerDiscoveryEnvironmentKey: "1",
                    "UNRELATED": "value"
                ],
                isXCTestRuntimeLoaded: false
            )
        )
    }

    func testMacStartupMigrationFailureKeepsCreationEditingConvergenceAndNetworkingUnavailable() async {
        let coordinator = MacStartupCoordinator()
        var events: [String] = []

        coordinator.startIfNeeded(actions: .init(
            migrateNoteSequenceStates: {
                events.append("migration")
                throw MacStartupTestError.injected
            },
            loadNotesCreatingFirstIfNeeded: { events.append("load-or-create") },
            configureConvergenceIfNeeded: { events.append("configure-convergence") },
            startNetworkingIfNeeded: { events.append("networking") },
            resumePendingConvergence: { events.append("resume-convergence") }
        ))
        await waitUntil {
            if case .failed = coordinator.state { return true }
            return false
        }

        XCTAssertEqual(events, ["migration"])
        guard case .failed = coordinator.state else {
            return XCTFail("The Mac editor gate must remain closed after migration failure")
        }
    }

    func testMacStartupRepeatedAppearancesShareOneBootstrapFlight() async {
        let coordinator = MacStartupCoordinator()
        let gate = MacStartupTestGate()
        var migrationCalls = 0
        var readyCalls = 0
        let actions = MacStartupCoordinator.Actions(
            migrateNoteSequenceStates: {
                migrationCalls += 1
                await gate.wait()
            },
            loadNotesCreatingFirstIfNeeded: { readyCalls += 1 },
            configureConvergenceIfNeeded: {},
            startNetworkingIfNeeded: {},
            resumePendingConvergence: {}
        )

        coordinator.startIfNeeded(actions: actions)
        coordinator.startIfNeeded(actions: actions)
        await waitUntil { migrationCalls == 1 }
        gate.release()
        await waitUntil { coordinator.state == .ready }
        coordinator.startIfNeeded(actions: actions)

        XCTAssertEqual(migrationCalls, 1)
        XCTAssertEqual(readyCalls, 1)
    }

    private func waitUntil(
        _ condition: @escaping @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }
}

@MainActor
private final class MacStartupTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false

    func wait() async {
        if isReleased { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}

private enum MacStartupTestError: Error {
    case injected
}

extension MacStartupCoordinatorTests {
    func testTrustAlonePreventsFreshAdmission() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("sync")
        XCTAssertThrowsError(try MacSandboxAdmission.admit(
            root: root, storeURL: fixture.appendingPathComponent("missing.store"),
            bundleID: "com.example.release", identity: nil, peerArchive: nil,
            trustArchive: Data([1]), hasPriorIdentity: false
        ))
        XCTAssertFalse(fm.fileExists(atPath: root.path))
    }

    func testSandboxFreshAdmissionAndExistingDatabaseRequiresMigration() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("sync")
        let store = fixture.appendingPathComponent("fixture.store")
        let id = "com.example.fixture"
        try Data([1]).write(to: store)
        XCTAssertThrowsError(try MacSandboxAdmission.admit(
            root: root, storeURL: store, bundleID: id, identity: nil,
            peerArchive: nil, trustArchive: nil, hasPriorIdentity: false
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(try Data(contentsOf: store), Data([1]))
        try FileManager.default.removeItem(at: store)
        try MacSandboxAdmission.admit(
            root: root, storeURL: store, bundleID: id, identity: nil,
            peerArchive: nil, trustArchive: nil, hasPriorIdentity: false
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(MacSandboxAdmission.markerName).path))
        XCTAssertThrowsError(try MacSandboxAdmission.admit(
            root: root, storeURL: store, bundleID: "com.example.debug", identity: nil,
            peerArchive: nil, trustArchive: nil, hasPriorIdentity: false
        ))
    }

    func testSandboxMigrationValidatesBytesIdentityAndResumesAfterRename() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = fixture.appendingPathComponent("support")
        let db = fixture.appendingPathComponent("database")
        let stage = support.appendingPathComponent(MacSandboxAdmission.migrationName)
        let root = support.appendingPathComponent("sync")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try fm.createDirectory(at: db, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let store = db.appendingPathComponent("fixture.store")
        let storeBytes = Data([10, 20])
        let pendingBytes = Data([30, 40])
        let peer = Data([50, 60])
        let id = UUID().uuidString
        let bundleID = "com.example.release"
        try storeBytes.write(to: store)
        try pendingBytes.write(to: stage.appendingPathComponent("pending.json"))
        let receipt = MacSandboxAdmission.Receipt(
            version: 1, bundle_identifier: bundleID, device_id: id,
            peer_archive_sha256: MacSandboxAdmission.hash(peer), trust_archive_sha256: nil,
            entries: try MacSandboxAdmission.inventory(stage),
            store_entries: try MacSandboxAdmission.inventory(db)
        )
        try JSONEncoder().encode(receipt).write(to: stage.appendingPathComponent(MacSandboxAdmission.receiptName))
        func admit(_ bundle: String) throws {
            try MacSandboxAdmission.admit(
                root: root, storeURL: store, bundleID: bundle, identity: id,
                peerArchive: peer, trustArchive: nil, hasPriorIdentity: true
            )
        }
        XCTAssertThrowsError(try admit("com.example.debug"))
        try Data([99]).write(to: stage.appendingPathComponent("pending.json"))
        XCTAssertThrowsError(try admit(bundleID))
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try pendingBytes.write(to: stage.appendingPathComponent("pending.json"))
        // Simulate interruption after the atomic rename but before admission.
        try fm.moveItem(at: stage, to: root)
        try admit(bundleID)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("pending.json")), pendingBytes)
        XCTAssertEqual(try Data(contentsOf: store), storeBytes)
        try admit(bundleID)
        XCTAssertThrowsError(try admit("com.example.debug"))
    }
}
