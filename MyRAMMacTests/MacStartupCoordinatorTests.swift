import SwiftData
import SwiftUI
import XCTest
@testable import MyRAMMac

@MainActor
final class MacStartupCoordinatorTests: XCTestCase {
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
