import AnchoredSequenceCore
import CryptoKit
import MultipeerConnectivity
import XCTest
@testable import MyRAM

@MainActor
final class SyncBatchPeerCapabilityTests: XCTestCase {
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
        XCTAssertEqual(
            SyncBatchPeerCapabilityCodec.encode(.v1Only),
            "1"
        )
        XCTAssertEqual(
            SyncBatchPeerCapabilityCodec.encode(.v2Only),
            "2"
        )
        XCTAssertEqual(
            SyncBatchPeerCapabilityCodec.encode(.v1AndV2),
            "1,2"
        )
    }

    func testCanonicalDecoding() throws {
        XCTAssertEqual(
            try SyncBatchPeerCapabilityCodec.decode("1"),
            .v1Only
        )
        XCTAssertEqual(
            try SyncBatchPeerCapabilityCodec.decode("2"),
            .v2Only
        )
        XCTAssertEqual(
            try SyncBatchPeerCapabilityCodec.decode("1,2"),
            .v1AndV2
        )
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
        let rejectedValues = [
            "",
            ",1",
            "1,",
            "1,,2",
            "1,1",
            "4",
            "0",
            "-1",
            "+1",
            "01",
            "1,02",
            " 1",
            "1 ",
            "1, 2",
            "1,2 ",
            "one",
            "2,1"
        ]

        for value in rejectedValues {
            XCTAssertThrowsError(
                try SyncBatchPeerCapabilityCodec.decode(value),
                "Expected strict capability rejection for \(value.debugDescription)"
            )
        }
    }

    func testMalformedUTF8InvitationContextIsRejected() {
        XCTAssertThrowsError(
            try SyncBatchPeerCapabilityCodec.decodeInvitationContext(
                Data([0xFF])
            )
        ) { error in
            XCTAssertEqual(
                error as? SyncBatchPeerCapabilityCodecError,
                .malformedUTF8
            )
        }
    }

    func testProductionCapabilityAdvertisesV1AndV2() {
        XCTAssertTrue(SyncBatchAnchoredPayloadCapability.isEnabled)
        XCTAssertEqual(
            SyncBatchPeerCapabilityCodec.productionCapability,
            .v1AndV2
        )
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

    func testStructuralMarkCapabilityRebindsSameStableDeviceWithoutRediscovery() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordStructuralMarkDiscoveryValue(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "peer"
        )
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")

        XCTAssertTrue(
            registry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: "peer"
            )
        )

        registry.clearCurrentSessionEvidence(forPeerDeviceID: "peer")
        XCTAssertFalse(
            registry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: "peer"
            )
        )

        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertTrue(
            registry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testStructuralMarkCapabilityCannotTransferToDifferentStableDevice() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordStructuralMarkDiscoveryValue(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "peer-a"
        )
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer-b")

        XCTAssertFalse(
            registry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: "peer-b"
            )
        )
        XCTAssertFalse(
            registry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: "peer-a"
            )
        )
    }

    func testContradictoryStructuralMarkEvidenceFailsClosed() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordStructuralMarkDiscoveryValue(
            nil,
            forPeerDeviceID: "peer"
        )
        registry.recordBootstrapStructuralMarkSchemaVersion(
            SyncStructuralMarkTransportSchemaVersion.v1.rawValue,
            forPeerDeviceID: "peer"
        )
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")

        XCTAssertFalse(
            registry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testBootstrapRequiresExplicitCurrentDiscoveryMarkerAndClearsOnDisconnect() {
        var registry = SyncBatchPeerCapabilityRegistry()
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        registry.recordBootstrapDiscoveryValue(nil, forPeerDeviceID: "peer")
        XCTAssertTrue(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        registry.recordBootstrapDiscoveryValue("1", forPeerDeviceID: "peer")
        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        registry.clearEvidence(forPeerDeviceID: "peer")
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
    }

    func testBootstrapAnnouncementResolvesSupportedWithoutDiscovery() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordBootstrapV1Announcement(forPeerDeviceID: "peer")
        XCTAssertTrue(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
    }

    func testBootstrapAnnouncementCannotBeDowngradedByMissingDiscoveryMarker() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordBootstrapV1Announcement(forPeerDeviceID: "peer")
        registry.recordBootstrapDiscoveryValue(nil, forPeerDeviceID: "peer")

        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
    }

    func testLostPeerClearsOnlyDiscoveryBootstrapEvidence() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordBootstrapDiscoveryValue("1", forPeerDeviceID: "peer")
        registry.recordBootstrapV1Announcement(forPeerDeviceID: "peer")

        registry.clearDiscoveryEvidence(forPeerDeviceID: "peer")

        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
    }

    func testDiscoveryOnlyBootstrapSupportUsedBySessionSurvivesDiscoveryLossUntilDisconnect() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordBootstrapDiscoveryValue("1", forPeerDeviceID: "peer")
        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        registry.clearDiscoveryEvidence(forPeerDeviceID: "peer")

        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
        XCTAssertTrue(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))

        registry.clearEvidence(forPeerDeviceID: "peer")
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
    }

    func testDiscoveryLossBeforeConnectionDoesNotCreateBootstrapSessionEvidence() async throws {
        let transport = CapabilityRecordingTransport()
        let controller = try makeController(transport: transport)
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let remotePeerID = MCPeerID(displayName: "Remote|never-connected-bootstrap")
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
        XCTAssertTrue(
            controller.isBootstrapCapabilityResolvedForTesting(
                peerDeviceID: "never-connected-bootstrap"
            )
        )

        controller.browser(browser, lostPeer: remotePeerID)
        await Task.yield()

        XCTAssertFalse(
            controller.isBootstrapCapabilityResolvedForTesting(
                peerDeviceID: "never-connected-bootstrap"
            )
        )
    }

    func testLateBootstrapAnnouncementSupersedesSessionFallback() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordBootstrapSessionFallbackUnsupported(forPeerDeviceID: "peer")
        XCTAssertFalse(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))

        registry.recordBootstrapV1Announcement(forPeerDeviceID: "peer")

        XCTAssertTrue(registry.hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: "peer"))
    }

    func testBootstrapCapablePeerWithholdsBatchesUntilPositiveAckAndPrunesOnlyCapturedIDs() async throws {
        let peer = MCPeerID(displayName: "Remote|bootstrap-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: snapshotID, folders: [], notes: [])
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-peer")
        let covered = makeV1Batch(idSuffix: 2161)
        let newer = makeV1Batch(idSuffix: 2162)

        try await controller.acceptLocalBatch(covered)
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)
        await controller.beginBootstrapForTesting(to: peer)
        try await controller.acceptLocalBatch(newer)
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshotID, coveredBatchIDs: [covered.id]),
            from: peer
        )

        XCTAssertTrue(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "bootstrap-peer"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id), [newer.id])
        XCTAssertEqual(transport.batchRecipientLists, [[peer]])
        controller.clearBootstrapStateForTesting(peerDeviceID: "bootstrap-peer")
        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "bootstrap-peer"))
    }

    func testFormattingCapablePeerRequiresFormattingCoverageBeforeOpeningBootstrapBarrier() async throws {
        let peer = MCPeerID(displayName: "Remote|formatting-bootstrap-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID(
            uuidString: "22700000-0000-0000-0000-000000000801"
        )!
        let noteID = UUID(
            uuidString: "22700000-0000-0000-0000-000000000802"
        )!
        controller.buildBootstrapSnapshot = {
            try self.makeBootstrapSnapshot(id: snapshotID, noteID: noteID)
        }
        controller.recordBootstrapCapabilityForTesting(
            "1",
            forPeerDeviceID: "formatting-bootstrap-peer"
        )
        controller.recordStructuralMarkCapabilityForTesting(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "formatting-bootstrap-peer"
        )

        await controller.beginBootstrapForTesting(to: peer)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [noteID]
            ),
            from: peer
        )
        XCTAssertFalse(
            controller.isOrdinarySyncReadyForTesting(
                peerDeviceID: "formatting-bootstrap-peer"
            )
        )

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [noteID],
                coveredFormattingNoteIDs: [noteID]
            ),
            from: peer
        )
        XCTAssertTrue(
            controller.isOrdinarySyncReadyForTesting(
                peerDeviceID: "formatting-bootstrap-peer"
            )
        )
    }

    func testMissingFormattingBaselineDoesNotBlockLaterCompatibleWorkForCapablePeer() async throws {
        let peer = MCPeerID(displayName: "Remote|partial-formatting-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        let noteID = UUID()
        controller.buildBootstrapSnapshot = {
            try self.makeBootstrapSnapshot(id: snapshotID, noteID: noteID, body: "AB")
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "partial-formatting-peer")
        controller.recordStructuralMarkCapabilityForTesting(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "partial-formatting-peer"
        )
        await controller.beginBootstrapForTesting(to: peer)
        await controller.handleBootstrapAcknowledgementForTesting(.init(
            snapshotID: snapshotID, coveredBatchIDs: [], coveredNoteIDs: [noteID]
        ), from: peer)
        let sequence = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: noteID, body: "AB").state
        let originID = UUID()
        let operation = try SyncTextMarkOperation(
            operationID: .init(deviceID: originID, localCounter: 1), logicalClock: 1,
            key: .bold, assignment: .enabled,
            startAnchor: sequence.operationAnchor(atVisibleUTF16Offset: 0),
            endAnchor: sequence.operationAnchor(atVisibleUTF16Offset: 2)
        )
        let mark = SyncBatch(id: UUID(), originDeviceID: originID, createdAt: .now, batchSequence: 1,
                             changes: [.noteStructuralMarksChanged(.init(
                                noteID: noteID, operations: [operation], modifiedAt: .now
                             ))])
        let compatible = makeV1TitleBatch(idSuffix: 227_883, noteID: noteID)
        try await controller.acceptLocalBatch(mark)
        try await controller.acceptLocalBatch(compatible)
        XCTAssertEqual(transport.batchRecipientLists, [[peer]])
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id), [mark.id, compatible.id])
        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "partial-formatting-peer"))
    }

    func testFormattingAcknowledgementCannotClaimPayloadAbsentFromFrozenSnapshot() async throws {
        let peer = MCPeerID(displayName: "Remote|missing-formatting-payload")
        let controller = try makeController(transport: CapabilityRecordingTransport(connectedPeers: [peer]))
        let snapshotID = UUID()
        let noteID = UUID()
        controller.buildBootstrapSnapshot = {
            try self.makeBootstrapSnapshot(id: snapshotID, noteID: noteID).withoutFormattingPayload()
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "missing-formatting-payload")
        controller.recordStructuralMarkCapabilityForTesting(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "missing-formatting-payload"
        )
        await controller.beginBootstrapForTesting(to: peer)
        await controller.handleBootstrapAcknowledgementForTesting(.init(
            snapshotID: snapshotID, coveredBatchIDs: [], coveredNoteIDs: [noteID],
            coveredFormattingNoteIDs: [noteID]
        ), from: peer)
        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "missing-formatting-payload"))
        XCTAssertTrue(controller.outboundFormattingBaselineForTesting(peerDeviceID: "missing-formatting-payload").isEmpty)
    }

    func testManifestedButUncoveredHistoryContinuesIncrementalReplayAfterBarrier() async throws {
        let peer = MCPeerID(displayName: "Remote|behind-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        let noteID = UUID()
        controller.buildBootstrapSnapshot = {
            try self.makeBootstrapSnapshot(id: snapshotID, noteID: noteID)
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "behind-peer")
        let historical = makeV1TitleBatch(idSuffix: 2170, noteID: noteID)

        try await controller.acceptLocalBatch(historical)
        await controller.beginBootstrapForTesting(to: peer)
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: []
            ),
            from: peer
        )

        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "behind-peer"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [historical])
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [noteID]
            ),
            from: peer
        )

        XCTAssertTrue(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "behind-peer"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [historical])
        XCTAssertEqual(transport.batchRecipientLists, [[peer]])
    }

    func testPartialBootstrapNoteCoverageReplaysBaselineSafeHistoryWithoutOpeningBarrier() async throws {
        let peer = MCPeerID(displayName: "Remote|partial-bootstrap-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        let coveredNoteID = UUID()
        let uncoveredNoteID = UUID()
        controller.buildBootstrapSnapshot = {
            let coveredSnapshot = try self.makeBootstrapSnapshot(
                id: snapshotID,
                noteID: coveredNoteID
            )
            let uncoveredSnapshot = try self.makeBootstrapSnapshot(
                id: snapshotID,
                noteID: uncoveredNoteID
            )
            return SyncPeerBootstrapSnapshot(
                id: snapshotID,
                folders: [],
                notes: coveredSnapshot.notes + uncoveredSnapshot.notes
            )
        }
        controller.recordBootstrapCapabilityForTesting(
            "1",
            forPeerDeviceID: "partial-bootstrap-peer"
        )
        let blockedHistorical = makeV1TitleBatch(idSuffix: 2173, noteID: uncoveredNoteID)
        let safeHistorical = makeV1TitleBatch(idSuffix: 2174, noteID: coveredNoteID)

        try await controller.acceptLocalBatch(blockedHistorical)
        try await controller.acceptLocalBatch(safeHistorical)
        await controller.beginBootstrapForTesting(to: peer)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [coveredNoteID]
            ),
            from: peer
        )

        XCTAssertFalse(
            controller.isOrdinarySyncReadyForTesting(
                peerDeviceID: "partial-bootstrap-peer"
            )
        )
        XCTAssertEqual(
            controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id),
            [blockedHistorical.id, safeHistorical.id]
        )
        XCTAssertEqual(transport.sentBatchIDs, [safeHistorical.id])

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [blockedHistorical.id, safeHistorical.id],
                coveredNoteIDs: [coveredNoteID, uncoveredNoteID]
            ),
            from: peer
        )

        XCTAssertTrue(
            controller.isOrdinarySyncReadyForTesting(
                peerDeviceID: "partial-bootstrap-peer"
            )
        )
        XCTAssertTrue(controller.unsentBatchQueueSnapshot().pendingBatches.isEmpty)
    }

    func testOrdinaryBatchAcknowledgementWakesPendingLocalConvergence() async throws {
        let peer = MCPeerID(displayName: "Remote|ack-wake-peer")
        let transport = CapabilityRecordingTransport()
        let controller = try makeController(transport: transport)
        var flushCount = 0
        controller.onFlushLocalConvergenceRequested = {
            flushCount += 1
        }
        let batch = makeV1Batch(idSuffix: 2175)

        try await controller.acceptLocalBatch(batch)
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id), [batch.id])

        await controller.handleBatchAcknowledgementForTesting(
            SyncBatchAcknowledgement(batchID: batch.id),
            from: peer
        )

        XCTAssertTrue(controller.unsentBatchQueueSnapshot().pendingBatches.isEmpty)
        XCTAssertEqual(flushCount, 1)
    }

    func testMYR229ReconnectRetriesProviderBeforeSendingLaterAnchoredDependent() async throws {
        let peer = MCPeerID(displayName: "Remote|myr-229-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let connectedLifecycleStarted = expectation(
            description: "Connected lifecycle announces bootstrap capability"
        )
        let bootstrapSent = expectation(description: "Bootstrap lifecycle sends snapshot")
        transport.onSendKind = { kind in
            if kind == .bootstrapCapability {
                connectedLifecycleStarted.fulfill()
            } else if kind == .bootstrapSnapshot {
                bootstrapSent.fulfill()
            }
        }
        let snapshotID = UUID(uuidString: "00000000-0000-0000-0000-000000229000")!
        let noteID = UUID(uuidString: "300BB942-B5DA-49D4-BDEA-D251D56D58CF")!
        let actorID = UUID(uuidString: "280CD3D7-6663-4881-B097-CD79AF5C88AF")!
        let providerID = SyncOperationID(deviceID: actorID, localCounter: 265)
        let dependentID = SyncOperationID(deviceID: actorID, localCounter: 269)
        let baseline = SyncTextSequenceState.empty
        let providerChange = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: 0,
            text: "iOS-op-261\n",
            modifiedAt: Date(timeIntervalSince1970: 2_290),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: providerID,
            state: baseline
        )
        guard case .noteBodyTextInsertedAnchored(let providerInsertion) = providerChange else {
            return XCTFail("Expected anchored provider")
        }
        let stateWithProvider = try SyncBatchAnchoredInsertReplay.applying(
            providerInsertion,
            to: baseline
        ).sequenceState
        let dependentChange = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: 11,
            text: "!",
            modifiedAt: Date(timeIntervalSince1970: 2_291),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: stateWithProvider.visibleText),
            operationID: dependentID,
            state: stateWithProvider
        )
        guard case .noteBodyTextInsertedAnchored(let dependentInsertion) = dependentChange else {
            return XCTFail("Expected anchored dependent")
        }
        XCTAssertEqual(
            dependentInsertion.payload.anchor,
            .after(try SyncTextElementID(operationID: providerID, elementOffset: 10))
        )

        let provider = SyncBatch(
            id: UUID(uuidString: "7BDBBD6A-7843-4022-AE43-B8C80C033CD3")!,
            originDeviceID: actorID,
            createdAt: Date(timeIntervalSince1970: 2_290),
            batchSequence: 264,
            changes: [providerChange]
        )
        let dependent = SyncBatch(
            id: UUID(uuidString: "E3C5B753-1B2F-46B9-B2B2-D003D68E42F5")!,
            originDeviceID: actorID,
            createdAt: Date(timeIntervalSince1970: 2_291),
            batchSequence: 268,
            changes: [dependentChange]
        )
        let receiverOutcome = try SyncConvergenceAnchoredBatchPlanner().plan(
            indexedChanges: [(0, dependentChange)],
            batch: dependent,
            expectedSnapshot: NoteSequenceStateMutationSnapshot(
                noteID: noteID,
                body: "",
                revision: 0,
                state: baseline
            ),
            recoverySnapshot: SyncBatchAnchoredRecoveryStoreSnapshot(records: [], health: .healthy)
        )
        guard case .deferred(let deferred) = receiverOutcome else {
            return XCTFail("A receiver missing operation 265 must defer operation 269")
        }
        XCTAssertEqual(
            deferred.dependency,
            .insertionAnchor(try SyncTextElementID(operationID: providerID, elementOffset: 10))
        )
        controller.buildBootstrapSnapshot = {
            try self.makeBootstrapSnapshot(id: snapshotID, noteID: noteID)
        }
        let localPeerID = MCPeerID(displayName: "Local|myr-229-local")
        let browser = MCNearbyServiceBrowser(
            peer: localPeerID,
            serviceType: "myram-sync"
        )
        let session = MCSession(
            peer: localPeerID,
            securityIdentity: nil,
            encryptionPreference: .required
        )
        controller.browser(
            browser,
            foundPeer: peer,
            withDiscoveryInfo: [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2"
            ]
        )
        await waitUntil {
            controller.effectivePeerCapability(
                forPeerDeviceID: "myr-229-peer"
            ).supportsV2
        }

        controller.session(controller.retainedSessionForInvitationTests, peer: peer, didChange: .connected)
        await fulfillment(of: [connectedLifecycleStarted], timeout: 1)
        await waitUntil {
            controller.hasExplicitPeerV2Support(
                forPeerDeviceID: "myr-229-peer"
            )
        }
        controller.recordBootstrapCapabilityForTesting(
            "1",
            forPeerDeviceID: "myr-229-peer"
        )

        try await controller.acceptLocalBatch(provider)
        await controller.beginBootstrapForTesting(to: peer)
        await fulfillment(of: [bootstrapSent], timeout: 1)
        transport.failNextBatchID = provider.id
        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [],
                coveredNoteIDs: [noteID]
            ),
            from: peer
        )
        try await controller.acceptLocalBatch(dependent)

        XCTAssertEqual(
            transport.attemptedBatchIDs,
            [provider.id, provider.id, dependent.id],
            "The unresolved provider must be retried ahead of its dependent"
        )
        XCTAssertEqual(transport.sentBatchIDs, [provider.id, dependent.id])
        XCTAssertEqual(
            controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id),
            [provider.id, dependent.id]
        )
    }

    func testCapturedButUnmanifestedCoverageAcknowledgementFailsClosed() async throws {
        let peer = MCPeerID(displayName: "Remote|unmanifested-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: snapshotID, folders: [], notes: [])
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "unmanifested-peer")
        let historical = makeV1TitleBatch(idSuffix: 2171, noteID: UUID())

        try await controller.acceptLocalBatch(historical)
        await controller.beginBootstrapForTesting(to: peer)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [historical.id]
            ),
            from: peer
        )

        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "unmanifested-peer"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [historical])
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)
    }

    func testUncoveredBootstrapHistoryIsWithheldAfterBarrierOpens() async throws {
        let peer = MCPeerID(displayName: "Remote|bootstrap-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: snapshotID, folders: [], notes: [])
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-peer")
        let covered = makeV1Batch(idSuffix: 2163)
        try await controller.acceptLocalBatch(covered)
        await controller.beginBootstrapForTesting(to: peer)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshotID, coveredBatchIDs: []),
            from: peer
        )

        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id), [covered.id])
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)
    }

    func testBootstrapPruningFailureKeepsBarrierClosedAndHistoryQueued() async throws {
        let peer = MCPeerID(displayName: "Remote|bootstrap-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: snapshotID, folders: [], notes: [])
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-peer")
        let historical = makeV1Batch(idSuffix: 2164)
        try await controller.acceptLocalBatch(historical)
        await controller.beginBootstrapForTesting(to: peer)
        controller.injectUnsentBatchPersistenceFailureForNextWrite()

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [historical.id]
            ),
            from: peer
        )

        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "bootstrap-peer"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [historical])
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)
    }

    func testInvalidBootstrapCoverageAcknowledgementFailsClosed() async throws {
        let peer = MCPeerID(displayName: "Remote|bootstrap-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshotID = UUID()
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: snapshotID, folders: [], notes: [])
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-peer")
        let historical = makeV1Batch(idSuffix: 2165)
        try await controller.acceptLocalBatch(historical)
        await controller.beginBootstrapForTesting(to: peer)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshotID,
                coveredBatchIDs: [UUID()]
            ),
            from: peer
        )

        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "bootstrap-peer"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [historical])
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)
    }

    func testCapabilityAnnouncementResolvesPeerAndStartsBootstrapBeforeBatchSync() async throws {
        let peer = MCPeerID(displayName: "Remote|announcement-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: [])
        }
        try await controller.acceptLocalBatch(makeV1Batch(idSuffix: 2166))
        XCTAssertTrue(transport.sentMessageKinds.isEmpty)

        await controller.handleBootstrapCapabilityAnnouncementForTesting(from: peer)

        XCTAssertTrue(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "announcement-peer"))
        XCTAssertEqual(transport.sentMessageKinds, [.bootstrapSnapshot])
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)
    }

    func testUnresolvedPeerFallsBackBeforeReceivingBatchSyncAndLateSupportStartsBootstrap() async throws {
        let peer = MCPeerID(displayName: "Remote|fallback-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: [])
        }
        let batch = makeV1Batch(idSuffix: 2167)
        try await controller.acceptLocalBatch(batch)
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)

        await controller.resolveBootstrapCapabilityFallbackForTesting(peerID: peer)

        XCTAssertEqual(transport.batchRecipientLists, [[peer]])
        await controller.handleBootstrapCapabilityAnnouncementForTesting(from: peer)
        XCTAssertEqual(transport.sentMessageKinds.last, .bootstrapSnapshot)
    }

    func testMYR238ReceiverDiagnosticsCorrelatePartialCoverageWithStructuralConflictWithoutMutation() async throws {
        let peer = MCPeerID(displayName: "Mac|23800000-0000-0000-0000-000000000701")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let coveredID = UUID(uuidString: "23800000-0000-0000-0000-000000000702")!
        let uncoveredID = UUID(uuidString: "23800000-0000-0000-0000-000000000703")!
        let snapshotID = UUID(uuidString: "23800000-0000-0000-0000-000000000704")!
        let first = try makeBootstrapSnapshot(id: snapshotID, noteID: coveredID)
        let second = try makeBootstrapSnapshot(id: snapshotID, noteID: uncoveredID)
        let snapshot = SyncPeerBootstrapSnapshot(
            id: snapshotID, folders: [], notes: first.notes + second.notes
        )
        controller.applyBootstrapSnapshot = { _ in
            SyncPeerBootstrapApplyDisposition(
                coveredBatchIDs: [],
                coveredNoteIDs: [coveredID],
                insertedNoteIDs: [],
                presentationRefreshRequired: false
            )
        }
        var lifecycleQueries: [UUID] = []
        controller.bootstrapConflictLifecycleForReadOnlyDiagnostics = { noteID in
            lifecycleQueries.append(noteID)
            return .active
        }
        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)
        let priorQueue = controller.unsentBatchQueueSnapshot()
        let acknowledgementCount = transport.sentBootstrapAcknowledgements.count
        let diagnostics = controller.readOnlySyncDiagnostics
        let missingHash = SHA256.hash(data: Data(
            ("myram.mac.sync-diagnostics.v1:" + uncoveredID.uuidString).utf8
        )).prefix(16).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(diagnostics.contains("schema=myram.iphone.sync-diagnostics.v1"))
        XCTAssertTrue(diagnostics.contains("receiver_pending_bootstrap_peer_count=1"))
        XCTAssertTrue(diagnostics.contains("expected_notes:2,covered_notes:1,missing_notes:1"))
        XCTAssertTrue(diagnostics.contains("missing_note_hashes:" + missingHash))
        XCTAssertTrue(diagnostics.contains("note:" + missingHash + ",structural_conflict_lifecycle:active"))
        XCTAssertEqual(lifecycleQueries, [uncoveredID])
        XCTAssertFalse(diagnostics.contains(coveredID.uuidString))
        XCTAssertFalse(diagnostics.contains(uncoveredID.uuidString))
        XCTAssertFalse(diagnostics.contains(snapshotID.uuidString))
        XCTAssertFalse(diagnostics.contains("Authoritative"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot(), priorQueue)
        XCTAssertEqual(transport.sentBootstrapAcknowledgements.count, acknowledgementCount)

        enum ReadError: Error { case unavailable }
        controller.bootstrapConflictLifecycleForReadOnlyDiagnostics = { _ in
            throw ReadError.unavailable
        }
        let failedRead = controller.readOnlySyncDiagnostics
        XCTAssertTrue(failedRead.contains("structural_conflict_lifecycle:structural_record_read_error"))
        XCTAssertFalse(failedRead.contains("structural_conflict_lifecycle:active"))
        XCTAssertEqual(controller.unsentBatchQueueSnapshot(), priorQueue)
    }

    func testMYR238ReceiverDiagnosticsShowEightDurableUnsentBatchesWithoutRelease() async throws {
        let controller = try makeController(transport: CapabilityRecordingTransport())
        for suffix in 238_710...238_717 {
            try await controller.acceptLocalBatch(makeV1Batch(idSuffix: suffix))
        }
        let before = controller.unsentBatchQueueSnapshot()
        XCTAssertEqual(before.pendingBatches.count, 8)
        let diagnostics = controller.readOnlySyncDiagnostics
        XCTAssertTrue(diagnostics.contains("unsent_count=8"))
        XCTAssertTrue(diagnostics.contains("receiver_pending_bootstrap_peer_count=0"))
        XCTAssertEqual(diagnostics.components(separatedBy: "\nunsent[").count - 1, 8)
        for batch in before.pendingBatches {
            XCTAssertFalse(diagnostics.contains(batch.id.uuidString))
            XCTAssertFalse(diagnostics.contains(batch.originDeviceID.uuidString))
        }
        XCTAssertEqual(controller.unsentBatchQueueSnapshot(), before)
    }

    func testConflictResolutionReappliesBlockedBootstrapAndSendsUpdatedAcknowledgement() async throws {
        let peer = MCPeerID(displayName: "Remote|conflict-resolution-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let noteID = UUID(uuidString: "23300000-0000-0000-0000-0000000002A1")!
        let snapshot = try makeBootstrapSnapshot(id: UUID(), noteID: noteID)
        var conflictResolved = false
        controller.applyBootstrapSnapshot = { _ in
            SyncPeerBootstrapApplyDisposition(
                coveredBatchIDs: [],
                coveredNoteIDs: conflictResolved ? [noteID] : [],
                insertedNoteIDs: [],
                presentationRefreshRequired: false
            )
        }

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)

        XCTAssertEqual(transport.sentBootstrapAcknowledgements.count, 1)
        XCTAssertEqual(transport.sentBootstrapAcknowledgements[0].snapshotID, snapshot.id)
        XCTAssertEqual(transport.sentBootstrapAcknowledgements[0].coveredNoteIDs, [])

        conflictResolved = true
        await controller.resumeBootstrapAfterConflictResolution()

        XCTAssertEqual(transport.sentBootstrapAcknowledgements.count, 2)
        XCTAssertEqual(transport.sentBootstrapAcknowledgements[1].snapshotID, snapshot.id)
        XCTAssertEqual(transport.sentBootstrapAcknowledgements[1].coveredNoteIDs, [noteID])
    }

    func testBootstrapSnapshotSendFailureAutomaticallyRetriesSameSnapshot() async throws {
        let peer = MCPeerID(displayName: "Remote|retry-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        transport.failNextBootstrapSnapshotSend = true
        let controller = try makeController(transport: transport)
        let snapshot = SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: [])
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "retry-peer")
        controller.buildBootstrapSnapshot = { snapshot }
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            1_000_000,
            1_000_000_000,
            1_000_000_000
        ])

        await controller.beginBootstrapForTesting(to: peer)
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertGreaterThanOrEqual(transport.attemptedBootstrapSnapshots.count, 2)
        XCTAssertEqual(
            Set(transport.attemptedBootstrapSnapshots.map(\.id)),
            Set([snapshot.id])
        )
        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "retry-peer"))

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: []),
            from: peer
        )
        let attemptsAfterAck = transport.attemptedBootstrapSnapshots.count
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertEqual(transport.attemptedBootstrapSnapshots.count, attemptsAfterAck)
        XCTAssertTrue(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "retry-peer"))
    }

    func testBootstrapAckTimeoutRetransmitsSameSnapshotUntilAck() async throws {
        let peer = MCPeerID(displayName: "Remote|ack-timeout-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        let snapshot = SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: [])
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "ack-timeout-peer")
        controller.buildBootstrapSnapshot = { snapshot }
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            1_000_000,
            1_000_000_000,
            1_000_000_000
        ])

        await controller.beginBootstrapForTesting(to: peer)
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertGreaterThanOrEqual(transport.attemptedBootstrapSnapshots.count, 2)
        XCTAssertEqual(
            Set(transport.attemptedBootstrapSnapshots.map(\.id)),
            Set([snapshot.id])
        )
        XCTAssertTrue(transport.batchRecipientLists.isEmpty)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: []),
            from: peer
        )
        let attemptsAfterAck = transport.attemptedBootstrapSnapshots.count
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertEqual(transport.attemptedBootstrapSnapshots.count, attemptsAfterAck)
        XCTAssertTrue(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "ack-timeout-peer"))
    }

    func testBootstrapAckSendLossIsRecoveredByDuplicateSnapshot() async throws {
        let peer = MCPeerID(displayName: "Remote|ack-loss-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        transport.failNextBootstrapAcknowledgementSend = true
        let controller = try makeController(transport: transport)
        let snapshot = SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: [])
        var applyCount = 0
        var resumeCount = 0
        controller.applyBootstrapSnapshot = { _ in
            applyCount += 1
            return SyncPeerBootstrapApplyDisposition(
                coveredBatchIDs: [],
                insertedNoteIDs: [],
                presentationRefreshRequired: false
            )
        }
        controller.onResumeIncomingAfterBootstrap = {
            resumeCount += 1
        }

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)
        XCTAssertEqual(applyCount, 1)
        XCTAssertEqual(resumeCount, 0)
        XCTAssertTrue(transport.sentBootstrapAcknowledgements.isEmpty)

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)

        XCTAssertEqual(applyCount, 2)
        XCTAssertEqual(resumeCount, 1)
        XCTAssertEqual(transport.sentBootstrapAcknowledgements.map(\.snapshotID), [snapshot.id])
    }

    func testDisconnectCancelsPendingBootstrapRetry() async throws {
        let peer = MCPeerID(displayName: "Remote|disconnect-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        controller.buildBootstrapSnapshot = {
            SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: [])
        }
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "disconnect-peer")
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            20_000_000,
            1_000_000_000,
            1_000_000_000
        ])
        await controller.beginBootstrapForTesting(to: peer)
        XCTAssertTrue(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "disconnect-peer"))
        let attemptsBeforeDisconnect = transport.attemptedBootstrapSnapshots.count

        controller.handlePeerDisconnectForTesting(peerDeviceID: "disconnect-peer")
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "disconnect-peer"))
        XCTAssertFalse(controller.isOrdinarySyncReadyForTesting(peerDeviceID: "disconnect-peer"))
        XCTAssertEqual(transport.attemptedBootstrapSnapshots.count, attemptsBeforeDisconnect)
    }

    func testReceiveBootstrapOrdersApplyThenAcknowledgementThenResume() async throws {
        let peer = MCPeerID(displayName: "Remote|ordering-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [peer])
        let controller = try makeController(transport: transport)
        var events: [String] = []
        transport.onSendKind = { kind in
            if kind == .bootstrapAcknowledgement { events.append("ack") }
        }
        controller.applyBootstrapSnapshot = { _ in
            events.append("apply")
            return SyncPeerBootstrapApplyDisposition(
                coveredBatchIDs: [],
                insertedNoteIDs: [],
                presentationRefreshRequired: false
            )
        }
        controller.onResumeIncomingAfterBootstrap = { events.append("resume") }

        await controller.receiveBootstrapSnapshotForTesting(
            SyncPeerBootstrapSnapshot(id: UUID(), folders: [], notes: []),
            from: peer
        )

        XCTAssertEqual(events, ["apply", "ack", "resume"])
    }

    func testUnknownPeerDefaultsToV1Only() {
        let registry = SyncBatchPeerCapabilityRegistry()

        XCTAssertEqual(
            registry.effectiveCapability(forPeerDeviceID: "peer"),
            .v1Only
        )
        XCTAssertFalse(
            registry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testRetainedDiscoveryAndInvitationEvidenceRequiresCurrentSessionBinding() {
        var discoveryRegistry = SyncBatchPeerCapabilityRegistry()
        discoveryRegistry.recordDiscoveryValue(
            "1,2",
            forPeerDeviceID: "peer"
        )
        XCTAssertEqual(
            discoveryRegistry.effectiveCapability(
                forPeerDeviceID: "peer"
            ),
            .v1AndV2
        )
        XCTAssertFalse(
            discoveryRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
        discoveryRegistry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertTrue(
            discoveryRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )

        var invitationRegistry = SyncBatchPeerCapabilityRegistry()
        invitationRegistry.recordInvitationContext(
            Data("1,2".utf8),
            forPeerDeviceID: "peer"
        )
        XCTAssertEqual(
            invitationRegistry.effectiveCapability(
                forPeerDeviceID: "peer"
            ),
            .v1AndV2
        )
        XCTAssertFalse(
            invitationRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
        invitationRegistry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertTrue(
            invitationRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testMatchingAndContradictoryEvidenceIntersects() {
        var matchingRegistry = SyncBatchPeerCapabilityRegistry()
        matchingRegistry.recordDiscoveryValue(
            "1,2",
            forPeerDeviceID: "peer"
        )
        matchingRegistry.recordInvitationContext(
            Data("1,2".utf8),
            forPeerDeviceID: "peer"
        )
        XCTAssertEqual(
            matchingRegistry.effectiveCapability(
                forPeerDeviceID: "peer"
            ),
            .v1AndV2
        )
        XCTAssertFalse(
            matchingRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
        matchingRegistry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertTrue(
            matchingRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )

        var contradictoryRegistry = SyncBatchPeerCapabilityRegistry()
        contradictoryRegistry.recordDiscoveryValue(
            "1,2",
            forPeerDeviceID: "peer"
        )
        contradictoryRegistry.recordInvitationContext(
            Data("1".utf8),
            forPeerDeviceID: "peer"
        )
        contradictoryRegistry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertEqual(
            contradictoryRegistry.effectiveCapability(
                forPeerDeviceID: "peer"
            ),
            .v1Only
        )
        XCTAssertFalse(
            contradictoryRegistry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testEvidenceIsNeverUnioned() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordDiscoveryValue("1", forPeerDeviceID: "peer")
        registry.recordInvitationContext(
            Data("2".utf8),
            forPeerDeviceID: "peer"
        )
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")

        XCTAssertTrue(
            registry.effectiveCapability(
                forPeerDeviceID: "peer"
            ).schemas.isEmpty
        )
        XCTAssertFalse(
            registry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testMissingAndMalformedEvidenceNormalizeToV1() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordDiscoveryValue(nil, forPeerDeviceID: "missing")
        registry.recordInvitationContext(nil, forPeerDeviceID: "missing")
        registry.recordDiscoveryValue("1,", forPeerDeviceID: "malformed")
        registry.recordInvitationContext(
            Data([0xFF]),
            forPeerDeviceID: "malformed"
        )

        XCTAssertEqual(
            registry.effectiveCapability(
                forPeerDeviceID: "missing"
            ),
            .v1Only
        )
        XCTAssertEqual(
            registry.effectiveCapability(
                forPeerDeviceID: "malformed"
            ),
            .v1Only
        )
    }

    func testSessionClearingRetainsEvidenceAndReconnectRebindsSameStableDevice() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordDiscoveryValue(
            "1,2",
            forPeerDeviceID: "peer"
        )
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))

        registry.clearCurrentSessionEvidence(forPeerDeviceID: "peer")

        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1AndV2)
        XCTAssertNotNil(
            registry.evidence(
                from: .discoveryInformation,
                forPeerDeviceID: "peer"
            )
        )

        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))

        registry.recordDiscoveryValue("1", forPeerDeviceID: "peer")
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        registry.recordDiscoveryValue("1,2", forPeerDeviceID: "peer")
        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
    }

    func testDifferentStableDeviceCannotConsumeRetainedEvidence() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordDiscoveryValue("1,2", forPeerDeviceID: "peer-a")
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer-b")

        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer-b"))
        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer-b"), .v1Only)
        XCTAssertFalse(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer-a"))
    }

    func testBrowserLossPreservesRetainedAndBoundV2Capability() {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.recordDiscoveryValue("1,2", forPeerDeviceID: "peer")
        registry.recordBootstrapDiscoveryValue("1", forPeerDeviceID: "peer")
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")

        registry.clearDiscoveryEvidence(forPeerDeviceID: "peer")

        XCTAssertTrue(registry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: "peer"))
        XCTAssertEqual(registry.effectiveCapability(forPeerDeviceID: "peer"), .v1AndV2)
        XCTAssertFalse(registry.isBootstrapCapabilityResolved(forPeerDeviceID: "peer"))
    }

    func testDecodedTrafficDoesNotUpgradeRegistry() throws {
        var registry = SyncBatchPeerCapabilityRegistry()
        registry.bindCurrentSessionV2Support(forPeerDeviceID: "peer")
        _ = try SyncBatchPeerCapabilityCodec.decode("1,2")

        XCTAssertEqual(
            registry.effectiveCapability(forPeerDeviceID: "peer"),
            .v1Only
        )
        XCTAssertFalse(
            registry.hasExplicitCurrentSessionV2Support(
                forPeerDeviceID: "peer"
            )
        )
    }

    func testControllerAdvertisesAndInvitesWithCanonicalV1AndV2Context() async throws {
        let transport = CapabilityRecordingTransport()
        let controller = try makeController(transport: transport)
        let peerID = MCPeerID(displayName: "Remote|capability-peer")

        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.contains { $0.peerID == peerID } }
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

        controller.invite(MyRAMDiscoveredPeer(
            peerID: peerID,
            deviceID: "capability-peer",
            displayName: "Remote",
            isTrusted: false
        ))

        XCTAssertEqual(transport.invitedPeerIDs, [peerID])
        XCTAssertEqual(transport.invitationContexts, [Data("1,2".utf8)])
    }

    func testControllerReconnectRebindsWithoutRediscoveryAndUpdatesRevokeImmediately() async throws {
        let localPeerID = MCPeerID(displayName: "Local|local-device")
        let remotePeerID = MCPeerID(displayName: "Remote|capability-peer")
        let transport = CapabilityRecordingTransport(connectedPeers: [remotePeerID])
        let controller = try makeController(transport: transport)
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

        controller.browser(
            browser,
            foundPeer: remotePeerID,
            withDiscoveryInfo: [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2"
            ]
        )
        await Task.yield()
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.session(controller.retainedSessionForInvitationTests, peer: remotePeerID, didChange: .connected)
        await Task.yield()
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.advertiser(
            advertiser,
            didReceiveInvitationFromPeer: remotePeerID,
            withContext: Data("1".utf8),
            invitationHandler: { _, _ in }
        )
        await Task.yield()
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.advertiser(
            advertiser,
            didReceiveInvitationFromPeer: remotePeerID,
            withContext: Data("1,2".utf8),
            invitationHandler: { _, _ in }
        )
        await Task.yield()
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.session(controller.retainedSessionForInvitationTests, peer: remotePeerID, didChange: .notConnected)
        await Task.yield()
        XCTAssertFalse(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
        XCTAssertEqual(
            controller.effectivePeerCapability(forPeerDeviceID: "capability-peer"),
            .v1AndV2
        )

        controller.session(controller.retainedSessionForInvitationTests, peer: remotePeerID, didChange: .connected)
        await Task.yield()
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))

        controller.browser(browser, lostPeer: remotePeerID)
        await Task.yield()
        XCTAssertTrue(controller.hasExplicitPeerV2Support(forPeerDeviceID: "capability-peer"))
    }

    func testControllerBroadcastsV1BatchToEveryConnectedEntry() async throws {
        let firstPeer = MCPeerID(displayName: "First|first-device")
        let secondPeer = MCPeerID(displayName: "Second|second-device")
        let transport = CapabilityRecordingTransport(
            connectedPeers: [firstPeer, secondPeer]
        )
        let controller = try makeController(transport: transport)
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "first-device")
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "second-device")
        let batch = makeV1Batch(idSuffix: 1)

        try await controller.acceptLocalBatch(batch)

        XCTAssertEqual(transport.batchRecipientLists, [[firstPeer, secondPeer]])
    }

    func testExplicitV2NegotiationAdmitsInboundV2WhenProductionActivated() async throws {
        let remotePeerID = MCPeerID(displayName: "Remote|capability-peer")
        let transport = CapabilityRecordingTransport(
            connectedPeers: [remotePeerID]
        )
        let controller = try makeController(transport: transport)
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
        let batch = try makeAnchoredInsertBatchForTest()
        var durableCaptureCount = 0
        var callbackCount = 0
        controller.onDurablyCaptureIncomingBatch = { _ in
            durableCaptureCount += 1
            return true
        }
        controller.onBatchReceived = { _ in
            callbackCount += 1
            return .acknowledgementPermitted
        }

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
        XCTAssertTrue(
            controller.hasExplicitPeerV2Support(
                forPeerDeviceID: "capability-peer"
            )
        )

        let previousConnectionEvent = controller.lastConnectionEvent
        let data = try MultipeerSyncMessageCoding.encode(
            kind: .batchSync,
            payload: SyncBatchEnvelopeCodec.encode(batch: batch)
        )
        controller.session(session, didReceive: data, fromPeer: remotePeerID)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(durableCaptureCount, 1)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertEqual(
            transport.sentBatchAcknowledgements.map(\.batchID),
            [batch.id]
        )
        XCTAssertTrue(controller.unsentBatchQueueSnapshot().pendingBatches.isEmpty)
        XCTAssertEqual(controller.lastSyncAt, batch.createdAt)
        XCTAssertNotEqual(controller.lastConnectionEvent, previousConnectionEvent)
    }

    private func makeController(
        transport: CapabilityRecordingTransport
    ) throws -> MyRAMSyncController {
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            pendingChangesFileURL: temporaryQueueFileURL(),
            startsNetworking: false,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        return controller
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

    private func makeBootstrapSnapshot(id: UUID, noteID: UUID, body: String = "") throws -> SyncPeerBootstrapSnapshot {
        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
            noteID: noteID,
            body: body
        )
        let record = prepared.makeRevisionZeroRecord()
        let timestamp = Date(timeIntervalSince1970: 2_160)
        return SyncPeerBootstrapSnapshot(
            id: id,
            folders: [],
            notes: [
                SyncPeerBootstrapNoteSnapshot(
                    id: noteID,
                    title: "Authoritative",
                    body: body,
                    isPinned: false,
                    createdAt: timestamp,
                    modifiedAt: timestamp,
                    deletedAt: nil,
                    folderID: nil,
                    formatVersion: record.formatVersion,
                    revision: record.revision,
                    visibleUTF16Count: record.visibleUTF16Count,
                    tombstonedUTF16Count: record.tombstonedUTF16Count,
                    payloadByteCount: record.payloadByteCount,
                    statePayloadData: record.statePayloadData,
                    markFormatVersion: record.markFormatVersion,
                    markRevision: record.markRevision,
                    markStatePayloadData: record.markStatePayloadData
                )
            ]
        )
    }

    private func temporaryQueueFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("sync-queue.json")
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            await Task.yield()
        }
    }
}

