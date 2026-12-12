import AnchoredSequenceCore
import Foundation
@preconcurrency import MultipeerConnectivity
import NearbySyncCore
import SwiftData
import XCTest
@testable import MyRAMMac

@MainActor
final class MacLegacyOutboundOwnerTests: XCTestCase {
    private enum Injected: Error { case failure }

    private func withFixture(_ body: (ModelContainer, SyncConflictStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try openContainer(directory)
        let conflictStore = makeConflictStore(directory)
        try body(container, conflictStore, directory)
    }

    private func makeConflictStore(_ directory: URL) -> SyncConflictStore {
        SyncConflictStore(fileURL: directory.appendingPathComponent("conflicts.json"), fileIO: .live)
    }

    private func openContainer(_ directory: URL, legacy: Bool = false) throws -> ModelContainer {
        let models = MyRAMModelRegistry.models.filter {
            !legacy || ($0 != MacLegacyOutboundJournalRecord.self && $0 != IncorporatedPinnedTextTransfer.self)
        }
        let schema = Schema(models)
        let config = ModelConfiguration("MYR226", schema: schema,
            url: directory.appendingPathComponent("store.sqlite"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        container.mainContext.autosaveEnabled = false
        return container
    }

    private func insertNote(_ context: ModelContext, title: String = "Title") throws -> Note {
        let note = Note(title: title, content: "Unchanged body 🌱\nsecond line")
        context.insert(note)
        try context.save()
        return note
    }

    private func pins(_ note: Note) -> [PinnedThought] { note.pinnedThoughts.sorted { $0.order < $1.order } }

    private func withTransferFixture(
        _ body: (ModelContainer, SyncConflictStore, URL, Note, AtomicTransferReserver) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try openContainer(directory)
        let context = container.mainContext
        let note = Note(title: "Transfer", content: "before  🌱\ne\u{301}  after")
        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: note.id, body: note.content)
        try NoteSequenceStateFullBodyIntegration.insertNewNote(note, preparedState: prepared, in: context)
        try context.save()
        try await body(container, makeConflictStore(directory), directory, note, AtomicTransferReserver())
    }

    private func captureTransfer(_ edit: SyncBatchPinnedTextBodyEdit, note: Note,
                                 context: ModelContext, reserver: AtomicTransferReserver) async throws -> SyncBatchPinnedTextBodyCapture {
        let snapshot = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
        return try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: note.id, expectedBody: snapshot.body, edit: edit,
            modifiedAt: Date(), snapshot: snapshot, operationIDReserver: reserver
        )
    }

    private func receiverFixture(directory: URL, source: Note, body: String) throws -> (ModelContainer, Note, SyncConflictStore) {
        let directory = directory.appendingPathComponent("receiver", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = try openContainer(directory)
        let note = Note(title: source.title, content: body)
        note.id = source.id
        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: note.id, body: body)
        try NoteSequenceStateFullBodyIntegration.insertNewNote(note, preparedState: prepared, in: container.mainContext)
        try container.mainContext.save()
        return (container, note, makeConflictStore(directory))
    }

    private var transferOrigin: UUID { UUID(uuidString: "22600000-0000-0000-0000-000000000001")! }

    private func delivery(_ transfer: MyRAMPinnedTextTransfer) throws -> SyncConvergencePinnedTextTransferDelivery {
        let batches = transfer.bodyChanges.map { captured in
            SyncBatch(id: UUID(), originDeviceID: transferOrigin, createdAt: Date(), changes: [captured.change])
        }
        return try SyncConvergencePinnedTextTransferDelivery(transfer: transfer, batches: batches)
    }

    private func transferContext(_ container: ModelContainer) -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func transferPlanningInput(_ batch: SyncBatch, context: ModelContext) throws -> SyncConvergencePlanningInput {
        let noteID = try XCTUnwrap(batch.changes.first?.noteID)
        let note = try XCTUnwrap(context.fetch(FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })).first)
        let snapshot = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
        return .init(incomingBatch: batch, currentNotes: [.init(noteID: noteID, folderID: note.folder?.id,
            title: note.title, body: note.content, createdAt: note.createdAt, modifiedAt: note.modifiedAt)],
            anchoredSequenceSnapshots: [snapshot], anchoredRecoverySnapshot: .init(records: [], health: .healthy))
    }

    private func incorporateTransfer(_ delivery: SyncConvergencePinnedTextTransferDelivery, context: ModelContext,
                                     conflicts: SyncConflictStore, save: ((ModelContext) throws -> Void)? = nil)
        throws -> SyncConvergenceIncorporationExecutor.PinnedTextTransferOutcome {
        try SyncConvergenceIncorporationExecutor().incorporatePinnedTextTransfer(
            delivery, transaction: .init(context: context, saveContext: save ?? { try $0.save() }),
            conflictStore: conflicts, committedAt: Date(), activationEnabled: true,
            planningInput: { try transferPlanningInput($0, context: context) },
            isTextApplicationUnsafe: { _, _, _ in false }
        )
    }

    func testTransferDeliveryAndAcknowledgementSurviveRestart() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let pending = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            let unprepared = try delivery(pending)
            XCTAssertFalse(try owner.acknowledgeTransfer(.init(delivery: unprepared)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            XCTAssertFalse(try owner.acknowledgeTransfer(.init(delivery: unprepared)))
            XCTAssertEqual(try owner.acknowledge(Set(pending.markerChanges.map(\.id))), 0)
            XCTAssertTrue(try owner.prepareDispatch(noteID: note.id).isEmpty)
            XCTAssertEqual(try owner.prepareTransferDelivery(noteID: note.id), outgoing)
            let reopened = try openContainer(directory)
            let restarted = MacLegacyOutboundOwner(context: reopened.mainContext,
                conflictStore: makeConflictStore(directory), deviceID: transferOrigin.uuidString)
            XCTAssertEqual(try restarted.prepareTransferDelivery(noteID: note.id), outgoing)
            XCTAssertTrue(try restarted.acknowledgeTransfer(.init(delivery: outgoing)))
            XCTAssertFalse(try restarted.acknowledgeTransfer(.init(delivery: outgoing)))
            XCTAssertEqual(try restarted.pendingCount(), 0)
            XCTAssertNil(try restarted.prepareTransferDelivery(noteID: note.id))
        }
    }

    func testAtomicBootstrapPreservesCompletePinnedTextAndRejectsLegacyWire() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let unrelated = Note(title: "Unrelated", content: "independent body")
            try NoteSequenceStateFullBodyIntegration.insertNewNote(unrelated, preparedState:
                NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: unrelated.id, body: unrelated.content), in: context)
            try context.save()
            let legacy = try SyncPeerBootstrapSnapshotPersistence.build(from: context)
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: outgoing)))
            XCTAssertEqual(try owner.pendingCount(), 0)
            let reopened = try openContainer(directory)
            let reopenedContext = reopened.mainContext
            // A body-only peer still bootstraps every unrelated note; the
            // protected note is absent rather than reduced.
            let bodyOnly = try SyncPeerBootstrapSnapshotPersistence.build(from: reopenedContext)
            XCTAssertEqual(bodyOnly.notes.map(\.id), [unrelated.id])
            XCTAssertNil(bodyOnly.pinnedTextSchemaVersion)
            let complete = try SyncPeerBootstrapSnapshotPersistence.build(from: reopenedContext, includePinnedText: true)
            let wirePayload = try JSONEncoder().encode(complete)
            XCTAssertEqual(try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: wirePayload), complete)
            let protectedWire = try MultipeerSyncMessageCoding.encode(kind: complete.wireKind, payload: wirePayload)
            let message = try MultipeerSyncMessageCoding.decodeMessage(from: protectedWire)
            XCTAssertEqual(message.kind, .protectedBootstrapSnapshot)
            XCTAssertEqual(try MultipeerSyncMessageCoding.decodeProtectedBootstrapSnapshot(message.payload), complete)
            XCTAssertEqual(complete.acknowledgementWireKind, .protectedBootstrapAcknowledgement)
            XCTAssertThrowsError(try MultipeerSyncMessageCoding.decodeProtectedBootstrapSnapshot(JSONEncoder().encode(legacy)))
            XCTAssertEqual(complete.withoutFormattingPayload(), complete)
            XCTAssertThrowsError(try MultipeerSyncMessageCoding.encode(kind: .bootstrapSnapshot, payload: wirePayload))
            XCTAssertThrowsError(try MultipeerSyncMessageCoding.decodeLegacyBootstrapSnapshot(wirePayload))
            XCTAssertEqual(try MultipeerSyncMessageCoding.decodeLegacyBootstrapSnapshot(JSONEncoder().encode(legacy)), legacy)
            let projected = try XCTUnwrap(complete.notes.first { $0.id == note.id })
            XCTAssertEqual(projected.pinnedText?.map(\.text), ["before"])
            XCTAssertEqual(projected.requiresAtomicPinnedTextBootstrap, true)
            XCTAssertEqual(complete.attachingHistoryCoverage(for: outgoing.batches).historyCoverage.count, 0)
            let targetURL = directory.appendingPathComponent("bootstrap-new")
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            let target = try openContainer(targetURL)
            let targetContext = target.mainContext
            let targetConflicts = makeConflictStore(targetURL)
            var attempts = 0
            XCTAssertThrowsError(try SyncPeerBootstrapSnapshotPersistence.apply(complete, to: targetContext,
                structuralConflictStore: targetConflicts, saveContext: {
                    attempts += 1
                    let noteID = note.id
                    let staged = try XCTUnwrap(targetContext.fetch(FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })).first)
                    XCTAssertEqual(staged.content, projected.body)
                    XCTAssertEqual(staged.pinnedThoughts.map(\.text), ["before"])
                    XCTAssertEqual(staged.requiresAtomicPinnedTextBootstrap, true)
                    let observer = self.transferContext(target)
                    XCTAssertTrue(try observer.fetch(FetchDescriptor<Note>()).isEmpty)
                    XCTAssertTrue(try observer.fetch(FetchDescriptor<PinnedThought>()).isEmpty)
                    throw Injected.failure
                })) { error in XCTAssertTrue(error is Injected) }
            XCTAssertEqual(attempts, 1)
            XCTAssertFalse(targetContext.hasChanges)
            let fresh = transferContext(target)
            XCTAssertTrue(try fresh.fetch(FetchDescriptor<Note>()).isEmpty)
            XCTAssertTrue(try fresh.fetch(FetchDescriptor<PinnedThought>()).isEmpty)
            let result = try SyncPeerBootstrapSnapshotPersistence.apply(complete, to: fresh, structuralConflictStore: targetConflicts)
            XCTAssertEqual(result.coveredNoteIDs, [note.id, unrelated.id])
            XCTAssertTrue(result.coveredBatchIDs.isEmpty)
            let restarted = try openContainer(targetURL)
            let durable = try XCTUnwrap(restarted.mainContext.fetch(FetchDescriptor<Note>(predicate: #Predicate { $0.title == "Transfer" })).first)
            XCTAssertEqual(durable.content, capture.body.finalState.visibleText)
            XCTAssertEqual(durable.requiresAtomicPinnedTextBootstrap, true)
            XCTAssertEqual(durable.pinnedThoughts.map(SyncPeerBootstrapPinnedText.init), projected.pinnedText)
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: durable, in: restarted.mainContext).state,
                           capture.body.finalState)
            _ = try SyncPeerBootstrapSnapshotPersistence.apply(complete, to: restarted.mainContext, structuralConflictStore: targetConflicts)
            XCTAssertEqual(try restarted.mainContext.fetch(FetchDescriptor<PinnedThought>()).count, 1)
            // A body-only snapshot isolates only the protected note.
            let isolated = try SyncPeerBootstrapSnapshotPersistence.apply(legacy, to: restarted.mainContext,
                structuralConflictStore: targetConflicts)
            XCTAssertEqual(isolated.coveredNoteIDs, [unrelated.id])
            XCTAssertEqual(durable.content, capture.body.finalState.visibleText)
            XCTAssertEqual(try restarted.mainContext.fetch(FetchDescriptor<PinnedThought>()).count, 1)
        }
    }

    /// A post-transfer projection (as published by a device that incorporated
    /// the transfer) moves the selected text into the pin. The receiver adopts
    /// the body and the pin in one save, never one without the other.
    func testAtomicBootstrapAdoptsTransferredBodyAndPinTogetherAndSyncsUnrelatedNotes() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let unrelated = Note(title: "Unrelated", content: "independent body")
            try NoteSequenceStateFullBodyIntegration.insertNewNote(unrelated, preparedState:
                NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: unrelated.id, body: unrelated.content), in: context)
            try context.save()
            let originalBody = note.content
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: originalBody)
            receiverNote.createdAt = note.createdAt
            receiverNote.modifiedAt = note.modifiedAt
            try receiver.mainContext.save()
            let initial = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: receiverNote, in: receiver.mainContext)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let snapshot = try SyncPeerBootstrapSnapshotPersistence.build(from: context, includePinnedText: true)
            var saves = 0
            let result = try SyncPeerBootstrapSnapshotPersistence.apply(snapshot, to: receiver.mainContext,
                structuralConflictStore: receiverConflicts, saveContext: {
                    saves += 1
                    try receiver.mainContext.save()
                })
            XCTAssertEqual(saves, 1)
            XCTAssertEqual(result.coveredNoteIDs, [unrelated.id, note.id])
            XCTAssertEqual(result.insertedNoteIDs, [unrelated.id])
            XCTAssertFalse(receiver.mainContext.hasChanges)
            XCTAssertEqual(receiverNote.content, note.content)
            XCTAssertFalse(receiverNote.content.hasPrefix("before"))
            XCTAssertEqual(receiverNote.pinnedThoughts.map(\.text), ["before"])
            XCTAssertEqual(try pinProjection(receiver, noteID: note.id), try pinProjection(sender, noteID: note.id))
            XCTAssertNotEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: receiverNote, in: receiver.mainContext), initial)
        }
    }

    func testAtomicBootstrapRejectsIncompleteProjectionBeforeAnySave() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let snapshot = try SyncPeerBootstrapSnapshotPersistence.build(from: context, includePinnedText: true)
            let encoded = try JSONEncoder().encode(snapshot)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            let notes = try XCTUnwrap(object["notes"] as? [[String: Any]])
            let projected = try XCTUnwrap(notes.first)
            let markers = try XCTUnwrap(projected["pinnedText"] as? [[String: Any]])
            let marker = try XCTUnwrap(markers.first)
            var missing = projected
            missing.removeValue(forKey: "pinnedText")
            var duplicates = projected
            duplicates["pinnedText"] = [marker, marker]
            let targetURL = directory.appendingPathComponent("bootstrap-invalid")
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            let target = try openContainer(targetURL)
            let targetConflicts = makeConflictStore(targetURL)
            for invalid in [missing, duplicates] {
                var envelope = object
                envelope["notes"] = [invalid]
                let malformed = try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: JSONSerialization.data(withJSONObject: envelope))
                var saves = 0
                XCTAssertThrowsError(try SyncPeerBootstrapSnapshotPersistence.apply(malformed, to: target.mainContext,
                    structuralConflictStore: targetConflicts, saveContext: { saves += 1 })) { error in
                    XCTAssertEqual(error as? SyncPeerBootstrapError, .invalidPinnedTextSnapshot(note.id))
                }
                XCTAssertEqual(saves, 0)
                XCTAssertFalse(target.mainContext.hasChanges)
                XCTAssertTrue(try target.mainContext.fetch(FetchDescriptor<Note>()).isEmpty)
                XCTAssertTrue(try target.mainContext.fetch(FetchDescriptor<PinnedThought>()).isEmpty)
            }
        }
    }

    func testPendingTransferBootstrapReplaysOldestCompleteBaselineThroughFreshPeerAndRestart() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let originalBody = note.content
            let noteID = note.id
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let pin = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: noteID, .pinSelection(pin)))
            let first = try XCTUnwrap(owner.prepareTransferDelivery(noteID: noteID))
            let sourcePin = try XCTUnwrap(note.pinnedThoughts.first)
            let unpin = try await captureTransfer(.unpinAppend(text: sourcePin.text, formatting: nil), note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: noteID, .unpin(.init(sourcePin), unpin)))
            XCTAssertTrue(note.pinnedThoughts.isEmpty)
            XCTAssertEqual(note.content, unpin.body.finalState.visibleText)
            let frozen = try owner.buildProtectedBootstrapSnapshot()
            XCTAssertEqual(frozen.notes.first?.body, originalBody)
            XCTAssertEqual(frozen.notes.first?.pinnedText, [])
            XCTAssertEqual(frozen.notes.first?.requiresAtomicPinnedTextBootstrap, true)
            XCTAssertTrue(frozen.attachingHistoryCoverage(for: first.batches).historyCoverage.isEmpty)
            XCTAssertEqual(try owner.pendingCount(), 2)
            XCTAssertEqual(try owner.pendingTransferNoteIDs(), [noteID])
            XCTAssertEqual(frozen.pendingTransferBaselineNoteIDs, [noteID])
            let emptyQueue = FileBackedSyncBatchQueueSnapshot(pendingBatches: [], health: .healthy)
            let ordinary = SyncBatch(id: UUID(), originDeviceID: transferOrigin, createdAt: Date(), changes: [
                .noteCreated(.init(noteID: noteID, title: note.title, body: originalBody, folderID: nil,
                                   createdAt: note.createdAt, modifiedAt: note.createdAt))
            ])
            let ordinaryOwnership = try SyncPeerBootstrapOwnershipCandidate(
                unsentSnapshot: .init(pendingBatches: [ordinary], health: .healthy), localObligationSnapshot: emptyQueue)
            XCTAssertTrue(frozen.attachingOrdinaryHistoryCoverage(for: ordinaryOwnership).historyCoverage.isEmpty)
            let componentOwnership = try SyncPeerBootstrapOwnershipCandidate(
                unsentSnapshot: .init(pendingBatches: first.batches, health: .healthy), localObligationSnapshot: emptyQueue)
            XCTAssertTrue(frozen.attachingOrdinaryHistoryCoverage(for: componentOwnership).historyCoverage.isEmpty)

            let senderReopened = try openContainer(directory)
            let restarted = MacLegacyOutboundOwner(context: senderReopened.mainContext,
                conflictStore: makeConflictStore(directory), deviceID: transferOrigin.uuidString)
            let replayBaseline = try restarted.buildProtectedBootstrapSnapshot()
            XCTAssertEqual(replayBaseline.notes, frozen.notes)
            XCTAssertEqual(try restarted.prepareTransferDelivery(noteID: noteID), first)
            let receiverDirectory = directory.appendingPathComponent("receiver")
            try FileManager.default.createDirectory(at: receiverDirectory, withIntermediateDirectories: true)
            let receiver = try openContainer(receiverDirectory)
            let receiverConflicts = makeConflictStore(receiverDirectory)
            let admission = try SyncPeerBootstrapSnapshotPersistence.apply(replayBaseline,
                to: transferContext(receiver), structuralConflictStore: receiverConflicts)
            XCTAssertEqual(admission.coveredNoteIDs, [noteID])
            XCTAssertTrue(admission.coveredBatchIDs.isEmpty)
            XCTAssertTrue(admission.coveredFormattingBatchIDs.isEmpty)
            XCTAssertTrue(try transferContext(receiver).fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
            XCTAssertEqual(try restarted.pendingCount(), 2)

            let queue = FileBackedSyncBatchQueue(fileURL: receiverDirectory.appendingPathComponent("runtime-incoming.json"))
            let transport = TransferRuntimeTransport()
            let runtime = transferRuntime(receiver, conflicts: receiverConflicts, directory: receiverDirectory, queue: queue, transport: transport)
            let refused = try await runtime.submitPinnedTextTransfer(first, allowsNewIncorporation: false, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertNil(refused)
            XCTAssertTrue(try transferContext(receiver).fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
            XCTAssertEqual(try transferContext(receiver).fetch(FetchDescriptor<Note>()).first?.content, originalBody)
            let firstACK = try await runtime.submitPinnedTextTransfer(first, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
            let acknowledged = try XCTUnwrap(firstACK)
            XCTAssertTrue(acknowledged.matches(first))
            XCTAssertTrue(transport.acknowledged.isEmpty)
            // Simulate a lost ACK: the receiver's receipt, not a reimport of the
            // pre-transfer snapshot, authorizes retry after restart.
            let receiverReopened = try openContainer(receiverDirectory)
            let reopenedConflicts = makeConflictStore(receiverDirectory)
            let reopenedRuntime = transferRuntime(receiverReopened, conflicts: reopenedConflicts, directory: receiverDirectory, queue: queue, transport: transport)
            let repeatedACK = try await reopenedRuntime.submitPinnedTextTransfer(first, allowsNewIncorporation: false, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertEqual(repeatedACK, firstACK)
            XCTAssertTrue(try restarted.acknowledgeTransfer(acknowledged))
            XCTAssertEqual(try restarted.pendingCount(), 1)

            let next = try restarted.buildProtectedBootstrapSnapshot()
            XCTAssertEqual(next.notes.first?.body, pin.body.finalState.visibleText)
            XCTAssertEqual(next.notes.first?.pinnedText?.map(\.text), ["before"])
            let second = try XCTUnwrap(restarted.prepareTransferDelivery(noteID: noteID))
            XCTAssertNotEqual(second.id, first.id)
            XCTAssertTrue(next.attachingHistoryCoverage(for: first.batches + second.batches).historyCoverage.isEmpty)
            let nextAdmission = try SyncPeerBootstrapSnapshotPersistence.apply(next,
                to: transferContext(receiverReopened), structuralConflictStore: reopenedConflicts)
            XCTAssertEqual(nextAdmission.coveredNoteIDs, [noteID])
            XCTAssertTrue(nextAdmission.coveredBatchIDs.isEmpty)
            let secondRuntime = transferRuntime(receiverReopened, conflicts: reopenedConflicts, directory: receiverDirectory, queue: queue, transport: transport)
            let secondACK = try await secondRuntime.submitPinnedTextTransfer(second, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertTrue(try restarted.acknowledgeTransfer(XCTUnwrap(secondACK)))
            XCTAssertEqual(try restarted.pendingCount(), 0)
            XCTAssertTrue(transport.acknowledged.isEmpty)
            let finalContext = transferContext(receiverReopened)
            let received = try XCTUnwrap(finalContext.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, unpin.body.finalState.visibleText)
            XCTAssertTrue(received.pinnedThoughts.isEmpty)
            XCTAssertEqual(try finalContext.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).count, 2)
            let final = try restarted.buildProtectedBootstrapSnapshot()
            XCTAssertEqual(final.notes.first?.body, received.content)
            XCTAssertEqual(final.notes.first?.pinnedText, [])
            XCTAssertEqual(final.pendingTransferBaselineNoteIDs, [])
            XCTAssertTrue(try restarted.pendingTransferNoteIDs().isEmpty)
            XCTAssertEqual(final.attachingOrdinaryHistoryCoverage(for: ordinaryOwnership).historyCoverage.map(\.batchID), [ordinary.id])
            // A forged ordinary coverage claim for an already incorporated
            // transfer component must fail before changing the receiver.
            let forged = final.attachingOrdinaryHistoryCoverage(for: componentOwnership)
            XCTAssertFalse(forged.historyCoverage.isEmpty)
            XCTAssertThrowsError(try SyncPeerBootstrapSnapshotPersistence.apply(forged,
                to: transferContext(receiverReopened), structuralConflictStore: reopenedConflicts))
            XCTAssertEqual(try transferContext(receiverReopened).fetch(FetchDescriptor<Note>()).first?.content, received.content)
        }
    }

    func testPendingTransferBootstrapReconcilesExistingPreTransferPeerWithoutPublishingPostState() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let original = note.content
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: original)
            receiverNote.createdAt = note.createdAt
            receiverNote.modifiedAt = note.modifiedAt
            try receiver.mainContext.save()
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let complete = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let before = try owner.buildProtectedBootstrapSnapshot()
            let admitted = try SyncPeerBootstrapSnapshotPersistence.apply(before,
                to: receiver.mainContext, structuralConflictStore: receiverConflicts)
            XCTAssertEqual(admitted.coveredNoteIDs, [note.id])
            XCTAssertTrue(admitted.coveredBatchIDs.isEmpty)
            XCTAssertEqual(receiverNote.content, original)
            XCTAssertTrue(receiverNote.pinnedThoughts.isEmpty)
            XCTAssertEqual(try owner.pendingCount(), 1)
            let queue = FileBackedSyncBatchQueue(fileURL: directory.appendingPathComponent("runtime-incoming.json"))
            let transport = TransferRuntimeTransport()
            let runtime = transferRuntime(receiver, conflicts: receiverConflicts, directory: directory, queue: queue, transport: transport)
            let acknowledgement = try await runtime.submitPinnedTextTransfer(complete, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertTrue(try owner.acknowledgeTransfer(XCTUnwrap(acknowledgement)))
            XCTAssertEqual(try owner.pendingCount(), 0)
            XCTAssertTrue(transport.acknowledged.isEmpty)
            let fresh = transferContext(receiver)
            let received = try XCTUnwrap(fresh.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, capture.body.finalState.visibleText)
            XCTAssertEqual(received.pinnedThoughts.map(\.text), ["before"])
        }
    }

    /// The receiver can hold a pending transfer's exact effects without its
    /// delivery: here from a post-transfer projection such as a third device
    /// publishes. The delivery could then never be incorporated there, so the
    /// originator completes the transfer from the receiver's own snapshot,
    /// which proves the transfer's reserved operation and pin identities.
    func testPendingTransferCompletesWhenPeerSnapshotProvesItsExactEffects() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let original = note.content
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: original)
            receiverNote.createdAt = note.createdAt
            receiverNote.modifiedAt = note.modifiedAt
            try receiver.mainContext.save()
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let receiverOwner = MacLegacyOutboundOwner(context: receiver.mainContext, conflictStore: receiverConflicts,
                deviceID: UUID().uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            // Before the receiver holds the effects, nothing is represented.
            XCTAssertNil(try owner.representedPendingTransferDelivery(in: receiverOwner.buildProtectedBootstrapSnapshot()))
            XCTAssertEqual(try owner.pendingCount(), 1)

            let postState = try SyncPeerBootstrapSnapshotPersistence.build(from: sender.mainContext, includePinnedText: true)
            XCTAssertEqual(try SyncPeerBootstrapSnapshotPersistence.apply(postState, to: receiver.mainContext,
                structuralConflictStore: receiverConflicts).coveredNoteIDs, [note.id])
            XCTAssertEqual(receiverNote.content, capture.body.finalState.visibleText)
            XCTAssertEqual(receiverNote.pinnedThoughts.map(\.text), ["before"])

            // A later edit of the transferred pin does not undo the proof.
            XCTAssertTrue(try receiverOwner.mutate(noteID: note.id, .edit(.init(pins(receiverNote)[0]), "before, edited")))
            let delivery = try XCTUnwrap(owner.representedPendingTransferDelivery(in: receiverOwner.buildProtectedBootstrapSnapshot()))
            XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: delivery)))
            XCTAssertEqual(try owner.pendingCount(), 0)
            XCTAssertNil(try owner.pendingTransfer(noteID: note.id))
        }
    }

    /// A formatted Unpin is a body insertion plus a structural formatting
    /// component. A peer's snapshot proves the transfer only when it holds
    /// every component: the body operation alone, without the transfer's
    /// mark operations, never retires it. Later legitimate body and
    /// formatting edits add operations and never remove that proof.
    func testPendingTransferRetirementRequiresEveryStructuralFormattingOperation() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let plain = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let bold = try SyncTextMarkOperation(operationID: await reserver.reserveOperationID(), logicalClock: 1,
                key: .bold, assignment: .enabled,
                startAnchor: plain.state.operationAnchor(atVisibleUTF16Offset: 8),
                endAnchor: plain.state.operationAnchor(atVisibleUTF16Offset: 10))
            _ = try NoteSequenceStateFullBodyIntegration.stageStructuralFormattingMutation(
                of: note, expected: plain,
                finalMarkState: plain.markState.merging(with: SyncTextMarkState(operations: [bold])), in: context)
            try context.save()
            let pinCapture = try await captureTransfer(.pinSelection(range: NSRange(location: 8, length: 5),
                expectedText: "🌱\ne\u{301}"), note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(pinCapture)))
            XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id)))))
            let pin = try XCTUnwrap(pins(note).first)
            let unpin = try await captureTransfer(.unpinAppend(text: pin.text, formatting: pin.formatting),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(.init(pin), unpin)))
            let pending = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            XCTAssertEqual(pending.bodyChanges.count, 2, "The formatted Unpin carries a formatting component")

            // The pre-transfer projection holds neither component.
            let frozen = try owner.buildProtectedBootstrapSnapshot()
            XCTAssertNil(try owner.representedPendingTransferDelivery(in: frozen))

            // Body insertion and pin removal present, formatting component absent.
            let complete = try SyncPeerBootstrapSnapshotPersistence.build(from: context, includePinnedText: true)
            let frozenNote = try XCTUnwrap(frozen.notes.first { $0.id == note.id })
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(complete)) as? [String: Any])
            var notes = try XCTUnwrap(object["notes"] as? [[String: Any]])
            let index = try XCTUnwrap(notes.firstIndex { ($0["id"] as? String) == note.id.uuidString })
            let frozenObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(frozenNote)) as? [String: Any])
            notes[index]["markStatePayloadData"] = frozenObject["markStatePayloadData"]
            notes[index]["markRevision"] = frozenObject["markRevision"]
            object["notes"] = notes
            let incomplete = try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self,
                                                      from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNotEqual(incomplete, complete)
            XCTAssertNil(try owner.representedPendingTransferDelivery(in: incomplete))
            XCTAssertNotNil(try owner.pendingTransfer(noteID: note.id))

            // Every component present: the transfer is proven.
            XCTAssertNotNil(try owner.representedPendingTransferDelivery(in: complete))

            // Later edits: clear the restored bold and extend the body.
            let current = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let end = current.body.utf16.count
            let clear = try SyncTextMarkOperation(operationID: await reserver.reserveOperationID(),
                logicalClock: current.markState.nextLogicalClock(), key: .bold, assignment: .clear,
                startAnchor: current.state.operationAnchor(atVisibleUTF16Offset: end - 5),
                endAnchor: current.state.operationAnchor(atVisibleUTF16Offset: end))
            _ = try NoteSequenceStateFullBodyIntegration.stageStructuralFormattingMutation(
                of: note, expected: current,
                finalMarkState: current.markState.merging(with: SyncTextMarkState(operations: [clear])), in: context)
            try context.save()
            _ = try NoteSequenceStateFullBodyIntegration.replaceBody(of: note, with: note.content + " later", in: context)
            try context.save()
            let edited = try SyncPeerBootstrapSnapshotPersistence.build(from: context, includePinnedText: true)
            let delivery = try XCTUnwrap(owner.representedPendingTransferDelivery(in: edited))
            XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: delivery)))
            XCTAssertNil(try owner.pendingTransfer(noteID: note.id))
        }
    }

    func testPendingTransferBootstrapMissingOrContradictoryBaselineFailsClosed() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let journal = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let original = journal.encodedGroups
            let groups = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [[String: Any]])
            var group = try XCTUnwrap(groups.first)
            let transfer = try XCTUnwrap(group["transfer"] as? [String: Any])
            var missing = transfer
            missing.removeValue(forKey: "bootstrapBaseline")
            var contradictory = transfer
            let postState = try SyncPeerBootstrapSnapshotPersistence.build(from: context, includePinnedText: true)
            let postBytes = try JSONEncoder().encode(XCTUnwrap(postState.notes.first))
            contradictory["bootstrapBaseline"] = try JSONSerialization.jsonObject(with: postBytes)
            for bad in [missing, contradictory] {
                group["transfer"] = bad
                journal.encodedGroups = try JSONSerialization.data(withJSONObject: [group])
                try context.save()
                XCTAssertThrowsError(try owner.buildProtectedBootstrapSnapshot())
                XCTAssertThrowsError(try owner.prepareTransferDelivery(noteID: note.id))
                XCTAssertThrowsError(try owner.prepareDispatch(noteID: note.id))
                XCTAssertFalse(context.hasChanges)
                XCTAssertEqual(note.content, capture.body.finalState.visibleText)
                XCTAssertEqual(note.pinnedThoughts.map(\.text), ["before"])
            }
            journal.encodedGroups = original
            try context.save()
            XCTAssertEqual(try owner.pendingCount(), 1)
            XCTAssertEqual(try owner.buildProtectedBootstrapSnapshot().notes.first?.body, capture.snapshot.body)
        }
    }

    func testTransferDispatchAndGroupAcknowledgementSaveFailureRetainExactJournal() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let record = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let pending = record.encodedGroups
            let failing = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
                deviceID: transferOrigin.uuidString, performSave: { throw Injected.failure })
            XCTAssertThrowsError(try failing.prepareTransferDelivery(noteID: note.id)) { XCTAssertTrue($0 is Injected) }
            XCTAssertEqual(record.encodedGroups, pending)
            XCTAssertFalse(context.hasChanges)
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let prepared = record.encodedGroups
            XCTAssertNotEqual(prepared, pending)
            XCTAssertThrowsError(try failing.acknowledgeTransfer(.init(delivery: outgoing))) { XCTAssertTrue($0 is Injected) }
            XCTAssertEqual(record.encodedGroups, prepared)
            XCTAssertFalse(context.hasChanges)
            let reopened = try openContainer(directory)
            let restarted = MacLegacyOutboundOwner(context: reopened.mainContext,
                conflictStore: makeConflictStore(directory), deviceID: transferOrigin.uuidString)
            XCTAssertEqual(try restarted.prepareTransferDelivery(noteID: note.id), outgoing)
            XCTAssertTrue(try restarted.acknowledgeTransfer(.init(delivery: outgoing)))
            XCTAssertEqual(try restarted.pendingCount(), 0)
        }
    }

    func testTransferWireDecodingRejectsIncompleteOrContradictoryIdentity() async throws {
        try await withTransferFixture { sender, conflicts, _, note, reserver in
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let encoded = try JSONEncoder().encode(outgoing)
            let decoded = try JSONDecoder().decode(SyncConvergencePinnedTextTransferDelivery.self, from: encoded)
            XCTAssertEqual(decoded, outgoing)
            let dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            let corruptions: [(String, Any)] = [("version", 2), ("markerChanges", [Any]()), ("batches", [Any]()), ("identityDigest", "invalid")]
            for (key, value) in corruptions {
                var corrupt = dictionary; corrupt[key] = value
                let bytes = try JSONSerialization.data(withJSONObject: corrupt)
                XCTAssertThrowsError(try JSONDecoder().decode(SyncConvergencePinnedTextTransferDelivery.self, from: bytes))
            }
            let acknowledgement = SyncConvergencePinnedTextTransferAcknowledgement(delivery: decoded)
            let ackData = try JSONEncoder().encode(acknowledgement)
            XCTAssertTrue(try JSONDecoder().decode(SyncConvergencePinnedTextTransferAcknowledgement.self, from: ackData).matches(outgoing))
            var invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: ackData) as? [String: Any])
            invalid["version"] = 2
            let invalidAck = try JSONDecoder().decode(SyncConvergencePinnedTextTransferAcknowledgement.self,
                from: JSONSerialization.data(withJSONObject: invalid))
            XCTAssertFalse(try owner.acknowledgeTransfer(invalidAck))
            XCTAssertEqual(try owner.prepareTransferDelivery(noteID: note.id), outgoing)
        }
    }

    func testCompleteTransferUsesDistinctMessageKindsAndExactIdentity() async throws {
        try await withTransferFixture { sender, conflicts, _, note, reserver in
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts,
                deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let bytes = try MultipeerSyncMessageCoding.encodePinnedTextTransfer(outgoing)
            let message = try MultipeerSyncMessageCoding.decodeMessage(from: bytes)
            XCTAssertEqual(message.kind, .pinnedTextTransfer)
            XCTAssertEqual(message.schemaVersion, MultipeerSyncMessageEnvelope.currentSchemaVersion)
            XCTAssertEqual(try MultipeerSyncMessageCoding.decodePinnedTextTransferPayload(message.payload), outgoing)
            XCTAssertThrowsError(try MultipeerSyncMessageCoding.decodeBatchPayload(message.payload))
            let corrupt = try XCTUnwrap(JSONSerialization.jsonObject(with: message.payload) as? [String: Any])
            var missingComponent = corrupt
            missingComponent["markerChanges"] = [Any]()
            XCTAssertThrowsError(try MultipeerSyncMessageCoding.decodePinnedTextTransferPayload(
                JSONSerialization.data(withJSONObject: missingComponent)))
            let acknowledgement = SyncConvergencePinnedTextTransferAcknowledgement(delivery: outgoing)
            let ackMessage = try MultipeerSyncMessageCoding.decodeMessage(from:
                MultipeerSyncMessageCoding.encodePinnedTextTransferAcknowledgement(acknowledgement))
            XCTAssertEqual(ackMessage.kind, .pinnedTextTransferAcknowledgement)
            XCTAssertTrue(try JSONDecoder().decode(SyncConvergencePinnedTextTransferAcknowledgement.self,
                from: ackMessage.payload).matches(outgoing))
            XCTAssertThrowsError(try JSONDecoder().decode(SyncBatchAcknowledgement.self, from: ackMessage.payload))
        }
    }

    func testUnverifiedPeerRetainsWholeGroupAndRejectsGroupAck() async throws {
        try await withTransferFixture { sender, conflicts, _, note, reserver in
            // Production activation never infers capability from a connection:
            // a peer without a current-session announcement receives nothing.
            XCTAssertTrue(SyncPinnedTextTransferTransportCapability.isEnabled)
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
                deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let journal = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let original = journal.encodedGroups
            let peer = MCPeerID(displayName: "Phone|\(UUID().uuidString)")
            var messages: [MultipeerSyncMessageKind] = []
            let controller = MacSyncBatchController(context: context, conflictStore: conflicts,
                unsentBatchQueueFileURL: nil, startsNetworking: false, exclusivePeerCaptureMode: false,
                identityProvider: { MacSyncDeviceIdentity(id: self.transferOrigin, displayName: "Mac") },
                connectedPeersProvider: { [peer] }, sendBatchDataOperation: { data, _, _ in
                    messages.append(try MultipeerSyncMessageCoding.decodeMessage(from: data).kind)
                })
            defer { controller.stopNetworking() }
            controller.flushPendingBatch()
            XCTAssertEqual(journal.encodedGroups, original)
            XCTAssertTrue(messages.isEmpty)
            let prepared = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let preparedJournal = journal.encodedGroups
            controller.session(controller.retainedSessionForInvitationTests,
                didReceive: try MultipeerSyncMessageCoding.encodePinnedTextTransferAcknowledgement(.init(delivery: prepared)),
                fromPeer: peer)
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while !controller.lastConnectionEvent.hasPrefix("Received sync from"), clock.now < deadline {
                await Task.yield()
            }
            XCTAssertTrue(controller.lastConnectionEvent.hasPrefix("Received sync from"), "ACK receive callback did not execute")
            XCTAssertTrue(messages.isEmpty)
            XCTAssertEqual(journal.encodedGroups, preparedJournal)
            XCTAssertEqual(try owner.prepareTransferDelivery(noteID: note.id), prepared)
            XCTAssertEqual(try owner.pendingCount(), prepared.transfer.markerChanges.count)
            XCTAssertEqual(pins(note).map(\.text), ["before"])
            XCTAssertEqual(note.content, capture.body.finalState.visibleText)
        }
    }

    private struct TransferPresentationFixture: SyncConvergencePresentationAdapter {
        func refreshPresentation(for request: SyncConvergencePresentationRequest) async -> SyncConvergencePostCommitAdapterResult {
            .verifiedComplete
        }
    }

    @MainActor
    private final class TransferRuntimeTransport: SyncConvergenceLocalBatchTransportAdapter,
        SyncConvergenceRemoteAcknowledgementRetaining {
        private(set) var acknowledged: Set<UUID> = []
        func acceptLocalBatch(_ batch: SyncBatch) async throws {}
        func retainCompletedRemoteBatchAcknowledgements(_ batchIDs: Set<SyncBatchID>) {
            acknowledged.formUnion(batchIDs)
        }
    }

    private func transferRuntime(_ container: ModelContainer, conflicts: SyncConflictStore,
                                 directory: URL, queue: FileBackedSyncBatchQueue,
                                 transport: TransferRuntimeTransport) -> SyncConvergenceRuntime {
        .init(context: transferContext(container), convergenceQueue: queue,
              localObligationQueue: .init(fileURL: directory.appendingPathComponent("runtime-local.json")),
              localBatchTransportAdapter: transport, presentationAdapter: TransferPresentationFixture(),
              conflictStore: conflicts, anchoredRecoveryStore: .init(fileURL: directory.appendingPathComponent("runtime-recovery.json")))
    }

    func testRuntimeIncorporatesCompleteTransferAndNeverAcknowledgesComponents() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (receiver, _, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let transfer = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            var bodyChanges = transfer.bodyChanges
            if bodyChanges.count == 1 {
                let final = capture.body.finalState
                let clear = try SyncTextMarkOperation(operationID: await reserver.reserveOperationID(),
                    logicalClock: 1, key: .bold, assignment: .clear,
                    startAnchor: final.operationAnchor(atVisibleUTF16Offset: 0),
                    endAnchor: final.operationAnchor(atVisibleUTF16Offset: final.visibleUTF16Count))
                bodyChanges.append(.init(change: .noteStructuralMarksChanged(.init(noteID: note.id,
                    operations: [clear], modifiedAt: Date())), evidence: nil))
            }
            let complete = try MyRAMPinnedTextTransfer(noteID: note.id, bodyChanges: bodyChanges, markerChanges: transfer.markerChanges)
            let outgoing = try delivery(complete)
            XCTAssertEqual(outgoing.batches.count, 2)
            let queue = FileBackedSyncBatchQueue(fileURL: directory.appendingPathComponent("runtime-incoming.json"))
            let transport = TransferRuntimeTransport()
            let runtime = transferRuntime(receiver, conflicts: receiverConflicts, directory: directory, queue: queue, transport: transport)
            let acknowledgement = try await runtime.submitPinnedTextTransfer(outgoing, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertTrue(try XCTUnwrap(acknowledgement).matches(outgoing))
            XCTAssertTrue(queue.isEmpty)
            XCTAssertTrue(transport.acknowledged.isEmpty)
            let completion = await runtime.awaitActiveDrainCompletion()
            XCTAssertTrue(try XCTUnwrap(completion).successfullyCompletedBatchIDs.isEmpty)
            let fresh = transferContext(receiver)
            let received = try XCTUnwrap(fresh.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, capture.body.finalState.visibleText)
            XCTAssertEqual(pins(received).map(\.text), ["before"])
            for batch in outgoing.batches {
                XCTAssertFalse(runtime.permitsOrdinaryRemoteBatch(batch.id))
                let duplicate = await runtime.submitRemoteBatchAwaitingDrainOwnership(batch)
                XCTAssertEqual(SyncConvergenceRemoteBatchDispositionPolicy.disposition(for: duplicate.outcome, batchID: batch.id), .acknowledgementDeferred)
                XCTAssertFalse(duplicate.successfullyCompletedBatchIDs.contains(batch.id))
            }
            XCTAssertTrue(queue.isEmpty)
            XCTAssertTrue(transport.acknowledged.isEmpty)
            // A disjoint ordinary batch must still complete normally.
            let ordinary = SyncBatch(id: UUID(), originDeviceID: transferOrigin, createdAt: Date(), changes: [
                .noteCreated(.init(noteID: UUID(), title: "Ordinary", body: "Independent", folderID: nil,
                                   createdAt: Date(), modifiedAt: Date()))
            ])
            let ordinaryCompletion = await runtime.submitRemoteBatchAwaitingDrainOwnership(ordinary)
            XCTAssertTrue(ordinaryCompletion.successfullyCompletedBatchIDs.contains(ordinary.id))
            XCTAssertEqual(transport.acknowledged, [ordinary.id])
        }
    }

    func testRuntimeRestartSuppressesComponentAcknowledgementUntilWholeGroupReplay() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (receiver, _, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            guard case .incorporated = try incorporateTransfer(outgoing, context: transferContext(receiver), conflicts: receiverConflicts) else {
                return XCTFail("Expected durable receiver receipt before restart")
            }
            let reopened = try openContainer(directory.appendingPathComponent("receiver"))
            let reopenedConflicts = makeConflictStore(directory.appendingPathComponent("receiver"))
            let queue = FileBackedSyncBatchQueue(fileURL: directory.appendingPathComponent("runtime-incoming.json"))
            let transport = TransferRuntimeTransport()
            let runtime = transferRuntime(reopened, conflicts: reopenedConflicts, directory: directory, queue: queue, transport: transport)
            _ = await runtime.resumePendingWork()
            let drain = await runtime.awaitActiveDrainCompletion()
            XCTAssertTrue(try XCTUnwrap(drain).successfullyCompletedBatchIDs.isEmpty)
            XCTAssertTrue(transport.acknowledged.isEmpty)
            let beforeReplay = transferContext(reopened)
            XCTAssertNil(try SwiftDataSyncConvergencePersistenceTransaction(context: beforeReplay).completedTransferAcknowledgement(outgoing))
            for batch in outgoing.batches { XCTAssertFalse(runtime.permitsOrdinaryRemoteBatch(batch.id)) }
            let ack = try await runtime.submitPinnedTextTransfer(outgoing, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertTrue(try XCTUnwrap(ack).matches(outgoing))
            let repeated = try await runtime.submitPinnedTextTransfer(outgoing, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertEqual(ack, repeated)
            XCTAssertTrue(transport.acknowledged.isEmpty)
            XCTAssertTrue(try owner.acknowledgeTransfer(XCTUnwrap(ack)))
            XCTAssertEqual(try owner.pendingCount(), 0)
            let final = transferContext(reopened)
            XCTAssertEqual(try final.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).count, 1)
            let received = try XCTUnwrap(final.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, capture.body.finalState.visibleText)
            XCTAssertEqual(pins(received).map(\.text), ["before"])
        }
    }

    func testRuntimeRejectsIndependentlyQueuedComponentBeforeAnyTransferMutation() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let original = note.content
            let (receiver, _, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: original)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let queue = FileBackedSyncBatchQueue(fileURL: directory.appendingPathComponent("runtime-incoming.json"))
            try queue.enqueueIncoming(outgoing.batches[0])
            let transport = TransferRuntimeTransport()
            let runtime = transferRuntime(receiver, conflicts: receiverConflicts, directory: directory, queue: queue, transport: transport)
            do {
                _ = try await runtime.submitPinnedTextTransfer(outgoing, allowsNewIncorporation: true, isTextApplicationUnsafe: { _, _, _ in false })
                XCTFail("Independently owned component must reject the entire transfer")
            } catch {
                XCTAssertEqual(error as? SyncConvergencePinnedTextTransferError, .independentlyIncorporatedComponent)
            }
            XCTAssertEqual(queue.pendingBatches, [outgoing.batches[0]])
            XCTAssertTrue(transport.acknowledged.isEmpty)
            let fresh = transferContext(receiver)
            let received = try XCTUnwrap(fresh.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, original)
            XCTAssertTrue(pins(received).isEmpty)
            XCTAssertTrue(try fresh.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
            XCTAssertTrue(try fresh.fetch(FetchDescriptor<IncorporatedSyncBatch>()).isEmpty)
        }
    }

    func testTransferAcknowledgementRequiresReceiptBaselineAndComponentCompletion() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (receiver, _, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            let context = transferContext(receiver)
            let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
            XCTAssertNil(try transaction.completedTransferAcknowledgement(outgoing))
            guard case .incorporated(let results) = try incorporateTransfer(outgoing, context: context, conflicts: receiverConflicts) else {
                return XCTFail("Expected atomic incorporation")
            }
            XCTAssertNil(try transaction.completedTransferAcknowledgement(outgoing))
            try transaction.materializeTransferMarkerBaselines(outgoing, conflictStore: receiverConflicts)
            XCTAssertNil(try transaction.completedTransferAcknowledgement(outgoing))
            let store = SwiftDataSyncConvergencePostCommitStore(context: transferContext(receiver))
            let queue = FileBackedSyncBatchQueue(fileURL: directory.appendingPathComponent("transfer-incoming.json"))
            let recovery = FileBackedSyncBatchAnchoredRecoveryStore(fileURL: directory.appendingPathComponent("transfer-recovery.json"))
            let executor = SyncConvergencePostCommitExecutor(store: store, queueCleanupAdapter: queue,
                anchoredRecoveryAdapter: recovery, presentationAdapter: TransferPresentationFixture())
            for result in results {
                let outcome = await executor.execute(.init(result: result))
                XCTAssertEqual(outcome, .complete)
            }
            let fresh = SwiftDataSyncConvergencePersistenceTransaction(context: transferContext(receiver))
            let ack = try XCTUnwrap(fresh.completedTransferAcknowledgement(outgoing))
            XCTAssertTrue(ack.matches(outgoing))
            XCTAssertTrue(try owner.acknowledgeTransfer(ack))
            XCTAssertEqual(try owner.pendingCount(), 0)
        }
    }

    func testIncomingAtomicPinReceiptCommitsAndReplaysWithoutRepeatingMutation() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let original = note.content
            let (receiver, _, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: original)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let transfer = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            let incoming = try delivery(transfer)
            let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: transfer.markerChanges[0].payload)
            let context = transferContext(receiver)
            var saves = 0
            let outcome = try incorporateTransfer(incoming, context: context, conflicts: receiverConflicts) { staged in
                saves += 1
                let stagedNote = try XCTUnwrap(staged.fetch(FetchDescriptor<Note>()).first)
                XCTAssertEqual(stagedNote.content, capture.body.finalState.visibleText)
                XCTAssertEqual(stagedNote.pinnedThoughts.map(\.text), ["before"])
                XCTAssertEqual(stagedNote.requiresAtomicPinnedTextBootstrap, true)
                XCTAssertEqual(try staged.fetch(FetchDescriptor<IncorporatedSyncBatch>()).count, incoming.batches.count)
                XCTAssertEqual(try staged.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).count, 1)
                let observer = self.transferContext(receiver)
                let old = try XCTUnwrap(observer.fetch(FetchDescriptor<Note>()).first)
                XCTAssertEqual(old.content, original)
                XCTAssertTrue(old.pinnedThoughts.isEmpty)
                XCTAssertNotEqual(old.requiresAtomicPinnedTextBootstrap, true)
                XCTAssertTrue(try observer.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
                try staged.save()
            }
            guard case .incorporated(let results) = outcome else { return XCTFail("Expected committed transfer") }
            XCTAssertEqual(results.map(\.batchID), incoming.batches.map(\.id))
            XCTAssertEqual(saves, 1)
            let reopened = try openContainer(directory.appendingPathComponent("receiver"))
            let fresh = transferContext(reopened)
            let received = try XCTUnwrap(fresh.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, capture.body.finalState.visibleText)
            XCTAssertEqual(received.pinnedThoughts.map(\.text), ["before"])
            XCTAssertEqual(received.requiresAtomicPinnedTextBootstrap, true)
            XCTAssertTrue(try SyncPeerBootstrapSnapshotPersistence.build(from: fresh).notes.isEmpty)
            let receipt = try XCTUnwrap(fresh.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).first)
            XCTAssertNotNil(receipt.pendingMarkerBaselines)
            XCTAssertEqual(receipt.identityDigest, incoming.identityDigest)
            XCTAssertNil(try receiverConflicts.remoteBaselineChecked(entityType: .pinnedThought, entityID: payload.id, field: .pinnedText))
            let restarted = SyncConvergenceIncorporationExecutor()
            let replay = try restarted.incorporatePinnedTextTransfer(incoming,
                transaction: .init(context: fresh), conflictStore: receiverConflicts, committedAt: Date(), activationEnabled: true,
                planningInput: { _ in XCTFail("Receipt replay must not plan another mutation"); throw Injected.failure },
                isTextApplicationUnsafe: { _, _, _ in false })
            XCTAssertEqual(replay, .alreadyIncorporated)
            XCTAssertFalse(fresh.hasChanges)
            let contradictory = try delivery(transfer)
            XCTAssertThrowsError(try incorporateTransfer(contradictory, context: fresh, conflicts: receiverConflicts)) { error in
                XCTAssertEqual(error as? SyncConvergencePinnedTextTransferError, .contradictoryReceipt)
            }
            XCTAssertFalse(fresh.hasChanges)

            // Failure after the external baseline is written must retain the
            // pending receipt. Reopening retries without applying the move again.
            let failing = SwiftDataSyncConvergencePersistenceTransaction(context: fresh, saveContext: { _ in throw Injected.failure })
            XCTAssertThrowsError(try failing.materializeTransferMarkerBaselines(incoming, conflictStore: receiverConflicts))
            let recovery = transferContext(reopened)
            let recoveredReceipt = try XCTUnwrap(recovery.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).first)
            XCTAssertNotNil(recoveredReceipt.pendingMarkerBaselines)
            let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: recovery)
            try transaction.materializeTransferMarkerBaselines(incoming, conflictStore: receiverConflicts)
            try transaction.materializeTransferMarkerBaselines(incoming, conflictStore: receiverConflicts)
            XCTAssertFalse(recovery.hasChanges)
            let final = transferContext(reopened)
            XCTAssertNil(try XCTUnwrap(final.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).first).pendingMarkerBaselines)
            let baseline = try XCTUnwrap(receiverConflicts.remoteBaselineChecked(entityType: .pinnedThought, entityID: payload.id, field: .pinnedText))
            XCTAssertEqual(baseline.text, "before")
            XCTAssertEqual(baseline.modifiedAt, payload.modifiedAt)
        }
    }

    /// Two peers sharing a protected note after a completed transfer and two
    /// acknowledged ordinary pins.
    private func protectedPeerPair(sender: ModelContainer, conflicts: SyncConflictStore, directory: URL, note: Note,
                                   reserver: AtomicTransferReserver) async throws
        -> (owner: MacLegacyOutboundOwner, receiver: ModelContainer, receiverConflicts: SyncConflictStore) {
        let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
        let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
            note: note, context: sender.mainContext, reserver: reserver)
        XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
        let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
        XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: outgoing)))
        for text in ["second", "third"] {
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add(text)))
            let dispatched = try owner.prepareDispatch(noteID: note.id)
            XCTAssertEqual(try owner.acknowledge(Set(dispatched.map(\.id))), dispatched.count)
        }
        XCTAssertEqual(try owner.pendingCount(), 0)
        let receiverURL = directory.appendingPathComponent("protected-peer")
        try FileManager.default.createDirectory(at: receiverURL, withIntermediateDirectories: true)
        let receiver = try openContainer(receiverURL)
        let receiverConflicts = makeConflictStore(receiverURL)
        let shared = try owner.buildProtectedBootstrapSnapshot()
        XCTAssertEqual(try SyncPeerBootstrapSnapshotPersistence.apply(shared, to: receiver.mainContext,
            structuralConflictStore: receiverConflicts).coveredLegacyNoteIDs, [note.id])
        return (owner, receiver, receiverConflicts)
    }

    private func pinProjection(_ container: ModelContainer, noteID: UUID) throws -> [SyncPeerBootstrapPinnedText] {
        let note = try XCTUnwrap(transferContext(container).fetch(FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })).first)
        return note.pinnedThoughts.map(SyncPeerBootstrapPinnedText.init).sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func sequenceRecord(_ container: ModelContainer, noteID: UUID) throws -> Data? {
        try transferContext(container).fetch(FetchDescriptor<NoteSequenceStateRecord>(
            predicate: #Predicate { $0.noteID == noteID })).first?.statePayloadData
    }

    func testProtectedBootstrapAdmitsOfflinePinEditDeleteAndReorderInBothDirectionsWithoutOverridingPendingIntent() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (owner, receiver, receiverConflicts) = try await protectedPeerPair(sender: sender, conflicts: conflicts,
                directory: directory, note: note, reserver: reserver)
            let sharedPins = try pinProjection(receiver, noteID: note.id)
            XCTAssertEqual(sharedPins.count, 3)
            // Offline on the sender: edit, delete and reorder pinned text.
            XCTAssertTrue(try owner.mutate(noteID: note.id, .edit(.init(pins(note)[1]), "second edited offline")))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .remove(.init(pins(note)[2]))))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .move(.init(pins(note)[0]), up: false)))
            let pending = try owner.pendingCount()
            XCTAssertGreaterThan(pending, 0)
            let offline = try owner.buildProtectedBootstrapSnapshot()
            let admitted = try SyncPeerBootstrapSnapshotPersistence.apply(offline, to: receiver.mainContext,
                structuralConflictStore: receiverConflicts)
            XCTAssertEqual(admitted.coveredNoteIDs, [note.id])
            XCTAssertEqual(admitted.coveredFormattingNoteIDs, [note.id])
            // The receiver adopts the offline edit and reorder from state. The
            // deletion is still only pending sender history, so the pin stays
            // until that history arrives, and nothing is exactly covered yet.
            XCTAssertTrue(admitted.coveredLegacyNoteIDs.isEmpty)
            let senderOffline = try pinProjection(sender, noteID: note.id)
            let receiverAdmitted = try pinProjection(receiver, noteID: note.id)
            XCTAssertEqual(receiverAdmitted.filter { pin in senderOffline.contains { $0.id == pin.id } }, senderOffline)
            XCTAssertEqual(Set(receiverAdmitted.map(\.id)), Set(sharedPins.map(\.id)))
            // Without exact pin coverage no offline marker group is retired.
            XCTAssertEqual(try owner.retireCoveredLegacyMarkerHistory(snapshot: offline,
                protectedNoteIDs: admitted.coveredLegacyNoteIDs), 0)
            XCTAssertEqual(try owner.pendingCount(), pending)

            // Offline on the receiver as well: the sender still covers it and
            // never overrides its own pending marker intent.
            let receiverNote = try XCTUnwrap(receiver.mainContext.fetch(FetchDescriptor<Note>()).first)
            let receiverOwner = MacLegacyOutboundOwner(context: receiver.mainContext, conflictStore: receiverConflicts,
                deviceID: UUID().uuidString)
            XCTAssertTrue(try receiverOwner.mutate(noteID: note.id, .remove(.init(pins(receiverNote)[1]))))
            let senderPins = try pinProjection(sender, noteID: note.id)
            let reverse = try SyncPeerBootstrapSnapshotPersistence.apply(receiverOwner.buildProtectedBootstrapSnapshot(),
                to: sender.mainContext, structuralConflictStore: conflicts)
            XCTAssertEqual(reverse.coveredNoteIDs, [note.id])
            XCTAssertTrue(reverse.coveredLegacyNoteIDs.isEmpty)
            XCTAssertEqual(try pinProjection(sender, noteID: note.id), senderPins)
        }
    }

    /// The sender edits a protected note's body and one of its pins while
    /// offline; its own marker history holds the pin edit. The receiver must
    /// adopt both together, and the exact projection retires that history.
    func testProtectedBootstrapConvergesOneSidedOfflineBodyAndPinEditsFromSenderHistory() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (owner, receiver, receiverConflicts) = try await protectedPeerPair(sender: sender, conflicts: conflicts,
                directory: directory, note: note, reserver: reserver)
            _ = try NoteSequenceStateFullBodyIntegration.replaceBody(of: note, with: note.content + "\nbody edited offline",
                in: sender.mainContext)
            try sender.mainContext.save()
            XCTAssertTrue(try owner.mutate(noteID: note.id, .edit(.init(pins(note)[1]), "second edited offline")))
            let pending = try owner.pendingCount()
            XCTAssertGreaterThan(pending, 0)

            let offline = try owner.buildProtectedBootstrapSnapshot()
            let admitted = try SyncPeerBootstrapSnapshotPersistence.apply(offline, to: receiver.mainContext,
                structuralConflictStore: receiverConflicts)
            XCTAssertEqual(admitted.coveredNoteIDs, [note.id])
            XCTAssertEqual(try sequenceRecord(receiver, noteID: note.id), try sequenceRecord(sender, noteID: note.id))
            XCTAssertEqual(try pinProjection(receiver, noteID: note.id), try pinProjection(sender, noteID: note.id))
            XCTAssertEqual(admitted.coveredLegacyNoteIDs, [note.id])
            XCTAssertEqual(try owner.retireCoveredLegacyMarkerHistory(snapshot: offline,
                protectedNoteIDs: admitted.coveredLegacyNoteIDs), pending)

            let senderBody = try sequenceRecord(sender, noteID: note.id)
            let senderPins = try pinProjection(sender, noteID: note.id)
            let receiverOwner = MacLegacyOutboundOwner(context: receiver.mainContext, conflictStore: receiverConflicts,
                deviceID: UUID().uuidString)
            let reverse = try SyncPeerBootstrapSnapshotPersistence.apply(receiverOwner.buildProtectedBootstrapSnapshot(),
                to: sender.mainContext, structuralConflictStore: conflicts)
            XCTAssertEqual(reverse.coveredNoteIDs, [note.id])
            XCTAssertEqual(try sequenceRecord(sender, noteID: note.id), senderBody)
            XCTAssertEqual(try pinProjection(sender, noteID: note.id), senderPins)
        }
    }

    /// The sender holds body and pin changes it incorporated from a third
    /// device, so no history for them exists anywhere in this pair: an unpin
    /// (pin deleted, its text appended to the body) and a pin edit. The
    /// receiver concurrently edits the pin the third device unpinned. Both
    /// peers must converge from snapshot state alone without losing any text.
    func testProtectedBootstrapConvergesBodyAndPinDivergenceThatHasNoHistory() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (owner, receiver, receiverConflicts) = try await protectedPeerPair(sender: sender, conflicts: conflicts,
                directory: directory, note: note, reserver: reserver)
            let thirdDevice = "22600000-0000-0000-0000-000000000003"
            let context = sender.mainContext
            let unpinned = pins(note)[2]
            let unpinnedID = unpinned.id
            let unpinnedText = unpinned.text
            let edited = pins(note)[1]
            let incorporatedAt = Date().addingTimeInterval(5)
            _ = try NoteSequenceStateFullBodyIntegration.replaceBody(of: note, with: note.content + "\n" + unpinnedText,
                in: context)
            note.pinnedThoughts.removeAll { $0.id == unpinnedID }
            context.delete(unpinned)
            edited.setText("second edited elsewhere", formatting: nil)
            edited.modifiedAt = incorporatedAt
            try context.save()
            try conflicts.saveRemoteBaselineChecked(SyncRemoteTextBaseline(entityType: .pinnedThought,
                entityID: unpinnedID, field: .pinnedText, text: unpinnedText, richTextContentData: nil,
                modifiedAt: incorporatedAt, originDeviceID: thirdDevice, isDeleted: true))
            try conflicts.saveRemoteBaselineChecked(SyncRemoteTextBaseline(entityType: .pinnedThought,
                entityID: edited.id, field: .pinnedText, text: edited.text, richTextContentData: nil,
                modifiedAt: incorporatedAt, originDeviceID: thirdDevice))
            XCTAssertEqual(try owner.pendingCount(), 0)

            let receiverNote = try XCTUnwrap(receiver.mainContext.fetch(FetchDescriptor<Note>()).first)
            let receiverOwner = MacLegacyOutboundOwner(context: receiver.mainContext, conflictStore: receiverConflicts,
                deviceID: "22600000-0000-0000-0000-000000000002")
            let receiverUnpinned = try XCTUnwrap(receiverNote.pinnedThoughts.first { $0.id == unpinnedID })
            XCTAssertTrue(try receiverOwner.mutate(noteID: note.id, .edit(.init(receiverUnpinned), "third kept and edited")))

            let toReceiver = try SyncPeerBootstrapSnapshotPersistence.apply(owner.buildProtectedBootstrapSnapshot(),
                to: receiver.mainContext, structuralConflictStore: receiverConflicts)
            let toSender = try SyncPeerBootstrapSnapshotPersistence.apply(receiverOwner.buildProtectedBootstrapSnapshot(),
                to: sender.mainContext, structuralConflictStore: conflicts)
            XCTAssertEqual(toReceiver.coveredNoteIDs, [note.id])
            XCTAssertEqual(toSender.coveredNoteIDs, [note.id])
            XCTAssertEqual(try sequenceRecord(receiver, noteID: note.id), try sequenceRecord(sender, noteID: note.id))
            XCTAssertTrue(try XCTUnwrap(receiver.mainContext.fetch(FetchDescriptor<Note>()).first).content
                .hasSuffix("\n" + unpinnedText))
            let converged = try pinProjection(receiver, noteID: note.id)
            XCTAssertEqual(try pinProjection(sender, noteID: note.id), converged)
            XCTAssertEqual(converged.map(\.order).sorted(), Array(0..<converged.count))
            XCTAssertTrue(converged.contains { $0.id == edited.id && $0.text == "second edited elsewhere" })
            // The edit made where the pin still existed outlives the unpin.
            XCTAssertTrue(converged.contains { $0.id == unpinnedID && $0.text == "third kept and edited" })
            XCTAssertTrue(receiverConflicts.activeConflicts(now: Date()).isEmpty)
        }
    }

    /// Both peers rewrite the same pinned text with no shared history to
    /// order them. Neither text may be lost: each peer keeps its own text and
    /// the other's is preserved as a conflict for the user to resolve.
    func testProtectedBootstrapPreservesOverlappingPinEditsAsConflictWithoutLosingText() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (_, receiver, receiverConflicts) = try await protectedPeerPair(sender: sender, conflicts: conflicts,
                directory: directory, note: note, reserver: reserver)
            let senderPin = pins(note)[1]
            let pinID = senderPin.id
            senderPin.setText("sender rewrite", formatting: nil)
            senderPin.modifiedAt = Date().addingTimeInterval(5)
            try sender.mainContext.save()
            let receiverNote = try XCTUnwrap(receiver.mainContext.fetch(FetchDescriptor<Note>()).first)
            let receiverPin = try XCTUnwrap(receiverNote.pinnedThoughts.first { $0.id == pinID })
            receiverPin.setText("receiver rewrite", formatting: nil)
            receiverPin.modifiedAt = Date().addingTimeInterval(6)
            try receiver.mainContext.save()

            let senderSnapshot = try SyncPeerBootstrapSnapshotPersistence.build(from: sender.mainContext, includePinnedText: true)
            let receiverSnapshot = try SyncPeerBootstrapSnapshotPersistence.build(from: receiver.mainContext, includePinnedText: true)
            XCTAssertEqual(try SyncPeerBootstrapSnapshotPersistence.apply(senderSnapshot, to: receiver.mainContext,
                structuralConflictStore: receiverConflicts).coveredNoteIDs, [note.id])
            XCTAssertEqual(try SyncPeerBootstrapSnapshotPersistence.apply(receiverSnapshot, to: sender.mainContext,
                structuralConflictStore: conflicts).coveredNoteIDs, [note.id])
            XCTAssertEqual(try pinProjection(receiver, noteID: note.id).first { $0.id == pinID }?.text, "receiver rewrite")
            XCTAssertEqual(try pinProjection(sender, noteID: note.id).first { $0.id == pinID }?.text, "sender rewrite")
            let receiverConflict = try XCTUnwrap(receiverConflicts.activeConflicts(now: Date()).first { $0.entityID == pinID })
            XCTAssertEqual(receiverConflict.remoteText, "sender rewrite")
            let senderConflict = try XCTUnwrap(conflicts.activeConflicts(now: Date()).first { $0.entityID == pinID })
            XCTAssertEqual(senderConflict.remoteText, "receiver rewrite")
        }
    }

    func testProtectedBootstrapAdmitsConcurrentPendingTransfersWithoutBodyOrPinMutation() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (owner, receiver, receiverConflicts) = try await protectedPeerPair(sender: sender, conflicts: conflicts,
                directory: directory, note: note, reserver: reserver)
            // Offline on the sender: Unpin a pinned text.
            let unpinned = pins(note)[1]
            let unpin = try await captureTransfer(.unpinAppend(text: unpinned.text, formatting: nil), note: note,
                context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(.init(unpinned), unpin)))
            // Offline on the receiver: Pin Selection on the same note.
            let receiverNote = try XCTUnwrap(receiver.mainContext.fetch(FetchDescriptor<Note>()).first)
            let receiverOwner = MacLegacyOutboundOwner(context: receiver.mainContext, conflictStore: receiverConflicts,
                deviceID: "22600000-0000-0000-0000-000000000002")
            let range = (receiverNote.content as NSString).range(of: "after")
            let pin = try await captureTransfer(.pinSelection(range: range, expectedText: "after"), note: receiverNote,
                context: receiver.mainContext,
                reserver: AtomicTransferReserver(deviceID: UUID(uuidString: "22600000-0000-0000-0000-000000000002")!))
            XCTAssertTrue(try receiverOwner.commitPreparedTransfer(noteID: note.id, .pinSelection(pin)))

            let senderBody = try sequenceRecord(sender, noteID: note.id)
            let senderPins = try pinProjection(sender, noteID: note.id)
            let receiverBody = try sequenceRecord(receiver, noteID: note.id)
            let receiverPins = try pinProjection(receiver, noteID: note.id)
            // Each snapshot is the peer's frozen pre-transfer baseline, which the
            // other peer already contains. Neither peer may wait for the other.
            let toReceiver = try SyncPeerBootstrapSnapshotPersistence.apply(owner.buildProtectedBootstrapSnapshot(),
                to: receiver.mainContext, structuralConflictStore: receiverConflicts)
            let toSender = try SyncPeerBootstrapSnapshotPersistence.apply(receiverOwner.buildProtectedBootstrapSnapshot(),
                to: sender.mainContext, structuralConflictStore: conflicts)
            XCTAssertEqual(toReceiver.coveredNoteIDs, [note.id])
            XCTAssertEqual(toSender.coveredNoteIDs, [note.id])
            XCTAssertEqual(try sequenceRecord(sender, noteID: note.id), senderBody)
            XCTAssertEqual(try sequenceRecord(receiver, noteID: note.id), receiverBody)
            XCTAssertEqual(try pinProjection(sender, noteID: note.id), senderPins)
            XCTAssertEqual(try pinProjection(receiver, noteID: note.id), receiverPins)
            XCTAssertNotNil(try owner.pendingTransfer(noteID: note.id))
            XCTAssertNotNil(try receiverOwner.pendingTransfer(noteID: note.id))
        }
    }

    func testCoveredLegacyMarkerRetirementUsesOnlyExactLeadingGroups() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("exact predecessor")))
            let first = try XCTUnwrap(owner.prepareDispatch(noteID: note.id).first)
            let pin = try XCTUnwrap(note.pinnedThoughts.first)
            let capture = try await captureTransfer(.unpinAppend(text: pin.text, formatting: nil), note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(.init(pin), capture)))
            let snapshot = try owner.buildProtectedBootstrapSnapshot()
            XCTAssertNil(try owner.prepareTransferDelivery(noteID: note.id))
            XCTAssertEqual(try owner.retireCoveredLegacyMarkerHistory(snapshot: snapshot, protectedNoteIDs: []), 0)
            XCTAssertEqual(owner.coveredLegacyChangeIDs(in: [first], snapshot: snapshot,
                protectedNoteIDs: [note.id], fullNoteIDs: []), [first.id])
            let failing = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString,
                performSave: { throw Injected.failure })
            XCTAssertThrowsError(try failing.retireCoveredLegacyMarkerHistory(snapshot: snapshot, protectedNoteIDs: [note.id]))
            XCTAssertEqual(try owner.pendingCount(), 2)
            XCTAssertEqual(try owner.retireCoveredLegacyMarkerHistory(snapshot: snapshot, protectedNoteIDs: [note.id]), 1)
            XCTAssertEqual(try owner.pendingCount(), 1)
            let reopened = try openContainer(directory)
            let restarted = MacLegacyOutboundOwner(context: reopened.mainContext, conflictStore: makeConflictStore(directory), deviceID: transferOrigin.uuidString)
            XCTAssertNotNil(try restarted.prepareTransferDelivery(noteID: note.id))
            XCTAssertEqual(try restarted.retireCoveredLegacyMarkerHistory(snapshot: snapshot, protectedNoteIDs: [note.id]), 0)
            XCTAssertEqual(try restarted.pendingCount(), 1)
        }
    }

    func testProtectedBootstrapLegacyNoteCoverageRequiresDurableExactMetadata() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let snapshot = try owner.buildProtectedBootstrapSnapshot()
            let targetURL = directory.appendingPathComponent("covered-legacy-peer")
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            let target = try openContainer(targetURL)
            let targetConflicts = makeConflictStore(targetURL)
            XCTAssertThrowsError(try SyncPeerBootstrapSnapshotPersistence.apply(snapshot, to: target.mainContext,
                structuralConflictStore: targetConflicts, saveContext: { throw Injected.failure }))
            XCTAssertTrue(try transferContext(target).fetch(FetchDescriptor<Note>()).isEmpty)
            let covered = try SyncPeerBootstrapSnapshotPersistence.apply(snapshot, to: target.mainContext, structuralConflictStore: targetConflicts)
            XCTAssertEqual(covered.coveredNoteIDs, [note.id])
            XCTAssertEqual(covered.coveredFormattingNoteIDs, [note.id])
            XCTAssertEqual(covered.coveredLegacyNoteIDs, [note.id])
            let peerNote = try XCTUnwrap(target.mainContext.fetch(FetchDescriptor<Note>()).first)
            peerNote.title = "Independently edited title"
            try target.mainContext.save()
            let partial = try SyncPeerBootstrapSnapshotPersistence.apply(snapshot, to: target.mainContext, structuralConflictStore: targetConflicts)
            XCTAssertEqual(partial.coveredNoteIDs, [note.id])
            XCTAssertTrue(partial.coveredLegacyNoteIDs.isEmpty)
            XCTAssertEqual(peerNote.title, "Independently edited title")
            let olderAck = SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: [], coveredNoteIDs: [note.id])
            let decoded = try JSONDecoder().decode(SyncPeerBootstrapAcknowledgement.self, from: JSONEncoder().encode(olderAck))
            XCTAssertNil(decoded.coveredLegacyNoteIDs)
        }
    }

    func testLegacyPredecessorCannotResurrectPinDuringPendingReceiptRecovery() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts,
                deviceID: transferOrigin.uuidString)
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("legacy predecessor")))
            let predecessor = try XCTUnwrap(owner.prepareDispatch(noteID: note.id).first)
            XCTAssertEqual(try owner.acknowledge([predecessor.id]), 1)
            let sourcePin = try XCTUnwrap(note.pinnedThoughts.first)
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            let initial = MyRAMSyncChangeApplier(context: receiver.mainContext, conflictStore: receiverConflicts)
                .apply([predecessor], activeNoteID: nil, currentNoteID: nil, currentFolderID: nil)
            XCTAssertTrue(initial.outcomes.first?.shouldAcknowledge == true)
            XCTAssertEqual(receiverNote.pinnedThoughts.map(\.id), [sourcePin.id])
            try receiver.mainContext.save()
            let capture = try await captureTransfer(.unpinAppend(text: sourcePin.text, formatting: nil), note: note,
                context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(.init(sourcePin), capture)))
            let incoming = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            XCTAssertEqual(try owner.legacyPredecessorMarkerIDs(in: [predecessor] + incoming.transfer.markerChanges), [predecessor.id])
            let incorporation = transferContext(receiver)
            guard case .incorporated = try incorporateTransfer(incoming, context: incorporation, conflicts: receiverConflicts) else {
                return XCTFail("Expected durable transfer receipt")
            }
            let reopened = try openContainer(directory.appendingPathComponent("receiver"))
            let fresh = transferContext(reopened)
            let recoveredNote = try XCTUnwrap(fresh.fetch(FetchDescriptor<Note>()).first)
            let receipt = try XCTUnwrap(fresh.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).first)
            XCTAssertNotNil(receipt.pendingMarkerBaselines)
            let applier = MyRAMSyncChangeApplier(context: fresh, conflictStore: receiverConflicts)
            let blocked = applier.apply([predecessor], activeNoteID: nil, currentNoteID: nil, currentFolderID: nil)
            XCTAssertEqual(blocked.outcomes.first?.disposition, .deferredMissingDependency)
            XCTAssertFalse(fresh.hasChanges)
            XCTAssertTrue(recoveredNote.pinnedThoughts.isEmpty)
            XCTAssertEqual(recoveredNote.content, capture.body.finalState.visibleText)
            try SwiftDataSyncConvergencePersistenceTransaction(context: fresh)
                .materializeTransferMarkerBaselines(incoming, conflictStore: receiverConflicts)
            let terminal = applier.apply([predecessor], activeNoteID: nil, currentNoteID: nil, currentFolderID: nil)
            XCTAssertEqual(terminal.outcomes.first?.disposition, .alreadySatisfiedOrSuperseded)
            XCTAssertTrue(recoveredNote.pinnedThoughts.isEmpty)
            XCTAssertEqual(recoveredNote.content, capture.body.finalState.visibleText)
        }
    }

    func testProtectedNoteRefusesNonstaleLegacyBodyUntilAnchoredStateMatches() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let original = note.content
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts,
                deviceID: transferOrigin.uuidString)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let current = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: sender.mainContext)
            let stale = Note(title: note.title, content: original)
            stale.id = note.id; stale.createdAt = note.createdAt
            stale.modifiedAt = note.modifiedAt.addingTimeInterval(1)
            let change = try MyRAMLegacySyncPayloadBuilder.change(entityType: .item, entityID: note.id,
                operation: .upsert, payload: MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: stale, baseContent: note.content)),
                updatedAt: stale.modifiedAt, originDeviceID: UUID().uuidString)
            let applier = MyRAMSyncChangeApplier(context: sender.mainContext, conflictStore: conflicts)
            let blocked = applier.apply([change], activeNoteID: nil, currentNoteID: nil, currentFolderID: nil)
            XCTAssertEqual(blocked.outcomes.first?.disposition, .deferredMissingDependency)
            XCTAssertFalse(sender.mainContext.hasChanges)
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: sender.mainContext), current)
            XCTAssertEqual(note.pinnedThoughts.map(\.text), ["before"])
            stale.content = note.content
            let matching = try MyRAMLegacySyncPayloadBuilder.change(entityType: .item, entityID: note.id,
                operation: .upsert, payload: MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: stale)),
                updatedAt: stale.modifiedAt, originDeviceID: change.originDeviceID)
            let admitted = applier.apply([matching], activeNoteID: nil, currentNoteID: nil, currentFolderID: nil)
            XCTAssertTrue(admitted.outcomes.first?.shouldAcknowledge == true)
            XCTAssertEqual(note.content, capture.body.finalState.visibleText)
            XCTAssertEqual(note.pinnedThoughts.map(\.text), ["before"])
        }
    }

    func testIncomingAtomicUnpinSaveFailurePreservesSourceAndNoReceiptThenRetries() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("🌱\nfirst")))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("remaining")))
            for _ in 0..<2 {
                let changes = try owner.prepareDispatch(noteID: note.id)
                XCTAssertEqual(try owner.acknowledge(Set(changes.map(\.id))), 1)
            }
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            for original in pins(note) {
                let pin = PinnedThought(text: original.text, order: original.order)
                pin.id = original.id; pin.createdAt = original.createdAt; pin.modifiedAt = original.modifiedAt
                receiver.mainContext.insert(pin); pin.note = receiverNote
                if !receiverNote.pinnedThoughts.contains(where: { $0.id == pin.id }) { receiverNote.pinnedThoughts.append(pin) }
            }
            try receiver.mainContext.save()
            let initial = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: receiverNote, in: receiver.mainContext)
            let sourcePin = try XCTUnwrap(pins(note).first)
            let preimage = MacLegacyOutboundOwner.PinPreimage(sourcePin)
            let capture = try await captureTransfer(.unpinAppend(text: sourcePin.text, formatting: nil), note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(preimage, capture)))
            let local = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            // A transfer can carry an explicit structural mark operation even
            // when its visible projection is already clear. Exercise the V3
            // component and its incorporation record in the same native save.
            var bodyChanges = local.bodyChanges
            var expectedMarks = capture.finalMarkState
            if capture.markChange == nil {
                let state = capture.body.finalState
                let clear = try SyncTextMarkOperation(operationID: await reserver.reserveOperationID(),
                    logicalClock: 1, key: .bold, assignment: .clear,
                    startAnchor: state.operationAnchor(atVisibleUTF16Offset: initial.state.visibleUTF16Count),
                    endAnchor: state.operationAnchor(atVisibleUTF16Offset: state.visibleUTF16Count))
                expectedMarks = try expectedMarks.merging(with: SyncTextMarkState(operations: [clear]))
                bodyChanges.append(.init(change: .noteStructuralMarksChanged(.init(noteID: note.id,
                    operations: [clear], modifiedAt: Date())), evidence: nil))
            }
            let complete = try MyRAMPinnedTextTransfer(noteID: note.id, bodyChanges: bodyChanges, markerChanges: local.markerChanges)
            let incoming = try delivery(complete)
            XCTAssertEqual(incoming.batches.count, 2)
            XCTAssertThrowsError(try SyncConvergencePinnedTextTransferDelivery(transfer: complete, batches: [incoming.batches[0]]))
            // Omitting the required reorder marker must roll back the staged body
            // and formatting, rather than issuing a receipt for a partial group.
            let incomplete = try MyRAMPinnedTextTransfer(noteID: note.id, bodyChanges: bodyChanges,
                markerChanges: [local.markerChanges[0]])
            let incompleteDelivery = try delivery(incomplete)
            let rejectedContext = transferContext(receiver)
            XCTAssertThrowsError(try incorporateTransfer(incompleteDelivery, context: rejectedContext, conflicts: receiverConflicts))
            let rejectedObserver = transferContext(receiver)
            XCTAssertTrue(try rejectedObserver.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
            XCTAssertTrue(try rejectedObserver.fetch(FetchDescriptor<IncorporatedSyncBatch>()).isEmpty)
            let stillOriginal = try XCTUnwrap(rejectedObserver.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: stillOriginal, in: rejectedObserver), initial)
            XCTAssertEqual(pins(stillOriginal).map(\.text), ["🌱\nfirst", "remaining"])
            let isolated = transferContext(receiver)
            var attempts = 0
            XCTAssertThrowsError(try incorporateTransfer(incoming, context: isolated, conflicts: receiverConflicts) { staged in
                attempts += 1
                let note = try XCTUnwrap(staged.fetch(FetchDescriptor<Note>()).first)
                XCTAssertEqual(note.content, capture.body.finalState.visibleText)
                XCTAssertEqual(self.pins(note).map(\.text), ["remaining"])
                XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: staged).markState, expectedMarks)
                XCTAssertEqual(try staged.fetch(FetchDescriptor<IncorporatedSyncBatch>()).count, 2)
                XCTAssertEqual(try staged.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).count, 1)
                throw Injected.failure
            }) { error in XCTAssertTrue(error is Injected) }
            XCTAssertEqual(attempts, 1)
            let reopened = try openContainer(directory.appendingPathComponent("receiver"))
            let fresh = transferContext(reopened)
            let before = try XCTUnwrap(fresh.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: before, in: fresh), initial)
            XCTAssertEqual(pins(before).map(\.text), ["🌱\nfirst", "remaining"])
            XCTAssertNotEqual(before.requiresAtomicPinnedTextBootstrap, true)
            XCTAssertTrue(try fresh.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
            XCTAssertTrue(try fresh.fetch(FetchDescriptor<IncorporatedSyncBatch>()).isEmpty)
            XCTAssertNil(try receiverConflicts.remoteBaselineChecked(entityType: .pinnedThought, entityID: preimage.id, field: .pinnedText))
            guard case .incorporated = try incorporateTransfer(incoming, context: fresh, conflicts: receiverConflicts) else {
                return XCTFail("Expected whole transfer retry")
            }
            let final = transferContext(reopened)
            let received = try XCTUnwrap(final.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(received.content, capture.body.finalState.visibleText)
            XCTAssertEqual(pins(received).map(\.text), ["remaining"])
            XCTAssertEqual(received.requiresAtomicPinnedTextBootstrap, true)
            XCTAssertEqual(pins(received).map(\.order), [0])
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: received, in: final).markState, expectedMarks)
            XCTAssertEqual(try final.fetch(FetchDescriptor<IncorporatedSyncBatch>()).count, 2)
            XCTAssertEqual(try final.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).count, 1)
        }
    }

    func testPinnedTextFormattingSurvivesPinSynchronizationBootstrapAndUnpin() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let context = sender.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: transferOrigin.uuidString)
            // Bold the 🌱 (UTF-16 8..<10) inside the text that will move.
            let plain = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let bold = try SyncTextMarkOperation(operationID: await reserver.reserveOperationID(), logicalClock: 1,
                key: .bold, assignment: .enabled,
                startAnchor: plain.state.operationAnchor(atVisibleUTF16Offset: 8),
                endAnchor: plain.state.operationAnchor(atVisibleUTF16Offset: 10))
            _ = try NoteSequenceStateFullBodyIntegration.stageStructuralFormattingMutation(
                of: note, expected: plain,
                finalMarkState: plain.markState.merging(with: SyncTextMarkState(operations: [bold])), in: context)
            try context.save()
            let moved = "🌱\ne\u{301}"
            let expected = try PinnedTextFormatting(text: moved, runs: [
                .init(startUTF16Offset: 0, utf16Length: 2, assignments: [.init(key: .bold, value: .enabled)])
            ])

            let pinCapture = try await captureTransfer(.pinSelection(range: NSRange(location: 8, length: 5),
                expectedText: moved), note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(pinCapture)))
            let pin = try XCTUnwrap(pins(note).first)
            XCTAssertEqual(pin.formatting, expected)

            // Synchronization: the transfer's pin payload carries the formatting,
            // and the receiver materializes the pin with it.
            let pending = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            XCTAssertEqual(try MyRAMSyncPayloadCoding.decodePinnedThought(from: pending.markerChanges[0].payload).formatting,
                           expected)
            let (receiver, _, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: plain.body)
            guard case .incorporated = try incorporateTransfer(try delivery(pending), context: transferContext(receiver),
                                                               conflicts: receiverConflicts) else {
                return XCTFail("Expected the formatted transfer to incorporate")
            }
            let receivedNote = try XCTUnwrap(transferContext(receiver).fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(pins(receivedNote).map(\.formatting), [expected])

            // Once delivered, bootstrap of a fresh peer carries the same formatting.
            let outgoing = try XCTUnwrap(owner.prepareTransferDelivery(noteID: note.id))
            XCTAssertTrue(try owner.acknowledgeTransfer(.init(delivery: outgoing)))
            let snapshot = try owner.buildProtectedBootstrapSnapshot()
            let projected = try XCTUnwrap(snapshot.notes.first { $0.id == note.id }?.pinnedText?.first)
            XCTAssertEqual(projected.formatting, expected)

            // Unpin restores the exact characters with their formatting.
            let unpinCapture = try await captureTransfer(.unpinAppend(text: pin.text, formatting: pin.formatting),
                note: note, context: context, reserver: reserver)
            let plainUnpin = try await captureTransfer(.unpinAppend(text: pin.text, formatting: nil), note: note,
                                                       context: context, reserver: reserver)
            XCTAssertThrowsError(try owner.commitPreparedTransfer(noteID: note.id, .unpin(.init(pin), plainUnpin)),
                                 "Unpin must restore the pin's own formatting")
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(.init(pin), unpinCapture)))
            XCTAssertTrue(note.pinnedThoughts.isEmpty)
            let restoredBody = note.content
            XCTAssertTrue(restoredBody.hasSuffix("\n\n" + moved))
            let start = restoredBody.utf16.count - moved.utf16.count
            let restored = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let spans = try restored.markState.visibleProjection(in: restored.state)
            for offset in 0..<restoredBody.utf16.count {
                let span = try XCTUnwrap(spans.first {
                    $0.startUTF16Offset <= offset && offset < $0.startUTF16Offset + $0.utf16Length
                })
                XCTAssertEqual(span.assignments[.bold] ?? .clear, (start..<start + 2).contains(offset) ? .enabled : .clear,
                               "Bold at \(offset)")
            }
        }
    }

    func testPinnedTextFormattingNeverOutlivesItsText() throws {
        let pin = PinnedThought(text: "Beta ", order: 0)
        let formatting = try PinnedTextFormatting(text: "Beta ", runs: [
            .init(startUTF16Offset: 0, utf16Length: 2, assignments: [.init(key: .bold, value: .enabled)])
        ])
        pin.adoptFormatting(formatting)
        XCTAssertEqual(pin.formatting, formatting)
        pin.setText("Beta!", formatting: nil)
        XCTAssertNil(pin.formatting)
        XCTAssertNil(pin.formattingData)
        // Returning to the original characters does not resurrect old formatting.
        pin.setText("Beta ", formatting: nil)
        XCTAssertNil(pin.formatting)
        pin.setText("Beta ", formatting: formatting)
        XCTAssertEqual(pin.formatting, formatting)
        // A resolution or merge that keeps the characters keeps their formatting.
        pin.setText("Beta ", formatting: pin.formatting)
        XCTAssertEqual(pin.formatting, formatting)
        pin.setText("Beta merged", formatting: pin.formatting)
        XCTAssertNil(pin.formatting)
        pin.setText("Beta ", formatting: formatting)
        pin.adoptFormatting(try PinnedTextFormatting(text: "Other", runs: []))
        XCTAssertNil(pin.formattingData, "Formatting for other text is not kept")
        let payload = MyRAMPinnedThoughtSyncPayload(id: UUID(), noteID: UUID(), text: "Beta!", order: 0, isCollapsed: false,
            createdAt: Date(), modifiedAt: Date(), isDeleted: false, baseText: nil, formatting: formatting)
        XCTAssertThrowsError(try MyRAMSyncPayloadCoding.decodePinnedThought(from: MyRAMSyncPayloadCoding.encode(payload)),
                             "A payload's formatting must describe its own text")
    }

    func testTransferAdmissionRejectsIncompleteOrMixedGroup() async throws {
        try await withTransferFixture { container, conflicts, _, note, reserver in
            let owner = MacLegacyOutboundOwner(context: container.mainContext, conflictStore: conflicts, deviceID: "mac")
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: container.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let transfer = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            XCTAssertThrowsError(try MyRAMPinnedTextTransfer(noteID: note.id, bodyChanges: transfer.bodyChanges, markerChanges: []))
            XCTAssertThrowsError(try MyRAMPinnedTextTransfer(noteID: note.id, bodyChanges: [], markerChanges: transfer.markerChanges))
            XCTAssertThrowsError(try MyRAMPinnedTextTransfer(noteID: UUID(), bodyChanges: transfer.bodyChanges, markerChanges: transfer.markerChanges))
            XCTAssertThrowsError(try MyRAMPinnedTextTransfer(noteID: note.id, bodyChanges: transfer.bodyChanges, markerChanges: transfer.markerChanges + transfer.markerChanges))
            let original = try XCTUnwrap(transfer.bodyChanges.first)
            let evidence = try XCTUnwrap(original.evidence)
            let contradictory = SyncConvergenceCapturedLocalChange(change: original.change, evidence: .init(
                noteID: note.id, preBodyHash: evidence.preBodyHash, postBodyHash: evidence.postBodyHash,
                preBodySnapshot: evidence.preBodySnapshot, postBodySnapshot: evidence.postBodySnapshot,
                insertedText: nil, deletedText: "different text"))
            XCTAssertThrowsError(try MyRAMPinnedTextTransfer(noteID: note.id,
                bodyChanges: [contradictory] + Array(transfer.bodyChanges.dropFirst()), markerChanges: transfer.markerChanges))
        }
    }

    func testIncomingPinMarkerStagingDoesNotSaveOrMaterializeBaseline() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let original = note.content
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: original)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let transfer = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: transfer.markerChanges[0].payload)
            let context = receiver.mainContext
            let effects = try MyRAMSyncChangeApplier.stagePinnedTextTransferMarkers(transfer, context: context, conflictStore: receiverConflicts)
            XCTAssertEqual(receiverNote.pinnedThoughts.map(\.text), ["before"])
            XCTAssertTrue(context.hasChanges)
            XCTAssertEqual(effects.remoteBaselines.map(\.entityID), [payload.id])
            XCTAssertNil(try receiverConflicts.remoteBaselineChecked(entityType: .pinnedThought, entityID: payload.id, field: .pinnedText))
            // Another context cannot observe half a transfer before the caller's
            // transaction commits. This test deliberately does not save the stage.
            let observer = ModelContext(receiver)
            let durable = try XCTUnwrap(observer.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(durable.content, original)
            XCTAssertTrue(durable.pinnedThoughts.isEmpty)
            context.rollback()
        }
    }

    func testIncomingPinMarkerCannotResurrectDeletedDestination() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: sender.mainContext, reserver: reserver)
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            let transfer = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: transfer.markerChanges[0].payload)
            try receiverConflicts.saveRemoteBaselineChecked(.init(entityType: .pinnedThought, entityID: payload.id,
                field: .pinnedText, text: payload.text, richTextContentData: nil,
                modifiedAt: payload.modifiedAt.addingTimeInterval(1), originDeviceID: "iphone", isDeleted: true))
            XCTAssertThrowsError(try MyRAMSyncChangeApplier.stagePinnedTextTransferMarkers(transfer,
                context: receiver.mainContext, conflictStore: receiverConflicts)) { error in
                XCTAssertEqual(error as? MyRAMSyncChangeApplier.PinnedTextTransferAdmissionError, .staleMarker(payload.id))
            }
            XCTAssertFalse(receiver.mainContext.hasChanges)
            XCTAssertTrue(receiverNote.pinnedThoughts.isEmpty)
            XCTAssertEqual(receiverNote.content, capture.snapshot.body)
        }
    }

    func testIncomingUnpinRejectsEditedReorderMarkerBeforeStagingAnyDeletion() async throws {
        try await withTransferFixture { sender, conflicts, directory, note, reserver in
            let owner = MacLegacyOutboundOwner(context: sender.mainContext, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("moving")))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("remaining")))
            for _ in 0..<2 {
                let changes = try owner.prepareDispatch(noteID: note.id)
                XCTAssertEqual(try owner.acknowledge(Set(changes.map(\.id))), 1)
            }
            let source = try XCTUnwrap(pins(note).first)
            let preimage = MacLegacyOutboundOwner.PinPreimage(source)
            let (receiver, receiverNote, receiverConflicts) = try receiverFixture(directory: directory, source: note, body: note.content)
            let context = receiver.mainContext
            for original in pins(note) {
                let pin = PinnedThought(text: original.text, order: original.order)
                pin.id = original.id
                pin.createdAt = original.createdAt
                pin.modifiedAt = original.modifiedAt
                context.insert(pin)
                pin.note = receiverNote
                if !receiverNote.pinnedThoughts.contains(where: { $0.id == pin.id }) { receiverNote.pinnedThoughts.append(pin) }
            }
            try context.save()
            let capture = try await captureTransfer(.unpinAppend(text: source.text, formatting: nil), note: note, context: sender.mainContext, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(preimage, capture)))
            let transfer = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            let remaining = try XCTUnwrap(pins(receiverNote).last)
            let originalText = remaining.text
            remaining.setText("locally edited remaining", formatting: nil)
            try context.save()
            XCTAssertThrowsError(try MyRAMSyncChangeApplier.stagePinnedTextTransferMarkers(transfer, context: context, conflictStore: receiverConflicts)) { error in
                XCTAssertEqual(error as? MyRAMSyncChangeApplier.PinnedTextTransferAdmissionError, .staleMarker(remaining.id))
            }
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(pins(receiverNote).map(\.text), ["moving", "locally edited remaining"])
            remaining.setText(originalText, formatting: nil)
            try context.save()
            let effects = try MyRAMSyncChangeApplier.stagePinnedTextTransferMarkers(transfer, context: context, conflictStore: receiverConflicts)
            XCTAssertEqual(pins(receiverNote).map(\.text), ["remaining"])
            XCTAssertEqual(pins(receiverNote).map(\.order), [0])
            XCTAssertEqual(effects.remoteBaselines.count, 2)
            XCTAssertTrue(effects.remoteBaselines.contains { $0.entityID == preimage.id && $0.isDeleted == true })
            XCTAssertNil(try receiverConflicts.remoteBaselineChecked(entityType: .pinnedThought, entityID: preimage.id, field: .pinnedText))
            XCTAssertTrue(context.hasChanges)
            context.rollback()
        }
    }

    func testMYR226EditorOwnershipIsRecheckedBeforeCommitAndPublication() async throws {
        try await withTransferFixture { container, conflicts, _, note, reserver in
            let context = container.mainContext
            let original = note.content
            let text = "  🌱\ne\u{301}  "
            let request = MacLegacyOutboundOwner.TransferRequest.pinSelection(
                range: NSRange(location: 6, length: text.utf16.count), expectedText: text)
            var checks = 0
            var saves = 0
            var publications = 0
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: "mac",
                performSave: { saves += 1; try context.save() })
            do {
                _ = try await owner.captureAndCommitTransfer(noteID: note.id, expectedBody: original,
                    request: request, operationIDReserver: reserver,
                    validateEditor: { checks += 1; return checks == 1 },
                    didCommit: { _ in publications += 1 })
                XCTFail("Stale editor committed a transfer")
            } catch { XCTAssertEqual(error as? MacLegacyOutboundOwner.AdmissionError, .staleTransfer) }
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(saves, 0)
            XCTAssertEqual(publications, 0)
            XCTAssertEqual(note.content, original)
            XCTAssertTrue(note.pinnedThoughts.isEmpty)
            XCTAssertEqual(try owner.pendingCount(), 0)
            let changed = try await owner.captureAndCommitTransfer(noteID: note.id, expectedBody: original,
                request: request, operationIDReserver: reserver,
                validateEditor: { true }, didCommit: { committed in
                    publications += 1
                    XCTAssertEqual(saves, 1)
                    XCTAssertFalse(context.hasChanges)
                    XCTAssertEqual(committed.content, "beforeafter")
                    XCTAssertTrue(committed.pinnedThoughts.first?.text.utf16.elementsEqual(text.utf16) == true)
                })
            XCTAssertTrue(changed)
            XCTAssertEqual(publications, 1)
            XCTAssertEqual(try owner.pendingCount(), 1)
        }
    }

    func testPinSelectionCommitsExactBodyAndMarkerInOneSaveAndReopensCompleteTransfer() async throws {
        try await withTransferFixture { container, conflicts, directory, note, reserver in
            let context = container.mainContext
            let text = "  🌱\ne\u{301}  "
            let capture = try await captureTransfer(
                .pinSelection(range: NSRange(location: 6, length: text.utf16.count), expectedText: text),
                note: note, context: context, reserver: reserver
            )
            var saves = 0
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
                deviceID: "mac", performSave: {
                    saves += 1
                    // All authoritative values and the outbound group must be
                    // staged before the single persistence call.
                    XCTAssertEqual(note.content, "beforeafter")
                    XCTAssertTrue(try XCTUnwrap(note.pinnedThoughts.first).text.utf16.elementsEqual(text.utf16))
                    XCTAssertEqual(try context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).count, 1)
                    XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context).state,
                                   capture.body.finalState)
                    try context.save()
                })
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture)))
            XCTAssertEqual(saves, 1)
            XCTAssertFalse(context.hasChanges)
            let pending = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            XCTAssertEqual(pending.bodyChanges, capture.body.capturedChanges + (capture.markChange.map { [$0] } ?? []))
            let marker = try XCTUnwrap(pending.markerChanges.first)
            XCTAssertEqual(marker.operation, .upsert)
            XCTAssertTrue(try MyRAMSyncPayloadCoding.decodePinnedThought(from: marker.payload).text.utf16.elementsEqual(text.utf16))
            XCTAssertEqual(try owner.pendingCount(), 1)
            XCTAssertTrue(try owner.prepareDispatch(noteID: note.id).isEmpty)
            XCTAssertEqual(try owner.acknowledge([marker.id]), 0)
            XCTAssertEqual(saves, 1)

            // An older marker-only reader cannot decode a transfer as a normal
            // marker group and accidentally send the marker half of the move.
            let record = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            struct OldGroup: Decodable {
                struct Entry: Decodable { let change: SyncChange; let dispatched: Bool }
                let noteID: UUID
                let entries: [Entry]
            }
            XCTAssertThrowsError(try JSONDecoder().decode([OldGroup].self, from: record.encodedGroups))
            let reopened = try openContainer(directory)
            let reopenedNote = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
            let restarted = MacLegacyOutboundOwner(context: reopened.mainContext,
                conflictStore: makeConflictStore(directory), deviceID: "mac")
            XCTAssertEqual(reopenedNote.content, "beforeafter")
            XCTAssertTrue(try XCTUnwrap(reopenedNote.pinnedThoughts.first).text.utf16.elementsEqual(text.utf16))
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: reopenedNote, in: reopened.mainContext).state,
                           capture.body.finalState)
            XCTAssertEqual(try restarted.pendingTransfer(noteID: note.id), pending)
            XCTAssertTrue(try restarted.prepareDispatch(noteID: note.id).isEmpty)
            XCTAssertEqual(try restarted.acknowledge([marker.id]), 0)
        }
    }

    func testUnpinCommitsAppendDeletionAndOrderTogetherWithoutLegacyTombstone() async throws {
        try await withTransferFixture { container, conflicts, directory, note, reserver in
            let context = container.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("🌱\nfirst")))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("second")))
            let pin = try XCTUnwrap(pins(note).first)
            let pinID = pin.id
            let pinText = pin.text
            for _ in 0..<2 {
                let changes = try owner.prepareDispatch(noteID: note.id)
                XCTAssertEqual(changes.count, 1)
                XCTAssertEqual(try owner.acknowledge(Set(changes.map(\.id))), 1)
            }
            let preimage = MacLegacyOutboundOwner.PinPreimage(pin)
            let originalBody = note.content
            let capture = try await captureTransfer(.unpinAppend(text: pinText, formatting: nil), note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.commitPreparedTransfer(noteID: note.id, .unpin(preimage, capture)))
            XCTAssertTrue(note.content.utf16.elementsEqual((originalBody + "\n\n" + pinText).utf16))
            XCTAssertEqual(pins(note).map(\.text), ["second"])
            XCTAssertEqual(pins(note).map(\.order), [0])
            let pending = try XCTUnwrap(owner.pendingTransfer(noteID: note.id))
            XCTAssertEqual(pending.markerChanges.map(\.operation), [.delete, .upsert])
            XCTAssertEqual(pending.bodyChanges.first, capture.body.capturedChanges.first)
            XCTAssertTrue(try owner.prepareDispatch(noteID: note.id).isEmpty)
            XCTAssertEqual(try owner.acknowledge(Set(pending.markerChanges.map(\.id))), 0)
            try owner.materializeTombstones()
            let baseline = try conflicts.remoteBaselineChecked(entityType: .pinnedThought, entityID: pinID, field: .pinnedText)
            XCTAssertEqual(baseline?.isDeleted, false)
            let reopened = try openContainer(directory)
            let reopenedNote = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
            let restarted = MacLegacyOutboundOwner(context: reopened.mainContext,
                conflictStore: makeConflictStore(directory), deviceID: "mac")
            XCTAssertTrue(reopenedNote.content.utf16.elementsEqual(note.content.utf16))
            XCTAssertEqual(pins(reopenedNote).map(\.text), ["second"])
            XCTAssertEqual(try restarted.pendingTransfer(noteID: note.id), pending)
            XCTAssertTrue(try restarted.prepareDispatch(noteID: note.id).isEmpty)
        }
    }

    func testTransferSaveFailureRestoresBodyMarksPinsAndJournalForBothDirections() async throws {
        try await withTransferFixture { container, conflicts, directory, note, reserver in
            let context = container.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("existing")))
            let pin = try XCTUnwrap(pins(note).first)
            let originalPins = pins(note).map(MacLegacyOutboundOwner.PinPreimage.init)
            let originalDate = note.modifiedAt
            let originalCache = note.richTextContentData
            let originalRequirement = note.requiresAtomicPinnedTextBootstrap
            let original = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let journal = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let originalJournal = journal.encodedGroups
            let pinCapture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                                                       note: note, context: context, reserver: reserver)
            let unpinCapture = try await captureTransfer(.unpinAppend(text: pin.text, formatting: nil), note: note, context: context, reserver: reserver)
            let mutations: [(MacLegacyOutboundOwner.TransferMutation, SyncBatchPinnedTextBodyCapture, Int)] = [
                (.pinSelection(pinCapture), pinCapture, 2),
                (.unpin(.init(pin), unpinCapture), unpinCapture, 0)
            ]
            for (mutation, capture, stagedPinCount) in mutations {
                var saveAttempts = 0
                let failing = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
                    deviceID: "mac", performSave: {
                        saveAttempts += 1
                        XCTAssertEqual(note.content, capture.body.finalState.visibleText)
                        XCTAssertEqual(note.pinnedThoughts.count, stagedPinCount)
                        XCTAssertEqual(note.requiresAtomicPinnedTextBootstrap, true)
                        XCTAssertNotEqual(journal.encodedGroups, originalJournal)
                        throw Injected.failure
                    })
                XCTAssertThrowsError(try failing.commitPreparedTransfer(noteID: note.id, mutation)) { error in
                    XCTAssertTrue(error is Injected)
                }
                XCTAssertEqual(saveAttempts, 1)
                XCTAssertFalse(context.hasChanges)
                XCTAssertTrue(note.content.utf16.elementsEqual(original.body.utf16))
                XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context), original)
                XCTAssertEqual(pins(note).map(MacLegacyOutboundOwner.PinPreimage.init), originalPins)
                XCTAssertTrue(pins(note).first === pin)
                XCTAssertEqual(note.modifiedAt, originalDate)
                XCTAssertEqual(note.richTextContentData, originalCache)
                XCTAssertEqual(note.requiresAtomicPinnedTextBootstrap, originalRequirement)
                XCTAssertEqual(journal.encodedGroups, originalJournal)
                XCTAssertEqual(try owner.pendingCount(), 1)
                XCTAssertNil(try owner.pendingTransfer(noteID: note.id))
                let reopened = try openContainer(directory)
                let reopenedNote = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
                XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: reopenedNote, in: reopened.mainContext), original)
                XCTAssertEqual(pins(reopenedNote).map(MacLegacyOutboundOwner.PinPreimage.init), originalPins)
                XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first?.encodedGroups, originalJournal)
            }
        }
    }

    func testStaleBodyAndPinPreimagesRejectWholeTransferBeforeSave() async throws {
        try await withTransferFixture { container, conflicts, _, note, reserver in
            let context = container.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("first")))
            let pin = try XCTUnwrap(pins(note).first)
            let stalePin = MacLegacyOutboundOwner.PinPreimage(pin)
            let unpin = try await captureTransfer(.unpinAppend(text: pin.text, formatting: nil), note: note, context: context, reserver: reserver)
            XCTAssertTrue(try owner.mutate(noteID: note.id, .edit(.init(pin), "edited")))
            XCTAssertThrowsError(try owner.commitPreparedTransfer(noteID: note.id, .unpin(stalePin, unpin))) {
                XCTAssertEqual($0 as? MacLegacyOutboundOwner.AdmissionError, .stalePin)
            }
            let pinCapture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                                                       note: note, context: context, reserver: reserver)
            // Commit an unrelated authoritative edit after operation IDs were reserved.
            let edit = try await captureTransfer(.unpinAppend(text: "later edit", formatting: nil), note: note, context: context, reserver: reserver)
            try NoteSequenceStateFullBodyIntegration.stageSuppliedStateAndStructuralFormattingMutation(
                of: note, expected: edit.snapshot, newBody: edit.body.finalState.visibleText,
                finalState: edit.body.finalState, finalMarkState: edit.finalMarkState, in: context
            )
            try context.save()
            let record = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let originalBytes = record.encodedGroups
            XCTAssertThrowsError(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(pinCapture))) {
                XCTAssertEqual($0 as? MacLegacyOutboundOwner.AdmissionError, .staleTransfer)
            }
            XCTAssertEqual(note.content, edit.body.finalState.visibleText)
            XCTAssertEqual(pins(note).map(\.text), ["edited"])
            XCTAssertEqual(record.encodedGroups, originalBytes)
            XCTAssertFalse(context.hasChanges)
        }
    }

    func testCommittedPinAndImmutableJournalReopenAndAckInOrder() throws {
        try withFixture { container, conflictStore, directory in
            let context = container.mainContext
            let note = try insertNote(context)
            let noteID = note.id
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: noteID, .add("  🌱\nline  ")))
            let pin = try XCTUnwrap(pins(note).first)
            let first = try XCTUnwrap(owner.prepareDispatch(noteID: noteID).first)
            XCTAssertTrue(try owner.mutate(noteID: noteID, .edit(.init(pin), "second")))
            XCTAssertEqual(try owner.pendingCount(), 2)
            XCTAssertEqual(try owner.prepareDispatch(noteID: noteID), [first])
            let reopened = try openContainer(directory)
            let reopenedContext = reopened.mainContext
            let restarted = MacLegacyOutboundOwner(context: reopenedContext, conflictStore: makeConflictStore(directory), deviceID: "mac")
            let reopenedNote = try XCTUnwrap(reopenedContext.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(pins(reopenedNote).first?.text, "second")
            XCTAssertEqual(reopenedNote.content, "Unchanged body 🌱\nsecond line")
            XCTAssertEqual(reopenedNote.title, "Title")
            XCTAssertEqual(try restarted.prepareDispatch(noteID: noteID), [first])
            XCTAssertEqual(try restarted.acknowledge([first.id]), 1)
            let second = try XCTUnwrap(restarted.prepareDispatch(noteID: noteID).first)
            XCTAssertNotEqual(first.id, second.id)
            let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: second.payload)
            XCTAssertEqual(payload.baseText, "🌱\nline")
            XCTAssertGreaterThan(second.updatedAt, first.updatedAt)
            XCTAssertEqual(try restarted.acknowledge([first.id]), 0)
            XCTAssertEqual(try restarted.pendingCount(), 1)
            XCTAssertEqual(try restarted.acknowledge([second.id]), 1)
            XCTAssertTrue(try restarted.prepareDispatch(noteID: noteID).isEmpty)
        }
    }

    func testFailedSaveAndEncodingRollBackBothOwnersWithoutSavingDirtyContext() throws {
        try withFixture { container, conflictStore, _ in
            let context = container.mainContext
            let note = try insertNote(context)
            let saveFailure = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", performSave: { throw Injected.failure })
            XCTAssertThrowsError(try saveFailure.mutate(noteID: note.id, .add("unsaved")))
            XCTAssertTrue(pins(note).isEmpty)
            XCTAssertEqual(try saveFailure.pendingCount(), 0)
            XCTAssertFalse(context.hasChanges)
            let encodingFailure = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", encodePayload: { _ in throw Injected.failure })
            XCTAssertThrowsError(try encodingFailure.mutate(noteID: note.id, .add("unencodable")))
            XCTAssertTrue(pins(note).isEmpty)
            XCTAssertEqual(try encodingFailure.pendingCount(), 0)
            note.title = "Pending draft"
            XCTAssertThrowsError(try encodingFailure.mutate(noteID: note.id, .add("rejected"))) {
                XCTAssertEqual($0 as? MacLegacyOutboundOwner.AdmissionError, .dirtyContext)
            }
            XCTAssertTrue(context.hasChanges)
            XCTAssertEqual(note.title, "Pending draft")
        }
    }

    func testRejectedAddPreservesExistingRelationshipAndDurableStore() throws {
        try withFixture { container, conflictStore, directory in
            let context = container.mainContext
            let note = try insertNote(context)
            // Use distinct, exactly representable persisted dates rather than wall-clock
            // fractions; a rejected save must not advance either persisted or live state.
            let committedDate = Date(timeIntervalSinceReferenceDate: 1_000_000_000)
            let rejectedDate = committedDate.addingTimeInterval(60)
            var clock = committedDate
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", now: { clock })
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("existing")))
            let original = try XCTUnwrap(pins(note).first)
            let originalID = original.id
            let retained = try owner.prepareDispatch(noteID: note.id)
            XCTAssertEqual(retained.count, 1)
            XCTAssertEqual(note.modifiedAt, committedDate)
            let persistedBefore = try openContainer(directory)
            let persistedBeforeNote = try XCTUnwrap(persistedBefore.mainContext.fetch(FetchDescriptor<Note>()).first)
            XCTAssertEqual(persistedBeforeNote.modifiedAt, committedDate)
            let saveFailure = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", performSave: {
                    XCTAssertEqual(note.modifiedAt, rejectedDate, "Save failure must occur after the new parent timestamp is staged")
                    throw Injected.failure
                }, now: { rejectedDate })
            let encodingFailure = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", encodePayload: { _ in throw Injected.failure }, now: { rejectedDate })
            for failing in [saveFailure, encodingFailure] {
                XCTAssertThrowsError(try failing.mutate(noteID: note.id, .add("rejected"))) { error in
                    XCTAssertTrue(error is Injected, "The intended failure injection must be reached")
                }
                XCTAssertEqual(pins(note).map(\.id), [originalID])
                XCTAssertTrue(pins(note).first === original)
                XCTAssertEqual(original.note?.id, note.id)
                XCTAssertEqual(note.modifiedAt.timeIntervalSinceReferenceDate, committedDate.timeIntervalSinceReferenceDate,
                    "Rejected mutation must restore the exact live committed parent timestamp")
                XCTAssertEqual(note.content, "Unchanged body 🌱\nsecond line")
                XCTAssertFalse(context.hasChanges)
                XCTAssertEqual(try context.fetch(FetchDescriptor<PinnedThought>()).map(\.id), [originalID])
                XCTAssertEqual(try owner.prepareDispatch(noteID: note.id), retained)
                XCTAssertEqual(try owner.pendingCount(), 1)
                let reopened = try openContainer(directory)
                let reopenedNote = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
                XCTAssertEqual(pins(reopenedNote).map(\.id), [originalID])
                XCTAssertEqual(reopenedNote.modifiedAt.timeIntervalSinceReferenceDate, committedDate.timeIntervalSinceReferenceDate,
                    "Rejected mutation must preserve the exact durable parent timestamp")
                XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<PinnedThought>()).map(\.id), [originalID])
                let restarted = MacLegacyOutboundOwner(context: reopened.mainContext,
                    conflictStore: makeConflictStore(directory), deviceID: "mac")
                XCTAssertEqual(try restarted.prepareDispatch(noteID: note.id), retained)
                XCTAssertEqual(try restarted.pendingCount(), 1)
            }
            clock = rejectedDate.addingTimeInterval(60)
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("accepted after failure")))
            XCTAssertEqual(note.modifiedAt, clock)
            XCTAssertEqual(pins(note).map(\.text), ["existing", "accepted after failure"])
            XCTAssertEqual(try owner.pendingCount(), 2)
        }
    }

    func testRejectedExistingPinMutationsRestoreLiveAndDurablePreimages() throws {
        try withFixture { container, conflictStore, directory in
            let context = container.mainContext
            let committed = Date(timeIntervalSinceReferenceDate: 1_000_000_000)
            let rejected = committed.addingTimeInterval(60)
            let folder = Folder(name: "Folder")
            context.insert(folder)
            let note = Note(title: "Title", content: "Unchanged body 🌱\nsecond line", folder: folder)
            context.insert(note)
            if !folder.notes.contains(where: { $0.id == note.id }) { folder.notes.append(note) }
            folder.modifiedAt = committed
            note.modifiedAt = committed
            try context.save()
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", now: { committed })
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("first")))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("second")))
            let originalPins = pins(note)
            let originalValues = originalPins.map(MacLegacyOutboundOwner.PinPreimage.init)
            let record = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let originalJournal = record.encodedGroups
            let before = try openContainer(directory)
            let beforeNote = try XCTUnwrap(before.mainContext.fetch(FetchDescriptor<Note>()).first)
            let durableValues = pins(beforeNote).map(MacLegacyOutboundOwner.PinPreimage.init)
            let actions: [MacLegacyOutboundOwner.Mutation] = [
                .edit(originalValues[0], "changed"), .collapse(originalValues[0], true),
                .move(originalValues[0], up: false), .remove(originalValues[0])
            ]
            let saveFailure = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", performSave: { throw Injected.failure }, now: { rejected })
            let encodeFailure = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", performSave: { XCTFail("Encoding failure must not reach save"); throw Injected.failure },
                encodePayload: { _ in
                    XCTAssertFalse(context.hasChanges, "Encoding must precede every model mutation")
                    XCTAssertEqual(self.pins(note).map(MacLegacyOutboundOwner.PinPreimage.init), originalValues)
                    XCTAssertTrue(self.pins(note).allSatisfy { $0.note === note })
                    XCTAssertEqual(record.encodedGroups, originalJournal)
                    throw Injected.failure
                }, now: { rejected })
            for (failureKind, failing) in [("save", saveFailure), ("encode", encodeFailure)] {
                for (actionIndex, action) in actions.enumerated() {
                    let actionName = ["edit", "collapse", "move", "remove"][actionIndex]
                    let label = "failure=\(failureKind) action=\(actionName)"
                    XCTAssertThrowsError(try failing.mutate(noteID: note.id, action)) {
                        XCTAssertTrue($0 is Injected, "Must reach the intended failure")
                    }
                    XCTAssertEqual(pins(note).map(MacLegacyOutboundOwner.PinPreimage.init), originalValues)
                    XCTAssertTrue(zip(pins(note), originalPins).allSatisfy { $0.0 === $0.1 })
                    // Read the inverse once per pin, at the original assertion
                    // boundary. Do not pre-fault or mutate relationships.
                    let inverseResults = pins(note).map { pin -> Bool in
                        let parent = pin.note
                        let sameObject = parent === note
                        let sameID = parent?.id == note.id
                        let samePersistentID = parent?.persistentModelID == note.persistentModelID
                        print("MYR226_ROLLBACK \(label) pin=\(pin.id) parentPresent=\(parent != nil) sameObject=\(sameObject) sameID=\(sameID) samePersistentID=\(samePersistentID)")
                        return sameObject
                    }
                    XCTAssertTrue(inverseResults.allSatisfy { $0 }, "\(label): live inverse identity must be restored")
                    XCTAssertEqual(note.modifiedAt, committed)
                    XCTAssertEqual(folder.modifiedAt, committed)
                    XCTAssertEqual(note.title, "Title")
                    XCTAssertEqual(note.content, "Unchanged body 🌱\nsecond line")
                    XCTAssertEqual(record.encodedGroups, originalJournal)
                    XCTAssertEqual(try owner.pendingCount(), 2)
                    XCTAssertFalse(context.hasChanges)
                    let reopened = try openContainer(directory)
                    let stored = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
                    XCTAssertEqual(pins(stored).map(MacLegacyOutboundOwner.PinPreimage.init), durableValues)
                    for pin in pins(stored) {
                        let parent = pin.note
                        let sameID = parent?.id == stored.id
                        let samePersistentID = parent?.persistentModelID == stored.persistentModelID
                        print("MYR226_DURABLE \(label) pin=\(pin.id) parentPresent=\(parent != nil) sameID=\(sameID) samePersistentID=\(samePersistentID)")
                        XCTAssertTrue(sameID && samePersistentID, "\(label): durable inverse must identify the committed note")
                    }
                    XCTAssertEqual(stored.modifiedAt, committed)
                    XCTAssertEqual(stored.folder?.modifiedAt, committed)
                    XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first?.encodedGroups, originalJournal)
                }
            }
        }
    }

    func testPinSelectionEncodingFailureNeverStagesSourceRemoval() async throws {
        try await withTransferFixture { container, conflicts, directory, note, reserver in
            let context = container.mainContext
            let original = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let originalDate = note.modifiedAt
            let originalCache = note.richTextContentData
            let capture = try await captureTransfer(.pinSelection(range: NSRange(location: 0, length: 6), expectedText: "before"),
                note: note, context: context, reserver: reserver)
            var encodes = 0
            var saves = 0
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
                deviceID: "mac", performSave: { saves += 1; throw Injected.failure },
                encodePayload: { _ in
                    encodes += 1
                    XCTAssertFalse(context.hasChanges)
                    XCTAssertEqual(note.content, original.body)
                    XCTAssertTrue(note.pinnedThoughts.isEmpty)
                    throw Injected.failure
                })
            XCTAssertThrowsError(try owner.commitPreparedTransfer(noteID: note.id, .pinSelection(capture))) {
                XCTAssertTrue($0 is Injected)
            }
            XCTAssertEqual(encodes, 1)
            XCTAssertEqual(saves, 0)
            XCTAssertFalse(context.hasChanges)
            XCTAssertTrue(note.pinnedThoughts.isEmpty)
            XCTAssertEqual(note.modifiedAt, originalDate)
            XCTAssertEqual(note.richTextContentData, originalCache)
            XCTAssertEqual(try owner.pendingCount(), 0)
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context), original)
            let reopened = try openContainer(directory)
            let stored = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
            XCTAssertTrue(stored.pinnedThoughts.isEmpty)
            XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: stored, in: reopened.mainContext), original)
            XCTAssertTrue(try reopened.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).isEmpty)
        }
    }

    func testSecondMarkerEncodingFailureNeverStagesMoveRemovalOrUnpin() async throws {
        try await withTransferFixture { container, conflicts, directory, note, reserver in
            let context = container.mainContext
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("first")))
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("second")))
            let originalPins = pins(note)
            let originalValues = originalPins.map(MacLegacyOutboundOwner.PinPreimage.init)
            let journal = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let originalJournal = journal.encodedGroups
            let originalDate = note.modifiedAt
            let originalBody = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let originalCache = note.richTextContentData
            let capture = try await captureTransfer(.unpinAppend(text: originalValues[0].text, formatting: nil),
                note: note, context: context, reserver: reserver)
            for action in ["move", "remove", "unpin"] {
                var encoded = 0
                var saves = 0
                let failing = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
                    deviceID: "mac", performSave: { saves += 1; throw Injected.failure },
                    encodePayload: { payload in
                        encoded += 1
                        XCTAssertFalse(context.hasChanges, "\(action): marker \(encoded) must be encoded before staging")
                        XCTAssertEqual(self.pins(note).map(MacLegacyOutboundOwner.PinPreimage.init), originalValues)
                        XCTAssertTrue(self.pins(note).allSatisfy { $0.note === note })
                        XCTAssertEqual(note.content, originalBody.body)
                        XCTAssertEqual(journal.encodedGroups, originalJournal)
                        if encoded == 2 { throw Injected.failure }
                        return try MyRAMSyncPayloadCoding.encode(payload)
                    })
                XCTAssertThrowsError(try {
                    switch action {
                    case "move": return try failing.mutate(noteID: note.id, .move(originalValues[0], up: false))
                    case "remove": return try failing.mutate(noteID: note.id, .remove(originalValues[0]))
                    default: return try failing.commitPreparedTransfer(noteID: note.id, .unpin(originalValues[0], capture))
                    }
                }()) { XCTAssertTrue($0 is Injected) }
                XCTAssertEqual(encoded, 2)
                XCTAssertEqual(saves, 0)
                XCTAssertFalse(context.hasChanges)
                XCTAssertEqual(pins(note).map(MacLegacyOutboundOwner.PinPreimage.init), originalValues)
                XCTAssertTrue(zip(pins(note), originalPins).allSatisfy { $0.0 === $0.1 })
                XCTAssertTrue(pins(note).allSatisfy { $0.note === note })
                XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context), originalBody)
                XCTAssertEqual(note.richTextContentData, originalCache)
                XCTAssertEqual(note.modifiedAt, originalDate)
                XCTAssertEqual(journal.encodedGroups, originalJournal)
                let reopened = try openContainer(directory)
                let stored = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Note>()).first)
                XCTAssertEqual(pins(stored).map(MacLegacyOutboundOwner.PinPreimage.init), originalValues)
                XCTAssertTrue(pins(stored).allSatisfy { $0.note === stored })
                XCTAssertEqual(try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: stored, in: reopened.mainContext), originalBody)
                XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first?.encodedGroups, originalJournal)
            }
        }
    }

    func testDispatchAndAckSaveFailuresDoNotLeakLiveJournalChanges() throws {
        try withFixture { container, conflictStore, directory in
            let context = container.mainContext
            let note = try insertNote(context)
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore, deviceID: "mac")
            XCTAssertTrue(try owner.mutate(noteID: note.id, .add("retained")))
            let record = try XCTUnwrap(context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first)
            let pending = record.encodedGroups
            let failing = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore,
                deviceID: "mac", performSave: { throw Injected.failure })
            XCTAssertThrowsError(try failing.prepareDispatch(noteID: note.id)) { XCTAssertTrue($0 is Injected) }
            XCTAssertEqual(record.encodedGroups, pending)
            XCTAssertFalse(context.hasChanges)
            let firstReopen = try openContainer(directory)
            XCTAssertEqual(try firstReopen.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first?.encodedGroups, pending)
            let sent = try XCTUnwrap(owner.prepareDispatch(noteID: note.id).first)
            let dispatched = record.encodedGroups
            XCTAssertNotEqual(dispatched, pending)
            XCTAssertThrowsError(try failing.acknowledge([sent.id])) { XCTAssertTrue($0 is Injected) }
            XCTAssertEqual(record.encodedGroups, dispatched)
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(try owner.pendingCount(), 1)
            XCTAssertEqual(try owner.prepareDispatch(noteID: note.id), [sent])
            let secondReopen = try openContainer(directory)
            XCTAssertEqual(try secondReopen.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first?.encodedGroups, dispatched)
            XCTAssertEqual(try owner.acknowledge([sent.id]), 1)
            XCTAssertEqual(try owner.pendingCount(), 0)
        }
    }

    func testDeleteRetainsPayloadAndMaterializesTombstoneBeforeDispatch() throws {
        try withFixture { container, conflictStore, directory in
            let context = container.mainContext
            let note = try insertNote(context)
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore, deviceID: "mac")
            try owner.mutate(noteID: note.id, .add("delete me"))
            try owner.mutate(noteID: note.id, .add("keep me"))
            let pin = try XCTUnwrap(pins(note).first)
            let pinID = pin.id
            try owner.mutate(noteID: note.id, .remove(.init(pin)))
            XCTAssertEqual(pins(note).map(\.text), ["keep me"])
            XCTAssertEqual(pins(note).map(\.order), [0])
            XCTAssertNil(try conflictStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: pinID, field: .pinnedText))
            let reopened = try openContainer(directory)
            let restarted = MacLegacyOutboundOwner(context: reopened.mainContext, conflictStore: makeConflictStore(directory), deviceID: "mac")
            try restarted.materializeTombstones()
            let tombstone = try XCTUnwrap(conflictStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: pinID, field: .pinnedText))
            XCTAssertEqual(tombstone.isDeleted, true)
            XCTAssertEqual(tombstone.text, "delete me")
            for _ in 0..<2 {
                let changes = try restarted.prepareDispatch(noteID: note.id)
                XCTAssertEqual(changes.count, 1)
                XCTAssertEqual(try restarted.acknowledge(Set(changes.map(\.id))), 1)
            }
            let deletionGroup = try restarted.prepareDispatch(noteID: note.id)
            XCTAssertEqual(deletionGroup.map(\.operation), [.delete, .upsert])
            let deletion = try MyRAMSyncPayloadCoding.decodePinnedThought(from: deletionGroup[0].payload)
            XCTAssertEqual(deletion.id, pinID)
            XCTAssertEqual(deletion.text, "delete me")
            XCTAssertEqual(try restarted.acknowledge(Set(deletionGroup.map(\.id))), 2)
            XCTAssertEqual(try restarted.pendingCount(), 0)
            XCTAssertEqual(try conflictStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: pinID, field: .pinnedText), tombstone)
        }
    }

    func testIndependentNotesAndStaleDraftRejection() throws {
        try withFixture { container, conflictStore, _ in
            let context = container.mainContext
            let a = try insertNote(context, title: "A")
            let b = try insertNote(context, title: "B")
            let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflictStore, deviceID: "mac")
            try owner.mutate(noteID: a.id, .add("A"))
            let pin = try XCTUnwrap(pins(a).first)
            let stale = MacLegacyOutboundOwner.PinPreimage(pin)
            try owner.mutate(noteID: a.id, .edit(stale, "A2"))
            XCTAssertThrowsError(try owner.mutate(noteID: a.id, .edit(stale, "lost update")))
            XCTAssertEqual(pin.text, "A2")
            try owner.mutate(noteID: b.id, .add("B"))
            XCTAssertEqual(try owner.pendingNoteIDs(), [a.id, b.id])
            let bChange = try XCTUnwrap(owner.prepareDispatch(noteID: b.id).first)
            XCTAssertEqual(try owner.acknowledge([bChange.id]), 1)
            XCTAssertEqual(try owner.pendingCount(), 2)
            XCTAssertEqual(try owner.pendingNoteIDs(), [a.id])
        }
    }

    func testPopulatedPreChangeSchemaUpgradePreservesNoteAndPin() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let noteID: UUID = try autoreleasepool {
            let old = try openContainer(directory, legacy: true)
            let note = try insertNote(old.mainContext)
            let pin = PinnedThought(text: "Existing pin", order: 0, note: note)
            old.mainContext.insert(pin)
            if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) { note.pinnedThoughts.append(pin) }
            try old.mainContext.save()
            return note.id
        }
        let new = try openContainer(directory)
        let note = try XCTUnwrap(new.mainContext.fetch(FetchDescriptor<Note>()).first)
        XCTAssertEqual(note.id, noteID)
        XCTAssertEqual(note.content, "Unchanged body 🌱\nsecond line")
        XCTAssertEqual(pins(note).map(\.text), ["Existing pin"])
        XCTAssertTrue(try new.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).isEmpty)
        XCTAssertTrue(try new.mainContext.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>()).isEmpty)
    }
}

private actor AtomicTransferReserver: SyncOperationIDReserving {
    private let deviceID: UUID
    private var counter: UInt64 = 0

    init(deviceID: UUID = UUID(uuidString: "22600000-0000-0000-0000-000000000001")!) {
        self.deviceID = deviceID
    }

    func reserveOperationID() async throws -> SyncOperationID {
        counter += 1
        return SyncOperationID(deviceID: deviceID, localCounter: counter)
    }
}
