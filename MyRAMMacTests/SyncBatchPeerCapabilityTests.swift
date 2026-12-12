import AnchoredSequenceCore
import MultipeerConnectivity
import SwiftData
import XCTest
@testable import MyRAMMac

@MainActor
final class SyncBatchPeerCapabilityTests: XCTestCase {
    private var retainedContainers: [ModelContainer] = []

    func testMYR227InterruptedFormattedImportRecoversViaReconnectBootstrapWithoutOutbox() throws {
        // Simulate process loss after the imported revision-zero note and marks
        // commit but before its asynchronous local batch capture begins. The
        // existing reconnect bootstrap must recover the whole note directly
        // from authoritative SwiftData; no extra outbox or trigger edit exists.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR227-InterruptedImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("authoritative.store")
        let schema = Schema(MyRAMModelRegistry.models)
        func openDurableStore() throws -> ModelContainer {
            let configuration = ModelConfiguration(
                "MYR227-InterruptedImport",
                schema: schema,
                url: storeURL,
                cloudKitDatabase: .none
            )
            return try ModelContainer(for: schema, configurations: configuration)
        }

        let noteID = UUID()
        let body = "A🚀B"
        let allAssignments: [(SyncTextMarkKey, SyncTextMarkAssignment)] = [
            (.bold, .enabled),
            (.italic, .enabled),
            (.underline, .enabled),
            (.strikethrough, .enabled),
            (.fontSize, .fontSizeMilliPoints(25_000)),
            (.textColor, .textColor(SyncTextMarkRGBAColor(
                red: 20, green: 60, blue: 140, alpha: 255
            )))
        ]

        do {
            let writer = try openDurableStore()
            let context = writer.mainContext
            let importedNote = Note(title: "Interrupted formatted import", content: body)
            importedNote.id = noteID
            let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
                noteID: noteID,
                body: body
            )
            let ops = try allAssignments.enumerated().map { index, pair in
                try SyncTextMarkOperation(
                    operationID: SyncOperationID(
                        deviceID: UUID(uuidString: "22700000-0000-0000-0000-000000003001")!,
                        localCounter: UInt64(index + 1)
                    ),
                    logicalClock: 1,
                    key: pair.0,
                    assignment: pair.1,
                    startAnchor: prepared.state.operationAnchor(atVisibleUTF16Offset: 0),
                    endAnchor: prepared.state.operationAnchor(
                        atVisibleUTF16Offset: prepared.state.visibleUTF16Count
                    )
                )
            }
            _ = try NoteSequenceStateFullBodyIntegration.insertNewNote(
                importedNote,
                preparedState: prepared,
                initialMarkState: SyncTextMarkState(operations: ops),
                in: context
            )
            try context.save()
            // Deliberately do not submit noteCreated or structural-mark batches.
        }

        let restarted = try openDurableStore()
        let savedSnapshot = try SyncPeerBootstrapSnapshotPersistence.build(
            from: restarted.mainContext
        )
        let exported = try XCTUnwrap(savedSnapshot.notes.first(where: { $0.id == noteID }))
        XCTAssertEqual(exported.body, body)
        XCTAssertEqual(exported.markRevision, 1)
        XCTAssertNotNil(exported.markStatePayloadData)

