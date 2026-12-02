import Foundation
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
            !legacy || $0 != MacLegacyOutboundJournalRecord.self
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
                deviceID: "mac", encodePayload: { _ in throw Injected.failure }, now: { rejected })
            for failing in [saveFailure, encodeFailure] {
                for action in actions {
                    XCTAssertThrowsError(try failing.mutate(noteID: note.id, action)) {
                        XCTAssertTrue($0 is Injected, "Must reach the intended failure")
                    }
                    XCTAssertEqual(pins(note).map(MacLegacyOutboundOwner.PinPreimage.init), originalValues)
                    XCTAssertTrue(zip(pins(note), originalPins).allSatisfy { $0.0 === $0.1 })
                    XCTAssertTrue(pins(note).allSatisfy { $0.note === note })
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
                    XCTAssertEqual(stored.modifiedAt, committed)
                    XCTAssertEqual(stored.folder?.modifiedAt, committed)
                    XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>()).first?.encodedGroups, originalJournal)
                }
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
    }
}