private final class CapabilityRecordingTransport: MyRAMSyncTransporting {
    var connectedPeerValues: [MCPeerID]
    private(set) var invitedPeerIDs: [MCPeerID] = []
    private(set) var invitationContexts: [Data] = []
    private(set) var batchRecipientLists: [[MCPeerID]] = []
    private(set) var sentBatchAcknowledgements: [SyncBatchAcknowledgement] = []
    private(set) var attemptedBootstrapSnapshots: [SyncPeerBootstrapSnapshot] = []
    private(set) var sentBootstrapSnapshots: [SyncPeerBootstrapSnapshot] = []
    private(set) var sentBootstrapAcknowledgements: [SyncPeerBootstrapAcknowledgement] = []
    private(set) var sentMessageKinds: [MultipeerSyncMessageKind] = []
    private(set) var attemptedBatchIDs: [SyncBatchID] = []
    private(set) var sentBatchIDs: [SyncBatchID] = []
    var onSendKind: ((MultipeerSyncMessageKind) -> Void)?
    var failNextBatchID: SyncBatchID?
    var failNextBootstrapSnapshotSend = false
    var failNextBootstrapAcknowledgementSend = false

    init(connectedPeers: [MCPeerID] = []) {
        connectedPeerValues = connectedPeers
    }

