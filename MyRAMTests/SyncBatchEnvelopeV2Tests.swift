import AnchoredSequenceCore
import Foundation
@preconcurrency import MultipeerConnectivity
import XCTest
@testable import MyRAM

final class SyncBatchEnvelopeV2Tests: XCTestCase {
    private let noteID = UUID(uuidString: "17400000-0000-0000-0000-000000000003")!
    private let deviceID = UUID(uuidString: "17400000-0000-0000-0000-000000000002")!
    private let leftAnchorOperationID = SyncOperationID(
        deviceID: UUID(uuidString: "17400000-0000-0000-0000-000000000004")!,
        localCounter: 4
    )
    private let rightAnchorOperationID = SyncOperationID(
        deviceID: UUID(uuidString: "17400000-0000-0000-0000-000000000005")!,
        localCounter: 5
    )

    func testSchemaIsDerivedFromBodyRepresentation() throws {
        XCTAssertEqual(try roundTrip(metadataBatch()).schemaVersion, .v1)
        XCTAssertEqual(try roundTrip(legacyBatch()).schemaVersion, .v1)

        let anchored = try roundTrip(anchoredBatch())
        XCTAssertEqual(anchored.schemaVersion, .v2)
        XCTAssertEqual(anchored.batch.bodyOperationRepresentation, .anchored)
        XCTAssertTrue(anchored.batch.changes.contains {
            if case .noteTitleChanged = $0 { return true }
            return false
        })
    }

    func testMixedRepresentationIsRejectedBeforeEnvelopeCreation() throws {
        let mixed = try mixedBatch()

        XCTAssertThrowsError(try SyncBatchEnvelopeCodec.encode(batch: mixed)) {
            XCTAssertEqual(
                $0 as? SyncBatchEnvelopeError,
                .mixedBodyOperationRepresentations
            )
        }
    }

    func testCraftedSchemaRepresentationMismatchesAreRejected() throws {
        let anchoredAsV1 = try replacingSchema(
            with: 1,
            in: SyncBatchEnvelopeCodec.encode(batch: anchoredBatch())
        )
        assertEnvelopeError(
            .representationMismatch(schema: .v1, representation: .anchoredV2),
            decoding: anchoredAsV1
        )

        let legacyAsV2 = try replacingSchema(
            with: 2,
            in: SyncBatchEnvelopeCodec.encode(batch: legacyBatch())
        )
        assertEnvelopeError(
            .representationMismatch(schema: .v2, representation: .v1Compatible),
            decoding: legacyAsV2
        )

        let metadataAsV2 = try replacingSchema(
            with: 2,
            in: SyncBatchEnvelopeCodec.encode(batch: metadataBatch())
        )
        assertEnvelopeError(
            .representationMismatch(schema: .v2, representation: .v1Compatible),
            decoding: metadataAsV2
        )

        assertEnvelopeError(
            .mixedBodyOperationRepresentations,
            decoding: try craftedMixedV2Data()
        )
    }

    func testUnsupportedIntegerVersionsFailBeforeNestedBatchDecode() {
        for version in [0, -1, 4] {
            let data = Data(
                "{\"schemaVersion\":\(version),\"batch\":\"malformed\"}".utf8
            )
            assertEnvelopeError(
                .unsupportedSchemaVersion(version),
                decoding: data
            )
        }
    }

    func testMalformedVersionsRemainDecodingErrors() {
        let cases = [
            #"{"batch":"malformed"}"#,
            #"{"schemaVersion":null,"batch":"malformed"}"#,
            #"{"schemaVersion":"2","batch":"malformed"}"#,
            #"{"schemaVersion":1.5,"batch":"malformed"}"#,
            #"{"schemaVersion":9223372036854775808,"batch":"malformed"}"#
        ]

        for fixture in cases {
            XCTAssertThrowsError(
                try SyncBatchEnvelopeCodec.decode(Data(fixture.utf8))
            ) {
                XCTAssertTrue($0 is DecodingError, "Unexpected error: \($0)")
            }
        }
    }

