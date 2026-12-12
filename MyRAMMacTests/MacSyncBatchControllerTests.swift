import AnchoredSequenceCore
import Combine
import NearbySyncCore
@preconcurrency import MultipeerConnectivity
import SwiftData
import XCTest
@testable import MyRAMMac

@MainActor
final class MacSyncBatchControllerTests: XCTestCase {
    private var retainedContainers: [ModelContainer] = []


    func testPinnedTextDeliveryPersistsBeforeSendAndRejectsForeignAck() async throws {
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let note = Note(title: "Pinned", content: "Body")
        context.insert(note)
        try context.save()
        let remoteID = UUID()
        let remote = MCPeerID(displayName: "Phone|\(remoteID.uuidString)")
        var peers: [MCPeerID] = []
        var sent: [SyncEnvelope] = []
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let conflictStore = SyncConflictStore(fileURL: directory.appendingPathComponent("conflicts.json"), fileIO: .live)
        let controller = MacSyncBatchController(context: context, conflictStore: conflictStore,
            unsentBatchQueueFileURL: nil, startsNetworking: false,
            exclusivePeerCaptureMode: false, connectedPeersProvider: { peers },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                if message.kind == .legacySyncEnvelope {
                    XCTAssertFalse(context.hasChanges)
                    sent.append(try JSONDecoder().decode(SyncEnvelope.self, from: message.payload))
                }
            })
        defer { controller.stopNetworking() }
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .add("First")))
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("legacy_pending_count=1"))
        peers = [remote]
        controller.flushPendingBatch()
        let first = try XCTUnwrap(sent.first?.changes.first)
        controller.flushPendingBatch()
        XCTAssertEqual(sent.last?.changes.first?.id, first.id)
        let pin = try XCTUnwrap(note.pinnedThoughts.first)
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .edit(.init(pin), "Second")))
        XCTAssertEqual(sent.last?.changes.first?.id, first.id)
        func deliverAck(sender: UUID, session: MCSession, ids: [UUID]) throws {
            let envelope = SyncEnvelope(senderDeviceID: sender.uuidString, changes: [], acknowledgedChangeIDs: ids)
            let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope,
                payload: JSONEncoder().encode(envelope))
            controller.session(session, didReceive: data, fromPeer: remote)
        }
        let staleSession = MCSession(peer: MCPeerID(displayName: "Stale"), securityIdentity: nil, encryptionPreference: .required)
        try deliverAck(sender: remoteID, session: staleSession, ids: [first.id])
        try deliverAck(sender: UUID(), session: controller.retainedSessionForInvitationTests, ids: [first.id])
        await Task.yield()
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("legacy_pending_count=2"))
        try deliverAck(sender: remoteID, session: controller.retainedSessionForInvitationTests, ids: [first.id])
        await waitUntil { sent.last?.changes.first?.id != first.id }
        let second = try XCTUnwrap(sent.last?.changes.first)
        XCTAssertNotEqual(second.id, first.id)
        try deliverAck(sender: remoteID, session: controller.retainedSessionForInvitationTests, ids: [first.id, second.id])
        await waitUntil { controller.readOnlySyncDiagnostics.contains("legacy_pending_count=0") }
        XCTAssertEqual(note.content, "Body")
        XCTAssertEqual(note.pinnedThoughts.first?.text, "Second")
    }

    func testPinnedTextRetryAndControllerRecreationRetainExactDelivery() async throws {
        enum TransportFailure: Error { case disconnected }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration("MYR226-retry", schema: schema,
            url: directory.appendingPathComponent("store.sqlite"), cloudKitDatabase: .none)
        let localID = UUID()
        let remoteID = UUID()
        let peer = MCPeerID(displayName: "Phone|\(remoteID.uuidString)")
        var peers: [MCPeerID] = []
        var sends: [SyncEnvelope] = []
        var shouldFail = true
        func makeController(_ context: ModelContext) -> MacSyncBatchController {
            MacSyncBatchController(context: context,
                conflictStore: SyncConflictStore(fileURL: directory.appendingPathComponent("conflicts.json"), fileIO: .live),
                unsentBatchQueueFileURL: nil, startsNetworking: false, exclusivePeerCaptureMode: false,
                identityProvider: { MacSyncDeviceIdentity(id: localID, displayName: "Mac") },
                connectedPeersProvider: { peers }, sendBatchDataOperation: { data, _, _ in
                    let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                    guard message.kind == .legacySyncEnvelope else { return }
                    let envelope = try JSONDecoder().decode(SyncEnvelope.self, from: message.payload)
                    guard !envelope.changes.isEmpty else { return }
                    sends.append(envelope)
                    if shouldFail { throw TransportFailure.disconnected }
                })
        }
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = container.mainContext
        context.autosaveEnabled = false
        let note = Note(title: "Retry", content: "Body remains unchanged")
        context.insert(note)
        try context.save()
        let noteID = note.id
        let controller = makeController(context)
        defer { controller.stopNetworking() }
        XCTAssertTrue(try controller.mutatePinnedText(noteID: noteID, .add("offline")))
        XCTAssertTrue(sends.isEmpty)
        peers = [peer]
        controller.flushPendingBatch()
        let original = try XCTUnwrap(sends.first?.changes.first)
        XCTAssertNotNil(controller.legacyDeliveryError)
        shouldFail = false
        // Let the real controller retry task, not a second manual flush, redrive the send.
        await waitUntil(timeout: .seconds(6)) { sends.count >= 2 }
        XCTAssertGreaterThanOrEqual(sends.count, 2)
        XCTAssertEqual(sends.last?.changes, [original])
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("legacy_pending_count=1"))
        peers = []
        controller.stopNetworking()
        let sentBeforeRestart = sends.count
        let reopened = try ModelContainer(for: schema, configurations: configuration)
        reopened.mainContext.autosaveEnabled = false
        let restarted = makeController(reopened.mainContext)
        defer { restarted.stopNetworking() }
        XCTAssertTrue(restarted.readOnlySyncDiagnostics.contains("legacy_pending_count=1"))
        peers = [peer]
        restarted.flushPendingBatch()
        XCTAssertEqual(sends.count, sentBeforeRestart + 1)
        XCTAssertEqual(sends.last?.changes, [original])
        let ack = SyncEnvelope(senderDeviceID: remoteID.uuidString, changes: [], acknowledgedChangeIDs: [UUID(), original.id])
        let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: JSONEncoder().encode(ack))
        restarted.session(restarted.retainedSessionForInvitationTests, didReceive: data, fromPeer: peer)
        await waitUntil { restarted.readOnlySyncDiagnostics.contains("legacy_pending_count=0") }
        XCTAssertTrue(restarted.readOnlySyncDiagnostics.contains("legacy_pending_count=0"))
        let sendCount = sends.count
        restarted.flushPendingBatch()
        XCTAssertEqual(sends.count, sendCount)
        let persisted = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
        XCTAssertEqual(persisted.id, noteID)
        XCTAssertEqual(persisted.content, "Body remains unchanged")
        XCTAssertEqual(persisted.pinnedThoughts.map(\.text), ["offline"])
    }

    func testPinnedTextMixedAckAndStaleReplayRespectDurableDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration("MYR226-replay", schema: schema,
            url: directory.appendingPathComponent("store.sqlite"), cloudKitDatabase: .none)
        let localID = UUID()
        let remoteID = UUID()
        let peer = MCPeerID(displayName: "Phone|\(remoteID.uuidString)")
        let baselineURL = directory.appendingPathComponent("conflicts.json")
        let contextContainer = try ModelContainer(for: schema, configurations: configuration)
        let context = contextContainer.mainContext
        context.autosaveEnabled = false
        let note = Note(title: "Replay", content: "Original body")
        context.insert(note)
        let pin = PinnedThought(text: "Deleted pin", order: 0)
        context.insert(pin)
        pin.note = note
        if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) { note.pinnedThoughts.append(pin) }
        try context.save()
        let noteID = note.id
        let deletedID = pin.id
        let stalePayload = MyRAMPinnedThoughtSyncPayload(thought: pin)
        let stale = try MyRAMLegacySyncPayloadBuilder.change(entityType: .marker, entityID: deletedID,
            payload: MyRAMSyncPayloadCoding.encode(stalePayload), updatedAt: stalePayload.modifiedAt,
            originDeviceID: remoteID.uuidString)
        let oldStore = SyncConflictStore(fileURL: baselineURL, fileIO: .live)
        let oldOwner = MacLegacyOutboundOwner(context: context, conflictStore: oldStore, deviceID: localID.uuidString)
        XCTAssertTrue(try oldOwner.mutate(noteID: noteID, .remove(.init(pin))))
        XCTAssertEqual(try oldOwner.pendingCount(), 1)
        XCTAssertNil(try oldStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: deletedID, field: .pinnedText))
        // Reopen before any materialization or dispatch of the durable deletion.
        let reopened = try ModelContainer(for: schema, configurations: configuration)
        let restartedContext = reopened.mainContext
        restartedContext.autosaveEnabled = false
        let restartedStore = SyncConflictStore(fileURL: baselineURL, fileIO: .live)
        let ledger = FileBackedMacLegacyAppliedChangeStore(fileURL: directory.appendingPathComponent("applied.json"))
        let receiver = MacLegacySyncReceiver(context: restartedContext, conflictStore: restartedStore, appliedStore: ledger)
        var sends: [SyncEnvelope] = []
        let controller = MacSyncBatchController(context: restartedContext, conflictStore: restartedStore,
            unsentBatchQueueFileURL: nil, startsNetworking: false, exclusivePeerCaptureMode: false,
            identityProvider: { MacSyncDeviceIdentity(id: localID, displayName: "Mac") }, legacyReceiver: receiver,
            connectedPeersProvider: { [peer] }, sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                if message.kind == .legacySyncEnvelope {
                    sends.append(try JSONDecoder().decode(SyncEnvelope.self, from: message.payload))
                }
            })
        defer { controller.stopNetworking() }
        func deliver(_ changes: [SyncChange], acks: [UUID] = []) throws {
            let envelope = SyncEnvelope(senderDeviceID: remoteID.uuidString, changes: changes, acknowledgedChangeIDs: acks)
            let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: JSONEncoder().encode(envelope))
            controller.session(controller.retainedSessionForInvitationTests, didReceive: data, fromPeer: peer)
        }
        try deliver([stale])
        await waitUntil { sends.contains { $0.acknowledgedChangeIDs.contains(stale.id) } }
        XCTAssertTrue(sends.contains { $0.acknowledgedChangeIDs.contains(stale.id) })
        let restored = try XCTUnwrap(restartedContext.fetch(FetchDescriptor<Note>()).first)
        XCTAssertTrue(restored.pinnedThoughts.isEmpty)
        XCTAssertEqual(try restartedStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: deletedID, field: .pinnedText)?.isDeleted, true)
        controller.flushPendingBatch()
        let deletion = try XCTUnwrap(sends.flatMap(\.changes).first)
        XCTAssertEqual(deletion.entityID, deletedID.uuidString)
        XCTAssertEqual(deletion.operation, .delete)
        // Construct an independent incoming marker without adding it to the live graph.
        let remoteNote = Note(title: "Wire fixture", content: "")
        remoteNote.id = noteID
        let remotePin = PinnedThought(text: "Incoming pin", order: 0, note: remoteNote)
        let payload = MyRAMPinnedThoughtSyncPayload(thought: remotePin)
        let incoming = try MyRAMLegacySyncPayloadBuilder.change(entityType: .marker, entityID: payload.id,
            payload: MyRAMSyncPayloadCoding.encode(payload), updatedAt: payload.modifiedAt,
            originDeviceID: remoteID.uuidString)
        try deliver([incoming], acks: [deletion.id])
        await waitUntil { sends.contains { $0.acknowledgedChangeIDs.contains(incoming.id) } }
        XCTAssertTrue(sends.contains { $0.acknowledgedChangeIDs.contains(incoming.id) })
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("legacy_pending_count=0"))
        XCTAssertEqual(restored.pinnedThoughts.map(\.id), [payload.id])
        XCTAssertEqual(restored.pinnedThoughts.map(\.text), ["Incoming pin"])
        XCTAssertEqual(restored.content, "Original body")
        let beforeReplay = sends.count
        try deliver([incoming])
        await waitUntil { sends.count > beforeReplay }
        XCTAssertEqual(sends.last?.acknowledgedChangeIDs, [incoming.id])
        XCTAssertEqual(restored.pinnedThoughts.map(\.id), [payload.id])
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("legacy_pending_count=0"))
        XCTAssertEqual(Set(sends.flatMap(\.changes).map(\.id)), [deletion.id], "Incoming work must never echo through the outbound owner")
    }

    func testIPhoneRoleSurvivesMissingRepeatedDiscovery() async throws {
        try await assertIPhoneRoleSurvivesRepeatedDiscovery(nil)
    }

    func testIPhoneRoleSurvivesMalformedRepeatedDiscovery() async throws {
        try await assertIPhoneRoleSurvivesRepeatedDiscovery([
            SyncBatchPeerCapabilityCodec.invitationRoleDiscoveryInfoKey: "invalid"
        ])
    }

    func testIPhoneRoleWinsConflictingValidRepeatedDiscovery() async throws {
        try await assertIPhoneRoleSurvivesRepeatedDiscovery(
            SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder)
        )
    }

    private func assertIPhoneRoleSurvivesRepeatedDiscovery(_ info: [String: String]?) async throws {
        let peerID = MCPeerID(displayName: "Remote|monotonic-role")
        var invites: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil, unsentBatchQueue: nil,
            connectedPeersProvider: { [] },
            invitePeerOperation: { candidate, _, _ in invites.append(candidate) }
        )
        defer { controller.stopNetworking() }
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        // A conflicting initial responder hint must not prevent an upgrade to iPhone ownership.
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo:
            SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder))
        await waitUntil { controller.availablePeers.count == 1 }
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo:
            SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .iosInitiator))
        let peer = try XCTUnwrap(controller.availablePeers.first)
        await waitUntil { controller.requiresIPhoneInitiation(peer) }
        XCTAssertTrue(controller.requiresIPhoneInitiation(peer))
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo: info)
        // The delegate publishes availablePeers after consuming each discovery callback.
        let updated = expectation(description: "Repeated discovery consumed")
        var subscription: AnyCancellable?
        subscription = controller.$availablePeers.dropFirst().sink { _ in updated.fulfill() }
        await fulfillment(of: [updated], timeout: 2)
        subscription?.cancel()
        controller.invite(peer)
        XCTAssertTrue(controller.requiresIPhoneInitiation(peer))
        XCTAssertTrue(invites.isEmpty)
        XCTAssertTrue(controller.lastConnectionEvent.contains("Pair from iPhone"))

        // Evidence belongs to the exact MCPeerID, not the logical device identifier.
        controller.browser(browser, lostPeer: peerID)
        await waitUntil { controller.availablePeers.isEmpty }
        let replacement = MCPeerID(displayName: peerID.displayName)
        XCTAssertNotEqual(peerID, replacement)
        controller.browser(browser, foundPeer: replacement, withDiscoveryInfo: info == nil ? nil : [
            SyncBatchPeerCapabilityCodec.invitationRoleDiscoveryInfoKey: "invalid"
        ])
        await waitUntil { controller.availablePeers.first?.peerID == replacement }
        let legacy = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertFalse(controller.requiresIPhoneInitiation(legacy))
        controller.invite(legacy)
        XCTAssertEqual(invites, [replacement])
    }

    func testUpdatedIPhoneIsMacResponderOnlyIncludingDuplicateIncomingAndStaleLoss() async throws {
        let deviceID = "22800000-0000-0000-0000-000000000701"
        let oldPeer = MCPeerID(displayName: "iPhone|\(deviceID)")
        let currentPeer = MCPeerID(displayName: "iPhone|\(deviceID)")
        var invites: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [] },
            invitePeerOperation: { peer, _, _ in invites.append(peer) }
        )
        let local = MCPeerID(displayName: "Mac|22800000-0000-0000-0000-000000000702")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        let info = SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .iosInitiator)
        controller.browser(browser, foundPeer: oldPeer, withDiscoveryInfo: info)
        await waitUntil { controller.availablePeers.first?.peerID == oldPeer }
        controller.browser(browser, foundPeer: currentPeer, withDiscoveryInfo: info)
        await waitUntil { controller.availablePeers.first?.peerID == currentPeer }
        controller.browser(browser, lostPeer: oldPeer)
        await Task.yield()
        let current = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertEqual(current.peerID, currentPeer)
        XCTAssertTrue(controller.requiresIPhoneInitiation(current))
        controller.invite(current)
        controller.invite(current)
        XCTAssertTrue(invites.isEmpty)
        XCTAssertTrue(controller.lastConnectionEvent.contains("Pair from iPhone"))

        let advertiser = MCNearbyServiceAdvertiser(
            peer: local, discoveryInfo: nil, serviceType: "myram-verify"
        )
        var first: Bool?
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: currentPeer, withContext: nil) {
            first = $0
            if $0 { XCTAssertNotNil($1) }
        }
        await waitUntil { first != nil }
        XCTAssertEqual(first, true)
        var second: Bool?
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: currentPeer, withContext: nil) { accepted, _ in
            second = accepted
        }
        await waitUntil { second != nil }
        XCTAssertEqual(second, false)
        XCTAssertTrue(invites.isEmpty)
        controller.stopNetworking()
    }

    func testUpdatedIPhoneExclusiveAuthorizationDoesNotInvite() async throws {
        let peer = MCPeerID(displayName: "iPhone|22800000-0000-0000-0000-000000000711")
        var invites: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [] },
            invitePeerOperation: { candidate, _, _ in invites.append(candidate) },
            exclusivePeerCaptureMode: true
        )
        let local = MCPeerID(displayName: "Mac|22800000-0000-0000-0000-000000000712")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        controller.browser(
            browser, foundPeer: peer,
            withDiscoveryInfo: SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .iosInitiator)
        )
        await waitUntil { controller.availablePeers.count == 1 }
        let discovered = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertTrue(controller.requiresIPhoneInitiation(discovered))
        XCTAssertTrue(controller.authorizeExclusivePeerForCapture(discovered))
        XCTAssertTrue(invites.isEmpty)
        XCTAssertTrue(controller.lastConnectionEvent.contains("pair from iPhone"))
        XCTAssertFalse(controller.authorizeExclusivePeerForCapture(discovered))
        let advertiser = MCNearbyServiceAdvertiser(
            peer: local, discoveryInfo: nil, serviceType: "myram-verify"
        )
        var accepted: Bool?
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: peer, withContext: nil) { allowed, _ in
            accepted = allowed
        }
        await waitUntil { accepted != nil }
        XCTAssertEqual(accepted, true)
        XCTAssertTrue(invites.isEmpty)
        controller.stopNetworking()
    }

    func testLegacyMacPairIsDeduplicatedUntilExactSessionTerminates() async throws {
        let peerID = MCPeerID(displayName: "legacy|22800000-0000-0000-0000-000000000721")
        var invites: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [] },
            invitePeerOperation: { candidate, _, _ in invites.append(candidate) }
        )
        let local = MCPeerID(displayName: "local")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.count == 1 }
        let peer = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertFalse(controller.requiresIPhoneInitiation(peer))
        controller.invite(peer)
        controller.invite(peer)
        XCTAssertEqual(invites, [peerID])

        let staleSession = MCSession(
            peer: local, securityIdentity: nil, encryptionPreference: .required
        )
        controller.session(staleSession, peer: peerID, didChange: .notConnected)
        await Task.yield()
        controller.invite(peer)
        XCTAssertEqual(invites, [peerID])

        controller.session(
            controller.retainedSessionForInvitationTests,
            peer: peerID, didChange: .notConnected
        )
        await waitUntil { controller.lastConnectionEvent.hasPrefix("Not connected:") }
        controller.invite(peer)
        XCTAssertEqual(invites, [peerID, peerID])
        controller.stopNetworking()
    }

    func testMYR238ExclusiveCaptureRequiresOneOperatorAuthorizedExactPeer() async throws {
        let allowed = MCPeerID(displayName: "iPhone|23800000-0000-0000-0000-000000000501")
        let other = MCPeerID(displayName: "Other|23800000-0000-0000-0000-000000000502")
        var members: [MCPeerID] = []
        var invitations: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { members },
            invitePeerOperation: { peer, _, _ in invitations.append(peer) },
            exclusivePeerCaptureMode: true
        )
        let local = MCPeerID(displayName: "local|23800000-0000-0000-0000-000000000503")
        let advertiser = MCNearbyServiceAdvertiser(
            peer: local, discoveryInfo: nil, serviceType: "myram-verify"
        )
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")

        var unarmed: Bool?
        controller.advertiser(
            advertiser, didReceiveInvitationFromPeer: allowed, withContext: nil
        ) { accepted, _ in unarmed = accepted }
        await waitUntil { unarmed != nil }
        XCTAssertEqual(unarmed, false)
        XCTAssertTrue(invitations.isEmpty)
        XCTAssertFalse(controller.hasConnectedPeers)

        controller.browser(browser, foundPeer: allowed, withDiscoveryInfo: nil)
        controller.browser(browser, foundPeer: other, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.count == 2 }
        let chosen = try XCTUnwrap(controller.availablePeers.first { $0.peerID == allowed })
        XCTAssertTrue(controller.authorizeExclusivePeerForCapture(chosen))
        XCTAssertEqual(invitations, [allowed])
        XCTAssertFalse(controller.authorizeExclusivePeerForCapture(chosen))
        let disallowed = try XCTUnwrap(controller.availablePeers.first { $0.peerID == other })
        controller.invite(disallowed)
        XCTAssertEqual(invitations, [allowed])

        var otherAccepted: Bool?
        controller.advertiser(
            advertiser, didReceiveInvitationFromPeer: other, withContext: nil
        ) { accepted, _ in otherAccepted = accepted }
        await waitUntil { otherAccepted != nil }
        XCTAssertEqual(otherAccepted, false)

        var allowedAccepted: Bool?
        controller.advertiser(
            advertiser, didReceiveInvitationFromPeer: allowed, withContext: nil
        ) { accepted, acceptedSession in
            allowedAccepted = accepted
            if accepted { XCTAssertNotNil(acceptedSession) }
        }
        await waitUntil { allowedAccepted != nil }
        XCTAssertEqual(allowedAccepted, true)
        members = [allowed]
        XCTAssertTrue(controller.hasConnectedPeers)
        let diagnostics = controller.readOnlySyncDiagnostics
        XCTAssertTrue(diagnostics.contains("exclusive_capture_mode=true"))
        XCTAssertTrue(diagnostics.contains("exclusive_peer_authorized=true"))
        XCTAssertTrue(diagnostics.contains("exclusive_session_ready=true"))
        XCTAssertFalse(diagnostics.contains(allowed.displayName))
        controller.stopNetworking()
    }

    func testMYR238ExclusiveCaptureCannotTrustConnectedPeerOrWrongACK() async throws {
        let allowed = MCPeerID(displayName: "iPhone|23800000-0000-0000-0000-000000000511")
        let impostor = MCPeerID(displayName: allowed.displayName)
        let other = MCPeerID(displayName: "Other|23800000-0000-0000-0000-000000000512")
        XCTAssertNotEqual(allowed, impostor)
        let queueURL = temporaryQueueFileURL(named: "myr238-exclusive-queue.json")
        let queue = FileBackedSyncBatchQueue(fileURL: queueURL)
        let pending = makeBatch(idSuffix: 238_019)
        try queue.enqueueDurably(pending)
        var members = [allowed]
        let controller = try makeController(
            unsentBatchQueueFileURL: nil, unsentBatchQueue: queue,
            connectedPeersProvider: { members },
            invitePeerOperation: { _, _, _ in },
            exclusivePeerCaptureMode: true
        )
        let local = MCPeerID(displayName: "local|23800000-0000-0000-0000-000000000513")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        let session = MCSession(
            peer: local, securityIdentity: nil, encryptionPreference: .required
        )
        controller.browser(browser, foundPeer: allowed, withDiscoveryInfo: nil)
        await waitUntil { !controller.availablePeers.isEmpty }
        let choice = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertFalse(controller.authorizeExclusivePeerForCapture(choice))
        XCTAssertFalse(controller.hasConnectedPeers)

        let payload = try MultipeerSyncMessageCoding.encode(
            kind: .batchAcknowledgement,
            payload: JSONEncoder().encode(SyncBatchAcknowledgement(batchID: pending.id))
        )
        controller.session(session, didReceive: payload, fromPeer: allowed)
        await Task.yield()
        XCTAssertTrue(queue.contains(pending.id))

        members = []
        XCTAssertTrue(controller.authorizeExclusivePeerForCapture(choice))
        members = [allowed]
        controller.session(session, didReceive: payload, fromPeer: impostor)
        controller.session(session, didReceive: payload, fromPeer: other)
        await Task.yield()
        XCTAssertTrue(queue.contains(pending.id))

        members = [allowed, other]
        XCTAssertFalse(controller.hasConnectedPeers)
        controller.session(session, didReceive: payload, fromPeer: allowed)
        await Task.yield()
        XCTAssertTrue(queue.contains(pending.id), "Mixed membership cannot release local history")
        controller.stopNetworking()
        XCTAssertTrue(queue.contains(pending.id))
    }

    func testMYR238ExclusiveCaptureWithholdsBootstrapSendDuringMixedMembership() async throws {
        let allowed = MCPeerID(displayName: "iPhone|23800000-0000-0000-0000-000000000531")
        let other = MCPeerID(displayName: "Other|23800000-0000-0000-0000-000000000532")
        let queueURL = temporaryQueueFileURL(named: "myr238-exclusive-outbound.json")
        let queue = FileBackedSyncBatchQueue(fileURL: queueURL)
        let historical = makeBatch(idSuffix: 238_020)
        try queue.enqueueDurably(historical)
        var members: [MCPeerID] = []
        var transmitted: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: queue,
            connectedPeersProvider: { members },
            sendBatchDataOperation: { data, _, _ in transmitted.append(data) },
            invitePeerOperation: { _, _, _ in },
            exclusivePeerCaptureMode: true
        )
        let local = MCPeerID(displayName: "local|23800000-0000-0000-0000-000000000533")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        controller.browser(browser, foundPeer: allowed, withDiscoveryInfo: nil)
        await waitUntil { !controller.availablePeers.isEmpty }
        let selected = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertTrue(controller.authorizeExclusivePeerForCapture(selected))
        let before = queue.snapshot()

        members = [allowed, other]
        controller.recordBootstrapCapabilityForTesting(
            "1", forPeerDeviceID: selected.deviceID
        )
        controller.beginBootstrapForTesting(to: allowed)
        XCTAssertTrue(transmitted.isEmpty, "Mixed membership cannot send bootstrap data")
        XCTAssertEqual(queue.snapshot(), before, "Denied bootstrap cannot release durable history")
        XCTAssertFalse(controller.hasConnectedPeers)
        controller.stopNetworking()
    }

    func testMYR238ExclusiveCaptureUnexpectedConnectionStopsTransport() async throws {
        let allowed = MCPeerID(displayName: "iPhone|23800000-0000-0000-0000-000000000521")
        let other = MCPeerID(displayName: "Other|23800000-0000-0000-0000-000000000522")
        var members: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil, unsentBatchQueue: nil,
            connectedPeersProvider: { members },
            invitePeerOperation: { _, _, _ in },
            exclusivePeerCaptureMode: true
        )
        let local = MCPeerID(displayName: "local|23800000-0000-0000-0000-000000000523")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        controller.browser(browser, foundPeer: allowed, withDiscoveryInfo: nil)
        await waitUntil { !controller.availablePeers.isEmpty }
        let chosen = try XCTUnwrap(controller.availablePeers.first)
        XCTAssertTrue(controller.authorizeExclusivePeerForCapture(chosen))
        members = [allowed, other]
        let session = MCSession(
            peer: local, securityIdentity: nil, encryptionPreference: .required
        )
        controller.session(controller.retainedSessionForInvitationTests, peer: other, didChange: .connected)
        await waitUntil {
            controller.lastErrorMessage?.contains("unexpected connection") == true
        }
        XCTAssertFalse(controller.hasConnectedPeers)
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("exclusive_capture_mode=true"))
    }

    func testReplacementInvitationWaitsForPrecedingConnectionToRetire() async throws {
        let prior = MCPeerID(displayName: "phone|replacement-owner")
        let replacement = prior // The restarted iPhone reuses its archived MCPeerID.
        let other = MCPeerID(displayName: "other|unrelated-owner")
        var members = [prior, other]
        let controller = try makeController(
            unsentBatchQueueFileURL: nil, unsentBatchQueue: nil,
            connectedPeersProvider: { members }
        )
        let local = MCPeerID(displayName: "local|admission-test")
        let advertiser = MCNearbyServiceAdvertiser(peer: local, discoveryInfo: nil, serviceType: "myram-verify")
        let session = MCSession(peer: local, securityIdentity: nil, encryptionPreference: .required)
        var admissions: [Bool] = []
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: replacement, withContext: nil) {
            accepted, admittedSession in
            admissions.append(accepted)
            if accepted { XCTAssertNotNil(admittedSession) }
        }
        await Task.yield()
        XCTAssertTrue(admissions.isEmpty, "Replacement must not be admitted while prior membership remains")
        controller.session(controller.retainedSessionForInvitationTests, peer: other, didChange: .notConnected)
        await Task.yield()
        XCTAssertTrue(admissions.isEmpty, "Another peer's callback cannot release admission")
        controller.session(controller.retainedSessionForInvitationTests, peer: prior, didChange: .notConnected)
        await Task.yield()
        XCTAssertTrue(admissions.isEmpty, "Callback alone cannot override retained membership")
        members = [other]
        controller.session(controller.retainedSessionForInvitationTests, peer: prior, didChange: .notConnected)
        await waitUntil { admissions == [true] }
        controller.session(controller.retainedSessionForInvitationTests, peer: prior, didChange: .notConnected)
        await Task.yield()
        XCTAssertEqual(admissions, [true], "Invitation handler must complete exactly once")
        XCTAssertEqual(members, [other], "Other peers retain their connection")
        controller.stopNetworking()
    }

    func testNewerReplacementInvitationSupersedesPendingHandler() async throws {
        let prior = MCPeerID(displayName: "phone|superseded-admission")
        let replacement = MCPeerID(displayName: "phone|superseded-admission")
        var members = [prior]
        let controller = try makeController(
            unsentBatchQueueFileURL: nil, unsentBatchQueue: nil,
            connectedPeersProvider: { members }
        )
        let local = MCPeerID(displayName: "local")
        let advertiser = MCNearbyServiceAdvertiser(peer: local, discoveryInfo: nil, serviceType: "myram-verify")
        let session = MCSession(peer: local, securityIdentity: nil, encryptionPreference: .required)
        var first: [Bool] = []
        var second: [Bool] = []
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: prior, withContext: nil) { accepted, _ in
            first.append(accepted)
        }
        await Task.yield()
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: replacement, withContext: nil) { accepted, _ in
            second.append(accepted)
        }
        await waitUntil { first == [false] }
        XCTAssertTrue(second.isEmpty)
        members = []
        controller.session(controller.retainedSessionForInvitationTests, peer: prior, didChange: .notConnected)
        await waitUntil { second == [true] }
        XCTAssertEqual(first, [false])
        controller.stopNetworking()
        XCTAssertEqual(second, [true])
    }

    func testShutdownRejectsReplacementInvitationWaitingForRetirement() async throws {
        let peer = MCPeerID(displayName: "phone|shutdown-admission")
        let controller = try makeController(
            unsentBatchQueueFileURL: nil, unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] }
        )
        let advertiser = MCNearbyServiceAdvertiser(peer: MCPeerID(displayName: "local"), discoveryInfo: nil, serviceType: "myram-verify")
        var admissions: [Bool] = []
        controller.advertiser(advertiser, didReceiveInvitationFromPeer: peer, withContext: nil) { accepted, session in
            admissions.append(accepted)
            XCTAssertNil(session)
        }
        await Task.yield()
        XCTAssertTrue(admissions.isEmpty)
        controller.stopNetworking()
        XCTAssertEqual(admissions, [false])
        controller.stopNetworking()
        XCTAssertEqual(admissions, [false])
    }

    func testMYR223LegacyFolderReceiptRedrivesDeferredConvergence() async throws {
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let controller = try makeController(
            context: context,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: nil,
            localObligationQueueFileURL: nil
        )

        let noteID = UUID()
        let folderID = UUID()
        let batch = SyncBatch(
            id: UUID(),
            originDeviceID: UUID(),
            createdAt: Date(timeIntervalSince1970: 1),
            changes: [
                .noteCreated(SyncBatchNoteCreatedChange(
                    noteID: noteID,
                    title: "Imported",
                    body: "Body",
                    folderID: folderID,
                    createdAt: Date(timeIntervalSince1970: 1),
                    modifiedAt: Date(timeIntervalSince1970: 2)
                ))
            ]
        )

        let initialDisposition = await coordinator.submitRemoteBatch(batch)
        XCTAssertEqual(initialDisposition, .acknowledgementDeferred)
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, 1)

        let folder = Folder(name: "Imported Folder")
        folder.id = folderID
        folder.createdAt = Date(timeIntervalSince1970: 1)
        folder.modifiedAt = Date(timeIntervalSince1970: 2)
        let folderChange = SyncChange(
            entityType: .collection,
            entityID: folderID.uuidString,
            operation: .upsert,
            payload: try MyRAMSyncPayloadCoding.encode(MyRAMFolderSyncPayload(folder: folder)),
            updatedAt: folder.modifiedAt,
            originDeviceID: "remote"
        )
        let envelope = SyncEnvelope(
            senderDeviceID: "remote",
            changes: [folderChange]
        )
        let data = try MultipeerSyncMessageCoding.encode(
            kind: .legacySyncEnvelope,
            payload: JSONEncoder().encode(envelope)
        )
        let peer = MCPeerID(displayName: "remote|myr223")
        let session = MCSession(
            peer: MCPeerID(displayName: "local|myr223"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(session, didReceive: data, fromPeer: peer)

        await waitUntil {
            let requestedNoteID = noteID
            guard let created = try? context.fetch(FetchDescriptor<Note>(
                predicate: #Predicate { $0.id == requestedNoteID }
            )).first else {
                return false
            }
            return created.folder?.id == folderID
                && coordinator.pendingIncomingBatchCount == 0
        }

        let created = try XCTUnwrap(context.fetch(FetchDescriptor<Note>(
            predicate: #Predicate { $0.id == noteID }
        )).first)
        XCTAssertEqual(created.folder?.id, folderID)
    }

    func testMYR233PersistedBootstrapOwnedRedeliveryRetiresIncomingQueueAndAcknowledges() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-bootstrap-owned-redelivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let noteID = UUID(uuidString: "23300000-0000-0000-0000-0000000000E1")!
        let batchID = UUID(uuidString: "23300000-0000-0000-0000-0000000000E2")!
        let originDeviceID = UUID(uuidString: "23300000-0000-0000-0000-0000000000E3")!
        let createdAt = Date(timeIntervalSinceReferenceDate: 2_331)
        let modifiedAt = createdAt.addingTimeInterval(1)

        let note = Note(title: "Shared", content: "B")
        note.id = noteID
        note.createdAt = createdAt
        note.modifiedAt = createdAt
        context.insert(note)
        _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: note, in: context)
        try context.save()

        let initial = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
            for: note,
            in: context
        )
        let change = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: 1,
            text: "A",
            modifiedAt: modifiedAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: "B"),
            operationID: SyncOperationID(deviceID: originDeviceID, localCounter: 1),
            state: initial.state
        )
        guard case .noteBodyTextInsertedAnchored(let anchoredInsertion) = change else {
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
            id: UUID(uuidString: "23300000-0000-0000-0000-0000000000E4")!,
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

        let recoveryURL = directory.appendingPathComponent("anchored-recovery.json")
        let recoveryStore = FileBackedSyncBatchAnchoredRecoveryStore(fileURL: recoveryURL)
        _ = try SyncPeerBootstrapSnapshotPersistence.apply(
            snapshot,
            to: context,
            anchoredRecoveryStore: recoveryStore
        )

        let recoveryChange = SyncBatchAnchoredRecoveryChange.insertion(anchoredInsertion)
        if recoveryStore.snapshot().record(for: recoveryChange.recordKey) == nil {
            // The physical MYR-233 state contains bootstrap-owned recovery evidence
            // for historical batches that remain durably queued for redelivery.
            let persistedOwnership = try SyncBatchAnchoredRecoveryRecord(
                change: recoveryChange,
                lifecycle: .bootstrapOwned
            )
            XCTAssertTrue(try recoveryStore.apply([
                .insertExpectedAbsent(persistedOwnership)
            ]))
        }
        let ownership = try XCTUnwrap(
            recoveryStore.snapshot().record(for: recoveryChange.recordKey)
        )
        XCTAssertEqual(ownership.lifecycle, .bootstrapOwned)

        let batch = SyncBatch(
            id: batchID,
            originDeviceID: originDeviceID,
            createdAt: modifiedAt,
            batchSequence: 1,
            changes: [change]
        )
        let pendingURL = directory.appendingPathComponent("pending-incoming.json")
        let pendingQueue = FileBackedSyncBatchQueue(fileURL: pendingURL)
        try pendingQueue.enqueueIncoming(batch)

        let peer = MCPeerID(displayName: "remote|myr233-bootstrap-owned-redelivery")
        var sentMessages: [Data] = []
        let controller = try makeController(
            context: context,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sentMessages.append(data) }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil,
            anchoredRecoveryStore: recoveryStore
        )

        let localPeerID = MCPeerID(displayName: "local|myr233-local")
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
            foundPeer: peer,
            withDiscoveryInfo: [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2",
                SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey: "1"
            ]
        )
        controller.advertiser(
            advertiser,
            didReceiveInvitationFromPeer: peer,
            withContext: Data("1,2".utf8),
            invitationHandler: { _, _ in }
        )
        await Task.yield()
        controller.session(controller.retainedSessionForInvitationTests, peer: peer, didChange: .connected)
        await Task.yield()
        // The connected peer announces batch schemas 1,2 and bootstrap v1.
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: peer,
            announcement: .init(structuralMarkSchemaVersion: nil, pinnedTextTransferSchemaVersion: nil, batchSchemas: "1,2"),
            receivedOn: controller.peerConnectionForTesting(peer))
        XCTAssertTrue(
            controller.hasExplicitPeerV2Support(
                forPeerDeviceID: "myr233-bootstrap-owned-redelivery"
            )
        )
        XCTAssertTrue(
            controller.isBootstrapCapabilityResolvedForTesting(
                peerDeviceID: "myr233-bootstrap-owned-redelivery"
            )
        )
        controller.session(
            session,
            didReceive: try MultipeerSyncMessageCoding.encodeBatch(batch),
            fromPeer: peer
        )

        await waitUntil(timeout: .seconds(2)) {
            sentMessages.contains { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batchID
            }
        }


        XCTAssertFalse(FileBackedSyncBatchQueue(fileURL: pendingURL).contains(batchID))
        XCTAssertNil(recoveryStore.snapshot().record(for: recoveryChange.recordKey))
        XCTAssertEqual(note.content, remoteState.visibleText)
        XCTAssertTrue(
            sentMessages.contains { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batchID
            }
        )
    }

    func testMYR233SequentialBootstrapOwnedRedeliveriesForSameNoteRetireAndAcknowledge() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-sequential-bootstrap-owned-redelivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let noteID = UUID(uuidString: "23300000-0000-0000-0000-0000000000F1")!
        let originDeviceID = UUID(uuidString: "23300000-0000-0000-0000-0000000000F2")!
        let createdAt = Date(timeIntervalSinceReferenceDate: 2_333)

        let note = Note(title: "Shared", content: "B")
        note.id = noteID
        note.createdAt = createdAt
        note.modifiedAt = createdAt
        context.insert(note)
        _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: note, in: context)
        try context.save()

        var authoritativeState = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
            for: note,
            in: context
        ).state
        var batches: [SyncBatch] = []
        var recoveryChanges: [SyncBatchAnchoredRecoveryChange] = []
        for index in 1...3 {
            let modifiedAt = createdAt.addingTimeInterval(TimeInterval(index))
            let operationID = SyncOperationID(
                deviceID: originDeviceID,
                localCounter: UInt64(index)
            )
            let change: SyncBatchChange
            let recoveryChange: SyncBatchAnchoredRecoveryChange
            if index == 2 {
                change = try SyncBatchAnchoredPayloadAdapter.makeDeletedChange(
                    noteID: noteID,
                    utf16Offset: 1,
                    utf16Length: 1,
                    expectedText: "1",
                    modifiedAt: modifiedAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: authoritativeState.visibleText),
                    operationID: operationID,
                    state: authoritativeState
                )
                guard case .noteBodyTextDeletedAnchored(let deletion) = change else {
                    return XCTFail("Expected anchored deletion")
                }
                authoritativeState = try SyncBatchAnchoredDeleteReplay.applying(
                    deletion,
                    to: authoritativeState
                ).sequenceState
                recoveryChange = .deletion(deletion)
            } else {
                change = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
                    noteID: noteID,
                    utf16Offset: authoritativeState.visibleUTF16Count,
                    text: String(index),
                    modifiedAt: modifiedAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: authoritativeState.visibleText),
                    operationID: operationID,
                    state: authoritativeState
                )
                guard case .noteBodyTextInsertedAnchored(let insertion) = change else {
                    return XCTFail("Expected anchored insertion")
                }
                authoritativeState = try SyncBatchAnchoredInsertReplay.applying(
                    insertion,
                    to: authoritativeState
                ).sequenceState
                recoveryChange = .insertion(insertion)
            }
            let batchID = UUID(uuidString: String(
                format: "23300000-0000-0000-0000-%012X",
                0xF2 + index
            ))!
            batches.append(SyncBatch(
                id: batchID,
                originDeviceID: originDeviceID,
                createdAt: modifiedAt,
                batchSequence: UInt64(index),
                changes: [change]
            ))
            recoveryChanges.append(recoveryChange)
        }

        let payload = try NoteSequenceStatePersistenceCodec.encode(
            state: authoritativeState,
            noteID: noteID
        )
        let unrelatedNoteID = UUID(uuidString: "23300000-0000-0000-0000-0000000000F7")!
        let unrelatedOriginDeviceID = UUID(uuidString: "23300000-0000-0000-0000-0000000000F8")!
        let unrelatedInitialState = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
            noteID: unrelatedNoteID,
            body: ""
        ).state
        let unrelatedChange = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: unrelatedNoteID,
            utf16Offset: 0,
            text: "Earlier",
            modifiedAt: createdAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: SyncOperationID(deviceID: unrelatedOriginDeviceID, localCounter: 1),
            state: unrelatedInitialState
        )
        guard case .noteBodyTextInsertedAnchored(let unrelatedInsertion) = unrelatedChange else {
            return XCTFail("Expected unrelated anchored insertion")
        }
        let unrelatedAuthoritativeState = try SyncBatchAnchoredInsertReplay.applying(
            unrelatedInsertion,
            to: unrelatedInitialState
        ).sequenceState
        let unrelatedPayload = try NoteSequenceStatePersistenceCodec.encode(
            state: unrelatedAuthoritativeState,
            noteID: unrelatedNoteID
        )
        let unrelatedBatch = SyncBatch(
            id: UUID(uuidString: "23300000-0000-0000-0000-0000000000F9")!,
            originDeviceID: unrelatedOriginDeviceID,
            createdAt: createdAt,
            batchSequence: 1,
            changes: [unrelatedChange]
        )
        let snapshot = SyncPeerBootstrapSnapshot(
            id: UUID(uuidString: "23300000-0000-0000-0000-0000000000F6")!,
            folders: [],
            notes: [
                SyncPeerBootstrapNoteSnapshot(
                    id: noteID,
                    title: note.title,
                    body: authoritativeState.visibleText,
                    isPinned: false,
                    createdAt: createdAt,
                    modifiedAt: createdAt.addingTimeInterval(3),
                    deletedAt: nil,
                    folderID: nil,
                    formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
                    revision: 3,
                    visibleUTF16Count: authoritativeState.visibleUTF16Count,
                    tombstonedUTF16Count: authoritativeState.tombstonedUTF16Count,
                    payloadByteCount: payload.count,
                    statePayloadData: payload
                ),
                SyncPeerBootstrapNoteSnapshot(
                    id: unrelatedNoteID,
                    title: "Earlier",
                    body: unrelatedAuthoritativeState.visibleText,
                    isPinned: false,
                    createdAt: createdAt,
                    modifiedAt: createdAt,
                    deletedAt: nil,
                    folderID: nil,
                    formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
                    revision: 1,
                    visibleUTF16Count: unrelatedAuthoritativeState.visibleUTF16Count,
                    tombstonedUTF16Count: unrelatedAuthoritativeState.tombstonedUTF16Count,
                    payloadByteCount: unrelatedPayload.count,
                    statePayloadData: unrelatedPayload
                )
            ],
            historyCoverage: zip(batches, recoveryChanges).map { batch, recoveryChange in
                SyncPeerBootstrapHistoryBatchCoverage(
                    batchID: batch.id,
                    noteIDs: [noteID],
                    anchoredRecoveryChanges: [recoveryChange]
                )
            }
        )

        let recoveryStore = FileBackedSyncBatchAnchoredRecoveryStore(
            fileURL: directory.appendingPathComponent("anchored-recovery.json")
        )
        _ = try SyncPeerBootstrapSnapshotPersistence.apply(
            snapshot,
            to: context,
            anchoredRecoveryStore: recoveryStore
        )
        for recoveryChange in recoveryChanges
            where recoveryStore.snapshot().record(for: recoveryChange.recordKey) == nil {
            XCTAssertTrue(try recoveryStore.apply([
                .insertExpectedAbsent(try SyncBatchAnchoredRecoveryRecord(
                    change: recoveryChange,
                    lifecycle: .bootstrapOwned
                ))
            ]))
        }
        XCTAssertEqual(
            recoveryChanges.compactMap {
                recoveryStore.snapshot().record(for: $0.recordKey)?.lifecycle
            },
            Array(repeating: .bootstrapOwned, count: recoveryChanges.count)
        )

        let pendingURL = directory.appendingPathComponent("pending-incoming.json")
        let pendingQueue = FileBackedSyncBatchQueue(fileURL: pendingURL)
        try pendingQueue.enqueueIncoming(unrelatedBatch)
        for batch in batches {
            try pendingQueue.enqueueIncoming(batch)
        }

        let peer = MCPeerID(displayName: "remote|myr233-sequential-bootstrap-owned-redelivery")
        var sentMessages: [Data] = []
        let controller = try makeController(
            context: context,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sentMessages.append(data) }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil,
            anchoredRecoveryStore: recoveryStore
        )
        _ = coordinator

        let localPeerID = MCPeerID(displayName: "local|myr233-sequential-local")
        let browser = MCNearbyServiceBrowser(peer: localPeerID, serviceType: "myram-sync")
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
            foundPeer: peer,
            withDiscoveryInfo: [
                SyncBatchPeerCapabilityCodec.discoveryInfoKey: "1,2",
                SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoKey: "1"
            ]
        )
        controller.advertiser(
            advertiser,
            didReceiveInvitationFromPeer: peer,
            withContext: Data("1,2".utf8),
            invitationHandler: { _, _ in }
        )
        await Task.yield()
        controller.session(controller.retainedSessionForInvitationTests, peer: peer, didChange: .connected)
        await Task.yield()
        // The connected peer announces batch schemas 1,2 and bootstrap v1.
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: peer,
            announcement: .init(structuralMarkSchemaVersion: nil, pinnedTextTransferSchemaVersion: nil, batchSchemas: "1,2"),
            receivedOn: controller.peerConnectionForTesting(peer))

        for batch in batches {
            controller.session(
                session,
                didReceive: try MultipeerSyncMessageCoding.encodeBatch(batch),
                fromPeer: peer
            )
        }

        await waitUntil(timeout: .seconds(2)) {
            let acknowledgedBatchIDs = Set(sentMessages.compactMap { data -> UUID? in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return nil
                }
                return acknowledgement.batchID
            })
            return acknowledgedBatchIDs == Set(batches.map(\.id))
        }

        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches.map(\.id),
            [unrelatedBatch.id]
        )
        XCTAssertTrue(recoveryChanges.allSatisfy {
            recoveryStore.snapshot().record(for: $0.recordKey) == nil
        })
        XCTAssertEqual(note.content, authoritativeState.visibleText)
        let acknowledgedBatchIDs = Set(sentMessages.compactMap { data -> UUID? in
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.kind == .batchAcknowledgement,
                  let acknowledgement = try? JSONDecoder().decode(
                    SyncBatchAcknowledgement.self,
                    from: message.payload
                  ) else {
                return nil
            }
            return acknowledgement.batchID
        })
        XCTAssertEqual(acknowledgedBatchIDs, Set(batches.map(\.id)))
    }


    func testMYR233BootstrapReceiveRedrivesPersistedOwnedTailPastQuarantine() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-bootstrap-redrive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let noteID = UUID(uuidString: "23300000-0000-0000-0000-000000000201")!
        let originDeviceID = UUID(uuidString: "23300000-0000-0000-0000-000000000202")!
        let createdAt = Date(timeIntervalSinceReferenceDate: 2_336)

        var authoritativeState = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
            noteID: noteID,
            body: "B"
        ).state
        var batches: [SyncBatch] = []
        var recoveryChanges: [SyncBatchAnchoredRecoveryChange] = []
        for index in 1...6 {
            let modifiedAt = createdAt.addingTimeInterval(TimeInterval(index))
            let operationID = SyncOperationID(
                deviceID: originDeviceID,
                localCounter: UInt64(index)
            )
            let change: SyncBatchChange
            let recoveryChange: SyncBatchAnchoredRecoveryChange
            if index == 2 || index == 6 {
                let expectedText = String(authoritativeState.visibleText.suffix(1))
                change = try SyncBatchAnchoredPayloadAdapter.makeDeletedChange(
                    noteID: noteID,
                    utf16Offset: authoritativeState.visibleUTF16Count - 1,
                    utf16Length: 1,
                    expectedText: expectedText,
                    modifiedAt: modifiedAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: authoritativeState.visibleText),
                    operationID: operationID,
                    state: authoritativeState
                )
                guard case .noteBodyTextDeletedAnchored(let deletion) = change else {
                    return XCTFail("Expected anchored deletion")
                }
                authoritativeState = try SyncBatchAnchoredDeleteReplay.applying(
                    deletion,
                    to: authoritativeState
                ).sequenceState
                recoveryChange = .deletion(deletion)
            } else {
                change = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
                    noteID: noteID,
                    utf16Offset: authoritativeState.visibleUTF16Count,
                    text: String(index),
                    modifiedAt: modifiedAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: authoritativeState.visibleText),
                    operationID: operationID,
                    state: authoritativeState
                )
                guard case .noteBodyTextInsertedAnchored(let insertion) = change else {
                    return XCTFail("Expected anchored insertion")
                }
                authoritativeState = try SyncBatchAnchoredInsertReplay.applying(
                    insertion,
                    to: authoritativeState
                ).sequenceState
                recoveryChange = .insertion(insertion)
            }

            batches.append(SyncBatch(
                id: UUID(uuidString: String(
                    format: "23300000-0000-0000-0000-%012X",
                    0x220 + index
                ))!,
                originDeviceID: originDeviceID,
                createdAt: modifiedAt,
                batchSequence: UInt64(index),
                changes: [change]
            ))
            recoveryChanges.append(recoveryChange)
        }

        let localNote = Note(title: "Local metadata", content: authoritativeState.visibleText)
        localNote.id = noteID
        localNote.createdAt = createdAt
        localNote.modifiedAt = createdAt.addingTimeInterval(6)
        context.insert(localNote)
        let authoritativePayload = try NoteSequenceStatePersistenceCodec.encode(
            state: authoritativeState,
            noteID: noteID
        )
        context.insert(NoteSequenceStateRecord(
            noteID: noteID,
            formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
            revision: 6,
            visibleUTF16Count: authoritativeState.visibleUTF16Count,
            tombstonedUTF16Count: authoritativeState.tombstonedUTF16Count,
            payloadByteCount: authoritativePayload.count,
            statePayloadData: authoritativePayload
        ))

        let unrelatedNoteID = UUID(uuidString: "23300000-0000-0000-0000-000000000230")!
        let unrelatedOriginDeviceID = UUID(uuidString: "23300000-0000-0000-0000-000000000231")!
        let unrelatedInitialState = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
            noteID: unrelatedNoteID,
            body: ""
        ).state
        let unrelatedChange = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: unrelatedNoteID,
            utf16Offset: 0,
            text: "Earlier",
            modifiedAt: createdAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: SyncOperationID(deviceID: unrelatedOriginDeviceID, localCounter: 1),
            state: unrelatedInitialState
        )
        guard case .noteBodyTextInsertedAnchored(let unrelatedInsertion) = unrelatedChange else {
            return XCTFail("Expected unrelated anchored insertion")
        }
        let unrelatedState = try SyncBatchAnchoredInsertReplay.applying(
            unrelatedInsertion,
            to: unrelatedInitialState
        ).sequenceState
        let unrelatedNote = Note(title: "Earlier", content: unrelatedState.visibleText)
        unrelatedNote.id = unrelatedNoteID
        unrelatedNote.createdAt = createdAt
        unrelatedNote.modifiedAt = createdAt
        context.insert(unrelatedNote)
        let unrelatedPayload = try NoteSequenceStatePersistenceCodec.encode(
            state: unrelatedState,
            noteID: unrelatedNoteID
        )
        context.insert(NoteSequenceStateRecord(
            noteID: unrelatedNoteID,
            formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
            revision: 1,
            visibleUTF16Count: unrelatedState.visibleUTF16Count,
            tombstonedUTF16Count: unrelatedState.tombstonedUTF16Count,
            payloadByteCount: unrelatedPayload.count,
            statePayloadData: unrelatedPayload
        ))
        try context.save()

        let unrelatedBatch = SyncBatch(
            id: UUID(uuidString: "23300000-0000-0000-0000-000000000232")!,
            originDeviceID: unrelatedOriginDeviceID,
            createdAt: createdAt,
            batchSequence: 1,
            changes: [unrelatedChange]
        )
        let pendingBatches = Array(batches.prefix(3))
        let pendingRecoveryChanges = Array(recoveryChanges.prefix(3))
        let newlyOwnedBatches = Array(batches.suffix(3))
        let newlyOwnedRecoveryChanges = Array(recoveryChanges.suffix(3))

        let recoveryStore = FileBackedSyncBatchAnchoredRecoveryStore(
            fileURL: directory.appendingPathComponent("anchored-recovery.json")
        )
        XCTAssertTrue(try recoveryStore.apply(
            pendingRecoveryChanges.map {
                .insertExpectedAbsent(try SyncBatchAnchoredRecoveryRecord(
                    change: $0,
                    lifecycle: .bootstrapOwned
                ))
            }
        ))

        let pendingURL = directory.appendingPathComponent("pending-incoming.json")
        let pendingQueue = FileBackedSyncBatchQueue(fileURL: pendingURL)
        try pendingQueue.enqueueIncoming(unrelatedBatch)
        for batch in pendingBatches {
            try pendingQueue.enqueueIncoming(batch)
        }

        let snapshot = SyncPeerBootstrapSnapshot(
            id: UUID(uuidString: "23300000-0000-0000-0000-000000000240")!,
            folders: [],
            notes: [SyncPeerBootstrapNoteSnapshot(
                id: noteID,
                title: "Remote metadata",
                body: authoritativeState.visibleText,
                isPinned: false,
                createdAt: createdAt,
                modifiedAt: createdAt.addingTimeInterval(6),
                deletedAt: nil,
                folderID: nil,
                formatVersion: NoteSequenceStatePersistenceCodec.formatVersion,
                revision: 6,
                visibleUTF16Count: authoritativeState.visibleUTF16Count,
                tombstonedUTF16Count: authoritativeState.tombstonedUTF16Count,
                payloadByteCount: authoritativePayload.count,
                statePayloadData: authoritativePayload
            )],
            historyCoverage: zip(newlyOwnedBatches, newlyOwnedRecoveryChanges).map {
                batch, recoveryChange in
                SyncPeerBootstrapHistoryBatchCoverage(
                    batchID: batch.id,
                    noteIDs: [noteID],
                    anchoredRecoveryChanges: [recoveryChange]
                )
            }
        )

        let peer = MCPeerID(displayName: "remote|\(originDeviceID.uuidString)")
        var sentMessages: [Data] = []
        let controller = try makeController(
            context: context,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sentMessages.append(data) }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil,
            anchoredRecoveryStore: recoveryStore
        )
        _ = coordinator

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)

        await waitUntil(timeout: .seconds(2)) {
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches.map(\.id)
                == [unrelatedBatch.id]
        }

        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches.map(\.id),
            [unrelatedBatch.id],
            "Bootstrap-triggered resume must retire eligible persisted incoming work past unrelated quarantine."
        )
        XCTAssertTrue(pendingRecoveryChanges.allSatisfy {
            recoveryStore.snapshot().record(for: $0.recordKey) == nil
        })
        XCTAssertEqual(
            newlyOwnedRecoveryChanges.compactMap {
                recoveryStore.snapshot().record(for: $0.recordKey)?.lifecycle
            },
            Array(repeating: .bootstrapOwned, count: newlyOwnedRecoveryChanges.count),
            "New ownership established by bootstrap history coverage must remain durable when its source batches are not pending incoming."
        )
        XCTAssertEqual(localNote.content, authoritativeState.visibleText)
        XCTAssertEqual(localNote.title, "Local metadata")

        let acknowledgedBatchIDs = Set(sentMessages.compactMap { data -> UUID? in
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.kind == .batchAcknowledgement,
                  let acknowledgement = try? JSONDecoder().decode(
                    SyncBatchAcknowledgement.self,
                    from: message.payload
                  ) else {
                return nil
            }
            return acknowledgement.batchID
        })
        XCTAssertEqual(
            acknowledgedBatchIDs,
            Set(pendingBatches.map(\.id)),
            "Persisted incoming batches completed during bootstrap redrive must acknowledge to the reconnected source peer."
        )
        XCTAssertTrue(
            sentMessages.contains {
                (try? MultipeerSyncMessageCoding.decodeMessage(from: $0).kind)
                    == .bootstrapAcknowledgement
            }
        )
    }

    func testMYR233DeferredBatchDoesNotBlockDisjointSameOriginBatch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-same-origin-progress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let blockedNoteID = UUID(uuidString: "23300000-0000-0000-0000-000000000101")!
        let disjointNoteID = UUID(uuidString: "23300000-0000-0000-0000-000000000102")!
        let originDeviceID = UUID(uuidString: "23300000-0000-0000-0000-000000000103")!

        let blockedNote = Note(title: "Blocked", content: "local-a")
        blockedNote.id = blockedNoteID
        let disjointNote = Note(title: "Before", content: "local-b")
        disjointNote.id = disjointNoteID
        context.insert(blockedNote)
        context.insert(disjointNote)
        try context.save()

        let pendingURL = directory.appendingPathComponent("pending-incoming.json")
        let controller = try makeController(
            context: context,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )

        let deferredBatch = SyncBatch(
            id: UUID(uuidString: "23300000-0000-0000-0000-000000000104")!,
            originDeviceID: originDeviceID,
            createdAt: Date(timeIntervalSinceReferenceDate: 2_334),
            batchSequence: 1,
            changes: [.noteBodyTextInserted(.init(
                noteID: blockedNoteID,
                utf16Offset: 4,
                text: " remote",
                modifiedAt: Date(timeIntervalSinceReferenceDate: 2_334),
                baseContentHash: SyncBatchContentHash.sha256Hex(for: "base")
            ))]
        )
        let disjointBatch = SyncBatch(
            id: UUID(uuidString: "23300000-0000-0000-0000-000000000105")!,
            originDeviceID: originDeviceID,
            createdAt: Date(timeIntervalSinceReferenceDate: 2_335),
            batchSequence: 2,
            changes: [.noteTitleChanged(.init(
                noteID: disjointNoteID,
                title: "After",
                modifiedAt: Date(timeIntervalSinceReferenceDate: 2_335)
            ))]
        )

        let deferredDisposition = await coordinator.submitRemoteBatch(deferredBatch)
        XCTAssertEqual(deferredDisposition, .recoverableAnchorlessCompatibilityRejection)

        let disjointDisposition = await coordinator.submitRemoteBatch(disjointBatch)
        XCTAssertEqual(
            disjointDisposition,
            .acknowledgementPermitted,
            "A deferred batch must not head-of-line block disjoint work from the same peer."
        )
        XCTAssertEqual(disjointNote.title, "After")
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches.map(\.id),
            [deferredBatch.id]
        )
    }

    func testMYR233StaleIncomingBatchDoesNotBlockDisjointRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-stale-head-of-line-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let staleNoteID = UUID(uuidString: "23300000-0000-0000-0000-000000000111")!
        let disjointNoteID = UUID(uuidString: "23300000-0000-0000-0000-000000000112")!
        let originDeviceID = UUID(uuidString: "23300000-0000-0000-0000-000000000113")!

        let disjointNote = Note(title: "Before", content: "")
        disjointNote.id = disjointNoteID
        context.insert(disjointNote)
        try context.save()

        let initialState = try NoteSequenceStateBootstrapAdapter.makeInitialState(
            noteID: staleNoteID,
            body: ""
        )
        let staleChange = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: staleNoteID,
            utf16Offset: 0,
            text: "stale",
            modifiedAt: Date(timeIntervalSinceReferenceDate: 2_336),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: SyncOperationID(deviceID: originDeviceID, localCounter: 1),
            state: initialState
        )
        let staleBatch = SyncBatch(
            id: UUID(uuidString: "23300000-0000-0000-0000-000000000114")!,
            originDeviceID: originDeviceID,
            createdAt: Date(timeIntervalSinceReferenceDate: 2_336),
            batchSequence: 1,
            changes: [staleChange]
        )
        let disjointBatch = SyncBatch(
            id: UUID(uuidString: "23300000-0000-0000-0000-000000000115")!,
            originDeviceID: originDeviceID,
            createdAt: Date(timeIntervalSinceReferenceDate: 2_337),
            batchSequence: 2,
            changes: [.noteTitleChanged(.init(
                noteID: disjointNoteID,
                title: "After",
                modifiedAt: Date(timeIntervalSinceReferenceDate: 2_337)
            ))]
        )

        let pendingURL = directory.appendingPathComponent("pending-incoming.json")
        let controller = try makeController(
            context: context,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )

        let staleDisposition = await coordinator.submitRemoteBatch(staleBatch)
        XCTAssertEqual(staleDisposition, .acknowledgementDeferred)
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches.map(\.id),
            [staleBatch.id]
        )

        let disjointDisposition = await coordinator.submitRemoteBatch(disjointBatch)
        XCTAssertEqual(
            disjointDisposition,
            .acknowledgementPermitted,
            "A stale batch must remain fail-closed without head-of-line blocking disjoint recovery."
        )
        XCTAssertEqual(disjointNote.title, "After")
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches.map(\.id),
            [staleBatch.id]
        )
        let quarantined = try XCTUnwrap(controller.quarantinedWork)
        XCTAssertEqual(quarantined.items.map(\.batchID), [staleBatch.id])
        XCTAssertEqual(
            quarantined.items.first?.reason,
            .staleAuthoritativeState(noteID: staleNoteID)
        )
    }

    func testInviteDoesNotStartAnotherAttemptForConnectedPeer() throws {
        let peerID = MCPeerID(displayName: "remote|connected-mac")
        var invitedPeerIDs: [MCPeerID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peerID] },
            invitePeerOperation: { peerID, _, _ in invitedPeerIDs.append(peerID) }
        )
        let peer = MacSyncDiscoveredPeer(
            peerID: peerID,
            deviceID: "connected-mac",
            displayName: "Remote"
        )

        controller.invite(peer)

        XCTAssertTrue(invitedPeerIDs.isEmpty)
        XCTAssertEqual(controller.lastConnectionEvent, "Connected: Remote")
    }

    func testBootstrapBarrierPositiveAckPrunesCapturedBatchesAndPreservesNewerWork() async throws {
        let peer = MCPeerID(displayName: "remote|bootstrap-mac")
        var sends: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sends.append(data) }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-mac")
        let covered = makeBatch(idSuffix: 2161)
        let newer = makeBatch(idSuffix: 2162)
        try await controller.acceptLocalBatch(covered)
        XCTAssertTrue(sends.isEmpty)

        controller.beginBootstrapForTesting(to: peer)
        let bootstrapData = try XCTUnwrap(sends.first)
        let bootstrapMessage = try MultipeerSyncMessageCoding.decodeMessage(from: bootstrapData)
        let snapshot = try JSONDecoder().decode(
            SyncPeerBootstrapSnapshot.self,
            from: bootstrapMessage.payload
        )
        try await controller.acceptLocalBatch(newer)
        XCTAssertEqual(sends.count, 1)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: [covered.id]),
            from: peer
        )

        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id), [newer.id])
        XCTAssertTrue(controller.bootstrapStateForTesting(peerDeviceID: "bootstrap-mac")?.ordinarySyncReady == true)
        XCTAssertEqual(try MultipeerSyncMessageCoding.decodeMessage(from: sends.last!).kind, .batchSync)
    }

    func testBootstrapBarrierWithholdsUncoveredHistoricalWork() async throws {
        let peer = MCPeerID(displayName: "remote|bootstrap-mac")
        var sends: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sends.append(data) }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-mac")
        let covered = makeBatch(idSuffix: 2163)
        try await controller.acceptLocalBatch(covered)
        controller.beginBootstrapForTesting(to: peer)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: sends[0])
        let snapshot = try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: []),
            from: peer
        )

        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id), [covered.id])
        XCTAssertEqual(try MultipeerSyncMessageCoding.decodeMessage(from: sends.last!).kind, .bootstrapSnapshot)
    }

    func testReconnectBootstrapRecoversWithFullUnsentQueueAndDurableLocalObligations() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-full-queue-bootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Mirrors the captured persisted-stuck shape: transport at capacity with local work behind it.
        let unsentURL = directory.appendingPathComponent("unsent-batches.json")
        let localURL = directory.appendingPathComponent("local-obligations.json")
        let unsentQueue = FileBackedSyncBatchQueue(fileURL: unsentURL)
        for index in 0..<100 {
            try unsentQueue.enqueueDurably(makeBatch(idSuffix: 233_000 + index))
        }
        let localQueue = FileBackedSyncConvergenceLocalObligationQueue(fileURL: localURL)
        for index in 0..<36 {
            try localQueue.enqueue(
                SyncConvergenceLocalObligation(
                    legacyBatch: makeBatch(idSuffix: 234_000 + index)
                )
            )
        }

        let peer = MCPeerID(displayName: "remote|myr233-full-queue-mac")
        var sends: [Data] = []
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let controller = try makeController(
            context: container.mainContext,
            unsentBatchQueueFileURL: unsentURL,
            unsentBatchQueue: unsentQueue,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sends.append(data) }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: nil,
            localObligationQueueFileURL: localURL
        )
        _ = coordinator
        controller.recordBootstrapCapabilityForTesting(
            "1",
            forPeerDeviceID: "myr233-full-queue-mac"
        )

        await controller.beginReconnectBootstrapForTesting(to: peer)

        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.count, 100)
        XCTAssertEqual(coordinator.pendingLocalObligationCount, 36)
        let data = try XCTUnwrap(sends.first)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
        XCTAssertEqual(message.kind, .bootstrapSnapshot)
        let snapshot = try JSONDecoder().decode(
            SyncPeerBootstrapSnapshot.self,
            from: message.payload
        )
        XCTAssertEqual(
            snapshot.historyCoverage.count,
            136,
            "Bootstrap must own both full unsent history and durable local obligations without transport promotion."
        )
    }

    func testOrdinaryBatchAcknowledgementWakesPendingLocalObligationAfterCapacityFrees() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-ack-capacity-wake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let unsentURL = directory.appendingPathComponent("unsent-batches.json")
        let localURL = directory.appendingPathComponent("local-obligations.json")
        let unsentQueue = FileBackedSyncBatchQueue(fileURL: unsentURL, limit: 1)
        let occupying = makeBatch(idSuffix: 234_900)
        let local = makeBatch(idSuffix: 234_901)
        try unsentQueue.enqueueDurably(occupying)

        let peer = MCPeerID(displayName: "remote|myr233-ack-capacity-wake")
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let controller = try makeController(
            context: container.mainContext,
            unsentBatchQueueFileURL: unsentURL,
            unsentBatchQueue: unsentQueue,
            connectedPeersProvider: { [] },
            sendBatchDataOperation: { _, _, _ in }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: nil,
            localObligationQueueFileURL: localURL
        )

        _ = await coordinator.submitLocalObligation(
            SyncConvergenceLocalObligation(legacyBatch: local)
        )
        XCTAssertEqual(coordinator.pendingLocalObligationCount, 1)
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id), [occupying.id])

        await controller.handleBatchAcknowledgementForTesting(
            SyncBatchAcknowledgement(batchID: occupying.id),
            from: peer
        )

        XCTAssertEqual(coordinator.pendingLocalObligationCount, 0)
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id), [local.id])
    }

    func testMYR233ResolvedStructuralConflictReappliesBlockedBootstrapAndUpdatesCoverage() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-conflict-bootstrap-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let context = container.mainContext
        let noteID = UUID(uuidString: "23300000-0000-0000-0000-0000000002B1")!
        let createdAt = Date(timeIntervalSinceReferenceDate: 2_339)
        let remoteModifiedAt = createdAt.addingTimeInterval(1)

        let note = Note(title: "Shared", content: "Local")
        note.id = noteID
        note.createdAt = createdAt
        note.modifiedAt = createdAt
        note.isPinned = false
        context.insert(note)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: note,
            in: context
        )
        try context.save()

        let remotePrepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
            noteID: noteID,
            body: "Remote"
        )
        let remoteRecord = remotePrepared.makeRevisionZeroRecord()
        let snapshot = SyncPeerBootstrapSnapshot(
            id: UUID(),
            folders: [],
            notes: [
                SyncPeerBootstrapNoteSnapshot(
                    id: noteID,
                    title: "Shared",
                    body: "Remote",
                    isPinned: false,
                    createdAt: createdAt,
                    modifiedAt: remoteModifiedAt,
                    deletedAt: nil,
                    folderID: nil,
                    formatVersion: remoteRecord.formatVersion,
                    revision: remoteRecord.revision,
                    visibleUTF16Count: remoteRecord.visibleUTF16Count,
                    tombstonedUTF16Count: remoteRecord.tombstonedUTF16Count,
                    payloadByteCount: remoteRecord.payloadByteCount,
                    statePayloadData: remoteRecord.statePayloadData
                )
            ]
        )

        let peerDeviceID = "23300000-0000-0000-0000-0000000002B2"
        let peer = MCPeerID(displayName: "remote|\(peerDeviceID)")
        let conflictStore = SyncConflictStore(
            fileURL: directory.appendingPathComponent("conflicts.json")
        )
        let structuralURL = directory.appendingPathComponent("structural-conflicts.json")
        var sentMessages: [Data] = []
        let controller = MacSyncBatchController(
            context: context,
            conflictStore: conflictStore,
            unsentBatchQueueFileURL: nil,
            startsNetworking: false,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sentMessages.append(data) }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: context,
            syncController: controller,
            conflictStore: conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: nil,
            localObligationQueueFileURL: nil,
            structuralConflictSidecarFileURL: structuralURL
        )
        _ = coordinator

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)

        let firstAcknowledgement = try XCTUnwrap(sentMessages.compactMap { data -> SyncPeerBootstrapAcknowledgement? in
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.kind == .bootstrapAcknowledgement else {
                return nil
            }
            return try? JSONDecoder().decode(
                SyncPeerBootstrapAcknowledgement.self,
                from: message.payload
            )
        }.last)
        XCTAssertEqual(firstAcknowledgement.snapshotID, snapshot.id)
        XCTAssertFalse(firstAcknowledgement.coveredNoteIDs?.contains(noteID) == true)

        let conflict = try XCTUnwrap(
            conflictStore.activeConflicts().first {
                $0.noteID == noteID || $0.entityID == noteID
            }
        )
        let service = MyRAMSyncConflictService(
            context: context,
            store: conflictStore,
            bootstrapStructuralConflictFileURL: structuralURL
        )
        _ = try await service.acceptIncomingChecked(conflict, activeNoteID: nil)
        XCTAssertEqual(note.content, "Remote")

        await controller.resumeBootstrapAfterConflictResolution()

        let acknowledgements = sentMessages.compactMap { data -> SyncPeerBootstrapAcknowledgement? in
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.kind == .bootstrapAcknowledgement else {
                return nil
            }
            return try? JSONDecoder().decode(
                SyncPeerBootstrapAcknowledgement.self,
                from: message.payload
            )
        }
        XCTAssertEqual(acknowledgements.count, 2)
        XCTAssertEqual(acknowledgements.last?.snapshotID, snapshot.id)
        XCTAssertTrue(acknowledgements.last?.coveredNoteIDs?.contains(noteID) == true)
    }

    func testBootstrapDeduplicatesIdenticalCrossDomainBatchAndAckRetiresBothOwners() async throws {
        let batch = makeBatch(idSuffix: 235_001)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [batch],
            localBatches: [batch],
            peerDeviceID: "myr233-duplicate-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)

        let snapshot = try fixture.firstBootstrapSnapshot()
        XCTAssertEqual(snapshot.historyCoverage.map(\.batchID), [batch.id])

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshot.id,
                coveredBatchIDs: [batch.id]
            ),
            from: fixture.peer
        )

        XCTAssertTrue(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 0)
        XCTAssertTrue(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-duplicate-mac")?
                .ordinarySyncReady == true
        )
    }

    func testBootstrapRejectsConflictingCrossDomainDuplicateBeforeTransmission() throws {
        let batch = makeBatch(idSuffix: 235_002)
        let conflicting = batchWithSameID(batch, createdAtOffset: 1)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [batch],
            localBatches: [conflicting],
            peerDeviceID: "myr233-conflict-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)

        XCTAssertTrue(fixture.sentMessages.values.isEmpty)
        XCTAssertNil(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-conflict-mac")
        )
        XCTAssertEqual(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 1)
    }

    func testBootstrapUnsentCleanupFailureRemainsRetryableOnAckReplay() async throws {
        let batch = makeBatch(idSuffix: 235_003)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [batch],
            localBatches: [],
            peerDeviceID: "myr233-unsent-replay-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)
        let snapshot = try fixture.firstBootstrapSnapshot()
        fixture.unsentQueue.injectPersistenceFailureForNextWrite()

        let acknowledgement = SyncPeerBootstrapAcknowledgement(
            snapshotID: snapshot.id,
            coveredBatchIDs: [batch.id]
        )
        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            acknowledgement,
            from: fixture.peer
        )

        XCTAssertEqual(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        XCTAssertFalse(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-unsent-replay-mac")?
                .ordinarySyncReady == true
        )

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            acknowledgement,
            from: fixture.peer
        )

        XCTAssertTrue(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        XCTAssertTrue(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-unsent-replay-mac")?
                .ordinarySyncReady == true
        )
    }

    func testBootstrapPartialCleanupLocalFailureConvergesOnAckReplay() async throws {
        let batch = makeBatch(idSuffix: 235_004)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [batch],
            localBatches: [batch],
            peerDeviceID: "myr233-local-replay-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)
        let snapshot = try fixture.firstBootstrapSnapshot()
        fixture.coordinator.injectLocalBootstrapOwnershipPersistenceFailureForTesting()

        let acknowledgement = SyncPeerBootstrapAcknowledgement(
            snapshotID: snapshot.id,
            coveredBatchIDs: [batch.id]
        )
        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            acknowledgement,
            from: fixture.peer
        )

        XCTAssertTrue(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 1)
        XCTAssertFalse(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-local-replay-mac")?
                .ordinarySyncReady == true
        )

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            acknowledgement,
            from: fixture.peer
        )

        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 0)
        XCTAssertTrue(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-local-replay-mac")?
                .ordinarySyncReady == true
        )
    }

    func testFrozenLocalObligationPromotedWhileAckPendingIsRemovedFromBothDomains() async throws {
        let batch = makeBatch(idSuffix: 235_005)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [],
            localBatches: [batch],
            peerDeviceID: "myr233-moved-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)
        let snapshot = try fixture.firstBootstrapSnapshot()
        try await fixture.controller.acceptLocalBatch(batch)

        XCTAssertEqual(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 1)

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshot.id,
                coveredBatchIDs: [batch.id]
            ),
            from: fixture.peer
        )

        XCTAssertTrue(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 0)
        XCTAssertTrue(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-moved-mac")?
                .ordinarySyncReady == true
        )
    }

    func testFrozenLocalObligationSameIDDifferentContentWhileAckPendingFailsClosed() async throws {
        let batch = makeBatch(idSuffix: 235_006)
        let conflicting = batchWithSameID(batch, createdAtOffset: 1)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [],
            localBatches: [batch],
            peerDeviceID: "myr233-moved-conflict-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)
        let snapshot = try fixture.firstBootstrapSnapshot()
        try await fixture.controller.acceptLocalBatch(conflicting)

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshot.id,
                coveredBatchIDs: [batch.id]
            ),
            from: fixture.peer
        )

        XCTAssertEqual(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [conflicting])
        XCTAssertEqual(fixture.coordinator.pendingLocalObligationCount, 1)
        XCTAssertFalse(
            fixture.controller.bootstrapStateForTesting(peerDeviceID: "myr233-moved-conflict-mac")?
                .ordinarySyncReady == true
        )
    }

    func testBootstrapMutationBetweenFreezePassesRetriesBeforeTransmission() async throws {
        let batch = makeBatch(idSuffix: 235_007)
        let replacement = batchWithSameID(batch, createdAtOffset: 1)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [batch],
            localBatches: [],
            peerDeviceID: "myr233-freeze-race-mac"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        var captureCount = 0
        var mutationError: Error?
        fixture.controller.onBootstrapCandidateCapturedForTesting = {
            captureCount += 1
            guard captureCount == 1 else { return }
            do {
                try fixture.unsentQueue.removeBatches(withIDs: [batch.id])
                try fixture.unsentQueue.enqueueDurably(replacement)
            } catch {
                mutationError = error
            }
        }

        await fixture.controller.beginReconnectBootstrapForTesting(to: fixture.peer)

        XCTAssertNil(mutationError)
        XCTAssertGreaterThanOrEqual(captureCount, 2)
        XCTAssertEqual(fixture.sentMessages.values.count, 1)
        let snapshot = try fixture.firstBootstrapSnapshot()
        XCTAssertEqual(snapshot.historyCoverage.map(\.batchID), [batch.id])
        XCTAssertEqual(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [replacement])
    }

    func testReconnectBootstrapCapturesPendingAccumulatorWorkWithoutQuietWindow() async throws {
        let peer = MCPeerID(displayName: "remote|myr229-accumulator-mac")
        var sends: [Data] = []
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let controller = try makeController(
            context: container.mainContext,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sends.append(data) }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: nil,
            localObligationQueueFileURL: nil
        )
        _ = coordinator
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "myr229-accumulator-mac")
        let operation87 = try makeAnchoredCapturedChange(localCounter: 87)
        let note = Note(title: "Shared", content: "")
        note.id = operation87.change.noteID
        container.mainContext.insert(note)
        _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: note,
            in: container.mainContext
        )
        let initialSnapshot = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
            for: note,
            in: container.mainContext
        )
        guard case .noteBodyTextInsertedAnchored(let inserted) = operation87.change else {
            return XCTFail("Expected operation 87 to be an anchored insertion")
        }
        let finalState = try SyncBatchAnchoredInsertReplay.applying(
            inserted,
            to: initialSnapshot.state
        ).sequenceState
        _ = try NoteSequenceStateFullBodyIntegration.stageSuppliedStateMutation(
            of: note,
            expected: initialSnapshot,
            newBody: finalState.visibleText,
            finalState: finalState,
            in: container.mainContext
        )
        try container.mainContext.save()
        await controller.record(
            operation87,
            at: Date(timeIntervalSince1970: 229)
        )

        await controller.beginReconnectBootstrapForTesting(to: peer)

        let capturedBatch = try XCTUnwrap(
            controller.unsentBatchQueueSnapshotForTesting().pendingBatches.first
        )
        _ = try XCTUnwrap(sends.first)
        XCTAssertEqual(
            controller.bootstrapStateForTesting(peerDeviceID: "myr229-accumulator-mac")?
                .snapshot.historyCoverage.map(\.batchID),
            [capturedBatch.id]
        )
    }

    func testBootstrapPruningFailureKeepsMacBarrierClosedAndHistoryQueued() async throws {
        let peer = MCPeerID(displayName: "remote|bootstrap-mac")
        var sends: [Data] = []
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-216-mac-pruning-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queueURL = directory.appendingPathComponent("unsent-batches.json")
        let queue = FileBackedSyncBatchQueue(fileURL: queueURL)
        let controller = try makeController(
            unsentBatchQueueFileURL: queueURL,
            unsentBatchQueue: queue,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in sends.append(data) }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "bootstrap-mac")
        let historical = makeBatch(idSuffix: 2164)
        try await controller.acceptLocalBatch(historical)
        controller.beginBootstrapForTesting(to: peer)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: sends[0])
        let snapshot = try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)
        queue.injectPersistenceFailureForNextWrite()

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshot.id,
                coveredBatchIDs: [historical.id]
            ),
            from: peer
        )

        XCTAssertFalse(controller.bootstrapStateForTesting(peerDeviceID: "bootstrap-mac")?.ordinarySyncReady == true)
        XCTAssertEqual(queue.pendingBatches, [historical])
        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: queueURL).pendingBatches, [historical])
        XCTAssertEqual(sends.count, 1)
    }

    func testIncapablePeerWithheldStructuralMarksDoNotHeadOfLineBlockCompatibleWork() async throws {
        let peer = MCPeerID(displayName: "remote|incapable-mark-mac")
        var sentBatchIDs: [UUID] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard message.kind == .batchSync else { return }
                sentBatchIDs.append(
                    try MultipeerSyncMessageCoding.decodeBatchPayload(message.payload).batch.id
                )
            }
        )
        controller.recordBootstrapCapabilityForTesting(
            nil,
            forPeerDeviceID: "incapable-mark-mac"
        )
        let markBatch = try makeStructuralMarkBatch(idSuffix: 227_610)
        let compatibleBatch = makeTitleBatch(idSuffix: 227_611)

        try await controller.acceptLocalBatch(markBatch)
        XCTAssertTrue(sentBatchIDs.isEmpty)

        try await controller.acceptLocalBatch(compatibleBatch)

        XCTAssertEqual(sentBatchIDs, [compatibleBatch.id])
        XCTAssertEqual(
            controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id),
            [markBatch.id, compatibleBatch.id]
        )

        let acknowledgementData = try MultipeerSyncMessageCoding.encode(
            kind: .batchAcknowledgement,
            payload: JSONEncoder().encode(
                SyncBatchAcknowledgement(batchID: compatibleBatch.id)
            )
        )
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "Local|local-device")
        )
        controller.session(
            dummySession,
            didReceive: acknowledgementData,
            fromPeer: peer
        )
        await Task.yield()

        XCTAssertEqual(
            controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id),
            [markBatch.id]
        )
    }

    // A peer announces structural marks together with bootstrap v1, so a batch
    // pending from before the restart waits for that bootstrap rather than being
    // sent ahead of it; manifested history replays after the barrier.
    func testPendingMacStructuralMarkBatchSurvivesRestartAndWaitsForAnnouncedBootstrap() async throws {
        let peer = MCPeerID(displayName: "remote|v3-restart-mac")
        let queueURL = temporaryQueueFileURL(named: "MYR227-v3-restart.json")
        addTeardownBlock {
            try? FileManager.default.removeItem(
                at: queueURL.deletingLastPathComponent()
            )
        }
        let batch = try makeStructuralMarkBatch(idSuffix: 227_620)
        var firstSentBatchIDs: [UUID] = []
        let firstController = try makeController(
            unsentBatchQueueFileURL: queueURL,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(
                    from: data
                )
                guard message.kind == .batchSync else { return }
                firstSentBatchIDs.append(
                    try MultipeerSyncMessageCoding.decodeBatchPayload(
                        message.payload
                    ).batch.id
                )
            }
        )
        firstController.recordBootstrapCapabilityForTesting(
            nil,
            forPeerDeviceID: "v3-restart-mac"
        )

        try await firstController.acceptLocalBatch(batch)

        XCTAssertTrue(firstSentBatchIDs.isEmpty)
        XCTAssertEqual(
            firstController.unsentBatchQueueSnapshotForTesting().pendingBatches,
            [batch]
        )

        var secondSentBatchIDs: [UUID] = []
        var secondSentKinds: [MultipeerSyncMessageKind] = []
        let secondController = try makeController(
            unsentBatchQueueFileURL: queueURL,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(
                    from: data
                )
                secondSentKinds.append(message.kind)
                guard message.kind == .batchSync else { return }
                secondSentBatchIDs.append(
                    try MultipeerSyncMessageCoding.decodeBatchPayload(
                        message.payload
                    ).batch.id
                )
            }
        )
        secondController.recordStructuralMarkCapabilityForTesting(
            SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue,
            forPeerDeviceID: "v3-restart-mac"
        )
        secondController.beginBootstrapForTesting(to: peer)
        secondController.flushPendingBatch()
        await waitUntil { secondSentKinds.contains(.bootstrapSnapshot) }

        XCTAssertTrue(secondSentKinds.contains(.bootstrapSnapshot))
        XCTAssertTrue(secondSentBatchIDs.isEmpty)
        XCTAssertEqual(
            secondController.unsentBatchQueueSnapshotForTesting().pendingBatches,
            [batch]
        )
    }

    // A reconnecting iPhone may reuse its MCPeerID. Pinned-text capability
    // announced on an earlier connection never authorizes the later one.
    func testMacPinnedTextCapabilityIgnoresAnnouncementFromEarlierConnectionOfSamePeer() async throws {
        let fixture = try makeMYR233BootstrapFixture(unsentBatches: [], localBatches: [], peerDeviceID: UUID().uuidString)
        defer {
            fixture.controller.stopNetworking()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        fixture.controller.setBootstrapRetryDelayNanosecondsForTesting([60_000_000_000])
        await fixture.controller.connectPinnedTextTransferPeerForTesting(fixture.peer)
        XCTAssertTrue(fixture.controller.permitsPinnedTextTransferForTesting(with: fixture.peer))
        let first = try XCTUnwrap(fixture.controller.peerConnectionForTesting(fixture.peer))

        fixture.controller.recordPeerConnectionStateForTesting(.notConnected, for: fixture.peer)
        fixture.controller.recordPeerConnectionStateForTesting(.connected, for: fixture.peer)
        let second = try XCTUnwrap(fixture.controller.peerConnectionForTesting(fixture.peer))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(fixture.controller.permitsPinnedTextTransferForTesting(with: fixture.peer))

        await fixture.controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: fixture.peer, announcement: .init(), receivedOn: first)
        XCTAssertFalse(fixture.controller.permitsPinnedTextTransferForTesting(with: fixture.peer))

        await fixture.controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: fixture.peer, announcement: .init(), receivedOn: second)
        XCTAssertTrue(fixture.controller.permitsPinnedTextTransferForTesting(with: fixture.peer))
    }

    func testMYR226MacFirstTransferRefreshesAlreadyConnectedBootstrap() async throws {
        let peerDeviceID = UUID().uuidString
        let fixture = try makeMYR233BootstrapFixture(unsentBatches: [], localBatches: [], peerDeviceID: peerDeviceID)
        defer {
            fixture.controller.stopNetworking()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let note = try insertMYR226TransferNote(in: fixture.context)
        let localID = MacSyncDeviceIdentityProvider().currentIdentity().id
        let owner = MacLegacyOutboundOwner(context: fixture.context,
            conflictStore: fixture.controller.conflictStore, deviceID: localID.uuidString)
        let reserver = MYR226MacDispatchReserver(deviceID: localID)
        fixture.controller.setBootstrapRetryDelayNanosecondsForTesting([60_000_000_000])
        await fixture.controller.connectPinnedTextTransferPeerForTesting(fixture.peer)
        let before = try XCTUnwrap(fixture.controller.bootstrapStateForTesting(peerDeviceID: peerDeviceID)?.snapshot)
        XCTAssertNotNil(before.pinnedTextSchemaVersion)
        XCTAssertEqual(before.pendingTransferBaselineNoteIDs, [])
        let original = note.content
        var published = 0
        let committed = try await fixture.controller.commitPinnedTextTransfer(noteID: note.id, expectedBody: original,
            request: .pinSelection(range: NSRange(location: 5, length: 5), expectedText: "same "),
            operationIDReserver: reserver, validateEditor: { true }, didCommit: { saved in
                published += 1
                XCTAssertEqual(saved.content, "same 🌱")
                XCTAssertEqual(saved.pinnedThoughts.map(\.text), ["same "])
                XCTAssertFalse(fixture.context.hasChanges)
            })
        XCTAssertTrue(committed)
        XCTAssertEqual(published, 1)
        fixture.controller.flushPendingBatch()
        await waitUntil(timeout: .seconds(5)) {
            fixture.controller.bootstrapStateForTesting(peerDeviceID: peerDeviceID)?
                .snapshot.pendingTransferBaselineNoteIDs == [note.id]
        }
        let after = try XCTUnwrap(fixture.controller.bootstrapStateForTesting(peerDeviceID: peerDeviceID)?.snapshot)
        XCTAssertNotEqual(after.id, before.id)
        XCTAssertEqual(after.pendingTransferBaselineNoteIDs, [note.id])
        let baseline = try XCTUnwrap(after.notes.first { $0.id == note.id })
        XCTAssertEqual(baseline.body, original)
        XCTAssertEqual(baseline.pinnedText?.count, 0)
        let messages = try fixture.sentMessages.values.map { try MultipeerSyncMessageCoding.decodeMessage(from: $0) }
        let snapshots = try messages.filter { $0.kind == .protectedBootstrapSnapshot }
            .map { try MultipeerSyncMessageCoding.decodeProtectedBootstrapSnapshot($0.payload) }
        XCTAssertEqual(snapshots.map(\.id), [before.id, after.id])
        let deliveries = try messages.filter { $0.kind == .pinnedTextTransfer }
            .map { try MultipeerSyncMessageCoding.decodePinnedTextTransferPayload($0.payload) }
        let delivery = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
        XCTAssertFalse(deliveries.isEmpty)
        XCTAssertTrue(deliveries.allSatisfy { $0 == delivery })
        XCTAssertFalse(messages.contains { $0.kind == .legacySyncEnvelope || $0.kind == .batchSync })
        // Repeated flushes retain both the new frozen baseline and delivery.
        fixture.controller.flushPendingBatch()
        XCTAssertEqual(fixture.controller.bootstrapStateForTesting(peerDeviceID: peerDeviceID)?.snapshotID, after.id)
        XCTAssertEqual(try owner.prepareTransferDelivery(noteID: note.id), delivery)
        XCTAssertEqual(try owner.pendingCount(), 1)
    }

    func testMYR226MacProtectedHistoryCannotReachIncompatiblePeerAfterGroupAck() async throws {
        let peerDeviceID = UUID().uuidString
        let fixture = try makeMYR233BootstrapFixture(unsentBatches: [], localBatches: [], peerDeviceID: peerDeviceID)
        defer {
            fixture.controller.stopNetworking()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let note = try insertMYR226TransferNote(in: fixture.context)
        let localID = MacSyncDeviceIdentityProvider().currentIdentity().id
        let owner = MacLegacyOutboundOwner(context: fixture.context,
            conflictStore: fixture.controller.conflictStore, deviceID: localID.uuidString)
        let committed = try await owner.captureAndCommitTransfer(noteID: note.id, expectedBody: note.content,
            request: .pinSelection(range: NSRange(location: 0, length: 5), expectedText: "same "),
            operationIDReserver: MYR226MacDispatchReserver(deviceID: localID))
        XCTAssertTrue(committed)
        let delivery = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
        XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: delivery)))
        XCTAssertTrue(try owner.pendingTransferNoteIDs().isEmpty)
        XCTAssertEqual(try owner.protectedTransferNoteIDs(), [note.id])
        let pin = try XCTUnwrap(note.pinnedThoughts.first)
        XCTAssertTrue(try owner.mutate(noteID: note.id, .edit(.init(pin), "edited")))
        // Simulate a legacy peer after restart, with no current transfer capability.
        fixture.controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: peerDeviceID)
        await fixture.controller.resolveBootstrapCapabilityFallbackForTesting(peerID: fixture.peer)
        let blocked = SyncBatch(id: UUID(), originDeviceID: localID, createdAt: .now,
            changes: [.noteTitleChanged(.init(noteID: note.id, title: "Protected", modifiedAt: .now))])
        let unrelated = makeTitleBatch(idSuffix: 226601)
        try await fixture.controller.acceptLocalBatch(blocked)
        try await fixture.controller.acceptLocalBatch(unrelated)
        fixture.controller.flushPendingBatch()
        let messages = try fixture.sentMessages.values.map { try MultipeerSyncMessageCoding.decodeMessage(from: $0) }
        XCTAssertFalse(messages.contains { $0.kind == .legacySyncEnvelope || $0.kind == .pinnedTextTransfer })
        XCTAssertEqual(messages.filter { $0.kind == .batchSync }.count, 1)
        XCTAssertEqual(Set(fixture.controller.unsentBatchQueueSnapshotForTesting().pendingBatches.map(\.id)), [blocked.id, unrelated.id])
        XCTAssertEqual(try owner.pendingCount(), 1)
    }

    private func insertMYR226TransferNote(in context: ModelContext) throws -> Note {
        let note = Note(title: "Atomic transfer", content: "same same 🌱")
        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: note.id, body: note.content)
        try NoteSequenceStateFullBodyIntegration.insertNewNote(note, preparedState: prepared, in: context)
        try context.save()
        return note
    }

    func testMacCapabilityAnnouncementResolvesPeerAndStartsBootstrapBeforeBatchSync() async throws {
        let peer = MCPeerID(displayName: "remote|announcement-mac")
        var kinds: [MultipeerSyncMessageKind] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                kinds.append(try MultipeerSyncMessageCoding.decodeMessage(from: data).kind)
            }
        )
        try await controller.acceptLocalBatch(makeBatch(idSuffix: 2165))
        XCTAssertTrue(kinds.isEmpty)

        controller.handleBootstrapCapabilityAnnouncementForTesting(from: peer)

        XCTAssertTrue(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "announcement-mac"))
        XCTAssertEqual(kinds, [.bootstrapSnapshot])
    }

    func testMacUnresolvedPeerFallsBackBeforeBatchSyncAndLateSupportStartsBootstrap() async throws {
        let peer = MCPeerID(displayName: "remote|fallback-mac")
        var kinds: [MultipeerSyncMessageKind] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                kinds.append(try MultipeerSyncMessageCoding.decodeMessage(from: data).kind)
            }
        )
        controller.recordPeerConnectionStateForTesting(.connected, for: peer)
        try await controller.acceptLocalBatch(makeBatch(idSuffix: 2166))
        XCTAssertTrue(kinds.isEmpty)

        await controller.resolveBootstrapCapabilityFallbackForTesting(peerID: peer)
        XCTAssertEqual(kinds, [.batchSync])

        controller.handleBootstrapCapabilityAnnouncementForTesting(from: peer)
        XCTAssertEqual(kinds.last, .bootstrapSnapshot)
    }

    func testMacBootstrapSnapshotSendFailureAutomaticallyRetriesSameSnapshot() async throws {
        let peer = MCPeerID(displayName: "remote|retry-mac")
        var shouldFail = true
        var attemptedSnapshots: [SyncPeerBootstrapSnapshot] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard message.kind == .bootstrapSnapshot else { return }
                let snapshot = try JSONDecoder().decode(
                    SyncPeerBootstrapSnapshot.self,
                    from: message.payload
                )
                attemptedSnapshots.append(snapshot)
                if shouldFail {
                    shouldFail = false
                    throw MacBootstrapSendTestError.injected
                }
            }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "retry-mac")
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            1_000_000,
            1_000_000_000,
            1_000_000_000
        ])

        controller.beginBootstrapForTesting(to: peer)
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertGreaterThanOrEqual(attemptedSnapshots.count, 2)
        XCTAssertEqual(Set(attemptedSnapshots.map(\.id)).count, 1)
        let snapshotID = try XCTUnwrap(attemptedSnapshots.first?.id)
        XCTAssertEqual(
            controller.bootstrapStateForTesting(peerDeviceID: "retry-mac")?.snapshotID,
            snapshotID
        )

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshotID, coveredBatchIDs: []),
            from: peer
        )
        let attemptsAfterAck = attemptedSnapshots.count
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(attemptedSnapshots.count, attemptsAfterAck)
    }

    func testMacBootstrapAckTimeoutRetransmitsSameSnapshotUntilAck() async throws {
        let peer = MCPeerID(displayName: "remote|ack-timeout-mac")
        var attemptedSnapshots: [SyncPeerBootstrapSnapshot] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard message.kind == .bootstrapSnapshot else { return }
                attemptedSnapshots.append(
                    try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)
                )
            }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "ack-timeout-mac")
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            1_000_000,
            1_000_000_000,
            1_000_000_000
        ])

        controller.beginBootstrapForTesting(to: peer)
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertGreaterThanOrEqual(attemptedSnapshots.count, 2)
        XCTAssertEqual(Set(attemptedSnapshots.map(\.id)).count, 1)
        let snapshotID = try XCTUnwrap(attemptedSnapshots.first?.id)

        await controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(snapshotID: snapshotID, coveredBatchIDs: []),
            from: peer
        )
        let attemptsAfterAck = attemptedSnapshots.count
        try await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertEqual(attemptedSnapshots.count, attemptsAfterAck)
        XCTAssertTrue(
            controller.bootstrapStateForTesting(peerDeviceID: "ack-timeout-mac")?.ordinarySyncReady == true
        )
    }

    func testMacDisconnectCancelsPendingBootstrapRetry() async throws {
        let peer = MCPeerID(displayName: "remote|disconnect-mac")
        var snapshotSendCount = 0
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                if try MultipeerSyncMessageCoding.decodeMessage(from: data).kind == .bootstrapSnapshot {
                    snapshotSendCount += 1
                }
            }
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: "disconnect-mac")
        controller.setBootstrapRetryDelayNanosecondsForTesting([
            20_000_000,
            1_000_000_000,
            1_000_000_000
        ])
        controller.beginBootstrapForTesting(to: peer)
        XCTAssertTrue(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "disconnect-mac"))
        let sendsBeforeDisconnect = snapshotSendCount

        controller.handlePeerDisconnectForTesting(peerDeviceID: "disconnect-mac")
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(controller.isBootstrapCapabilityResolvedForTesting(peerDeviceID: "disconnect-mac"))
        XCTAssertNil(controller.bootstrapStateForTesting(peerDeviceID: "disconnect-mac"))
        XCTAssertEqual(snapshotSendCount, sendsBeforeDisconnect)
    }

    func testMacReceiveBootstrapPersistsBeforeAckAndResumesRealPendingWorkAfterSuccessfulAck() async throws {
        let peer = MCPeerID(displayName: "remote|ordering-mac")
        let destinationContainer = try makeInMemoryContainer()
        let destinationContext = destinationContainer.mainContext
        let sourceContainer = try makeInMemoryContainer()
        let sourceContext = sourceContainer.mainContext
        let noteID = UUID(uuidString: "21600000-0000-0000-0000-0000000000A1")!

        let sourceNote = Note(title: "", content: "")
        sourceNote.id = noteID
        sourceContext.insert(sourceNote)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: sourceNote,
            in: sourceContext
        )
        try sourceContext.save()

        let sourceRecord = try XCTUnwrap(
            try sourceContext.fetch(FetchDescriptor<NoteSequenceStateRecord>())
                .first(where: { $0.noteID == noteID })
        )
        let initialState = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
            record: sourceRecord,
            noteID: noteID
        )
        let snapshot = try SyncPeerBootstrapSnapshotPersistence.build(from: sourceContext)
        XCTAssertEqual(snapshot.notes.map(\.id), [noteID])

        let originDeviceID = UUID(uuidString: "21600000-0000-0000-0000-0000000000A2")!
        let change = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: 0,
            text: "A",
            modifiedAt: Date(timeIntervalSince1970: 216),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: SyncOperationID(deviceID: originDeviceID, localCounter: 1),
            state: initialState
        )
        let historicalBatch = SyncBatch(
            id: UUID(uuidString: "21600000-0000-0000-0000-0000000000A3")!,
            originDeviceID: originDeviceID,
            createdAt: Date(timeIntervalSince1970: 216),
            batchSequence: 1,
            changes: [change]
        )

        var acknowledgementAttempts = 0
        var acknowledgementBodies: [String] = []
        var successfulAcknowledgement: SyncPeerBootstrapAcknowledgement?
        let controller = try makeController(
            context: destinationContext,
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard message.kind == .bootstrapAcknowledgement else { return }
                acknowledgementAttempts += 1

                let notes = try destinationContext.fetch(FetchDescriptor<Note>())
                let records = try destinationContext.fetch(
                    FetchDescriptor<NoteSequenceStateRecord>()
                )
                if let note = notes.first(where: { $0.id == noteID }),
                   let record = records.first(where: { $0.noteID == noteID }) {
                    let state = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                        record: record,
                        noteID: noteID
                    )
                    XCTAssertTrue(NoteSequenceStateExactText.matches(note.content, ""))
                    XCTAssertTrue(NoteSequenceStateExactText.matches(state.visibleText, ""))
                    acknowledgementBodies.append(note.content)
                }

                let acknowledgement = try JSONDecoder().decode(
                    SyncPeerBootstrapAcknowledgement.self,
                    from: message.payload
                )
                if acknowledgementAttempts == 1 {
                    throw MacBootstrapSendTestError.injected
                }
                successfulAcknowledgement = acknowledgement
            }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: destinationContext,
            syncController: controller,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: temporaryQueueFileURL(
                named: "ordering-pending-incoming.json"
            ),
            localObligationQueueFileURL: temporaryQueueFileURL(
                named: "ordering-local-obligations.json"
            )
        )
        XCTAssertTrue(coordinator.durablyCaptureIncomingBatch(historicalBatch))
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, 1)

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)

        XCTAssertEqual(acknowledgementAttempts, 1)
        XCTAssertEqual(acknowledgementBodies, [""])
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, 1)
        let persistedBaseline = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<Note>())
                .first(where: { $0.id == noteID })
        )
        XCTAssertTrue(NoteSequenceStateExactText.matches(persistedBaseline.content, ""))

        await controller.receiveBootstrapSnapshotForTesting(snapshot, from: peer)

        XCTAssertEqual(acknowledgementAttempts, 2)
        XCTAssertEqual(acknowledgementBodies, ["", ""])
        XCTAssertEqual(successfulAcknowledgement?.snapshotID, snapshot.id)
        let finalNote = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<Note>())
                .first(where: { $0.id == noteID })
        )
        let finalRecord = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<NoteSequenceStateRecord>())
                .first(where: { $0.noteID == noteID })
        )
        let finalState = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
            record: finalRecord,
            noteID: noteID
        )
        XCTAssertTrue(NoteSequenceStateExactText.matches(finalNote.content, "A"))
        XCTAssertTrue(NoteSequenceStateExactText.matches(finalState.visibleText, "A"))
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, 0)
        _ = coordinator
    }

    func testMYR178MacConsumerUsesSharedMatchingBaseDecisionSemantics() {
        let noteID = UUID(uuidString: "17800000-0000-0000-0000-000000000001")!
        let body = "Mac authoritative body"

        let matching: SyncBatchChange = .noteBodyTextInserted(.init(
            noteID: noteID,
            utf16Offset: 0,
            text: "x",
            modifiedAt: Date(timeIntervalSince1970: 1_780),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: body)
        ))

        let hashless: SyncBatchChange = .noteBodyTextDeleted(.init(
            noteID: noteID,
            utf16Offset: 0,
            utf16Length: 3,
            expectedText: "Mac",
            modifiedAt: Date(timeIntervalSince1970: 1_780)
        ))

        guard case .eligible =
            SyncBatchAnchorlessCompatibilityEvaluator.evaluate(
                change: matching,
                authoritativeBody: body
            )
        else {
            return XCTFail("Expected matching hash eligibility on native Mac")
        }

        XCTAssertEqual(
            SyncBatchAnchorlessCompatibilityEvaluator.evaluate(
                change: hashless,
                authoritativeBody: body
            ),
            .unavailableEvidence(noteID: noteID)
        )
    }

    func testMacControllerDoesNotStartNetworkingBeforeExplicitStart() throws {
        var advertisingCalls = 0
        var browsingCalls = 0

        _ = MacSyncBatchController(
            context: try makeInMemoryContainer().mainContext,
            unsentBatchQueueFileURL: nil,
            startsNetworking: false,
            startAdvertisingOperation: { advertisingCalls += 1 },
            startBrowsingOperation: { browsingCalls += 1 }
        )

        XCTAssertEqual(advertisingCalls, 0)
        XCTAssertEqual(browsingCalls, 0)
    }

    func testMacControllerBootstrapsWithBoundedMultibytePeerIdentityBeforeNetworking() throws {
        var advertisingCalls = 0
        var browsingCalls = 0
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000210")!
        let identity = MacSyncDeviceIdentity(
            id: id,
            displayName: String(repeating: "é", count: 100)
        )

        _ = MacSyncBatchController(
            context: try makeInMemoryContainer().mainContext,
            unsentBatchQueueFileURL: nil,
            startsNetworking: false,
            identityProvider: { identity },
            startAdvertisingOperation: { advertisingCalls += 1 },
            startBrowsingOperation: { browsingCalls += 1 }
        )

        XCTAssertLessThanOrEqual(
            identity.peerDisplayName.utf8.count,
            MacSyncDeviceIdentity.maximumPeerDisplayNameUTF8ByteCount
        )
        XCTAssertTrue(identity.peerDisplayName.hasSuffix("|\(id.uuidString)"))
        XCTAssertEqual(advertisingCalls, 0)
        XCTAssertEqual(browsingCalls, 0)
    }

    func testMacControllerAdvertisingAndBrowsingEachStartExactlyOnce() throws {
        var advertisingCalls = 0
        var browsingCalls = 0
        let controller = MacSyncBatchController(
            context: try makeInMemoryContainer().mainContext,
            unsentBatchQueueFileURL: nil,
            startsNetworking: false,
            startAdvertisingOperation: { advertisingCalls += 1 },
            startBrowsingOperation: { browsingCalls += 1 }
        )

        controller.startNetworkingIfNeeded()
        controller.startNetworkingIfNeeded()

        XCTAssertEqual(advertisingCalls, 1)
        XCTAssertEqual(browsingCalls, 1)
    }

    func testDisconnectedTransportAcceptsByDurablyEnqueuingUnsentBatch() async throws {
        let unsentURL = temporaryQueueFileURL(named: "mac-unsent-batch-queue.json")
        let controller = try makeController(unsentBatchQueueFileURL: unsentURL)
        let batch = makeBatch(idSuffix: 1)

        try await controller.acceptLocalBatch(batch)

        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: unsentURL).pendingBatches, [batch])
        XCTAssertNil(controller.lastErrorMessage)
    }

    func testConnectedTransportSendsAndRetainsLegacyBatchUntilAcknowledgement() async throws {
        let remotePeerID = MCPeerID(displayName: "remote|legacy-outbound")
        let unsentURL = temporaryQueueFileURL(named: "mac-unsent-batch-queue.json")
        var recordedSends: [(data: Data, peers: [MCPeerID], mode: MCSessionSendDataMode)] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: unsentURL,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [remotePeerID] },
            sendBatchDataOperation: { data, peers, mode in
                recordedSends.append((data, peers, mode))
            }
        )
        controller.recordBootstrapCapabilityForTesting(
            nil,
            forPeerDeviceID: "legacy-outbound"
        )
        let batch = makeLegacyBodyBatch(idSuffix: 2)

        XCTAssertTrue(controller.hasConnectedPeers)
        try await controller.acceptLocalBatch(batch)

        let recordedSend = try XCTUnwrap(recordedSends.first)
        XCTAssertEqual(recordedSends.count, 1)
        XCTAssertEqual(recordedSend.peers, [remotePeerID])
        XCTAssertEqual(recordedSend.mode, .reliable)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: recordedSend.data)
        XCTAssertEqual(message.kind, .batchSync)
        XCTAssertEqual(
            try MultipeerSyncMessageCoding.decodeBatchPayload(message.payload).batch,
            batch
        )
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: unsentURL).pendingBatches,
            [batch]
        )
        XCTAssertEqual(controller.lastSyncAt, batch.createdAt)
    }


    func testMYR225LostTitleAckRetransmitsDurableBatchUntilAcknowledged() async throws {
        let peer = MCPeerID(displayName: "phone|title-ack-retry")
        let queueURL = temporaryQueueFileURL(named: "mac-title-ack-retry.json")
        var sent: [SyncBatch] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: queueURL,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let envelope = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                if envelope.kind == .batchSync {
                    sent.append(try MultipeerSyncMessageCoding.decodeBatchPayload(envelope.payload).batch)
                }
            }
        )
        defer { controller.stopNetworking() }
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "title-ack-retry")
        controller.setBatchAckRetryDelaysForTesting([40_000_000])
        let batch = makeTitleBatch(idSuffix: 225911)

        try await controller.acceptLocalBatch(batch)
        XCTAssertEqual(sent, [batch])
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        await waitUntil { sent.count >= 2 }
        XCTAssertEqual(Array(sent.prefix(2)), [batch, batch])
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])

        await controller.handleBatchAcknowledgementForTesting(
            SyncBatchAcknowledgement(batchID: batch.id), from: peer
        )
        XCTAssertTrue(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        let sendsAfterAcknowledgement = sent.count
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(sent.count, sendsAfterAcknowledgement)
    }

    func testMYR225DisconnectPreservesTitleBatchAndCancelsOldSessionRetry() async throws {
        let peer = MCPeerID(displayName: "phone|title-disconnect")
        let queueURL = temporaryQueueFileURL(named: "mac-title-disconnect.json")
        var connected = [peer]
        var sent: [SyncBatch] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: queueURL,
            unsentBatchQueue: nil,
            connectedPeersProvider: { connected },
            sendBatchDataOperation: { data, _, _ in
                let envelope = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                if envelope.kind == .batchSync {
                    sent.append(try MultipeerSyncMessageCoding.decodeBatchPayload(envelope.payload).batch)
                }
            }
        )
        defer { controller.stopNetworking() }
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "title-disconnect")
        controller.setBatchAckRetryDelaysForTesting([50_000_000])
        let batch = makeTitleBatch(idSuffix: 225912)
        try await controller.acceptLocalBatch(batch)
        XCTAssertEqual(sent, [batch])
        connected = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: "title-disconnect")
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(sent, [batch])
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        connected = [peer]
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "title-disconnect")
        controller.flushPendingBatch()
        await waitUntil { sent.count >= 2 }
        XCTAssertEqual(Array(sent.prefix(2)), [batch, batch])
    }

    func testMYR225FailedSendsRetainRetryOwnershipUntilAcknowledged() async throws {
        let peer = MCPeerID(displayName: "phone|title-send-retry")
        let queueURL = temporaryQueueFileURL(named: "mac-title-send-retry.json")
        let batch = makeTitleBatch(idSuffix: 225913)
        var attempted: [SyncBatch] = []
        var delivered: [SyncBatch] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: queueURL,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                let envelope = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard envelope.kind == .batchSync else { return }
                let sent = try MultipeerSyncMessageCoding.decodeBatchPayload(envelope.payload).batch
                attempted.append(sent)
                // Fail both the initial send and a later ACK-timeout resend.
                if attempted.count == 1 || attempted.count == 3 {
                    throw NSError(domain: "MYR225InjectedTransportFailure", code: 1)
                }
                delivered.append(sent)
            }
        )
        defer { controller.stopNetworking() }
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "title-send-retry")
        controller.setBatchAckRetryDelaysForTesting([40_000_000])

        try await controller.acceptLocalBatch(batch)
        XCTAssertEqual(attempted, [batch])
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        await waitUntil { delivered.count >= 2 }
        XCTAssertEqual(Array(attempted.prefix(4)), [batch, batch, batch, batch])
        XCTAssertEqual(Array(delivered.prefix(2)), [batch, batch])
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])

        await controller.handleBatchAcknowledgementForTesting(
            SyncBatchAcknowledgement(batchID: batch.id), from: peer
        )
        XCTAssertTrue(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        let attemptsAfterAcknowledgement = attempted.count
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(attempted.count, attemptsAfterAcknowledgement)
    }

    func testMYR225PartialDisconnectPreservesRetryForRemainingPeer() async throws {
        let departing = MCPeerID(displayName: "phone|title-departing")
        let remaining = MCPeerID(displayName: "phone|title-remaining")
        var connected = [departing, remaining]
        let batch = makeTitleBatch(idSuffix: 225914)
        var sent: [SyncBatch] = []
        var recipients: [[MCPeerID]] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(named: "mac-title-partial-disconnect.json"),
            unsentBatchQueue: nil,
            connectedPeersProvider: { connected },
            sendBatchDataOperation: { data, peers, _ in
                let envelope = try MultipeerSyncMessageCoding.decodeMessage(from: data)
                guard envelope.kind == .batchSync else { return }
                sent.append(try MultipeerSyncMessageCoding.decodeBatchPayload(envelope.payload).batch)
                recipients.append(peers)
            }
        )
        defer { controller.stopNetworking() }
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "title-departing")
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "title-remaining")
        controller.setBatchAckRetryDelaysForTesting([50_000_000])

        try await controller.acceptLocalBatch(batch)
        XCTAssertEqual(sent, [batch])
        XCTAssertEqual(Set(recipients.first ?? []), Set([departing, remaining]))
        connected = [remaining]
        controller.handlePeerDisconnectForTesting(peerDeviceID: "title-departing")

        await waitUntil { sent.count >= 2 }
        XCTAssertEqual(Array(sent.prefix(2)), [batch, batch])
        XCTAssertEqual(recipients.dropFirst().first, [remaining])
        XCTAssertEqual(controller.unsentBatchQueueSnapshotForTesting().pendingBatches, [batch])
        await controller.handleBatchAcknowledgementForTesting(
            SyncBatchAcknowledgement(batchID: batch.id), from: remaining
        )
        XCTAssertTrue(controller.unsentBatchQueueSnapshotForTesting().pendingBatches.isEmpty)
        let sendsAfterAcknowledgement = sent.count
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(sent.count, sendsAfterAcknowledgement)
    }

    func testMYR221BatchAcceptedDuringActiveDrainRetainsAcknowledgementOwnership() async throws {
        let senderPeerID = MCPeerID(displayName: "remote|compatible-redelivery-sender")
        let receiverPeerID = MCPeerID(displayName: "remote|compatible-redelivery-receiver")
        let senderUnsentURL = temporaryQueueFileURL(named: "mac-unsent-batch-queue.json")
        let receiverPendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-batch-queue.json")
        var senderSends: [Data] = []
        var receiverSends: [Data] = []

        let sender = MacSyncBatchController(
            context: try makeInMemoryContainer().mainContext,
            unsentBatchQueueFileURL: senderUnsentURL,
            startsNetworking: false,
            connectedPeersProvider: { [receiverPeerID] },
            sendBatchDataOperation: { data, _, _ in senderSends.append(data) }
        )
        sender.recordBootstrapCapabilityForTesting(
            nil,
            forPeerDeviceID: "compatible-redelivery-receiver"
        )
        let receiverContainer = try makeInMemoryContainer()
        let receiverContext = receiverContainer.mainContext
        let receiver = MacSyncBatchController(
            context: receiverContext,
            unsentBatchQueueFileURL: nil,
            startsNetworking: false,
            connectedPeersProvider: { [senderPeerID] },
            sendBatchDataOperation: { data, _, _ in receiverSends.append(data) }
        )
        let noteA = Note(title: "Drain holder", content: "A0")
        noteA.id = UUID(uuidString: "17800000-0000-0000-0000-000000000241")!
        let noteB = Note(title: "FIFO target", content: "B0")
        noteB.id = UUID(uuidString: "17800000-0000-0000-0000-000000000242")!
        let noteC = Note(title: "Unrelated deferred target", content: "C0")
        noteC.id = UUID(uuidString: "17800000-0000-0000-0000-000000000243")!
        receiverContext.insert(noteA)
        receiverContext.insert(noteB)
        receiverContext.insert(noteC)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: noteA, in: receiverContext)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: noteB, in: receiverContext)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(for: noteC, in: receiverContext)
        try receiverContext.save()

        let boundaryReached = expectation(description: "Batch A holds the active drain")
        var boundaryContinuation: CheckedContinuation<MacIncomingBoundaryResult, Never>?
        var didSuspendBatchA = false
        let coordinator = MacSyncConvergenceCoordinator(
            context: receiverContext,
            syncController: receiver,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { noteIDs in
                    if noteIDs.contains(noteA.id), !didSuspendBatchA {
                        didSuspendBatchA = true
                        return await withCheckedContinuation { continuation in
                            boundaryContinuation = continuation
                            boundaryReached.fulfill()
                        }
                    }
                    return .ready
                }
            ),
            pendingIncomingQueueFileURL: receiverPendingURL,
            localObligationQueueFileURL: nil
        )
        let batchA = makeCompatibleBodyBatch(
            idSuffix: 241,
            noteID: noteA.id,
            base: "A0",
            inserted: "-hold"
        )
        let batchB = makeCompatibleBodyBatch(
            idSuffix: 242,
            noteID: noteB.id,
            base: "B0",
            inserted: "-once"
        )
        let unrelatedDeferredBatch = SyncBatch(
            id: UUID(uuidString: "17800000-0000-0000-0000-000000000243")!,
            originDeviceID: UUID(uuidString: "17800000-0000-0000-0000-000000000244")!,
            createdAt: Date(timeIntervalSince1970: 243),
            changes: [.noteBodyTextInserted(.init(
                noteID: noteC.id,
                utf16Offset: noteC.content.utf16.count,
                text: "-deferred",
                modifiedAt: Date(timeIntervalSince1970: 243)
            ))]
        )
        let receiverSession = MCSession(
            peer: MCPeerID(displayName: "local|compatible-redelivery-receiver"),
            securityIdentity: nil,
            encryptionPreference: .required
        )
        let senderSession = MCSession(
            peer: MCPeerID(displayName: "local|compatible-redelivery-sender"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        XCTAssertTrue(coordinator.durablyCaptureIncomingBatch(batchA))
        let activeDrain = Task { await coordinator.submitRemoteBatch(batchA) }
        await fulfillment(of: [boundaryReached], timeout: 1)

        try await sender.acceptLocalBatch(batchB)
        await waitUntil { senderSends.count == 1 }
        receiver.session(receiverSession, didReceive: senderSends[0], fromPeer: senderPeerID)
        XCTAssertTrue(coordinator.durablyCaptureIncomingBatch(unrelatedDeferredBatch))
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(FileBackedSyncBatchQueue(fileURL: receiverPendingURL).contains(batchB.id))
        XCTAssertTrue(
            receiverSends.allSatisfy { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return true
                }
                return acknowledgement.batchID != batchB.id
            }
        )
        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: senderUnsentURL).pendingBatches, [batchB])
        XCTAssertEqual(noteB.content, "B0")

        boundaryContinuation?.resume(returning: .ready)
        await waitUntil {
            noteB.content == "B0-once" &&
            receiverSends.contains { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batchB.id
            }
        }

        let sentBatches = try senderSends.map { data in
            let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
            return try MultipeerSyncMessageCoding.decodeBatchPayload(message.payload).batch
        }
        XCTAssertEqual(sentBatches, [batchB])

        let acknowledgementData = try XCTUnwrap(
            receiverSends.first { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batchB.id
            }
        )
        sender.session(senderSession, didReceive: acknowledgementData, fromPeer: receiverPeerID)
        await waitUntil { FileBackedSyncBatchQueue(fileURL: senderUnsentURL).pendingBatches.isEmpty }

        let batchBAcknowledgementCount = receiverSends.reduce(into: 0) { count, data in
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.kind == .batchAcknowledgement,
                  let acknowledgement = try? JSONDecoder().decode(
                    SyncBatchAcknowledgement.self,
                    from: message.payload
                  ), acknowledgement.batchID == batchB.id else {
                return
            }
            count += 1
        }
        XCTAssertEqual(batchBAcknowledgementCount, 1)
        XCTAssertEqual(noteB.content, "B0-once")
        let activeDrainDisposition = await activeDrain.value
        XCTAssertEqual(activeDrainDisposition, .acknowledgementPermitted)
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: receiverPendingURL).pendingBatches,
            [unrelatedDeferredBatch]
        )
        XCTAssertNil(receiver.lastSyncAt)
        _ = coordinator
    }

    func testSessionLevelLegacyBatchAcknowledgesOnlyAfterDurableCapture() async throws {
        let pendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-batch-queue.json")
        let remotePeerID = MCPeerID(displayName: "remote|legacy-inbound")
        var recordedSends: [Data] = []
        var pendingSnapshotAtSend: FileBackedSyncBatchQueueSnapshot?
        let acknowledgementSent = expectation(description: "Legacy batch acknowledgement sent")
        let boundaryReached = expectation(description: "Durable capture precedes incorporation")
        var boundaryContinuation: CheckedContinuation<MacIncomingBoundaryResult, Never>?
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [remotePeerID] },
            sendBatchDataOperation: { data, _, _ in
                recordedSends.append(data)
                pendingSnapshotAtSend = FileBackedSyncBatchQueue(
                    fileURL: pendingURL
                ).snapshot()
                acknowledgementSent.fulfill()
            }
        )
        let container = try makeInMemoryContainer()
        let note = Note(title: "Legacy", content: "")
        note.id = UUID(uuidString: "17100000-0000-0000-0000-0000000000BA")!
        container.mainContext.insert(note)
        try container.mainContext.save()
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in
                    await withCheckedContinuation { continuation in
                        boundaryContinuation = continuation
                        boundaryReached.fulfill()
                    }
                }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let batch = makeLegacyBodyBatch(idSuffix: 3)
        let data = try MultipeerSyncMessageCoding.encodeBatch(batch)
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "local|legacy-inbound"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(dummySession, didReceive: data, fromPeer: remotePeerID)
        await fulfillment(of: [boundaryReached], timeout: 1)
        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches, [batch])
        XCTAssertTrue(recordedSends.isEmpty)

        boundaryContinuation?.resume(returning: .ready)
        await fulfillment(of: [acknowledgementSent], timeout: 1)

        let recordedData = try XCTUnwrap(recordedSends.first)
        XCTAssertEqual(recordedSends.count, 1)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: recordedData)
        XCTAssertEqual(message.kind, .batchAcknowledgement)
        XCTAssertEqual(
            try JSONDecoder().decode(
                SyncBatchAcknowledgement.self,
                from: message.payload
            ).batchID,
            batch.id
        )
        XCTAssertEqual(pendingSnapshotAtSend?.pendingBatches, [])
        XCTAssertEqual(note.content, "A")
        _ = coordinator
    }

    func testMYR233DurableSamePeerRedeliveryRetriesDeferredConvergenceAndRejectsWrongPeer() async throws {
        let pendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-batch-queue.json")
        let batch = makeLegacyBodyBatch(idSuffix: 233_011)
        let noteID = UUID(uuidString: "17100000-0000-0000-0000-0000000000BA")!
        let originalPeerDeviceID = batch.originDeviceID.uuidString
        let originalPeerID = MCPeerID(displayName: "remote|\(originalPeerDeviceID)")
        let wrongPeerID = MCPeerID(
            displayName: "remote|23300000-0000-0000-0000-000000000BAD"
        )
        var recordedSends: [Data] = []
        var boundaryReady = false

        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: { [originalPeerID, wrongPeerID] },
            sendBatchDataOperation: { data, _, _ in recordedSends.append(data) }
        )
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let note = Note(title: "Retry", content: "")
        note.id = noteID
        container.mainContext.insert(note)
        try container.mainContext.save()
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in
                    boundaryReady ? .ready : .staleLocalState(noteID: noteID)
                }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let data = try MultipeerSyncMessageCoding.encodeBatch(batch)
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "local|myr233-durable-redelivery"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(dummySession, didReceive: data, fromPeer: originalPeerID)
        await waitUntil(timeout: .seconds(2)) {
            FileBackedSyncBatchQueue(fileURL: pendingURL).contains(batch.id)
                && controller.lastErrorMessage != nil
        }

        XCTAssertTrue(FileBackedSyncBatchQueue(fileURL: pendingURL).contains(batch.id))
        XCTAssertTrue(recordedSends.isEmpty)
        XCTAssertEqual(note.content, "")

        boundaryReady = true
        controller.session(dummySession, didReceive: data, fromPeer: wrongPeerID)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(FileBackedSyncBatchQueue(fileURL: pendingURL).contains(batch.id))
        XCTAssertTrue(recordedSends.isEmpty)
        XCTAssertEqual(note.content, "")

        controller.session(dummySession, didReceive: data, fromPeer: originalPeerID)
        await waitUntil(timeout: .seconds(2)) {
            recordedSends.contains { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batch.id
            }
        }

        XCTAssertFalse(FileBackedSyncBatchQueue(fileURL: pendingURL).contains(batch.id))
        XCTAssertEqual(note.content, "A")
        XCTAssertTrue(
            recordedSends.contains { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batch.id
            }
        )
        _ = coordinator
    }

    func testMYR233DurableCaptureRejectsSameIDDifferentContentRedelivery() throws {
        let pendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-duplicate-content.json")
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil
        )
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let original = makeLegacyBodyBatch(idSuffix: 233_012)
        let noteID = UUID(uuidString: "17100000-0000-0000-0000-0000000000BA")!
        let conflicting = SyncBatch(
            id: original.id,
            originDeviceID: original.originDeviceID,
            createdAt: original.createdAt,
            batchSequence: original.batchSequence,
            changes: [
                .noteBodyTextInserted(.init(
                    noteID: noteID,
                    utf16Offset: 0,
                    text: "B",
                    modifiedAt: original.createdAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: "")
                ))
            ]
        )

        XCTAssertTrue(coordinator.durablyCaptureIncomingBatch(original))
        XCTAssertFalse(
            coordinator.durablyCaptureIncomingBatch(conflicting),
            "A same-ID/different-content redelivery must not borrow the original durable batch's ACK ownership."
        )
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches,
            [original]
        )
    }

    func testSessionLevelHashlessBodyBatchRemainsDurableWithoutAcknowledgement() async throws {
        let pendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-batch-queue.json")
        let remotePeerID = MCPeerID(displayName: "remote|hashless-inbound")
        var recordedSends: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: nil,
            sendBatchDataOperation: { data, _, _ in recordedSends.append(data) }
        )
        let container = try makeInMemoryContainer()
        let noteID = UUID(uuidString: "17800000-0000-0000-0000-0000000000A1")!
        let note = Note(title: "Local", content: "local")
        note.id = noteID
        container.mainContext.insert(note)
        try container.mainContext.save()
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let batch = SyncBatch(
            id: UUID(uuidString: "17800000-0000-0000-0000-0000000000A2")!,
            originDeviceID: UUID(uuidString: "17800000-0000-0000-0000-0000000000A3")!,
            createdAt: Date(timeIntervalSince1970: 1780),
            changes: [.noteBodyTextInserted(.init(
                noteID: noteID,
                utf16Offset: 5,
                text: "!",
                modifiedAt: Date(timeIntervalSince1970: 1781)
            ))]
        )
        let data = try MultipeerSyncMessageCoding.encodeBatch(batch)
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "local|hashless-inbound"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(dummySession, didReceive: data, fromPeer: remotePeerID)
        try await Task.sleep(for: .milliseconds(100))
        controller.session(dummySession, didReceive: data, fromPeer: remotePeerID)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(recordedSends.isEmpty)
        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches, [batch])
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, 1)
        XCTAssertEqual(note.content, "local")
        XCTAssertNil(controller.lastSyncAt)
    }

    func testConnectedAnchoredLocalBatchIsDurablyQueuedWithoutCompatiblePeer() async throws {
        let unsentURL = temporaryQueueFileURL(named: "mac-unsent-batch-queue.json")
        let remotePeerID = MCPeerID(displayName: "remote|anchored-outbound")
        let queue = FileBackedSyncBatchQueue(fileURL: unsentURL)
        var recordedSends: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: queue,
            connectedPeersProvider: { [remotePeerID] },
            sendBatchDataOperation: { data, _, _ in recordedSends.append(data) }
        )
        let batch = try makeAnchoredBatch()
        XCTAssertTrue(controller.hasConnectedPeers)

        try await controller.acceptLocalBatch(batch)

        XCTAssertTrue(recordedSends.isEmpty)
        XCTAssertEqual(queue.pendingBatches, [batch])
        XCTAssertEqual(queue.pendingCount, 1)
        XCTAssertNotNil(try dataIfPresent(at: unsentURL))
        XCTAssertNil(controller.lastSyncAt)
        XCTAssertTrue(controller.hasConnectedPeers)
    }

    func testDirectReceiveRejectsAnchoredBatchBeforeCoordinatorSubmission() async throws {
        let controller = try makeController(unsentBatchQueueFileURL: nil)
        let batch = try makeAnchoredBatch()

        controller.receive(batch)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(controller.pendingIncomingBatchCount, 0)
        XCTAssertNil(controller.lastSyncAt)
    }

    func testSessionLevelAnchoredBatchRejectsBeforeCaptureAcknowledgementOrStatus() async throws {
        let pendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-batch-queue.json")
        let remotePeerID = MCPeerID(displayName: "remote|anchored-inbound")
        var recordedSends: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: nil,
            sendBatchDataOperation: { data, _, _ in recordedSends.append(data) }
        )
        let container = try makeInMemoryContainer()
        var boundaryCalls = 0
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in
                    boundaryCalls += 1
                    return .ready
                }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let batch = try makeAnchoredBatch()
        let beforeSnapshot = FileBackedSyncBatchQueue(fileURL: pendingURL).snapshot()
        let beforeBytes = try dataIfPresent(at: pendingURL)
        let beforePendingCount = coordinator.pendingIncomingBatchCount
        let lastSyncAtBefore = controller.lastSyncAt
        let lastConnectionEventBefore = controller.lastConnectionEvent
        let data = try MultipeerSyncMessageCoding.encode(
            kind: .batchSync,
            payload: SyncBatchEnvelopeCodec.encode(batch: batch)
        )
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "local|anchored-inbound"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(dummySession, didReceive: data, fromPeer: remotePeerID)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(recordedSends.isEmpty)
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, beforePendingCount)
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).snapshot(),
            beforeSnapshot
        )
        XCTAssertEqual(try dataIfPresent(at: pendingURL), beforeBytes)
        XCTAssertEqual(controller.lastSyncAt, lastSyncAtBefore)
        XCTAssertEqual(controller.lastConnectionEvent, lastConnectionEventBefore)
        XCTAssertEqual(boundaryCalls, 0)
    }

    func testOuterSchemaZeroRejectsBatchBeforeControllerSideEffects() async throws {
        try await assertInvalidOuterBatchSchemaRejected(
            schemaVersion: 0,
            peerDeviceID: "outer-schema-zero",
            batchIDSuffix: 4
        )
    }

    func testOuterSchemaNegativeOneRejectsBatchBeforeControllerSideEffects() async throws {
        try await assertInvalidOuterBatchSchemaRejected(
            schemaVersion: -1,
            peerDeviceID: "outer-schema-negative-one",
            batchIDSuffix: 5
        )
    }

    func testFailedDurableUnsentEnqueueThrowsAndLeavesQueueUnchanged() async throws {
        let unsentURL = temporaryQueueFileURL(named: "mac-unsent-batch-queue.json")
        let queue = FileBackedSyncBatchQueue(fileURL: unsentURL)
        let existing = makeBatch(idSuffix: 1)
        try queue.enqueueDurably(existing)
        let before = queue.snapshot()
        let beforeBytes = try Data(contentsOf: unsentURL)
        let failingQueue = FileBackedSyncBatchQueue(fileURL: unsentURL)
        failingQueue.injectPersistenceFailureForNextWrite()
        let controller = try makeController(unsentBatchQueue: failingQueue)
        let batch = makeBatch(idSuffix: 2)

        var thrownError: Error?
        do {
            try await controller.acceptLocalBatch(batch)
        } catch {
            thrownError = error
        }
        XCTAssertNotNil(thrownError)
        XCTAssertEqual(failingQueue.snapshot().pendingBatches, before.pendingBatches)
        XCTAssertEqual(try Data(contentsOf: unsentURL), beforeBytes)
        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: unsentURL).snapshot(), before)
    }

    func testReceiveDoesNotIndependentlyEnqueueRemoteBatchBeforeRuntimeSubmission() async throws {
        let pendingURL = temporaryQueueFileURL(named: "mac-pending-incoming-batch-queue.json")
        let controller = try makeController(unsentBatchQueueFileURL: nil)
        let container = try makeInMemoryContainer()
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(prepareForIncomingBodyMutation: { _ in .ready }),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let emptyBatch = makeBatch(idSuffix: 1)

        controller.receive(emptyBatch)
        try? await Task.sleep(nanoseconds: 50_000_000)
        _ = coordinator

        XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: pendingURL).pendingBatches, [])
        XCTAssertEqual(controller.pendingIncomingBatchCount, 0)
    }

    func testQuarantinedConvergenceStatusPreservesWorkReason() throws {
        let controller = try makeController(unsentBatchQueueFileURL: nil)
        let item = SyncConvergenceQuarantinedItem(
            domain: .localObligation,
            batchID: UUID(uuidString: "00000000-0000-0000-0000-000000000201")!,
            affectedNoteIDs: [UUID(uuidString: "00000000-0000-0000-0000-000000000202")!],
            originDeviceID: UUID(uuidString: "00000000-0000-0000-0000-000000000203")!,
            reason: .localEvidenceBaseHashMismatch
        )
        let work = SyncConvergenceQuarantinedWork(items: [item])

        controller.markConvergenceQuarantined(work)

        XCTAssertEqual(controller.quarantinedWork, work)
        XCTAssertNotEqual(
            controller.lastErrorMessage,
            SyncBatchDrainFailureClassifier.userMessage(
                for: SyncBatchDrainFailure(batchID: item.batchID, kind: .corruptHistory)
            )
        )
    }

    func testMYR238DiagnosticControlLivesOutsideSelectableNoteList() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        try ProtectedRepositoryAuditPolicy.skipIfNeeded(repositoryURL: repository)
        let source = try String(
            contentsOf: repository.appendingPathComponent("MyRAM/Mac/MyRAMMacRootView.swift"),
            encoding: .utf8
        )
        let noteListStart = try XCTUnwrap(source.range(of: "private struct MacNoteListView: View"))
        let statusStart = try XCTUnwrap(source.range(of: "private struct MacSyncStatusView: View"))
        let noteList = source[noteListStart.lowerBound..<statusStart.lowerBound]
        let syncPanel = try XCTUnwrap(noteList.range(of: "MacSyncStatusView(syncController: syncController)"))
        let selectableList = try XCTUnwrap(noteList.range(of: "List(selection: selectedBinding)"))
        XCTAssertLessThan(syncPanel.lowerBound, selectableList.lowerBound)

        let sheetStart = try XCTUnwrap(source.range(of: "private struct MacSyncReadOnlyDiagnosticsSheet: View"))
        let nextType = try XCTUnwrap(source.range(
            of: "enum MacMarkdownModeBindingFactory",
            range: sheetStart.upperBound..<source.endIndex
        ))
        let statusView = source[statusStart.lowerBound..<sheetStart.lowerBound]
        let sheetView = source[sheetStart.lowerBound..<nextType.lowerBound]
        XCTAssertTrue(statusView.contains("Button(\"Sync diagnostics (read only)\")"))
        XCTAssertTrue(statusView.contains(".sheet(isPresented: $showingSyncDiagnostics)"))
        XCTAssertTrue(statusView.contains(".buttonStyle(.borderless)"))
        XCTAssertFalse(statusView.contains("DisclosureGroup("))
        XCTAssertTrue(sheetView.contains("syncController.readOnlySyncDiagnostics"))
        XCTAssertTrue(sheetView.contains("Button(\"Copy diagnostics\")"))
        XCTAssertFalse(sheetView.contains("flushPendingBatch("))
        XCTAssertFalse(sheetView.contains("invite("))
    }

    func testMYR238ReadOnlyDiagnosticsRetainQuarantineAndHideRawIdentifiers() throws {
        let controller = try makeController(unsentBatchQueueFileURL: nil)
        let batchID = UUID(uuidString: "23800000-0000-0000-0000-000000000101")!
        let noteID = UUID(uuidString: "23800000-0000-0000-0000-000000000102")!
        let originID = UUID(uuidString: "23800000-0000-0000-0000-000000000103")!
        let item = SyncConvergenceQuarantinedItem(
            domain: .localObligation,
            batchID: batchID,
            affectedNoteIDs: [noteID],
            originDeviceID: originID,
            reason: .localEvidenceBaseHashMismatch
        )
        let work = SyncConvergenceQuarantinedWork(items: [item])
        controller.markConvergenceQuarantined(work)
        let retainedMessage = controller.lastErrorMessage

        let snapshot = controller.readOnlySyncDiagnostics

        XCTAssertEqual(snapshot, controller.readOnlySyncDiagnostics)
        XCTAssertTrue(snapshot.contains("schema=myram.mac.sync-diagnostics.v1"))
        XCTAssertTrue(snapshot.contains("quarantine_count=1"))
        XCTAssertTrue(snapshot.contains("domain:localObligation,reason:localEvidenceBaseHashMismatch"))
        XCTAssertTrue(snapshot.contains("affected_notes:1"))
        XCTAssertTrue(snapshot.contains("mc_session_connected_count=0"))
        XCTAssertTrue(snapshot.contains("ack_outbox_count=0"))
        XCTAssertTrue(snapshot.contains("awaiting_delivery_ack_count=0"))
        XCTAssertFalse(snapshot.contains(batchID.uuidString))
        XCTAssertFalse(snapshot.contains(noteID.uuidString))
        XCTAssertFalse(snapshot.contains(originID.uuidString))
        XCTAssertEqual(controller.quarantinedWork, work)
        XCTAssertEqual(controller.lastErrorMessage, retainedMessage)
    }

    func testMYR238PartialBaselineDiagnosticsExposeMissingHashesWithoutMutatingQueues() async throws {
        let batch = makeBatch(idSuffix: 238_017)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [batch],
            localBatches: [],
            peerDeviceID: "myr238-partial-coverage"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let coveredNoteID = UUID(uuidString: "23800000-0000-0000-0000-000000000201")!
        let uncoveredNoteID = UUID(uuidString: "23800000-0000-0000-0000-000000000202")!
        for (id, body) in [(coveredNoteID, "Covered test text"), (uncoveredNoteID, "Hidden test text")] {
            let note = Note(title: "Test note", content: body)
            note.id = id
            fixture.context.insert(note)
            try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                for: note, in: fixture.context
            )
        }
        try fixture.context.save()

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)
        let snapshot = try fixture.firstBootstrapSnapshot()
        XCTAssertEqual(Set(snapshot.notes.map(\.id)), [coveredNoteID, uncoveredNoteID])
        let before = fixture.unsentQueue.snapshot()

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshot.id,
                coveredBatchIDs: [],
                coveredNoteIDs: [coveredNoteID]
            ),
            from: fixture.peer
        )
        let diagnostic = fixture.controller.readOnlySyncDiagnostics
        XCTAssertEqual(diagnostic, fixture.controller.readOnlySyncDiagnostics)
        XCTAssertTrue(diagnostic.contains(
            "state:partial_note_baseline,expected_notes:2,acknowledged_notes:1,missing_notes:1"
        ))
        XCTAssertTrue(diagnostic.contains("cause:empty_history"))
        XCTAssertTrue(diagnostic.contains("withheld_historical_batches:1"))
        XCTAssertFalse(diagnostic.contains(coveredNoteID.uuidString))
        XCTAssertFalse(diagnostic.contains(uncoveredNoteID.uuidString))
        XCTAssertFalse(diagnostic.contains("Covered test text"))
        XCTAssertFalse(diagnostic.contains("Hidden test text"))
        XCTAssertEqual(fixture.unsentQueue.snapshot(), before)
        XCTAssertFalse(fixture.controller.bootstrapStateForTesting(
            peerDeviceID: "myr238-partial-coverage"
        )?.ordinarySyncReady == true)
    }

    func testMYR238AbsentManifestReferenceDiagnosticsStayHashedAndPreserveQueue() async throws {
        let historical = makeLegacyBodyBatch(idSuffix: 238_018)
        let fixture = try makeMYR233BootstrapFixture(
            unsentBatches: [historical],
            localBatches: [],
            peerDeviceID: "myr238-absent-reference"
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let presentNoteID = UUID(uuidString: "23800000-0000-0000-0000-000000000203")!
        let absentNoteID = UUID(uuidString: "17100000-0000-0000-0000-0000000000BA")!
        let note = Note(title: "Present test note", content: "Present test body")
        note.id = presentNoteID
        fixture.context.insert(note)
        try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
            for: note, in: fixture.context
        )
        try fixture.context.save()

        fixture.controller.beginBootstrapForTesting(to: fixture.peer)
        let snapshot = try fixture.firstBootstrapSnapshot()
        XCTAssertEqual(Set(snapshot.notes.map(\.id)), [presentNoteID])
        XCTAssertTrue(snapshot.historyCoverage.isEmpty)
        let before = fixture.unsentQueue.snapshot()

        await fixture.controller.handleBootstrapAcknowledgementForTesting(
            SyncPeerBootstrapAcknowledgement(
                snapshotID: snapshot.id,
                coveredBatchIDs: [],
                coveredNoteIDs: [presentNoteID]
            ),
            from: fixture.peer
        )

        let diagnostic = fixture.controller.readOnlySyncDiagnostics
        let withheld = try XCTUnwrap(
            diagnostic.split(separator: "\n").first {
                $0.contains("cause:absent_from_manifest")
            }
        )
        XCTAssertTrue(withheld.contains("frozen_changes:1"))
        XCTAssertTrue(withheld.contains("referenced_notes:1"))
        XCTAssertTrue(withheld.contains("absent_reference_count:1"))
        XCTAssertTrue(withheld.contains("absent_note_hashes:"))
        XCTAssertFalse(withheld.contains("absent_note_hashes:,"))
        XCTAssertFalse(diagnostic.contains(absentNoteID.uuidString))
        XCTAssertFalse(diagnostic.contains(presentNoteID.uuidString))
        XCTAssertFalse(diagnostic.contains("Present test body"))
        XCTAssertEqual(diagnostic, fixture.controller.readOnlySyncDiagnostics)
        XCTAssertEqual(fixture.unsentQueue.snapshot(), before)
    }

    func testMYR238ReadOnlyTransportOwnershipProjectionsDoNotAcknowledgeOrRelease() {
        let batchID = UUID(uuidString: "23800000-0000-0000-0000-000000000104")!
        let deviceID = "diagnostic-peer"
        var ackOutbox = SyncBatchAcknowledgementOutbox()
        ackOutbox.enqueue(batchID, forPeerDeviceID: deviceID)
        XCTAssertEqual(ackOutbox.pendingOwnersForDiagnostics.count, 1)
        XCTAssertEqual(ackOutbox.pendingBatchIDs(forPeerDeviceID: deviceID), [batchID])

        var deliveries = SyncBatchOutstandingDeliveryTracker()
        let reservation = deliveries.reserve(batchID, forPeerDeviceID: deviceID)
        XCTAssertNotNil(reservation)
        XCTAssertEqual(deliveries.pendingOwnersForDiagnostics.count, 1)
        XCTAssertTrue(deliveries.isAwaitingAcknowledgement(batchID, forPeerDeviceID: deviceID))

        var receives = SyncBatchPendingReceiveTracker()
        XCTAssertTrue(receives.begin(batchID))
        XCTAssertEqual(receives.pendingBatchIDsForDiagnostics, [batchID])
        XCTAssertTrue(receives.contains(batchID))
    }

    func testProductionMacSyncFilesDoNotConstructOldDrainEngine() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        try ProtectedRepositoryAuditPolicy.skipIfNeeded(repositoryURL: repo)
        let checkedFiles = [
            "MyRAM/Mac/MyRAMMacRootView.swift",
            "MyRAM/Mac/MacNotePersistenceAdapter.swift",
            "MyRAM/Mac/Sync/MacSyncBatchController.swift",
            "MyRAM/Mac/Sync/MacSyncBatchAccumulator.swift",
            "MyRAM/Mac/Sync/MacSyncConvergenceCoordinator.swift",
            "MyRAM/Mac/Sync/MacSyncConvergencePresentationAdapter.swift"
        ]
        let forbiddenTokens = [
            "MacSyncBatchApplier",
            "SyncBatchDrainCoordinator",
            "drainPendingIncomingBatchesIfPossible",
            "onBeforeApplyingRemoteBatch",
            "onBatchApplied",
            "handleAppliedSyncBatch",
            "MacAppliedSyncBatch",
            "submitLocalBatch(",
            "bodyTextChanged(",
            "record(_ change: SyncBatchChange",
            "func record(_ change",
            "import UIKit"
        ]

        for relativePath in checkedFiles {
            let source = try String(contentsOf: repo.appendingPathComponent(relativePath), encoding: .utf8)
            for token in forbiddenTokens {
                XCTAssertFalse(source.contains(token), "\(relativePath) contains forbidden token \(token)")
            }
        }

        let coordinatorSource = try String(
            contentsOf: repo.appendingPathComponent("MyRAM/Mac/Sync/MacSyncConvergenceCoordinator.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(coordinatorSource.contains("kind: .corruptHistory"))
    }

    func testSyncTargetMembershipIncludesSharedCaptureAndMacPresentationTests() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        try ProtectedRepositoryAuditPolicy.skipIfNeeded(repositoryURL: repo)
        let project = try String(
            contentsOf: repo.appendingPathComponent("MyRAM.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )

        XCTAssertGreaterThanOrEqual(project.countOccurrences(of: "SyncBatchNoteChangeCapture.swift in Sources"), 2)
        XCTAssertGreaterThanOrEqual(project.countOccurrences(of: "SyncBatchAnchoredPayloadAdapter.swift in Sources"), 2)
        XCTAssertGreaterThanOrEqual(project.countOccurrences(of: "SyncBatchAnchoredPayloadPolicy.swift in Sources"), 2)
        XCTAssertEqual(project.countOccurrences(of: "SyncBatchAnchoredPayloadTests.swift in Sources"), 2)
        XCTAssertEqual(project.countOccurrences(of: "SyncBatchAnchoredInsertReplay.swift in Sources"), 4)
        XCTAssertEqual(project.countOccurrences(of: "SyncBatchAnchoredInsertReplayTests.swift in Sources"), 4)
        XCTAssertTrue(project.contains("MacSyncConvergencePresentationAdapter.swift in Sources"))
        XCTAssertTrue(project.contains("MacSyncConvergencePresentationAdapterTests.swift in Sources"))
        XCTAssertTrue(project.contains("MacSyncConvergenceCoordinatorTests.swift in Sources"))
        XCTAssertTrue(project.contains("MacSyncIncomingLocalBoundaryTests.swift in Sources"))
        XCTAssertTrue(project.contains("MacNotePersistenceAdapterTests.swift in Sources"))

        let iosAppSources = try XCTUnwrap(project.section(startingWith: "\t\tBC9F1BA82EA47D2E0045FD72 /* Sources */ = {"))
        let iosTestSources = try XCTUnwrap(project.section(startingWith: "\t\tBC9F1BBA2EA47D310045FD72 /* Sources */ = {"))
        let macAppSources = try XCTUnwrap(project.section(startingWith: "\t\tBCA105040000000000000001 /* Sources */ = {"))
        let macTestSources = try XCTUnwrap(project.section(startingWith: "\t\tBCA107040000000000000001 /* Sources */ = {"))
        XCTAssertTrue(iosAppSources.contains("SyncBatchAnchoredInsertReplay.swift in Sources"))
        XCTAssertTrue(macAppSources.contains("SyncBatchAnchoredInsertReplay.swift in Sources"))
        XCTAssertTrue(iosTestSources.contains("SyncBatchAnchoredInsertReplayTests.swift in Sources"))
        XCTAssertTrue(macTestSources.contains("SyncBatchAnchoredInsertReplayTests.swift in Sources"))
        XCTAssertTrue(iosTestSources.contains("SyncBatchAnchoredPayloadTests.swift in Sources"))
        XCTAssertFalse(macTestSources.contains("SyncBatchAnchoredPayloadTests.swift in Sources"))
        XCTAssertFalse(macAppSources.contains("MacSyncBatchApplier.swift in Sources"))
        XCTAssertFalse(macTestSources.contains("MacSyncBatchApplierTests.swift in Sources"))
    }

    func testMyRAMMacSchemeScopesHostedTestModeToTestAction() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        try ProtectedRepositoryAuditPolicy.skipIfNeeded(repositoryURL: repo)
        let scheme = try String(
            contentsOf: repo.appendingPathComponent(
                "MyRAM.xcodeproj/xcshareddata/xcschemes/MyRAMMac.xcscheme"
            ),
            encoding: .utf8
        )
        let testAction = try XCTUnwrap(scheme.xmlSection(named: "TestAction"))
        let launchAction = try XCTUnwrap(scheme.xmlSection(named: "LaunchAction"))

        XCTAssertTrue(testAction.contains("MYRAM_HOSTED_TEST_MODE"))
        XCTAssertTrue(testAction.contains("value = \"1\""))
        XCTAssertFalse(launchAction.contains("MYRAM_HOSTED_TEST_MODE"))
    }

    func testProtectedRepositoryAuditPolicyClassifiesProtectedCheckoutBeforeRead() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let repository = home.appendingPathComponent("Documents/ChatGPT/MyRAM", isDirectory: true)

        XCTAssertEqual(
            ProtectedRepositoryAuditPolicy.protectedDirectory(
                containing: repository,
                homeDirectoryURL: home
            ),
            "Documents"
        )
    }

    func testProtectedRepositoryAuditPolicyAllowsCIStyleCheckout() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let repository = URL(fileURLWithPath: "/private/tmp/ci/MyRAM", isDirectory: true)

        XCTAssertNil(
            ProtectedRepositoryAuditPolicy.protectedDirectory(
                containing: repository,
                homeDirectoryURL: home
            )
        )
    }

    private func assertInvalidOuterBatchSchemaRejected(
        schemaVersion: Int,
        peerDeviceID: String,
        batchIDSuffix: Int
    ) async throws {
        let pendingURL = temporaryQueueFileURL(
            named: "mac-pending-invalid-outer-schema.json"
        )
        let remotePeerID = MCPeerID(
            displayName: "remote|\(peerDeviceID)"
        )
        var recordedSends: [Data] = []
        let controller = try makeController(
            unsentBatchQueueFileURL: nil,
            unsentBatchQueue: nil,
            connectedPeersProvider: nil,
            sendBatchDataOperation: { data, _, _ in
                recordedSends.append(data)
            }
        )
        let container = try makeInMemoryContainer()
        var boundaryCalls = 0
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in
                    boundaryCalls += 1
                    return .ready
                }
            ),
            pendingIncomingQueueFileURL: pendingURL,
            localObligationQueueFileURL: nil
        )
        let batch = makeLegacyBodyBatch(idSuffix: batchIDSuffix)
        let beforeSnapshot = FileBackedSyncBatchQueue(
            fileURL: pendingURL
        ).snapshot()
        let beforeBytes = try dataIfPresent(at: pendingURL)
        let beforePendingCount = coordinator.pendingIncomingBatchCount
        let beforeLastSyncAt = controller.lastSyncAt
        let beforeLastConnectionEvent = controller.lastConnectionEvent
        let beforeAvailablePeers = controller.availablePeers
        let innerPayload = try SyncBatchEnvelopeCodec.encode(batch: batch)
        let outerEnvelope = MultipeerSyncMessageEnvelope(
            kind: .batchSync,
            schemaVersion: schemaVersion,
            payload: innerPayload
        )
        let data = try JSONEncoder().encode(outerEnvelope)
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "local|outer-schema"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(
            dummySession,
            didReceive: data,
            fromPeer: remotePeerID
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(recordedSends.isEmpty)
        XCTAssertEqual(
            FileBackedSyncBatchQueue(fileURL: pendingURL).snapshot(),
            beforeSnapshot
        )
        XCTAssertEqual(try dataIfPresent(at: pendingURL), beforeBytes)
        XCTAssertEqual(coordinator.pendingIncomingBatchCount, beforePendingCount)
        XCTAssertEqual(boundaryCalls, 0)
        XCTAssertEqual(controller.lastSyncAt, beforeLastSyncAt)
        XCTAssertEqual(controller.lastConnectionEvent, beforeLastConnectionEvent)
        XCTAssertEqual(controller.availablePeers, beforeAvailablePeers)
    }

    private func makeMYR233BootstrapFixture(
        unsentBatches: [SyncBatch],
        localBatches: [SyncBatch],
        peerDeviceID: String
    ) throws -> MYR233MacBootstrapFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYR-233-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unsentURL = directory.appendingPathComponent("unsent-batches.json")
        let localURL = directory.appendingPathComponent("local-obligations.json")

        let unsentQueue = FileBackedSyncBatchQueue(fileURL: unsentURL)
        for batch in unsentBatches {
            try unsentQueue.enqueueDurably(batch)
        }
        let localQueue = FileBackedSyncConvergenceLocalObligationQueue(fileURL: localURL)
        for batch in localBatches {
            try localQueue.enqueue(SyncConvergenceLocalObligation(legacyBatch: batch))
        }

        let peer = MCPeerID(displayName: "remote|\(peerDeviceID)")
        let sentMessages = MYR233MacSentMessageRecorder()
        let container = try makeInMemoryContainer()
        retainedContainers.append(container)
        let controller = try makeController(
            context: container.mainContext,
            unsentBatchQueueFileURL: unsentURL,
            unsentBatchQueue: unsentQueue,
            connectedPeersProvider: { [peer] },
            sendBatchDataOperation: { data, _, _ in
                sentMessages.values.append(data)
            }
        )
        let coordinator = MacSyncConvergenceCoordinator(
            context: container.mainContext,
            syncController: controller,
            conflictStore: controller.conflictStore,
            presentationSurface: completingPresentationSurface(),
            incomingBoundarySurface: MacSyncIncomingLocalBoundarySurface(
                prepareForIncomingBodyMutation: { _ in .ready }
            ),
            pendingIncomingQueueFileURL: nil,
            localObligationQueueFileURL: localURL
        )
        controller.recordBootstrapCapabilityForTesting("1", forPeerDeviceID: peerDeviceID)
        return MYR233MacBootstrapFixture(
            directory: directory,
            context: container.mainContext,
            controller: controller,
            coordinator: coordinator,
            unsentQueue: unsentQueue,
            peer: peer,
            sentMessages: sentMessages
        )
    }

    private func batchWithSameID(
        _ batch: SyncBatch,
        createdAtOffset: TimeInterval
    ) -> SyncBatch {
        SyncBatch(
            id: batch.id,
            originDeviceID: batch.originDeviceID,
            createdAt: batch.createdAt.addingTimeInterval(createdAtOffset),
            batchSequence: batch.batchSequence,
            changes: batch.changes
        )
    }

    private func makeController(unsentBatchQueueFileURL: URL?) throws -> MacSyncBatchController {
        try makeController(unsentBatchQueueFileURL: unsentBatchQueueFileURL, unsentBatchQueue: nil)
    }

    private func makeController(unsentBatchQueue: FileBackedSyncBatchQueue) throws -> MacSyncBatchController {
        try makeController(unsentBatchQueueFileURL: nil, unsentBatchQueue: unsentBatchQueue)
    }

    private func makeController(
        context: ModelContext? = nil,
        unsentBatchQueueFileURL: URL?,
        unsentBatchQueue: FileBackedSyncBatchQueue?,
        connectedPeersProvider: (() -> [MCPeerID])? = nil,
        sendBatchDataOperation:
            ((Data, [MCPeerID], MCSessionSendDataMode) throws -> Void)? = nil,
        invitePeerOperation:
            ((MCPeerID, Data, TimeInterval) -> Void)? = nil,
        exclusivePeerCaptureMode: Bool = false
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
            unsentBatchQueueFileURL: unsentBatchQueueFileURL,
            unsentBatchQueue: unsentBatchQueue,
            startsNetworking: false,
            exclusivePeerCaptureMode: exclusivePeerCaptureMode,
            connectedPeersProvider: connectedPeersProvider,
            sendBatchDataOperation: sendBatchDataOperation,
            invitePeerOperation: invitePeerOperation
        )
    }

    private func makeBatch(idSuffix: Int) -> MacSyncBatch {
        MacSyncBatch(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", idSuffix))!,
            originDeviceID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            createdAt: Date(timeIntervalSince1970: TimeInterval(idSuffix)),
            changes: []
        )
    }

    private func makeTitleBatch(idSuffix: Int) -> MacSyncBatch {
        let batch = makeBatch(idSuffix: idSuffix)
        return SyncBatch(
            id: batch.id,
            originDeviceID: batch.originDeviceID,
            createdAt: batch.createdAt,
            batchSequence: batch.batchSequence,
            changes: [
                .noteTitleChanged(
                    SyncBatchNoteTitleChangedChange(
                        noteID: UUID(uuidString: "22700000-0000-0000-0000-000000000611")!,
                        title: "Compatible",
                        modifiedAt: batch.createdAt
                    )
                )
            ]
        )
    }

    private func makeStructuralMarkBatch(idSuffix: Int) throws -> SyncBatch {
        let batch = makeBatch(idSuffix: idSuffix)
        let actorID = UUID(uuidString: "22700000-0000-0000-0000-000000000612")!
        let operation = try SyncTextMarkOperation(
            operationID: SyncOperationID(
                deviceID: actorID,
                localCounter: UInt64(idSuffix)
            ),
            logicalClock: UInt64(idSuffix),
            key: .bold,
            assignment: .enabled,
            startAnchor: .empty,
            endAnchor: .empty
        )
        return SyncBatch(
            id: batch.id,
            originDeviceID: batch.originDeviceID,
            createdAt: batch.createdAt,
            batchSequence: batch.batchSequence,
            changes: [
                .noteStructuralMarksChanged(
                    SyncBatchNoteStructuralMarksChangedChange(
                        noteID: UUID(uuidString: "22700000-0000-0000-0000-000000000613")!,
                        operations: [operation],
                        modifiedAt: batch.createdAt
                    )
                )
            ]
        )
    }

    private func makeLegacyBodyBatch(idSuffix: Int) -> MacSyncBatch {
        let batch = makeBatch(idSuffix: idSuffix)
        let noteID = UUID(uuidString: "17100000-0000-0000-0000-0000000000BA")!
        return SyncBatch(
            id: batch.id,
            originDeviceID: batch.originDeviceID,
            createdAt: batch.createdAt,
            batchSequence: batch.batchSequence,
            changes: [
                .noteBodyTextInserted(.init(
                    noteID: noteID,
                    utf16Offset: 0,
                    text: "A",
                    modifiedAt: batch.createdAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: "")
                ))
            ]
        )
    }

    private func makeCompatibleBodyBatch(
        idSuffix: Int,
        noteID: UUID,
        base: String,
        inserted: String
    ) -> SyncBatch {
        let batch = makeBatch(idSuffix: idSuffix)
        return SyncBatch(
            id: batch.id,
            originDeviceID: batch.originDeviceID,
            createdAt: batch.createdAt,
            batchSequence: batch.batchSequence,
            changes: [
                .noteBodyTextInserted(.init(
                    noteID: noteID,
                    utf16Offset: base.utf16.count,
                    text: inserted,
                    modifiedAt: batch.createdAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: base)
                ))
            ]
        )
    }

    private func makeAnchoredBatch(localCounter: UInt64 = 1) throws -> SyncBatch {
        let deviceID = UUID(uuidString: "17100000-0000-0000-0000-0000000000BB")!
        let state = try SyncTextSequenceState(runs: [], fragments: [])
        let change = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: UUID(uuidString: "17100000-0000-0000-0000-0000000000BC")!,
            utf16Offset: 0,
            text: "A",
            modifiedAt: Date(timeIntervalSince1970: 1_710),
            baseContentHash: SyncBatchContentHash.sha256Hex(for: ""),
            operationID: SyncOperationID(deviceID: deviceID, localCounter: localCounter),
            state: state
        )
        return SyncBatch(
            id: UUID(uuidString: "17100000-0000-0000-0000-0000000000BD")!,
            originDeviceID: deviceID,
            createdAt: Date(timeIntervalSince1970: 1_710),
            batchSequence: 1,
            changes: [change]
        )
    }

    private func makeAnchoredCapturedChange(
        localCounter: UInt64
    ) throws -> SyncConvergenceCapturedLocalChange {
        let initialState = try SyncTextSequenceState(runs: [], fragments: [])
        let change = try XCTUnwrap(makeAnchoredBatch(localCounter: localCounter).changes.first)
        guard case .noteBodyTextInsertedAnchored(let inserted) = change else {
            throw MacBootstrapSendTestError.injected
        }
        let finalState = try SyncBatchAnchoredInsertReplay.applying(
            inserted,
            to: initialState
        ).sequenceState
        return try SyncConvergenceLocalEvidenceCapture.capturedAnchoredChange(
            for: change,
            structuralPreState: initialState,
            structuralPostState: finalState
        )
    }

    private func temporaryQueueFileURL(named filename: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return directory.appendingPathComponent(filename)
    }

    private func dataIfPresent(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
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

    private func completingPresentationSurface() -> MacSyncConvergencePresentationSurface {
        MacSyncConvergencePresentationSurface(
            selectedNoteID: { nil },
            hasUnsavedChanges: { false },
            refreshNotesList: {},
            closeRemovedSelectedEditor: { _ in },
            applyIncremental: { _, _, _ in
                EditorRemoteBatchApplyResult(appliedCount: 0, disposition: .noApplicableMutations)
            },
            reloadSelectedEditor: { _ in true },
            currentEditorBody: { nil }
        )
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "MacSyncBatchControllerTests-\(UUID().uuidString)",
            schema: Schema(MyRAMModelRegistry.models),
            isStoredInMemoryOnly: true
        )

        let container = try ModelContainer(
            for: Schema(MyRAMModelRegistry.models),
            configurations: configuration
        )
        // A ModelContext does not keep its container alive. Retain every
        // container for the test so a controller built from `.mainContext`
        // never fetches through a destroyed store.
        retainedContainers.append(container)
        return container
    }
}