    func invite(
        _ peerID: MCPeerID,
        context: Data,
        timeout: TimeInterval
    ) {
        invitedPeerIDs.append(peerID)
        invitationContexts.append(context)
    }

    func connectedPeers() async -> [MCPeerID] {
        connectedPeerValues
    }

    func hasConnectedPeer(_ peerID: MCPeerID) -> Bool {
        connectedPeerValues.contains(peerID)
    }

    var currentConnectedPeers: [MCPeerID] { connectedPeerValues }

    func send(
        _ data: Data,
        toPeers peers: [MCPeerID],
        mode: MCSessionSendDataMode
    ) async throws {
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
        if message.kind == .batchSync {
            let batch = try SyncBatchEnvelopeCodec.decode(message.payload).batch
            attemptedBatchIDs.append(batch.id)
            if failNextBatchID == batch.id {
                failNextBatchID = nil
                throw CapabilityRecordingTransportError.injected
            }
            sentBatchIDs.append(batch.id)
        }
        if message.kind == .bootstrapSnapshot {
            attemptedBootstrapSnapshots.append(
                try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)
            )
            if failNextBootstrapSnapshotSend {
                failNextBootstrapSnapshotSend = false
                throw CapabilityRecordingTransportError.injected
            }
        }
        if message.kind == .bootstrapAcknowledgement,
           failNextBootstrapAcknowledgementSend {
            failNextBootstrapAcknowledgementSend = false
            throw CapabilityRecordingTransportError.injected
        }
        sentMessageKinds.append(message.kind)
        onSendKind?(message.kind)
        switch message.kind {
        case .batchSync:
            batchRecipientLists.append(peers)
        case .batchAcknowledgement:
            sentBatchAcknowledgements.append(
                try JSONDecoder().decode(
                    SyncBatchAcknowledgement.self,
                    from: message.payload
                )
            )
        case .bootstrapSnapshot, .protectedBootstrapSnapshot:
            sentBootstrapSnapshots.append(
                try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)
            )
        case .bootstrapAcknowledgement, .protectedBootstrapAcknowledgement:
            sentBootstrapAcknowledgements.append(
                try JSONDecoder().decode(
                    SyncPeerBootstrapAcknowledgement.self,
                    from: message.payload
                )
            )
        case .legacySyncEnvelope, .bootstrapCapability, .pinnedTextTransfer, .pinnedTextTransferAcknowledgement:
            break
        }
    }
}

private enum CapabilityRecordingTransportError: Error {
    case injected
}