    func testV1EncodingRemainsStructurallyCompatibleAndBidirectional() throws {
        let batch = legacyBatch()
        let current = try SyncBatchEnvelopeCodec.encode(batch: batch)
        let legacy = try JSONEncoder().encode(
            LegacyV1Envelope(schemaVersion: 1, batch: batch)
        )

        XCTAssertEqual(try jsonObject(current), try jsonObject(legacy))
        XCTAssertEqual(
            try JSONDecoder().decode(LegacyV1Envelope.self, from: current).batch,
            batch
        )
        XCTAssertEqual(try SyncBatchEnvelopeCodec.decode(legacy).batch, batch)
    }

    func testV2EncodingIsCanonicalAndMatchesFrozenFixture() throws {
        let first = try SyncBatchEnvelopeCodec.encode(batch: anchoredBatch())
        let second = try SyncBatchEnvelopeCodec.encode(batch: anchoredBatch())
        let decoded = try SyncBatchEnvelopeCodec.decode(first)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first, Data(Self.frozenV2JSON.utf8))
        XCTAssertEqual(decoded.schemaVersion, .v2)
        guard let firstChange = decoded.batch.changes.first,
              case .noteBodyTextInsertedAnchored(let inserted) = firstChange else {
            return XCTFail("Expected anchored insertion fixture")
        }
        XCTAssertEqual(inserted.payload.anchor.kind, .between)
        XCTAssertEqual(
            inserted.payload.anchor.leftElementID,
            try SyncTextElementID(
                operationID: leftAnchorOperationID,
                elementOffset: 0
            )
        )
        XCTAssertEqual(
            inserted.payload.anchor.rightElementID,
            try SyncTextElementID(
                operationID: rightAnchorOperationID,
                elementOffset: 0
            )
        )
    }

    func testV3EncodingIsCanonicalMarkOnlyAndRejectsSchemaDowngrade() throws {
        let batch = try structuralMarkBatch()
        let first = try SyncBatchEnvelopeCodec.encode(batch: batch)
        let second = try SyncBatchEnvelopeCodec.encode(batch: batch)
        let decoded = try SyncBatchEnvelopeCodec.decode(first)

        XCTAssertEqual(first, second)
        XCTAssertEqual(decoded.schemaVersion, .v3)
        XCTAssertEqual(
            SyncBatchDeliveryPartitionPlanner.classification(
                of: decoded.batch.changes
            ),
            .structuralMarkV3
        )
        XCTAssertEqual(decoded.batch, batch)

        let downgraded = try replacingSchema(with: 2, in: first)
        assertEnvelopeError(
            .representationMismatch(
                schema: .v2,
                representation: .structuralMarkV3
            ),
            decoding: downgraded
        )
    }

    func testOuterV1CarriesInnerV2ThroughActivatedProductionTransport() throws {
        let batch = try anchoredBatch()
        let innerV2 = try SyncBatchEnvelopeCodec.encode(batch: batch)
        let outerV1 = try MultipeerSyncMessageCoding.encode(
            kind: .batchSync,
            payload: innerV2
        )
        let decodedOuter = try MultipeerSyncMessageCoding.decodeMessage(from: outerV1)

        XCTAssertEqual(decodedOuter.kind.rawValue, "myram.batchSync.v1")
        XCTAssertEqual(decodedOuter.schemaVersion, 1)
        XCTAssertEqual(
            try MultipeerSyncMessageCoding.decodeBatchPayload(decodedOuter.payload)
                .schemaVersion,
            .v2
        )

        XCTAssertNoThrow(try MultipeerSyncMessageCoding.encodeBatch(batch))
        XCTAssertTrue(SyncBatchAnchoredPayloadCapability.isEnabled)
    }

    func testPreMYR174PeerRejectsInnerV2BeforeDownstreamEffect() throws {
        let innerV2 = try SyncBatchEnvelopeCodec.encode(batch: anchoredBatch())
        let outerV1 = try MultipeerSyncMessageCoding.encode(
            kind: .batchSync,
            payload: innerV2
        )
        let decodedOuter = try JSONDecoder().decode(
            PreMYR174OuterEnvelope.self,
            from: outerV1
        )
        let decodedInner = try JSONDecoder().decode(
            PreMYR174InnerEnvelope.self,
            from: decodedOuter.payload
        )
        var downstreamCount = 0

        XCTAssertEqual(decodedOuter.kind, .batchSync)
        XCTAssertEqual(decodedOuter.schemaVersion, 1)
        XCTAssertEqual(decodedInner.schemaVersion, 2)
        XCTAssertEqual(decodedInner.batch, try anchoredBatch())
        XCTAssertFalse(try preMYR174Admit(outerV1) { downstreamCount += 1 })
        XCTAssertEqual(downstreamCount, 0)
    }

    private func structuralMarkBatch() throws -> SyncBatch {
        let operation = try SyncTextMarkOperation(
            operationID: SyncOperationID(
                deviceID: deviceID,
                localCounter: 227
            ),
            logicalClock: 1,
            key: .bold,
            assignment: .enabled,
            startAnchor: .empty,
            endAnchor: .empty
        )
        return SyncBatch(
            id: UUID(uuidString: "17400000-0000-0000-0000-000000000227")!,
            originDeviceID: deviceID,
            createdAt: Date(timeIntervalSinceReferenceDate: 227),
            batchSequence: 8,
            changes: [
                .noteStructuralMarksChanged(
                    SyncBatchNoteStructuralMarksChangedChange(
                        noteID: noteID,
                        operations: [operation],
                        modifiedAt: Date(timeIntervalSinceReferenceDate: 228)
                    )
                )
            ]
        )
    }

    private static let frozenV2JSON = #"{"batch":{"batchSequence":7,"changes":[{"noteBodyTextInsertedAnchored":{"_0":{"baseContentHash":"096d92ee9c796a7c2419a6ff814b2c0322f13c2eae282894002f99e433ec5641","modifiedAt":-978306199,"noteID":"17400000-0000-0000-0000-000000000003","payload":{"anchor":{"kind":"between","leftElementID":{"elementOffset":0,"operationID":{"deviceID":"17400000-0000-0000-0000-000000000004","localCounter":4}},"rightElementID":{"elementOffset":0,"operationID":{"deviceID":"17400000-0000-0000-0000-000000000005","localCounter":5}}},"formatVersion":1,"operationID":{"deviceID":"17400000-0000-0000-0000-000000000002","localCounter":9}},"text":"A","utf16Offset":1}}},{"noteTitleChanged":{"_0":{"modifiedAt":-978306198,"noteID":"17400000-0000-0000-0000-000000000003","title":"Title"}}}],"createdAt":-978306200,"id":"17400000-0000-0000-0000-000000000001","originDeviceID":"17400000-0000-0000-0000-000000000002"},"schemaVersion":2}"#

    private struct LegacyV1Envelope: Codable {
        let schemaVersion: Int
        let batch: SyncBatch
    }

    private struct PreMYR174OuterEnvelope: Decodable {
        let kind: MultipeerSyncMessageKind
        let schemaVersion: Int
        let payload: Data
    }

    private struct PreMYR174InnerEnvelope: Decodable {
        let schemaVersion: Int
        let batch: SyncBatch
    }

    private func preMYR174Admit(
        _ data: Data,
        downstream: () -> Void
    ) throws -> Bool {
        let outer = try JSONDecoder().decode(PreMYR174OuterEnvelope.self, from: data)
        guard outer.kind == .batchSync, outer.schemaVersion <= 1 else {
            return false
        }
        let inner = try JSONDecoder().decode(
            PreMYR174InnerEnvelope.self,
            from: outer.payload
        )
        guard inner.schemaVersion <= 1 else {
            return false
        }
        downstream()
        return true
    }

    private func roundTrip(_ batch: SyncBatch) throws -> SyncBatchEnvelope {
        try SyncBatchEnvelopeCodec.decode(
            SyncBatchEnvelopeCodec.encode(batch: batch)
        )
    }

    private func metadataBatch() -> SyncBatch {
        batch(changes: [
            .noteTitleChanged(.init(
                noteID: noteID,
                title: "Title",
                modifiedAt: Date(timeIntervalSince1970: 1_002)
            ))
        ])
    }

    private func legacyBatch() -> SyncBatch {
        batch(changes: [
            .noteBodyTextInserted(.init(
                noteID: noteID,
                utf16Offset: 0,
                text: "A",
                modifiedAt: Date(timeIntervalSince1970: 1_001)
            ))
        ])
    }

    private func anchoredBatch() throws -> SyncBatch {
        let state = try anchoredFixtureState()
        let anchored = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: 1,
            text: "A",
            modifiedAt: Date(timeIntervalSince1970: 1_001),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: state.visibleText),
            operationID: SyncOperationID(deviceID: deviceID, localCounter: 9),
            state: state
        )
        return batch(changes: [
            anchored,
            .noteTitleChanged(.init(
                noteID: noteID,
                title: "Title",
                modifiedAt: Date(timeIntervalSince1970: 1_002)
            ))
        ])
    }

    private func anchoredFixtureState() throws -> SyncTextSequenceState {
        let leftElementID = try SyncTextElementID(
            operationID: leftAnchorOperationID,
            elementOffset: 0
        )
        return try SyncTextSequenceState(
            runs: [
                try SyncTextSequenceRun(
                    operationID: leftAnchorOperationID,
                    origin: SyncTextInsertionOrigin(
                        leftElementID: nil,
                        rightElementID: nil
                    ),
                    text: "L"
                ),
                try SyncTextSequenceRun(
                    operationID: rightAnchorOperationID,
                    origin: SyncTextInsertionOrigin(
                        leftElementID: leftElementID,
                        rightElementID: nil
                    ),
                    text: "R"
                )
            ],
            fragments: [
                try SyncTextSequenceFragment(
                    operationID: leftAnchorOperationID,
                    startOffset: 0,
                    utf16Length: 1,
                    visibility: .visible
                ),
                try SyncTextSequenceFragment(
                    operationID: rightAnchorOperationID,
                    startOffset: 0,
                    utf16Length: 1,
                    visibility: .visible
                )
            ]
        )
    }

    private func mixedBatch() throws -> SyncBatch {
        batch(changes: [legacyBatch().changes[0], try anchoredBatch().changes[0]])
    }

    private func batch(changes: [SyncBatchChange]) -> SyncBatch {
        SyncBatch(
            id: UUID(uuidString: "17400000-0000-0000-0000-000000000001")!,
            originDeviceID: deviceID,
            createdAt: Date(timeIntervalSince1970: 1_000),
            batchSequence: 7,
            changes: changes
        )
    }

    private func replacingSchema(with schema: Int, in data: Data) throws -> Data {
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object["schemaVersion"] = schema
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func craftedMixedV2Data() throws -> Data {
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: SyncBatchEnvelopeCodec.encode(batch: anchoredBatch())
            ) as? [String: Any]
        )
        var batchObject = try XCTUnwrap(object["batch"] as? [String: Any])
        var changes = try XCTUnwrap(batchObject["changes"] as? [Any])
        changes.append(
            try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(legacyBatch().changes[0])
            )
        )
        batchObject["changes"] = changes
        object["batch"] = batchObject
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func assertEnvelopeError(
        _ expected: SyncBatchEnvelopeError,
        decoding data: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try SyncBatchEnvelopeCodec.decode(data),
            file: file,
            line: line
        ) {
            XCTAssertEqual($0 as? SyncBatchEnvelopeError, expected, file: file, line: line)
        }
    }

    private func jsonObject(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? NSDictionary
        )
    }
}