private actor MYR226MacDispatchReserver: SyncOperationIDReserving {
    let deviceID: UUID
    private var counter: UInt64 = 100
    init(deviceID: UUID) { self.deviceID = deviceID }
    func reserveOperationID() async throws -> SyncOperationID {
        counter += 1
        return SyncOperationID(deviceID: deviceID, localCounter: counter)
    }
}

private final class MYR233MacSentMessageRecorder {
    var values: [Data] = []
}

private struct MYR233MacBootstrapFixture {
    let directory: URL
    let context: ModelContext
    let controller: MacSyncBatchController
    let coordinator: MacSyncConvergenceCoordinator
    let unsentQueue: FileBackedSyncBatchQueue
    let peer: MCPeerID
    let sentMessages: MYR233MacSentMessageRecorder

    func firstBootstrapSnapshot() throws -> SyncPeerBootstrapSnapshot {
        let data = try XCTUnwrap(sentMessages.values.first)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
        XCTAssertEqual(message.kind, .bootstrapSnapshot)
        return try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: message.payload)
    }
}

private enum MacBootstrapSendTestError: Error {
    case injected
}

private enum ProtectedRepositoryAuditPolicy {
    static func protectedDirectory(
        containing repositoryURL: URL,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let repositoryPath = repositoryURL.standardizedFileURL.path
        for directory in ["Documents", "Desktop", "Downloads"] {
            let protectedPath = homeDirectoryURL
                .appendingPathComponent(directory, isDirectory: true)
                .standardizedFileURL.path
            if repositoryPath == protectedPath || repositoryPath.hasPrefix(protectedPath + "/") {
                return directory
            }
        }
        return nil
    }

    static func skipIfNeeded(repositoryURL: URL) throws {
        guard let directory = protectedDirectory(containing: repositoryURL) else { return }
        throw XCTSkip(
            "Repository static audit intentionally deferred to CI/static completion verification because the checkout is under the macOS-protected \(directory) folder"
        )
    }
}

private extension String {
    func countOccurrences(of needle: String) -> Int {
        components(separatedBy: needle).count - 1
    }

    func section(startingWith marker: String) -> String? {
        guard let startRange = range(of: marker),
              let endRange = range(of: "\n\t\t};", range: startRange.upperBound..<endIndex) else {
            return nil
        }
        return String(self[startRange.lowerBound..<endRange.upperBound])
    }

    func xmlSection(named element: String) -> String? {
        guard let startRange = range(of: "<\(element)"),
              let endRange = range(of: "</\(element)>", range: startRange.upperBound..<endIndex) else {
            return nil
        }
        return String(self[startRange.lowerBound..<endRange.upperBound])
    }
}