        let receiver = try makeInMemoryContainer()
        let disposition = try SyncPeerBootstrapSnapshotPersistence.apply(
            savedSnapshot,
            to: receiver.mainContext
        )
        XCTAssertEqual(disposition.coveredNoteIDs, [noteID])
        XCTAssertEqual(disposition.coveredFormattingNoteIDs, [noteID])
        let received = try XCTUnwrap(receiver.mainContext.fetch(
            FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })
        ).first)
        let projection = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
            for: received,
            in: receiver.mainContext
        )
        XCTAssertEqual(Array(received.content.utf16), Array(body.utf16))
        XCTAssertEqual(projection.revision, 0)
        XCTAssertEqual(projection.markRevision, 1)
        XCTAssertEqual(projection.markState.operations.count, 6)
        XCTAssertEqual(
            Set(projection.markState.operations.map(\.key)),
            Set(SyncTextMarkKey.allCases)
        )
        XCTAssertEqual(
            try projection.markState.visibleProjection(in: projection.state).count,
            1
        )
    }

    func testInvitationRoleIsStrictDiscoveryOnlyAndDoesNotChangeInvitationContext() {
        let original = SyncBatchPeerCapabilityCodec.productionDiscoveryInfo
        let originalContext = SyncBatchPeerCapabilityCodec.productionInvitationContext
        let iPhone = SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .iosInitiator)
        let mac = SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder)

        XCTAssertNil(SyncBatchPeerCapabilityCodec.invitationRole(from: original))
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.invitationRole(from: iPhone), .iosInitiator)
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.invitationRole(from: mac), .macResponder)
        XCTAssertEqual(
            iPhone[SyncBatchPeerCapabilityCodec.discoveryInfoKey],
            original[SyncBatchPeerCapabilityCodec.discoveryInfoKey]
        )
        XCTAssertEqual(
            mac[SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey],
            original[SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey]
        )
        XCTAssertNil(SyncBatchPeerCapabilityCodec.invitationRole(
            from: [SyncBatchPeerCapabilityCodec.invitationRoleDiscoveryInfoKey: "ios-v2"]
        ))
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.productionInvitationContext, originalContext)
    }

    func testCanonicalEncoding() throws {
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.encode(.v1Only), "1")
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.encode(.v2Only), "2")
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.encode(.v1AndV2), "1,2")
    }

    func testCanonicalDecoding() throws {
        XCTAssertEqual(try SyncBatchPeerCapabilityCodec.decode("1"), .v1Only)
        XCTAssertEqual(try SyncBatchPeerCapabilityCodec.decode("2"), .v2Only)
        XCTAssertEqual(try SyncBatchPeerCapabilityCodec.decode("1,2"), .v1AndV2)
    }

    func testDiscoveryAndInvitationRepresentationsAreIdentical() throws {
        let discoveryValue = try XCTUnwrap(
            SyncBatchPeerCapabilityCodec.productionDiscoveryInfo[
                SyncBatchPeerCapabilityCodec.discoveryInfoKey
            ]
        )
        XCTAssertEqual(
            Data(discoveryValue.utf8),
            SyncBatchPeerCapabilityCodec.productionInvitationContext
        )
    }

    func testStrictDecoderRejectsNoncanonicalValues() {
        for value in [
            "", ",1", "1,", "1,,2", "1,1", "4", "0", "-1",
            "+1", "01", "1,02", " 1", "1 ", "1, 2", "1,2 ",
            "one", "2,1"
        ] {
            XCTAssertThrowsError(
                try SyncBatchPeerCapabilityCodec.decode(value),
                "Expected strict capability rejection for \(value.debugDescription)"
            )
        }
    }

    func testMalformedUTF8InvitationContextIsRejected() {
        XCTAssertThrowsError(
            try SyncBatchPeerCapabilityCodec.decodeInvitationContext(Data([0xFF]))
        ) { error in
            XCTAssertEqual(
                error as? SyncBatchPeerCapabilityCodecError,
                .malformedUTF8
            )
        }
    }

    func testProductionCapabilityAdvertisesV1AndV2() {
        XCTAssertTrue(SyncBatchAnchoredPayloadCapability.isEnabled)
        XCTAssertEqual(SyncBatchPeerCapabilityCodec.productionCapability, .v1AndV2)
        XCTAssertEqual(
            SyncBatchPeerCapabilityCodec.productionDiscoveryInfo,
            [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2",
                SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey: "1",
                SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoKey: "1"
            ]
        )
        XCTAssertEqual(
            SyncBatchPeerCapabilityCodec.productionInvitationContext,
            Data("1,2".utf8)
        )
    }

    func testPinnedTextTransferCapabilityRequiresExplicitCurrentSessionAndActivation() throws {
        let peerID = UUID().uuidString
        let otherID = UUID().uuidString
        let ledger = SyncPeerConnectionLedger()
        var registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        let mcPeer = MCPeerID(displayName: "iPhone|\(peerID)")
        func permits(_ peers: [String], enabled: Bool = true) -> Bool {
            registry.permitsPinnedTextTransfer(forPeerDeviceID: peerID,
                connectedPeerDeviceIDs: peers, activationEnabled: enabled)
        }
        func announce(pinned: Int?, on connection: SyncPeerConnectionLedger.Connection) {
            registry.recordCurrentConnectionAnnouncement(
                makeAnnouncement(pinnedTextTransferSchemaVersion: pinned),
                forPeerDeviceID: peerID, connection: connection)
        }
        let announcement = SyncPeerBootstrapCapabilityAnnouncement()
        XCTAssertEqual(announcement.pinnedTextTransferSchemaVersion, SyncPinnedTextTransferTransportCapability.schemaVersion)
        let oldBytes = Data("{\"version\":1,\"structuralMarkSchemaVersion\":1}".utf8)
        XCTAssertNil(try JSONDecoder().decode(SyncPeerBootstrapCapabilityAnnouncement.self,
            from: oldBytes).pinnedTextTransferSchemaVersion)
        let explicit = SyncPeerBootstrapCapabilityAnnouncement(pinnedTextTransferSchemaVersion: 1)
        XCTAssertEqual(try JSONDecoder().decode(SyncPeerBootstrapCapabilityAnnouncement.self,
            from: JSONEncoder().encode(explicit)), explicit)

        XCTAssertFalse(permits([peerID])) // No current session.
        var connection = try connect(mcPeer, in: ledger)
        XCTAssertFalse(permits([peerID])) // A connection without an announcement.
        announce(pinned: 1, on: connection)
        XCTAssertTrue(permits([peerID]))
        XCTAssertFalse(permits([peerID], enabled: false))
        XCTAssertTrue(permits([peerID], enabled: SyncPinnedTextTransferTransportCapability.isEnabled))
        XCTAssertFalse(permits([peerID, otherID]))
        XCTAssertFalse(permits([otherID]))
        announce(pinned: 2, on: connection)
        XCTAssertFalse(permits([peerID]))
        announce(pinned: nil, on: connection)
        XCTAssertFalse(permits([peerID]))
        registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(batchSchemas: "1"), forPeerDeviceID: peerID, connection: connection)
        XCTAssertFalse(permits([peerID])) // Pinned text needs announced v2.
        announce(pinned: 1, on: connection)
        XCTAssertTrue(permits([peerID]))
        // Evidence from an earlier connection never authorizes a later one,
        // even when disconnect cleanup has not run between them.
        ledger.recordState(.notConnected, for: mcPeer)
        XCTAssertFalse(permits([peerID]))
        connection = try connect(mcPeer, in: ledger)
        XCTAssertFalse(permits([peerID]))
        announce(pinned: 1, on: connection)
        XCTAssertTrue(permits([peerID]))
    }

    // MARK: Current-connection capability negotiation

    private func makeAnnouncement(
        batchSchemas: String? = "1,2",
        structuralMarkSchemaVersion: Int? = SyncStructuralMarkTransportSchemaVersion.v1.rawValue,
        pinnedTextTransferSchemaVersion: Int? = SyncPinnedTextTransferTransportCapability.schemaVersion
    ) -> SyncPeerBootstrapCapabilityAnnouncement {
        SyncPeerBootstrapCapabilityAnnouncement(
            structuralMarkSchemaVersion: structuralMarkSchemaVersion,
            pinnedTextTransferSchemaVersion: pinnedTextTransferSchemaVersion,
            batchSchemas: batchSchemas
        )
    }

    private func connect(
        _ peer: MCPeerID, in ledger: SyncPeerConnectionLedger
    ) throws -> SyncPeerConnectionLedger.Connection {
        ledger.recordState(.connected, for: peer)
        return try XCTUnwrap(ledger.connection(for: peer))
    }

    func testUnknownPeerDefaultsToV1Only() {
        let registry = SyncBatchPeerCapabilityRegistry(connectionLedger: SyncPeerConnectionLedger())

        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1Only)
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
    }

    func testOnlyAnAnnouncementOnTheLiveConnectionAuthorizesCapabilities() throws {
        let ledger = SyncPeerConnectionLedger()
        var registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        let peer = MCPeerID(displayName: "Remote|peer")

        // A connection alone, like cached discovery, authorizes nothing.
        let connection = try connect(peer, in: ledger)
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        XCTAssertTrue(registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(), forPeerDeviceID: "peer", connection: connection))
        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1AndV2)
        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.hasCurrentSessionPinnedTextTransferSupport(forPeerDeviceID: "peer"))

        // Another device cannot use this device's announcement.
        XCTAssertFalse(registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(), forPeerDeviceID: "other", connection: connection))
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "other"))
    }

    func testStaleAnnouncementFromEarlierConnectionIsNeverRecorded() throws {
        let ledger = SyncPeerConnectionLedger()
        var registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        let peer = MCPeerID(displayName: "Remote|peer")
        let first = try connect(peer, in: ledger)
        ledger.recordState(.notConnected, for: peer)
        let second = try connect(peer, in: ledger)

        XCTAssertFalse(registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(), forPeerDeviceID: "peer", connection: first))
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))

        XCTAssertTrue(registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(batchSchemas: "1"), forPeerDeviceID: "peer", connection: second))
        XCTAssertFalse(registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(), forPeerDeviceID: "peer", connection: first))
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
    }

    func testReconnectEndsPriorEvidenceBeforeDisconnectCleanup() throws {
        let ledger = SyncPeerConnectionLedger()
        var registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        let peer = MCPeerID(displayName: "Remote|peer")
        registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(), forPeerDeviceID: "peer", connection: try connect(peer, in: ledger))

        // Same MCPeerID, new connection, no disconnect callback processed yet.
        _ = try connect(peer, in: ledger)
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasCurrentSessionPinnedTextTransferSupport(forPeerDeviceID: "peer"))

        // A relaunched process with a new MCPeerID supersedes the old one, and
        // the old one's late disconnect cannot end the new connection.
        let relaunched = MCPeerID(displayName: "Remote|peer")
        let current = try connect(relaunched, in: ledger)
        registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(), forPeerDeviceID: "peer", connection: current)
        ledger.recordState(.notConnected, for: peer)
        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))

        ledger.recordState(.notConnected, for: relaunched)
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
    }

    func testUpgradeAndDowngradeFollowTheLiveConnectionsAnnouncement() throws {
        let ledger = SyncPeerConnectionLedger()
        var registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        let peer = MCPeerID(displayName: "Remote|peer")

        let older = try connect(peer, in: ledger)
        registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(batchSchemas: "1", structuralMarkSchemaVersion: nil, pinnedTextTransferSchemaVersion: nil),
            forPeerDeviceID: "peer", connection: older)
        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1Only)
        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: "peer"))

        let upgraded = try connect(peer, in: ledger)
        registry.recordCurrentConnectionAnnouncement(makeAnnouncement(), forPeerDeviceID: "peer", connection: upgraded)
        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: "peer"))

        let downgraded = try connect(peer, in: ledger)
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        registry.recordCurrentConnectionAnnouncement(
            makeAnnouncement(batchSchemas: "1", structuralMarkSchemaVersion: nil, pinnedTextTransferSchemaVersion: nil),
            forPeerDeviceID: "peer", connection: downgraded)
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasCurrentSessionPinnedTextTransferSupport(forPeerDeviceID: "peer"))
    }

    func testMissingAndMalformedAnnouncedBatchSchemasNegotiateV1Only() throws {
        let olderPeerBytes = Data("{\"version\":1,\"structuralMarkSchemaVersion\":1}".utf8)
        let olderPeer = try JSONDecoder().decode(SyncPeerBootstrapCapabilityAnnouncement.self, from: olderPeerBytes)
        XCTAssertNil(olderPeer.batchSchemas)
        XCTAssertEqual(olderPeer.batchCapability, .v1Only)
        for malformed in ["", "2,1", "1,1", "01,2", "1,9", "1,,2"] {
            XCTAssertEqual(makeAnnouncement(batchSchemas: malformed).batchCapability, .v1Only, malformed)
        }
        XCTAssertEqual(makeAnnouncement(batchSchemas: "2").batchCapability, .v2Only)
        XCTAssertEqual(SyncPeerBootstrapCapabilityAnnouncement().batchSchemas, "1,2")
        let roundTrip = makeAnnouncement()
        XCTAssertEqual(try JSONDecoder().decode(SyncPeerBootstrapCapabilityAnnouncement.self,
            from: JSONEncoder().encode(roundTrip)), roundTrip)
    }

    func testFallbackIsBoundToTheLiveConnectionAndSupersededByLateAnnouncement() throws {
        let ledger = SyncPeerConnectionLedger()
        var registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        let peer = MCPeerID(displayName: "Remote|peer")

        registry.recordBootstrapSessionFallbackUnsupported(forPeerDeviceID: "peer")
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))

        let connection = try connect(peer, in: ledger)
        registry.recordBootstrapSessionFallbackUnsupported(forPeerDeviceID: "peer")
        XCTAssertTrue(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1Only)

        registry.recordCurrentConnectionAnnouncement(makeAnnouncement(), forPeerDeviceID: "peer", connection: connection)
        registry.recordBootstrapSessionFallbackUnsupported(forPeerDeviceID: "peer")
        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        _ = try connect(peer, in: ledger)
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
    }

    func testDecodedTrafficDoesNotUpgradeRegistry() throws {
        let ledger = SyncPeerConnectionLedger()
        let registry = SyncBatchPeerCapabilityRegistry(connectionLedger: ledger)
        _ = try connect(MCPeerID(displayName: "Remote|peer"), in: ledger)
        _ = try SyncBatchPeerCapabilityCodec.decode("1,2")

        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1Only)
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
    }

    func testMacDiscoveryLossBeforeConnectionDoesNotCreateBootstrapSessionEvidence() async throws {
        let controller = try makeController(connectedPeersProvider: { [] })
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let remotePeerID = MCPeerID(displayName: "Remote|never-connected-mac")
        let browser = MCNearbyServiceBrowser(
            peer: localPeerID,
            serviceType: "myram-sync"
        )

        controller.browser(
            browser,
            foundPeer: remotePeerID,
            withDiscoveryInfo: [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2",
                SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey: "1",
                SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoKey:
                    SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue
            ]
        )
        await Task.yield()
        // Discovery is a routing hint; it never resolves capabilities.
        XCTAssertFalse(
            controller.isBootstrapCapabilityResolvedForTesting(
                peerDeviceID: "never-connected-mac"
            )
        )
        XCTAssertFalse(
            controller.hasExplicitPeerV2Support(
                forPeerDeviceID: "never-connected-mac"
            )
        )

        controller.browser(browser, lostPeer: remotePeerID)
        await Task.yield()

        XCTAssertFalse(
            controller.isBootstrapCapabilityResolvedForTesting(
                peerDeviceID: "never-connected-mac"
            )
        )
        XCTAssertFalse(
            controller.hasExplicitPeerV2Support(
                forPeerDeviceID: "never-connected-mac"
            )
        )
    }

    func testDiscoveryLossDuringActiveMacBootstrapKeepsSameSnapshotRetryAlive() async throws {
        let peer = MCPeerID(displayName: "Remote|lost-discovery-mac")
        let retrySent = expectation(description: "Bootstrap snapshot retransmitted after discovery loss")
        var attemptedSnapshots: [SyncPeerBootstrapSnapshot] = []
        let controller = try makeController(
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard message.kind == .bootstrapSnapshot else { return }
                attemptedSnapshots.append(
                    try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)
                )
                if attemptedSnapshots.count == 2 {
                    retrySent.fulfill()
                }
            }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "lost-discovery-mac")
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            5_000_000,
            1_000_000_000,
            1_000_000_000
        ])
        controller.beginBootstrapForTesting(to: peer)
        let snapshotID = try XCTUnwrap(attemptedSnapshots.first?.id)
        let attemptsBeforeLoss = attemptedSnapshots.count
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let browser = MCNearbyServiceBrowser(peer: localPeerID, serviceType: "myram-sync")

        controller.browser(browser, lostPeer: peer)
        await fulfillment(of: [retrySent], timeout: 2.0)

        XCTAssertGreaterThan(attemptedSnapshots.count, attemptsBeforeLoss)
        XCTAssertEqual(Set(attemptedSnapshots.map(\.id)), Set([snapshotID]))
        XCTAssertFalse(
            controller.bootstrapStateForTesting(peerDeviceID: "lost-discovery-mac")?.ordinarySyncReady == true
        )
    }

    func testExistingMacBaselineContinuesManifestedHistoryAfterBootstrapAck() async throws {
        let peer = MCPeerID(displayName: "Remote|behind-mac")
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let noteID = UUID(uuidString: "21600000-0000-0000-0000-0000000000B1")!
        let note = Note(title: "Authoritative", content: "")
        note.id = noteID
        context.insert(note)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: note,
            in: context
        )
        try context.save()

        var kinds: [MultipeerSyncMessageKind] = []
        let controller = try makeController(
            context: context,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                kinds.append(try MultipeerSyncMessageCoding.decodeMessage(from: data).kind)
            }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "behind-mac")
        let historical = makeV1TitleBatch(idSuffix: 2172, noteID: noteID)

        try await controller.acceptLocalBatch(historical)
        controller.beginBootstrapForTesting(to: peer)
        let state = try XCTUnwrap(controller.bootstrapStateForTesting(peerDeviceID: "behind-mac"))
        XCTAssertEqual(kinds, [.bootstrapSnapshot])

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: state.snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: []
            ),
            from: peer
        )

        XCTAssertFalse(
            controller.bootstrapStateForTesting(peerDeviceID: "behind-mac")?.ordinarySyncReady == true
        )
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [historical])
        XCTAssertEqual(kinds, [.bootstrapSnapshot])

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: state.snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [noteID]
            ),
            from: peer
        )

        XCTAssertTrue(
            controller.bootstrapStateForTesting(peerDeviceID: "behind-mac")?.ordinarySyncReady == true
        )
        XCTAssertEqual(kinds, [.bootstrapSnapshot, .batchSync])
    }

    func testFormattingCapableMacPeerRequiresFormattingCoverageBeforeOpeningBootstrapBarrier() async throws {
        let peer = MCPeerID(displayName: "Remote|formatting-bootstrap-mac")
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let note = Note(title: "Formatting", content: "AB")
        note.id = UUID(
            uuidString: "22700000-0000-0000-0000-000000000811"
        )!
        context.insert(note)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: note,
            in: context
        )
        try context.save()

        let controller = try makeController(
            context: context,
            connectedPeersProvider: { [peer] }
        )
        controller.recordBootstrapCapabilityForTesting(
            "1",
            forPeerDeviceID: "formatting-bootstrap-mac"
        )
        controller.recordStructuralMarkCapabilityForTesting(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "formatting-bootstrap-mac"
        )

        controller.beginBootstrapForTesting(to: peer)
        let state = try XCTUnwrap(
            controller.bootstrapStateForTesting(
                peerDeviceID: "formatting-bootstrap-mac"
            )
        )

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: state.snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [note.id]
            ),
            from: peer
        )
        XCTAssertFalse(
            controller.bootstrapStateForTesting(
                peerDeviceID: "formatting-bootstrap-mac"
            )?.ordinarySyncReady == true
        )

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: state.snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [note.id],
                coveredFormattingNoteIDs: [note.id]
            ),
            from: peer
        )
        XCTAssertTrue(
            controller.bootstrapStateForTesting(
                peerDeviceID: "formatting-bootstrap-mac"
            )?.ordinarySyncReady == true
        )
    }

    func testPartialBootstrapNoteCoverageReplaysBaselineSafeHistoryWithoutOpeningMacBarrier() async throws {
        let peer = MCPeerID(displayName: "Remote|partial-bootstrap-mac")
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let coveredNoteID = UUID(uuidString: "23300000-0000-0000-0000-0000000000C1")!
        let uncoveredNoteID = UUID(uuidString: "23300000-0000-0000-0000-0000000000C2")!
        let coveredNote = Note(title: "Covered", content: "")
        coveredNote.id = coveredNoteID
        let uncoveredNote = Note(title: "Uncovered", content: "")
        uncoveredNote.id = uncoveredNoteID
        context.insert(coveredNote)
        context.insert(uncoveredNote)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: coveredNote,
            in: context
        )
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: uncoveredNote,
            in: context
        )
        try context.save()

        var kinds: [MultipeerSyncMessageKind] = []
        var sentBatchIDs: [SyncBatchID] = []
        let controller = try makeController(
            context: context,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                kinds.append(message.kind)
                if message.kind == .batchSync {
                    sentBatchIDs.append(try SyncBatchEnvelopeCodec.decode(message.payload).batch.id)
                }
            }
        )
        controller.recordBootstrapCapabilityForTesting(
            "1",
            forPeerDeviceID: "partial-bootstrap-mac"
        )
        let blockedHistorical = makeV1TitleBatch(idSuffix: 2173, noteID: uncoveredNoteID)
        let safeHistorical = makeV1TitleBatch(idSuffix: 2174, noteID: coveredNoteID)

        try await controller.acceptLocalBatch(blockedHistorical)
        try await controller.acceptLocalBatch(safeHistorical)
        controller.beginBootstrapForTesting(to: peer)
        let state = try XCTUnwrap(
            controller.bootstrapStateForTesting(peerDeviceID: "partial-bootstrap-mac")
        )

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: state.snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [coveredNoteID]
            ),
            from: peer
        )

        XCTAssertFalse(
            controller.bootstrapStateForTesting(peerDeviceID: "partial-bootstrap-mac")?
                .ordinarySyncReady == true
        )
        XCTAssertEqual(
            controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id),
            [blockedHistorical.id, safeHistorical.id]
        )
        XCTAssertEqual(sentBatchIDs, [safeHistorical.id])

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: state.snapshotID,
                coveredBatchIDs: [blockedHistorical.id, safeHistorical.id],
                coveredNoteIDs: [coveredNoteID, uncoveredNoteID]
            ),
            from: peer
        )

        XCTAssertTrue(
            controller.bootstrapStateForTesting(peerDeviceID: "partial-bootstrap-mac")?
                .ordinarySyncReady == true
        )
        XCTAssertTrue(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        XCTAssertTrue(kinds.contains(.batchSync))
    }

    func testBootstrapApplyRejectsDirtyDestinationWithoutSavingOrRollingBackLocalChanges() throws {
        let sourceContainer = try makeInMemoryContainer()
        let sourceContext = sourceContainer.mainContext
        let remoteNote = Note(title: "Remote", content: "")
        sourceContext.insert(remoteNote)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: remoteNote,
            in: sourceContext
        )
        try sourceContext.save()
        let snapshot = try SyncPeerBootstrapSnapshotPersistence.build(from: sourceContext)

        let destinationContainer = try makeInMemoryContainer()
        let destinationContext = destinationContainer.mainContext
        let localNote = Note(title: "Local", content: "")
        destinationContext.insert(localNote)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: localNote,
            in: destinationContext
        )
        try destinationContext.save()
        localNote.title = "Unsaved local edit"
        XCTAssertTrue(destinationContext.hasChanges)

        XCTAssertThrowsError(
            try SyncPeerBootstrapSnapshotPersistence.apply(snapshot, to: destinationContext)
        ) { error in
            XCTAssertEqual(
                error as? SyncPeerBootstrapError,
                .destinationContextHasPendingChanges
            )
        }

        XCTAssertEqual(localNote.title, "Unsaved local edit")
        XCTAssertTrue(destinationContext.hasChanges)
        XCTAssertFalse(
            try destinationContext.fetch(FetchDescriptor<Note>())
                .contains(where: { $0.id == remoteNote.id })
        )
    }

    func testBootstrapMergeReportsCausallySubsumedHistoricalBatchAsCovered() throws {
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let noteID = UUID(uuidString: "23300000-0000-0000-0000-0000000000D1")!
        let batchID = UUID(uuidString: "23300000-0000-0000-0000-0000000000D2")!
        let originDeviceID = UUID(uuidString: "23300000-0000-0000-0000-0000000000D3")!
        let createdAt = Date(timeIntervalSinceReferenceDate: 2_330)
        let modifiedAt = createdAt.addingTimeInterval(1)
        let note = Note(title: "Shared", content: "B")
        note.id = noteID
        note.createdAt = createdAt
        note.modifiedAt = createdAt
        context.insert(note)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: note, in: context)
        try context.save()

        let initial = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
            for: note,
            in: context
        )
        let insertion = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: 1,
            text: "A",
            modifiedAt: modifiedAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: "B"),
            operationID: SyncOperationID(deviceID: originDeviceID, localCounter: 1),
            state: initial.state
        )
        guard case .noteBodyTextInsertedAnchored(let anchoredInsertion) = insertion else {
            return XCTFail("Expected anchored insertion")
        }
        let remoteState = try SyncBatchAnchoredInsertReplay.applying(
            anchoredInsertion,
            to: initial.state
        ).sequenceState
        let payload = try NoteSequenceStatePersistenceCodec.encode(
            state: remoteState,
            noteID: noteID
        )
        let snapshot = SyncPeerBootstrapSnapshot(
            id: UUID(uuidString: "23300000-0000-0000-0000-0000000000D4")!,
            folders: [],
            notes: [SyncPeerBootstrapNoteSnapshot(
                id: noteID,
                title: note.title,
                body: remoteState.visibleText,
                isPinned: false,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                deletedAt: nil,
                folderID: nil,
                formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
                revision: 1,
                visibleUTF16Count: remoteState.visibleUTF16Count,
                tombstonedUTF16Count: remoteState.tombstonedUTF16Count,
                payloadByteCount: payload.count,
                statePayloadData: payload
            )],
            historyCoverage: [SyncPeerBootstrapHistoryBatchCoverage(
                batchID: batchID,
                noteIDs: [noteID],
                anchoredRecoveryChanges: [.insertion(anchoredInsertion)]
            )]
        )

        let disposition = try SyncPeerBootstrapSnapshotPersistence.apply(snapshot, to: context)

        XCTAssertEqual(note.content, "BA")
        XCTAssertEqual(disposition.coveredNoteIDs, [noteID])
        XCTAssertEqual(
            disposition.coveredBatchIDs,
            [batchID],
            "History incorporated by the committed bootstrap baseline must retire through the bootstrap acknowledgement instead of replaying against that newer baseline."
        )
    }

    func testMYR222NonMergeableBootstrapMaterializesDurableStructuralConflict() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let noteID = UUID(uuidString: "22200000-0000-0000-0000-000000000231")!
        let createdAt = Date(timeIntervalSinceReferenceDate: 2_230)
        let note = Note(title: "", content: "Local")
        note.id = noteID
        note.createdAt = createdAt
        context.insert(note)
        _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: note, in: context)
        try context.save()
        let localSnapshot = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
        let remoteState = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
            noteID: UUID(uuidString: "22200000-0000-0000-0000-000000000239")!,
            body: "Remote"
        ).state
        let remotePayload = try NoteSequenceStatePersistenceCodec.encode(state: remoteState, noteID: noteID)
        let snapshot = SyncPeerBootstrapSnapshot(
            id: UUID(uuidString: "22200000-0000-0000-0000-000000000232")!,
            folders: [],
            notes: [SyncPeerBootstrapNoteSnapshot(
                id: noteID,
                title: "",
                body: "Remote",
                isPinned: false,
                createdAt: createdAt,
                modifiedAt: createdAt.addingTimeInterval(1),
                deletedAt: nil,
                folderID: nil,
                formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
                revision: 0,
                visibleUTF16Count: remoteState.visibleUTF16Count,
                tombstonedUTF16Count: remoteState.tombstonedUTF16Count,
                payloadByteCount: remotePayload.count,
                statePayloadData: remotePayload
            )]
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-222-mac-structural-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SyncConflictStore(fileURL: directory.appendingPathComponent("conflicts.json"))
        let sidecarURL = directory.appendingPathComponent("bootstrap-structural.json")

        let disposition = try SyncPeerBootstrapSnapshotPersistence.apply(
            snapshot,
            to: context,
            structuralConflictStore: store,
            structuralConflictSidecarFileURL: sidecarURL
        )

        XCTAssertEqual(note.content, "Local")
        XCTAssertEqual(
            try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context),
            localSnapshot
        )
        XCTAssertFalse(disposition.coveredNoteIDs.contains(noteID))
        XCTAssertTrue(disposition.presentationRefreshRequired)
        XCTAssertEqual(store.activeConflicts().count, 1)
        let conflict = try XCTUnwrap(store.activeConflicts().first)
        XCTAssertEqual(conflict.field, .noteContent)
        XCTAssertEqual(conflict.localText, "Local")
        XCTAssertEqual(conflict.remoteText, "Remote")
        let record = try XCTUnwrap(store.bootstrapStructuralConflictRecordChecked(
            id: conflict.id,
            sidecarFileURL: sidecarURL
        ))
        XCTAssertEqual(record.remoteStatePayloadData, remotePayload)
        XCTAssertEqual(try store.validatedBootstrapStructuralRemoteState(record), remoteState)
    }

    func testControllerAdvertisesAndInvitesWithCanonicalV1AndV2Context() async throws {
        var invitedPeerIDs: [MCPeerID] = []
        var invitationContexts: [Data] = []
        let controller = try makeController(
            invitePeerOperation: { peerID, context, _ in
                invitedPeerIDs.append(peerID)
                invitationContexts.append(context)
            }
        )
        let peerID = MCPeerID(displayName: "Remote|capability-peer")
        let browser = MCNearbyServiceBrowser(
            peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify"
        )
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo: nil)
        let discoveryDeadline = Date().addingTimeInterval(2)
        while !controller.availablePeers.contains(where: { $0.peerID == peerID }),
              Date() < discoveryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(controller.availablePeers.contains { $0.peerID == peerID })

        XCTAssertEqual(
            controller.advertisedBatchSchemaDiscoveryInfo,
            [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2",
                SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey: "1",
                SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoKey:
                    SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue
            ]
        )

        controller.invite(MacSyncDiscoveredPeer(
            peerID: peerID,
            deviceID: "capability-peer",
            displayName: "Remote"
        ))

        XCTAssertEqual(invitedPeerIDs, [peerID])
        XCTAssertEqual(invitationContexts, [Data("1,2".utf8)])
    }

    func testControllerNegotiatesFromCurrentConnectionAnnouncementsAcrossUpgradeDowngradeAndReconnect() async throws {
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let remotePeerID = MCPeerID(displayName: "Remote|capability-peer")
        var connectedPeers = [remotePeerID]
        let controller = try makeController(connectedPeersProvider: { connectedPeers })
        let session = controller.retainedSessionForInvitationTests
        let browser = MCNearbyServiceBrowser(peer: localPeerID, serviceType: "myram-sync")
        let advertiser = MCNearbyServiceAdvertiser(peer: localPeerID, discoveryInfo: nil, serviceType: "myram-sync")
        func announce(_ batchSchemas: String?, on connection: SyncPeerConnectionLedger.Connection?) async {
            await controller.handleBootstrapCapabilityAnnouncementForTesting(
                from: remotePeerID,
                announcement: .init(pinnedTextTransferSchemaVersion: nil, batchSchemas: batchSchemas),
                receivedOn: connection)
        }

        // Cached discovery and invitation context never resolve or authorize.
        controller.browser(browser, foundPeer: remotePeerID,
                           withDiscoveryInfo: SyncBatchPeerCapabilityCodec.productionDiscoveryInfo)
        controller.session(session, peer: remotePeerID, didChange: .connected)
        let first = try XCTUnwrap(controller.peerConnectionForTesting(remotePeerID))
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: remotePeerID,
                              withContext: Data("1,2".utf8), invitationHandler: { _, _ in })
        await Task.yield()
        XCTAssertFalse(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "capability-peer"))
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
        XCTAssertEqual(controller.effectivePeerCapability(forPeerDeviceID: "capability-peer"), .v1Only)

        await announce("1", on: first)
        XCTAssertTrue(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "capability-peer"))
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
        await announce("1,2", on: first)
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        // Reconnect: the earlier process's evidence ends at the transport
        // callback, and its late announcement changes nothing.
        connectedPeers = []
        controller.session(session, peer: remotePeerID, didChange: .notConnected)
        connectedPeers = [remotePeerID]
        controller.session(session, peer: remotePeerID, didChange: .connected)
        let second = try XCTUnwrap(controller.peerConnectionForTesting(remotePeerID))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
        await announce("1,2", on: first)
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        // Downgrade, then an older peer without batch schemas: v1 only.
        await announce("1", on: second)
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
        await announce(nil, on: second)
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        // Upgrade on the next connection.
        controller.session(session, peer: remotePeerID, didChange: .notConnected)
        controller.session(session, peer: remotePeerID, didChange: .connected)
        await announce("1,2", on: controller.peerConnectionForTesting(remotePeerID))
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.browser(browser, lostPeer: remotePeerID)
        await Task.yield()
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
    }

    func testControllerBroadcastsV1BatchToEveryConnectedEntry() async throws {
        let firstPeer = MCPeerID(displayName: "First|first-device")
        let secondPeer = MCPeerID(displayName: "Second|second-device")
        var recipientLists: [[MCPeerID]] = []
        let controller = try makeController(
            connectedPeersProvider: { [firstPeer, secondPeer] },
            sendBatchDataOperation: { _, peers, _ in
                recipientLists.append(peers)
            }
        )
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let browser = MCNearbyServiceBrowser(
            peer: localPeerID,
            serviceType: "myram-sync"
        )
        let legacyDiscoveryInfo = [
            SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2"
        ]

        controller.browser(
            browser,
            foundPeer: firstPeer,
            withDiscoveryInfo: legacyDiscoveryInfo
        )
        controller.browser(
            browser,
            foundPeer: secondPeer,
            withDiscoveryInfo: legacyDiscoveryInfo
        )
        await Task.yield()
        // Neither connection announced before the fallback deadline.
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "first-device")
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "second-device")
        recipientLists.removeAll()

        try await controller.acceptLocalBatch(makeV1Batch(idSuffix: 1))

        XCTAssertEqual(recipientLists, [[firstPeer, secondPeer]])
    }

    func testExplicitV2NegotiationReachesActivatedInboundPath() async throws {
        let remotePeerID = MCPeerID(displayName: "Remote|capability-peer")
        var sentData: [Data] = []
        let controller = try makeController(
            connectedPeersProvider: { [remotePeerID] },
            sendBatchDataOperation: { data, _, _ in sentData.append(data) }
        )
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let browser = MCNearbyServiceBrowser(
            peer: localPeerID,
            serviceType: "myram-sync"
        )
        let advertiser = MCNearbyServiceAdvertiser(
            peer: localPeerID,
            discoveryInfo: nil,
            serviceType: "myram-sync"
        )
        let session = MCSession(
            peer: localPeerID,
            securityIdentity: nil,
            encryptionPreference: .required
        )
        let batch = try makeAnchoredBatch()

        controller.browser(
            browser,
            foundPeer: remotePeerID,
            withDiscoveryInfo: [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2"
            ]
        )
        controller.advertiser(
            advertiser,
            didReceiveInvitationFromPeer: remotePeerID,
            withContext: Data("1,2".utf8),
            invitationHandler: { _, _ in }
        )
        await Task.yield()
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.session(controller.retainedSessionForInvitationTests, peer: remotePeerID, didChange: .connected)
        await Task.yield()
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: remotePeerID,
            announcement: .init(pinnedTextTransferSchemaVersion: nil),
            receivedOn: controller.peerConnectionForTesting(remotePeerID))
        XCTAssertTrue(
            controller.hasExplicitPeerV2Support(
                forPeerDeviceID: "capability-peer"
            )
        )
        sentData.removeAll()

        let lastConnectionEvent = controller.lastConnectionEvent
        let data = try MultipeerSyncMessageCoding.encode(
            kind: .batchSync,
            payload: SyncBatchEnvelopeCodec.encode(batch: batch)
        )
        controller.session(session, didReceive: data, fromPeer: remotePeerID)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(sentData.isEmpty)
        XCTAssertEqual(controller.pendingIncomingBatchCount, 0)
        XCTAssertNil(controller.lastSyncAt)
        XCTAssertNotEqual(controller.lastConnectionEvent, lastConnectionEvent)
        XCTAssertEqual(controller.lastConnectionEvent, "Received sync from Remote")
    }

    private func makeController(
        context: ModelContext? = nil,
        connectedPeersProvider: (() -> [MCPeerID])? = nil,
        sendBatchDataOperation:
            ((Data, [MCPeerID], MCSessionSendDataMode) throws -> Void)? = nil,
        invitePeerOperation:
            ((MCPeerID, Data, TimeInterval) -> Void)? = nil
    ) throws -> MacSyncBatchController {
        let resolvedContext: ModelContext
        if let context {
            resolvedContext = context
        } else {
            let container = try makeInMemoryContainer()
            retainedContainers.append(container)
            resolvedContext = container.mainContext
        }
        return MacSyncBatchController(
            context: resolvedContext,
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            startsNetworking: false,
            connectedPeersProvider: connectedPeersProvider,
            sendBatchDataOperation: sendBatchDataOperation,
            invitePeerOperation: invitePeerOperation
        )
    }

    private func makeV1Batch(idSuffix: Int) -> SyncBatch {
        SyncBatch(
            id: UUID(uuidString: String(
                format: "00000000-0000-0000-0000-%012d",
                idSuffix
            ))!,
            originDeviceID: UUID(
                uuidString: "00000000-0000-0000-0000-000000000001"
            )!,
            createdAt: Date(timeIntervalSince1970: TimeInterval(idSuffix)),
            changes: []
        )
    }

    private func makeV1TitleBatch(idSuffix: Int, noteID: UUID) -> SyncBatch {
        let modifiedAt = Date(timeIntervalSince1970: TimeInterval(idSuffix))
        return SyncBatch(
            id: UUID(uuidString: String(
                format: "00000000-0000-0000-0000-%012d",
                idSuffix
            ))!,
            originDeviceID: UUID(
                uuidString: "00000000-0000-0000-0000-000000000001"
            )!,
            createdAt: modifiedAt,
            changes: [
                .noteTitleChanged(.init(
                    noteID: noteID,
                    title: "Historical title",
                    modifiedAt: modifiedAt
                ))
            ]
        )
    }

    private func makeAnchoredBatch() throws -> SyncBatch {
        let deviceID = UUID(
            uuidString: "17400000-0000-0000-0000-000000000001"
        )!
        let state = try SyncTextSequenceState(runs: [], fragments: [])
        let change = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: UUID(
                uuidString: "17400000-0000-0000-0000-000000000002"
            )!,
            utf16Offset: 0,
            text: "A",
            modifiedAt: Date(timeIntervalSince1970: 1_740),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: SyncOperationID(
                deviceID: deviceID,
                localCounter: 1
            ),
            state: state
        )
        return SyncBatch(
            id: UUID(
                uuidString: "17400000-0000-0000-0000-000000000003"
            )!,
            originDeviceID: deviceID,
            createdAt: Date(timeIntervalSince1970: 1_740),
            batchSequence: 1,
            changes: [change]
        )
    }

    private func temporaryQueueFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("sync-queue.json")
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration(
            "SyncBatchPeerCapabilityTests-\(UUID().uuidString)",
            schema: schema,
            isStoredInMemoryOnly: true
        )
        return try ModelContainer(for: schema, configurations: configuration)
    }
}