final class MyRAMSyncBenchmarkRecorderTests: XCTestCase {
    func testBenchmarkConfigurationIsExplicitAndDefaultOff() {
        XCTAssertFalse(MyRAMSyncBenchmarkConfiguration.isEnabled(environment: [:]))
        XCTAssertFalse(MyRAMSyncBenchmarkConfiguration.isEnabled(environment: [
            MyRAMSyncBenchmarkConfiguration.loggingEnvironmentKey: "0"
        ]))
        for enabledValue in ["1", "true", "TRUE", "yes", "on"] {
            XCTAssertTrue(MyRAMSyncBenchmarkConfiguration.isEnabled(environment: [
                MyRAMSyncBenchmarkConfiguration.loggingEnvironmentKey: enabledValue
            ]))
        }
    }

    func testDisabledRecorderDoesNotCreateArtifact() {
        let directory = temporaryDirectory()
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: false,
            platform: .iOS,
            deviceID: "device-a",
            outputDirectoryURL: directory
        )

        recorder.record(.sessionStarted)
        recorder.flushForTesting()

        XCTAssertNil(recorder.artifactURL)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [], [])
    }

    func testEnabledRecorderWritesStructuredJSONLWithoutUserTextFields() throws {
        let directory = temporaryDirectory()
        let sessionID = UUID(uuidString: "21800000-0000-0000-0000-000000000001")!
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "device-a",
            runID: "live-convergence-01",
            sessionID: sessionID,
            outputDirectoryURL: directory
        )

        recorder.record(
            .batchQueued,
            batchID: "batch-1",
            peerDeviceID: "device-b",
            queueName: "ios-unsent-batch-queue.json",
            queueDepth: 3,
            itemCount: 1,
            outcome: "durable"
        )
        recorder.flushForTesting()

        let artifactURL = try XCTUnwrap(recorder.artifactURL)
        let rawData = try Data(contentsOf: artifactURL)
        let lines = rawData.split(separator: 0x0A)
        XCTAssertEqual(lines.count, 1)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let event = try decoder.decode(MyRAMSyncBenchmarkEvent.self, from: Data(lines[0]))
        XCTAssertEqual(event.sessionID, sessionID)
        XCTAssertEqual(event.runID, "live-convergence-01")
        XCTAssertEqual(event.platform, .iOS)
        XCTAssertEqual(event.deviceID, "device-a")
        XCTAssertEqual(event.eventType, .batchQueued)
        XCTAssertEqual(event.batchID, "batch-1")
        XCTAssertEqual(event.peerDeviceID, "device-b")
        XCTAssertEqual(event.queueDepth, 3)
        XCTAssertGreaterThan(event.monotonicNanoseconds, 0)

        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any]
        )
        XCTAssertNil(json["title"])
        XCTAssertNil(json["body"])
        XCTAssertNil(json["content"])
        XCTAssertNil(json["text"])
    }

    func testRecordersUseDistinctSessionArtifacts() throws {
        let directory = temporaryDirectory()
        let first = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "device-a",
            outputDirectoryURL: directory
        )
        let second = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "device-a",
            outputDirectoryURL: directory
        )

        first.record(.sessionStarted)
        second.record(.sessionStarted)
        first.flushForTesting()
        second.flushForTesting()

        XCTAssertNotEqual(first.sessionID, second.sessionID)
        XCTAssertNotEqual(first.artifactURL, second.artifactURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(first.artifactURL).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(second.artifactURL).path))
    }

    func testTelemetryWriteFailureDoesNotEscapeIntoSyncCaller() throws {
        let root = temporaryDirectory()
        let blockingFile = root.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "device-a",
            outputDirectoryURL: blockingFile
        )

        recorder.record(.batchQueued, batchID: "batch-1", queueDepth: 1)
        recorder.flushForTesting()

        XCTAssertTrue(FileManager.default.fileExists(atPath: blockingFile.path))
    }

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-218-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }
}

@MainActor
final class MyRAMSyncBenchmarkProductionTelemetryTests: XCTestCase {
    func testControllerRecordsConnectionSendAcknowledgementAndDequeueLifecycle() async throws {
        let directory = try benchmarkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "local-ios",
            runID: "production-seam",
            outputDirectoryURL: directory
        )
        MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(recorder)
        defer { MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(nil) }

        let peer = MCPeerID(displayName: "Remote|telemetry-peer")
        let transport = BenchmarkRecordingTransport(connectedPeers: [peer])
        let queueURL = directory.appendingPathComponent("unsent.json")
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: queueURL,
            pendingChangesFileURL: directory.appendingPathComponent("legacy.json"),
            startsNetworking: false,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "telemetry-peer")
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "Local|local-ios"),
            securityIdentity: nil,
            encryptionPreference: .required
        )
        controller.session(controller.retainedSessionForInvitationTests, peer: peer, didChange: .connecting)

        let batch = makeBatch(idSuffix: 2181)
        try await controller.acceptLocalBatch(batch)
        let acknowledgementData = try MultipeerSyncMessageCoding.encode(
            kind: .batchAcknowledgement,
            payload: JSONEncoder().encode(SyncBatchAcknowledgement(batchID: batch.id))
        )
        controller.session(dummySession, didReceive: acknowledgementData, fromPeer: peer)
        await waitUntil { controller.unsentBatchQueueSnapshot().pendingBatches.isEmpty }

        let events = try events(from: recorder)
        let batchID = String(describing: batch.id)
        XCTAssertTrue(events.contains {
            $0.eventType == .peerConnectionState &&
            $0.peerDeviceID == "telemetry-peer" &&
            $0.outcome == "connecting"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchSendStarted &&
            $0.batchID == batchID &&
            $0.peerDeviceID == "telemetry-peer"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchSendSucceeded &&
            $0.batchID == batchID &&
            $0.peerDeviceID == "telemetry-peer" &&
            $0.outcome == "awaitingAcknowledgement"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchAcknowledgementReceived &&
            $0.batchID == batchID &&
            $0.peerDeviceID == "telemetry-peer"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchDequeued && $0.batchID == batchID
        })
    }

    func testControllerRecordsInboundCaptureConvergenceAndAcknowledgement() async throws {
        let directory = try benchmarkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "local-ios",
            outputDirectoryURL: directory
        )
        MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(recorder)
        defer { MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(nil) }

        let peer = MCPeerID(displayName: "Remote|inbound-peer")
        let transport = BenchmarkRecordingTransport(connectedPeers: [peer])
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: directory.appendingPathComponent("unsent-inbound.json"),
            pendingChangesFileURL: directory.appendingPathComponent("legacy-inbound.json"),
            startsNetworking: false,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        controller.onDurablyCaptureIncomingBatch = { _ in true }
        controller.onBatchReceived = { _ in .acknowledgementPermitted }
        let batch = makeBatch(idSuffix: 2182)
        let data = try MultipeerSyncMessageCoding.encodeBatch(batch)
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "Local|local-ios"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(dummySession, didReceive: data, fromPeer: peer)
        let batchID = String(describing: batch.id)
        await waitUntil {
            guard let recordedEvents = try? self.events(from: recorder) else { return false }
            return recordedEvents.contains {
                $0.eventType == .batchAcknowledgementSent &&
                $0.batchID == batchID &&
                $0.peerDeviceID == "inbound-peer"
            }
        }

        let events = try events(from: recorder)
        XCTAssertTrue(events.contains {
            $0.eventType == .batchReceived &&
            $0.batchID == batchID &&
            $0.peerDeviceID == "inbound-peer"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchCaptureCompleted &&
            $0.batchID == batchID &&
            $0.outcome == "captured"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchConvergenceCompleted &&
            $0.batchID == batchID &&
            $0.outcome == "acknowledgementPermitted"
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchAcknowledgementSent &&
            $0.batchID == batchID &&
            $0.peerDeviceID == "inbound-peer"
        })
    }

    func testControllerDefersPermittedAcknowledgementUntilPeerReconnects() async throws {
        let directory = try benchmarkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "local-ios",
            outputDirectoryURL: directory
        )
        MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(recorder)
        defer { MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(nil) }

        let peer = MCPeerID(displayName: "Remote|ack-reconnect-peer")
        let transport = BenchmarkRecordingTransport(connectedPeers: [])
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: directory.appendingPathComponent("unsent-ack-reconnect.json"),
            pendingChangesFileURL: directory.appendingPathComponent("legacy-ack-reconnect.json"),
            startsNetworking: false,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        controller.onDurablyCaptureIncomingBatch = { _ in true }
        controller.onBatchReceived = { _ in .acknowledgementPermitted }
        let batch = makeBatch(idSuffix: 2301)
        let data = try MultipeerSyncMessageCoding.encodeBatch(batch)
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "Local|local-ios"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(dummySession, didReceive: data, fromPeer: peer)
        let batchID = String(describing: batch.id)
        await waitUntil {
            guard let recordedEvents = try? self.events(from: recorder) else { return false }
            return recordedEvents.contains {
                $0.eventType == .batchAcknowledgementDeferred &&
                $0.batchID == batchID &&
                $0.peerDeviceID == "ack-reconnect-peer" &&
                $0.outcome == "peerNotConnected"
            }
        }
        XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
        XCTAssertFalse(try events(from: recorder).contains {
            $0.eventType == .batchAcknowledgementSendFailed && $0.batchID == batchID
        })

        transport.connectedPeers = [peer]
        controller.session(controller.retainedSessionForInvitationTests, peer: peer, didChange: .connected)
        await waitUntil { transport.sentBatchAcknowledgements.count == 1 }
        await waitUntil {
            guard let recordedEvents = try? self.events(from: recorder) else { return false }
            return recordedEvents.contains {
                $0.eventType == .batchAcknowledgementSent &&
                $0.batchID == batchID &&
                $0.peerDeviceID == "ack-reconnect-peer"
            }
        }

        XCTAssertEqual(
            transport.sentBatchAcknowledgements,
            [SyncBatchAcknowledgement(batchID: batch.id)]
        )
        let finalEvents = try events(from: recorder)
        XCTAssertTrue(finalEvents.contains {
            $0.eventType == .batchAcknowledgementSent &&
            $0.batchID == batchID &&
            $0.peerDeviceID == "ack-reconnect-peer"
        })
        XCTAssertFalse(finalEvents.contains {
            $0.eventType == .batchAcknowledgementSendFailed && $0.batchID == batchID
        })
    }

    func testControllerRecordsTransportFailureWithoutSuccess() async throws {
        let directory = try benchmarkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "local-ios",
            outputDirectoryURL: directory
        )
        MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(recorder)
        defer { MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(nil) }

        let peer = MCPeerID(displayName: "Remote|failing-peer")
        let transport = BenchmarkRecordingTransport(connectedPeers: [peer])
        transport.failNextBatchSend = true
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: directory.appendingPathComponent("unsent-failure.json"),
            pendingChangesFileURL: directory.appendingPathComponent("legacy-failure.json"),
            startsNetworking: false,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "failing-peer")
        let batch = makeBatch(idSuffix: 2183)

        try await controller.acceptLocalBatch(batch)

        let events = try events(from: recorder)
        let batchID = String(describing: batch.id)
        XCTAssertTrue(events.contains {
            $0.eventType == .batchSendStarted && $0.batchID == batchID
        })
        XCTAssertTrue(events.contains {
            $0.eventType == .batchSendFailed &&
            $0.batchID == batchID &&
            $0.outcome == "transportFailed" &&
            $0.detail?.contains("BenchmarkTransportError.injected") == true
        })
        XCTAssertFalse(events.contains {
            $0.eventType == .batchSendSucceeded && $0.batchID == batchID
        })
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [batch])
    }

    func testControllerRecordsExactRoutingWithholdReason() async throws {
        let directory = try benchmarkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = MyRAMSyncBenchmarkRecorder(
            enabled: true,
            platform: .iOS,
            deviceID: "local-ios",
            outputDirectoryURL: directory
        )
        MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(recorder)
        defer { MyRAMSyncBenchmarkTelemetry.shared.replaceRecorderForTesting(nil) }

        let transport = BenchmarkRecordingTransport(connectedPeers: [])
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: directory.appendingPathComponent("unsent-withheld.json"),
            pendingChangesFileURL: directory.appendingPathComponent("legacy-withheld.json"),
            startsNetworking: false,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        let batch = makeBatch(idSuffix: 2184)

        try await controller.acceptLocalBatch(batch)

        let events = try events(from: recorder)
        let batchID = String(describing: batch.id)
        XCTAssertTrue(events.contains {
            $0.eventType == .batchSendDeferred &&
            $0.batchID == batchID &&
            $0.outcome == "routingWithheld:noConnectedPeers" &&
            $0.detail == "none"
        })
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [batch])
    }

    private func makeBatch(idSuffix: Int) -> SyncBatch {
        SyncBatch(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", idSuffix))!,
            originDeviceID: UUID(uuidString: "21800000-0000-0000-0000-000000000020")!,
            createdAt: Date(timeIntervalSince1970: TimeInterval(idSuffix)),
            changes: []
        )
    }

    private func benchmarkDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-218-iOS-production-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    private func events(
        from recorder: MyRAMSyncBenchmarkRecorder
    ) throws -> [MyRAMSyncBenchmarkEvent] {
        MyRAMSyncBenchmarkTelemetry.shared.flushForTesting()
        let artifactURL = try XCTUnwrap(recorder.artifactURL)
        let data = try Data(contentsOf: artifactURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try data.split(separator: 0x0A).map {
            try decoder.decode(MyRAMSyncBenchmarkEvent.self, from: Data($0))
        }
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

private final class BenchmarkRecordingTransport: MyRAMSyncTransporting {
    var connectedPeers: [MCPeerID]
    var failNextBatchSend = false
    private(set) var sentBatchAcknowledgements: [SyncBatchAcknowledgement] = []

    init(connectedPeers: [MCPeerID]) {
        self.connectedPeers = connectedPeers
    }

    func invite(
        _ peerID: MCPeerID,
        context: Data,
        timeout: TimeInterval
    ) {}

    func connectedPeers() async -> [MCPeerID] {
        connectedPeers
    }

    func hasConnectedPeer(_ peerID: MCPeerID) -> Bool {
        connectedPeers.contains(peerID)
    }

    var currentConnectedPeers: [MCPeerID] { connectedPeers }

    func send(
        _ data: Data,
        toPeers peers: [MCPeerID],
        mode: MCSessionSendDataMode
    ) async throws {
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
        switch message.kind {
        case .batchSync:
            if failNextBatchSend {
                failNextBatchSend = false
                throw BenchmarkTransportError.injected
            }
        case .batchAcknowledgement:
            sentBatchAcknowledgements.append(
                try JSONDecoder().decode(SyncBatchAcknowledgement.self, from: message.payload)
            )
        case .legacySyncEnvelope, .bootstrapCapability, .bootstrapSnapshot, .protectedBootstrapSnapshot, .bootstrapAcknowledgement, .protectedBootstrapAcknowledgement, .pinnedTextTransfer, .pinnedTextTransferAcknowledgement:
            break
        }
    }

    private enum BenchmarkTransportError: Error {
        case injected
    }
}
