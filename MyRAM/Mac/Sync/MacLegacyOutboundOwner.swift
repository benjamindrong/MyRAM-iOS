#if os(macOS) || os(iOS)
import Foundation
import NearbySyncCore
import SwiftData
#if os(iOS)
import UIKit
#endif

/// Shared owner of the existing durable pinned-text journal. The historical
/// Mac source/model name is retained; both native application targets use this
/// transaction, not a separate iOS body-save or outbound queue.
@MainActor
final class MacLegacyOutboundOwner {
    enum AdmissionError: Error, Equatable {
        case dirtyContext, missingNote, stalePin, activeConflict
        case invalidJournal, invalidTimestamp, orderOverflow
        case invalidTransfer, staleTransfer
        case restorationFailed
    }

    struct PinPreimage: Equatable {
        let id: UUID
        let text: String
        let order: Int
        let isCollapsed: Bool
        let modifiedAt: Date
        let formattingData: Data?

        init(_ pin: PinnedThought) {
            id = pin.id
            text = pin.text
            order = pin.order
            isCollapsed = pin.isCollapsed
            modifiedAt = pin.modifiedAt
            formattingData = pin.formattingData
        }

        /// The formatting of exactly this preimage's text.
        var formatting: PinnedTextFormatting? { PinnedTextFormatting.stored(formattingData, boundTo: text) }
    }

    enum Mutation {
        case add(String)
        case edit(PinPreimage, String)
        case collapse(PinPreimage, Bool)
        case move(PinPreimage, up: Bool)
        case remove(PinPreimage)
    }

    enum TransferMutation {
        case pinSelection(SyncBatchPinnedTextBodyCapture)
        case unpin(PinPreimage, SyncBatchPinnedTextBodyCapture)
    }

    /// The UI supplies its exact displayed body and selection or pin preimage.
    /// Neither an ambiguous string search nor a later live pin read can define
    /// the text that an asynchronous capture is allowed to move.
    enum TransferRequest {
        case pinSelection(range: NSRange, expectedText: String)
        case unpin(PinPreimage)
    }

    /// An immutable, complete outbound transfer. The existing journal owns the
    /// marker and captured body/mark operations until a transfer-aware sender
    /// and receiver can consume them together. It is not a legacy marker batch.
    typealias PendingTransfer = MyRAMPinnedTextTransfer

    private struct Entry: Codable {
        let change: SyncChange
        var dispatched = false
    }

    private struct Group: Codable {
        let noteID: UUID
        var entries: [Entry]
        let transferBodyChanges: [SyncConvergenceCapturedLocalChange]?
        let transferBootstrapBaseline: SyncPeerBootstrapNoteSnapshot?
        var deliveryBatches: [SyncBatch]?

        private enum CodingKeys: String, CodingKey { case noteID, entries, transfer }
        private struct TransferContents: Codable {
            let entries: [Entry]
            let bodyChanges: [SyncConvergenceCapturedLocalChange]
            let bootstrapBaseline: SyncPeerBootstrapNoteSnapshot
            let deliveryBatches: [SyncBatch]?
        }

        init(noteID: UUID, entries: [Entry],
             transferBodyChanges: [SyncConvergenceCapturedLocalChange]? = nil,
             transferBootstrapBaseline: SyncPeerBootstrapNoteSnapshot? = nil) {
            self.noteID = noteID
            self.entries = entries
            self.transferBodyChanges = transferBodyChanges
            self.transferBootstrapBaseline = transferBootstrapBaseline
            self.deliveryBatches = nil
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            noteID = try container.decode(UUID.self, forKey: .noteID)
            // The legacy reader requires the top-level entries key. A transfer
            // intentionally does not have that key, so a downgrade fails closed
            // instead of silently discarding the coupled body operations.
            guard container.contains(.entries) != container.contains(.transfer) else {
                throw AdmissionError.invalidJournal
            }
            if container.contains(.transfer) {
                let transfer = try container.decode(TransferContents.self, forKey: .transfer)
                entries = transfer.entries
                transferBodyChanges = transfer.bodyChanges
                transferBootstrapBaseline = transfer.bootstrapBaseline
                deliveryBatches = transfer.deliveryBatches
            } else {
                entries = try container.decode([Entry].self, forKey: .entries)
                transferBodyChanges = nil
                transferBootstrapBaseline = nil
                deliveryBatches = nil
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(noteID, forKey: .noteID)
            if let transferBodyChanges {
                guard let transferBootstrapBaseline else { throw AdmissionError.invalidJournal }
                try container.encode(TransferContents(entries: entries, bodyChanges: transferBodyChanges,
                    bootstrapBaseline: transferBootstrapBaseline, deliveryBatches: deliveryBatches),
                                     forKey: .transfer)
            } else {
                try container.encode(entries, forKey: .entries)
            }
        }
    }

    private let context: ModelContext
    private let conflictStore: SyncConflictStore
    private let deviceID: String
    private let performSave: () throws -> Void
    private let encodePayload: (MyRAMPinnedThoughtSyncPayload) throws -> Data
    private let now: () -> Date

    init(context: ModelContext, conflictStore: SyncConflictStore, deviceID: String,
         performSave: (() throws -> Void)? = nil,
         encodePayload: @escaping (MyRAMPinnedThoughtSyncPayload) throws -> Data = { try MyRAMSyncPayloadCoding.encode($0) },
         now: @escaping () -> Date = { .now }) {
        self.context = context
        self.conflictStore = conflictStore
        self.deviceID = deviceID
        self.performSave = performSave ?? { try context.save() }
        self.encodePayload = encodePayload
        self.now = now
    }

    func pendingCount() throws -> Int {
        try load().groups.reduce(0) { $0 + $1.entries.count }
    }

    @discardableResult
    func mutate(noteID: UUID, _ mutation: Mutation) throws -> Bool {
        try mutate(noteID: noteID, mutation, transfer: nil)
    }

    /// Capture against an immutable body and pin preimage, then use the same
    /// durable commit as the existing native Mac path. The capture may suspend
    /// to reserve operation identities; the commit revalidates both preimages.
    @discardableResult
    func captureAndCommitTransfer(
        noteID: UUID, expectedBody: String, request: TransferRequest,
        operationIDReserver: any SyncOperationIDReserving,
        validateEditor: () -> Bool = { true },
        didCommit: (Note) -> Void = { _ in }
    ) async throws -> Bool {
        guard validateEditor() else { throw AdmissionError.staleTransfer }
        try requireCleanContext()
        let descriptor = FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })
        guard let note = try context.fetch(descriptor).first, note.deletedAt == nil else {
            throw AdmissionError.missingNote
        }
        guard !conflictStore.hasActiveConflict(entityType: .note, entityID: noteID, field: .noteContent) else {
            throw AdmissionError.activeConflict
        }
        let snapshot = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
        guard NoteSequenceStateExactText.matches(snapshot.body, expectedBody) else {
            throw AdmissionError.staleTransfer
        }
        let edit: SyncBatchPinnedTextBodyEdit
        switch request {
        case .pinSelection(let range, let expectedText):
            edit = .pinSelection(range: range, expectedText: expectedText)
        case .unpin(let preimage):
            guard let pin = note.pinnedThoughts.first(where: { $0.id == preimage.id }),
                  PinPreimage(pin) == preimage,
                  NoteSequenceStateExactText.matches(pin.text, preimage.text) else {
                throw AdmissionError.stalePin
            }
            guard !conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: pin.id, field: .pinnedText) else {
                throw AdmissionError.activeConflict
            }
            edit = .unpinAppend(text: preimage.text, formatting: pin.formatting)
        }
        let capture = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: expectedBody, edit: edit,
            modifiedAt: now(), snapshot: snapshot, operationIDReserver: operationIDReserver
        )
        try Task.checkCancellation()
        // Operation-ID reservation suspends. A still-durable model preimage
        // is not proof that the editor still owns the captured draft.
        guard validateEditor() else { throw AdmissionError.staleTransfer }
        let changed: Bool
        switch request {
        case .pinSelection:
            changed = try commitPreparedTransfer(noteID: noteID, .pinSelection(capture))
        case .unpin(let preimage):
            changed = try commitPreparedTransfer(noteID: noteID, .unpin(preimage, capture))
        }
        // Publish on the same actor turn as the save, before returning to an
        // awaiting editor or allowing ordinary editor input to resume.
        if changed { didCommit(note) }
        return changed
    }

    /// The local transaction boundary. Editor actions use the checked capture
    /// entry above, never separate body-save or marker-queue callbacks.
    @discardableResult
    func commitPreparedTransfer(noteID: UUID, _ mutation: TransferMutation) throws -> Bool {
        switch mutation {
        case .pinSelection(let capture):
            guard case .noteBodyTextDeletedAnchored = capture.body.capturedChanges.first?.change else {
                throw AdmissionError.invalidTransfer
            }
            return try mutate(noteID: noteID, .add(capture.transferredText), transfer: capture)
        case .unpin(let pin, let capture):
            guard case .noteBodyTextInsertedAnchored = capture.body.capturedChanges.first?.change,
                  NoteSequenceStateExactText.matches(pin.text, capture.transferredText),
                  capture.transferredFormatting == pin.formatting else {
                throw AdmissionError.invalidTransfer
            }
            return try mutate(noteID: noteID, .remove(pin), transfer: capture)
        }
    }

    private func mutate(noteID: UUID, _ mutation: Mutation,
                        transfer: SyncBatchPinnedTextBodyCapture?) throws -> Bool {
        try requireCleanContext()
        let noteDescriptor = FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })
        guard let note = try context.fetch(noteDescriptor).first, note.deletedAt == nil else {
            throw AdmissionError.missingNote
        }
        let (record, groups) = try load()
        let transferChanges: [SyncConvergenceCapturedLocalChange]?
        let transferRichText: Data?
        let transferBootstrapBaseline: SyncPeerBootstrapNoteSnapshot?
        if let transfer {
            guard transfer.snapshot.noteID == noteID,
                  transfer.body.capturedChanges.count == 1 else {
                throw AdmissionError.invalidTransfer
            }
            guard !conflictStore.hasActiveConflict(entityType: .note, entityID: noteID, field: .noteContent) else {
                throw AdmissionError.activeConflict
            }
            let current = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            guard current == transfer.snapshot,
                  NoteSequenceStateExactText.matches(current.body, transfer.snapshot.body) else {
                throw AdmissionError.staleTransfer
            }
            transferBootstrapBaseline = try SyncPeerBootstrapSnapshotPersistence.captureTransferBaseline(for: note, in: context)
            transferChanges = transfer.body.capturedChanges + (transfer.markChange.map { [$0] } ?? [])
            #if os(macOS)
            transferRichText = try RTFCoding.encode(MacStructuralFormattingAdapter.render(
                sequence: transfer.body.finalState, marks: transfer.finalMarkState
            ))
            #else
            transferRichText = try RTFCoding.encode(EditorStructuralFormattingAdapter.render(
                sequence: transfer.body.finalState, marks: transfer.finalMarkState,
                baseBodyFont: EditorTypography.defaultTextFont, traitCollection: UITraitCollection.current
            ))
            #endif
        } else {
            transferChanges = nil
            transferRichText = nil
            transferBootstrapBaseline = nil
        }
        // SwiftData rollback clears its change tracking, but can leave live
        // registered model accessors holding staged values. Preserve the exact
        // committed preimages before touching any of those objects.
        let originalPins = note.pinnedThoughts
        let originalBody = note.content
        let originalRichText = note.richTextContentData
        let originalBootstrapRequirement = note.requiresAtomicPinnedTextBootstrap
        let originalNoteDate = note.modifiedAt
        let originalFolder = note.folder
        let originalFolderDate = originalFolder?.modifiedAt
        let originalPinValues = originalPins.map { (pin: $0, value: PinPreimage($0)) }
        let ordered = originalPins.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        // Use the existing wire payload as the immutable proposed value. All
        // admission checks and encoding must finish before touching live models.
        var prepared: [(pin: PinnedThought?, payload: MyRAMPinnedThoughtSyncPayload, entry: Entry)] = []
        var touchFolder = true

        func checkedPin(_ preimage: PinPreimage) throws -> PinnedThought {
            guard let pin = ordered.first(where: { $0.id == preimage.id }),
                  PinPreimage(pin) == preimage,
                  NoteSequenceStateExactText.matches(pin.text, preimage.text) else { throw AdmissionError.stalePin }
            return pin
        }

        func prepare(_ pin: PinnedThought?, text: String, formatting: PinnedTextFormatting?, order: Int,
                     collapsed: Bool, deleting: Bool = false) throws {
            let id = pin?.id ?? UUID()
            let createdAt = pin?.createdAt ?? .now
            guard !conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: id, field: .pinnedText)
            else { throw AdmissionError.activeConflict }
            let baseline = try checkedBaseline(id)
            let predecessor = groups.reversed().flatMap { $0.entries.reversed() }
                .first { $0.change.entityID == id.uuidString }
            let predecessorPayload = try predecessor.map {
                try MyRAMSyncPayloadCoding.decodePinnedThought(from: $0.change.payload)
            }
            let floor = max(pin?.modifiedAt ?? createdAt, max(baseline?.modifiedAt ?? .distantPast,
                                                predecessorPayload?.modifiedAt ?? .distantPast))
            let timestamp = max(now(), Date(timeIntervalSinceReferenceDate: floor.timeIntervalSinceReferenceDate.nextUp))
            guard timestamp > floor, timestamp.timeIntervalSinceReferenceDate.isFinite else {
                throw AdmissionError.invalidTimestamp
            }
            let payload = MyRAMPinnedThoughtSyncPayload(id: id, noteID: noteID, text: text,
                order: order, isCollapsed: collapsed, createdAt: createdAt, modifiedAt: timestamp,
                isDeleted: deleting, baseText: predecessorPayload?.text ?? baseline?.text,
                formatting: formatting)
            let change = try MyRAMLegacySyncPayloadBuilder.change(entityType: .marker, entityID: id,
                operation: deleting ? .delete : .upsert, payload: encodePayload(payload),
                updatedAt: timestamp, originDeviceID: deviceID)
            prepared.append((pin, payload, Entry(change: change)))
        }

        func renumber(_ pins: [PinnedThought]) throws {
            for (index, pin) in pins.enumerated() where pin.order != index {
                try prepare(pin, text: pin.text, formatting: pin.formatting, order: index, collapsed: pin.isCollapsed)
            }
        }

        switch mutation {
        case .add(let text):
            // Manual add keeps its established trimming behavior; a move
            // must preserve every source character, including whitespace.
            let pinText = transfer == nil ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
            guard !pinText.isEmpty else { return false }
            let maxOrder = ordered.map(\.order).max() ?? -1
            guard maxOrder < Int.max else { throw AdmissionError.orderOverflow }
            // A move keeps the formatting of the moved characters; a manual
            // add is plain text.
            try prepare(nil, text: pinText, formatting: transfer?.transferredFormatting,
                        order: maxOrder + 1, collapsed: false)
        case .edit(let preimage, let text):
            let pin = try checkedPin(preimage)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard pin.text != trimmed else { return false }
            // The pinned text editor edits plain text, so edited text is plain.
            try prepare(pin, text: trimmed, formatting: nil, order: pin.order, collapsed: pin.isCollapsed)
        case .collapse(let preimage, let collapsed):
            let pin = try checkedPin(preimage)
            guard pin.isCollapsed != collapsed else { return false }
            touchFolder = false
            try prepare(pin, text: pin.text, formatting: pin.formatting, order: pin.order, collapsed: collapsed)
        case .move(let preimage, let up):
            let pin = try checkedPin(preimage)
            guard let index = ordered.firstIndex(where: { $0.id == pin.id }) else {
                throw AdmissionError.stalePin
            }
            let target = index + (up ? -1 : 1)
            guard ordered.indices.contains(target) else { return false }
            var moved = ordered
            moved.swapAt(index, target)
            try renumber(moved)
        case .remove(let preimage):
            let pin = try checkedPin(preimage)
            try prepare(pin, text: pin.text, formatting: pin.formatting, order: pin.order,
                        collapsed: pin.isCollapsed, deleting: true)
            try renumber(ordered.filter { $0.id != pin.id })
        }
        // The original ordering contract allows equal orders. A swap of
        // equal-order rows must still be represented if it changes their order.
        guard !prepared.isEmpty else { return false }
        let group = Group(noteID: noteID, entries: prepared.map { $0.entry }, transferBodyChanges: transferChanges,
                          transferBootstrapBaseline: transferBootstrapBaseline)
        try Self.validateTransferGroup(group)
        let encodedGroups = try JSONEncoder().encode(groups + [group])
        let date = max(now(), transferChanges?.map { $0.change.modifiedAtForReplayOrdering }.max() ?? .distantPast)

        // The structural owner also completes its validation and encoding
        // before staging any values. Only the final save can fail after staging.
        var insertedPin: PinnedThought?
        if let transfer {
            _ = try NoteSequenceStateFullBodyIntegration.stageSuppliedStateAndStructuralFormattingMutation(
                of: note, expected: transfer.snapshot,
                newBody: transfer.body.finalState.visibleText,
                finalState: transfer.body.finalState, finalMarkState: transfer.finalMarkState, in: context
            )
            note.richTextContentData = transferRichText
            note.requiresAtomicPinnedTextBootstrap = true
        }
        do {
            for (existing, payload, _) in prepared {
                let pin: PinnedThought
                if let existing {
                    pin = existing
                } else {
                    pin = PinnedThought(text: payload.text, order: payload.order)
                    pin.id = payload.id
                    pin.createdAt = payload.createdAt
                    context.insert(pin)
                    insertedPin = pin
                    pin.note = note
                    if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) {
                        note.pinnedThoughts.append(pin)
                    }
                }
                pin.setText(payload.text, formatting: payload.formatting)
                if pin.order != payload.order { pin.order = payload.order }
                if pin.isCollapsed != payload.isCollapsed { pin.isCollapsed = payload.isCollapsed }
                pin.modifiedAt = payload.modifiedAt
                if payload.isDeleted {
                    note.pinnedThoughts.removeAll { $0.id == pin.id }
                    context.delete(pin)
                }
            }
            note.modifiedAt = max(note.modifiedAt, date)
            if touchFolder, let folder = note.folder { folder.modifiedAt = max(folder.modifiedAt, date) }
            try save(record: record, encoded: encodedGroups)
            return true
        } catch {
            var structuralRestorationError: Error?
            if let transfer {
                do {
                    try NoteSequenceStateFullBodyIntegration.restoreSuppliedStateAndStructuralFormattingMutationAfterFailedSave(
                        of: note, expected: transfer.snapshot,
                        failedFinalState: transfer.body.finalState,
                        failedFinalMarkState: transfer.finalMarkState, in: context
                    )
                } catch { structuralRestorationError = error }
                note.content = originalBody
                note.richTextContentData = originalRichText
                note.requiresAtomicPinnedTextBootstrap = originalBootstrapRequirement
            }
            // A rollback invalidates newly inserted models. Sever the introduced
            // relationship while the inserted object is still valid, so the live
            // parent cannot retain an uncommitted pin through its inverse cache.
            if let insertedPin {
                insertedPin.note = nil
                if note.pinnedThoughts.contains(where: { $0 === insertedPin }) {
                    note.pinnedThoughts.removeAll { $0 === insertedPin }
                }
            }
            // Restore the live graph while it is still registered, then cancel
            // the unsaved transaction (including any staged deletion). No second
            // save is allowed on the failure path.
            for (pin, value) in originalPinValues {
                pin.setText(value.text, formatting: nil)
                if pin.formattingData != value.formattingData { pin.formattingData = value.formattingData }
                if pin.order != value.order { pin.order = value.order }
                if pin.isCollapsed != value.isCollapsed { pin.isCollapsed = value.isCollapsed }
                if pin.modifiedAt != value.modifiedAt { pin.modifiedAt = value.modifiedAt }
                if pin.note !== note { pin.note = note }
            }
            if note.pinnedThoughts.map(\.id) != originalPins.map(\.id) {
                note.pinnedThoughts = originalPins
            }
            if note.modifiedAt != originalNoteDate { note.modifiedAt = originalNoteDate }
            if let originalFolder, let originalFolderDate,
               originalFolder.modifiedAt != originalFolderDate {
                originalFolder.modifiedAt = originalFolderDate
            }
            context.rollback()
            // Rollback discards an inserted pin but can leave the registered
            // note's to-many relationship backed by an unresolved store snapshot,
            // so the next `pinnedThoughts` read (for example by a live editor)
            // aborts. Re-materialize the registered note from its committed row
            // and prove the committed preimage before control returns.
            guard let restored = try? context.fetch(noteDescriptor).first, restored === note,
                  !context.hasChanges,
                  NoteSequenceStateExactText.matches(note.content, originalBody),
                  note.pinnedThoughts.map(\.id).sorted() == originalPins.map(\.id).sorted() else {
                throw AdmissionError.restorationFailed
            }
            if let structuralRestorationError { throw structuralRestorationError }
            throw error
        }
    }

    /// Return only the head transfer for a note; never skip an earlier marker
    /// group. This is a read of the same committed journal, not a second queue.
    func pendingTransfer(noteID: UUID) throws -> PendingTransfer? {
        try requireCleanContext()
        guard let group = try load().groups.first(where: { $0.noteID == noteID }),
              let bodyChanges = group.transferBodyChanges else { return nil }
        return try PendingTransfer(noteID: noteID, bodyChanges: bodyChanges, markerChanges: group.entries.map(\.change))
    }

    /// The first dispatch reserves immutable component batch identities in the
    /// existing journal. A retry after restart must use the exact same delivery.
    /// No ordinary body queue or marker ACK owns these component identities.
    func prepareTransferDelivery(noteID: UUID) throws -> SyncConvergencePinnedTextTransferDelivery? {
        try requireCleanContext()
        let (record, groups) = try load()
        guard let index = groups.firstIndex(where: { $0.noteID == noteID }),
              let captured = groups[index].transferBodyChanges else { return nil }
        let transfer = try PendingTransfer(noteID: noteID, bodyChanges: captured,
            markerChanges: groups[index].entries.map(\.change))
        if let batches = groups[index].deliveryBatches {
            return try .init(transfer: transfer, batches: batches)
        }
        guard let origin = UUID(uuidString: deviceID) else { throw AdmissionError.invalidTransfer }
        let createdAt = now()
        let batches = captured.map {
            SyncBatch(id: UUID(), originDeviceID: origin, createdAt: createdAt, changes: [$0.change])
        }
        let delivery = try SyncConvergencePinnedTextTransferDelivery(transfer: transfer, batches: batches)
        var updated = groups
        updated[index].deliveryBatches = batches
        do { try save(record: record, groups: updated) }
        catch { context.rollback(); throw error }
        return delivery
    }

    /// A current-session authenticated group ACK is the only transfer dequeue
    /// authority. An ACK for an unprepared or later group cannot consume it.
    @discardableResult
    func acknowledgeTransfer(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement) throws -> Bool {
        try requireCleanContext()
        let (record, groups) = try load()
        guard let (index, transfer) = try matchingTransfer(acknowledgement, in: groups) else { return false }
        for change in transfer.markerChanges { try persistBaseline(for: change) }
        var updated = groups
        updated.remove(at: index)
        do { try save(record: record, groups: updated) }
        catch { context.rollback(); throw error }
        return true
    }

    /// A peer can hold a transfer's exact effects without its delivery, for
    /// example from another device's snapshot. Its delivery could then never
    /// be incorporated or acknowledged there. Return the delivery of the first
    /// note-head transfer the peer's snapshot proves it holds, so the caller
    /// completes it through the ordinary acknowledgement path.
    func representedPendingTransferDelivery(in snapshot: SyncPeerBootstrapSnapshot) throws
        -> SyncConvergencePinnedTextTransferDelivery? {
        var seen = Set<UUID>()
        for group in try load().groups where seen.insert(group.noteID).inserted {
            guard let captured = group.transferBodyChanges else { continue }
            let transfer = try PendingTransfer(noteID: group.noteID, bodyChanges: captured,
                markerChanges: group.entries.map(\.change))
            if SyncPeerBootstrapSnapshotPersistence.snapshot(snapshot, represents: transfer) {
                return try prepareTransferDelivery(noteID: group.noteID)
            }
        }
        return nil
    }

    private func matchingTransfer(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement,
                                  in groups: [Group]) throws -> (Int, PendingTransfer)? {
        guard let index = groups.firstIndex(where: { $0.entries.first?.change.id == acknowledgement.transferID }),
              groups.firstIndex(where: { $0.noteID == groups[index].noteID }) == index,
              let captured = groups[index].transferBodyChanges,
              let batches = groups[index].deliveryBatches else { return nil }
        let transfer = try PendingTransfer(noteID: groups[index].noteID, bodyChanges: captured,
            markerChanges: groups[index].entries.map(\.change))
        let delivery = try SyncConvergencePinnedTextTransferDelivery(transfer: transfer, batches: batches)
        return acknowledgement.matches(delivery) ? (index, transfer) : nil
    }

    /// A lost bootstrap ACK must not leave the exact deleted predecessor in
    /// the old iOS queue after a valid whole-transfer ACK. The complete ACK
    /// proves the final marker mutation, not arbitrary earlier note metadata.
    /// Use only the frozen pin preimage of a marker actually superseded by it.
    func supersededLegacyMarkerIDs(in changes: [SyncChange],
        by acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement) throws -> Set<UUID>? {
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        let groups = try load(from: committed).groups
        guard let (index, transfer) = try matchingTransfer(acknowledgement, in: groups),
              let baseline = groups[index].transferBootstrapBaseline,
              let pins = baseline.pinnedText else { return nil }
        let finalMarkers = try transfer.markerChanges.map { try MyRAMSyncPayloadCoding.decodePinnedThought(from: $0.payload) }
        let superseded = Set(pins.compactMap { pin -> UUID? in
            guard finalMarkers.contains(where: {
                $0.id == pin.id && $0.createdAt == pin.createdAt && $0.modifiedAt > pin.modifiedAt
                    && NoteSequenceStateExactText.matches($0.text, pin.text)
            }) else { return nil }
            return pin.id
        })
        let candidates = changes.filter { change in
            guard change.entityType == .marker,
                  let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else { return false }
            return superseded.contains(payload.id)
        }
        return representedLegacyChangeIDs(in: candidates, baselines: [baseline.id: baseline], fullNoteIDs: [])
    }

    /// Freeze the oldest unacknowledged transfer's complete preimage for each
    /// note. Later journal groups and edits cannot replace this baseline. Only
    /// whole-group acknowledgement advances it; snapshot capture changes no journal bytes.
    func buildProtectedBootstrapSnapshot() throws -> SyncPeerBootstrapSnapshot {
        try requireCleanContext()
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        let baselines = try pendingTransferBaselines(from: committed)
        // A deletion is published only for a pin this device holds nowhere,
        // live or in a frozen pre-transfer baseline.
        let heldPinIDs = Set(try committed.fetch(FetchDescriptor<PinnedThought>()).map(\.id))
            .union(baselines.values.flatMap { $0.pinnedText ?? [] }.map(\.id))
        let tombstones = try conflictStore.pinnedTextDeletionBaselinesChecked()
            .compactMap(SyncPeerBootstrapPinnedTextTombstone.init)
            .filter { !heldPinIDs.contains($0.id) }
        let current = try SyncPeerBootstrapSnapshotPersistence.build(from: committed, includePinnedText: true)
            .attachingPinnedTextTombstones(tombstones)
        return try SyncPeerBootstrapSnapshotPersistence.replacingPendingTransferBaselines(in: current, with: baselines)
    }

    /// Committed local pinned-text intent that bootstrap must not overwrite:
    /// notes with an unacknowledged transfer, and every pin a pending journal
    /// group will still publish. Reads the same journal, never a copy.
    static func pendingPinnedTextIntent(in container: ModelContainer) throws -> (transferNoteIDs: Set<UUID>, pinIDs: Set<UUID>) {
        let committed = ModelContext(container)
        committed.autosaveEnabled = false
        let groups = try decodeJournal(from: committed).groups
        return (Set(groups.compactMap { $0.transferBodyChanges == nil ? nil : $0.noteID }),
                Set(try groups.flatMap(\.entries).map {
                    try MyRAMSyncPayloadCoding.decodePinnedThought(from: $0.change.payload).id
                }))
    }

    private func pendingTransferBaselines(from committed: ModelContext) throws -> [UUID: SyncPeerBootstrapNoteSnapshot] {
        var baselines: [UUID: SyncPeerBootstrapNoteSnapshot] = [:]
        for group in try load(from: committed).groups {
            if let baseline = group.transferBootstrapBaseline, baselines[group.noteID] == nil {
                baselines[group.noteID] = baseline
            }
        }
        return baselines
    }

    /// A historical ordinary pin upsert can reconcile a peer that has not yet
    /// received the pre-transfer pin. Only the exact frozen projection is
    /// eligible: never a new transfer marker, later edit, delete or note body.
    /// The existing legacy queue retains ownership until its ordinary ACK.
    func legacyPredecessorMarkerIDs(in changes: [SyncChange]) throws -> Set<UUID> {
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        let baselines = try pendingTransferBaselines(from: committed)
        return representedLegacyChangeIDs(in: changes, baselines: baselines, fullNoteIDs: [])
    }

    /// Only exact immutable payloads represented by a peer-confirmed projection
    /// may be retired. A missing pin is not evidence of a deletion, and a newer
    /// timestamp alone is not evidence of incorporation.
    func coveredLegacyChangeIDs(in changes: [SyncChange], snapshot: SyncPeerBootstrapSnapshot,
                                protectedNoteIDs: Set<UUID>, fullNoteIDs: Set<UUID>) -> Set<UUID> {
        guard snapshot.pinnedTextSchemaVersion == SyncPinnedTextTransferTransportCapability.schemaVersion else { return [] }
        let baselines = Dictionary(uniqueKeysWithValues: snapshot.notes.filter {
            protectedNoteIDs.contains($0.id) && $0.requiresAtomicPinnedTextBootstrap == true
        }.map { ($0.id, $0) })
        return representedLegacyChangeIDs(in: changes, baselines: baselines, fullNoteIDs: fullNoteIDs)
    }

    private func representedLegacyChangeIDs(in changes: [SyncChange], baselines: [UUID: SyncPeerBootstrapNoteSnapshot],
                                             fullNoteIDs: Set<UUID>) -> Set<UUID> {
        Set(changes.compactMap { change in
            guard change.operation == .upsert, change.originDeviceID == deviceID,
                  MyRAMLegacySyncChangeValidator.validate(change) == .valid else { return nil }
            switch change.entityType {
            case .marker:
                guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload),
                      let noteID = payload.noteID, payload.modifiedAt == change.updatedAt,
                      let pins = baselines[noteID]?.pinnedText else { return nil }
                let projection = SyncPeerBootstrapPinnedText(id: payload.id, text: payload.text,
                    order: payload.order, isCollapsed: payload.isCollapsed,
                    createdAt: payload.createdAt, modifiedAt: payload.modifiedAt, formatting: payload.formatting)
                return pins.contains(projection) ? change.id : nil
            case .item:
                guard let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload),
                      fullNoteIDs.contains(payload.id), let note = baselines[payload.id],
                      payload.modifiedAt == change.updatedAt, note.modifiedAt == payload.modifiedAt,
                      note.createdAt == payload.createdAt, note.deletedAt == payload.deletedAt,
                      note.folderID == payload.folderID, note.isPinned == payload.isPinned,
                      // A nonnil legacy formatting blob is not represented by this wire projection.
                      payload.richTextContentData == nil,
                      NoteSequenceStateExactText.matches(note.title, payload.title),
                      NoteSequenceStateExactText.matches(note.body, payload.content) else { return nil }
                return change.id
            default: return nil
            }
        })
    }

    /// Retire only complete leading ordinary marker groups whose exact states
    /// are covered. Never skip an earlier unproven group or consume transfer work.
    @discardableResult
    func retireCoveredLegacyMarkerHistory(snapshot: SyncPeerBootstrapSnapshot,
                                           protectedNoteIDs: Set<UUID>) throws -> Int {
        guard !protectedNoteIDs.isEmpty else { return 0 }
        try requireCleanContext()
        let (record, groups) = try load()
        let covered = coveredLegacyChangeIDs(in: groups.flatMap { $0.entries.map(\.change) },
            snapshot: snapshot, protectedNoteIDs: protectedNoteIDs, fullNoteIDs: [])
        var blocked = Set<UUID>()
        var retained: [Group] = []
        var retired: [SyncChange] = []
        for group in groups {
            if !blocked.contains(group.noteID), group.transferBodyChanges == nil,
               group.entries.allSatisfy({ covered.contains($0.change.id) }) {
                retired.append(contentsOf: group.entries.map(\.change))
            } else {
                blocked.insert(group.noteID)
                retained.append(group)
            }
        }
        guard !retired.isEmpty else { return 0 }
        for change in retired { try persistBaseline(for: change) }
        do { try save(record: record, groups: retained) }
        catch { context.rollback(); throw error }
        return retired.count
    }

    /// A legacy marker upsert after the final transfer must represent a live
    /// committed pin. An old queued upsert for a removed pin must not be sent
    /// to a fresh peer that has no local deletion baseline. Retain unproven
    /// entries; only a real coverage acknowledgement may dequeue them.
    func fencedLegacyMarkerIDs(in changes: [SyncChange]) throws -> Set<UUID> {
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        let notes = try committed.fetch(FetchDescriptor<Note>()).filter { $0.requiresAtomicPinnedTextBootstrap == true }
        guard !notes.isEmpty else { return [] }
        let notesByID = Dictionary(grouping: notes, by: \.id)
        let protectedPins = Set(notes.flatMap { $0.pinnedThoughts.map(\.id) })
        return Set(changes.compactMap { change in
            guard change.entityType == .marker else { return nil }
            guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload),
                  let noteID = payload.noteID,
                  MyRAMLegacySyncChangeValidator.validate(change) == .valid else { return change.id }
            guard let matches = notesByID[noteID] else { return protectedPins.contains(payload.id) ? change.id : nil }
            guard matches.count == 1, let note = matches.first else { return change.id }
            let pin = note.pinnedThoughts.first(where: { $0.id == payload.id })
            if change.operation == .delete { return pin == nil ? nil : change.id }
            let projection = SyncPeerBootstrapPinnedText(id: payload.id, text: payload.text,
                order: payload.order, isCollapsed: payload.isCollapsed,
                createdAt: payload.createdAt, modifiedAt: payload.modifiedAt, formatting: payload.formatting)
            guard payload.modifiedAt == change.updatedAt, let pin,
                  SyncPeerBootstrapPinnedText(pin) == projection else { return change.id }
            return nil
        })
    }

    /// A later ordinary body batch may depend on a transfer that the peer has
    /// not incorporated. Read all pending groups, not just the per-note head.
    func pendingTransferNoteIDs() throws -> Set<UUID> {
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        return Set(try load(from: committed).groups.compactMap {
            $0.transferBodyChanges == nil ? nil : $0.noteID
        })
    }

    /// The bootstrap fence survives group acknowledgement and process restart.
    /// A compatibility peer cannot receive the note through another lane.
    func protectedTransferNoteIDs() throws -> Set<UUID> {
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        return Set(try committed.fetch(FetchDescriptor<Note>())
            .filter { $0.requiresAtomicPinnedTextBootstrap == true }.map(\.id))
    }

    /// Stable order of independent notes; the controller can dispatch one
    /// bounded envelope per note without a blocked note starving its peers.
    func pendingNoteIDs() throws -> [UUID] {
        var seen = Set<UUID>()
        return try load().groups.compactMap { seen.insert($0.noteID).inserted ? $0.noteID : nil }
    }

    /// Persist eligibility before returning data to the transport. Never send
    /// a later mutation group while the earlier group for this note remains.
    func prepareDispatch(noteID: UUID) throws -> [SyncChange] {
        try requireCleanContext()
        try materializeTombstones()
        let (record, groups) = try load()
        guard let index = groups.firstIndex(where: { $0.noteID == noteID }),
              groups[index].transferBodyChanges == nil else { return [] }
        var updated = groups
        let range = updated[index].entries.indices.prefix(100)
        let changes = range.map { updated[index].entries[$0].change }
        if range.contains(where: { !updated[index].entries[$0].dispatched }) {
            for entryIndex in range { updated[index].entries[entryIndex].dispatched = true }
            do { try save(record: record, groups: updated) }
            catch { context.rollback(); throw error }
        }
        return changes
    }

    /// The controller must authenticate the current session and sender first.
    /// Acknowledging a predecessor cannot remove its unsent successor.
    @discardableResult
    func acknowledge(_ ids: Set<UUID>) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        try requireCleanContext()
        let (record, groups) = try load()
        var updated = groups
        var count = 0
        for groupIndex in updated.indices where updated[groupIndex].transferBodyChanges == nil {
            let acknowledged = updated[groupIndex].entries.filter { $0.dispatched && ids.contains($0.change.id) }
            for entry in acknowledged { try persistBaseline(for: entry.change) }
            let exactIDs = Set(acknowledged.map { $0.change.id })
            updated[groupIndex].entries.removeAll { exactIDs.contains($0.change.id) }
            count += acknowledged.count
        }
        guard count > 0 else { return 0 }
        updated.removeAll { $0.entries.isEmpty }
        do { try save(record: record, groups: updated) }
        catch { context.rollback(); throw error }
        return count
    }

    /// Required before legacy send or receive, including after process restart.
    func materializeTombstones() throws {
        var notesAwaitingTransfer = Set<UUID>()
        for group in try load().groups {
            if group.transferBodyChanges != nil { notesAwaitingTransfer.insert(group.noteID) }
            guard !notesAwaitingTransfer.contains(group.noteID) else { continue }
            for entry in group.entries where entry.change.operation == .delete {
                try persistBaseline(for: entry.change)
            }
        }
    }

    private func requireCleanContext() throws {
        guard !context.hasChanges else { throw AdmissionError.dirtyContext }
    }

    private func checkedBaseline(_ id: UUID) throws -> SyncRemoteTextBaseline? {
        try conflictStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: id, field: .pinnedText)
    }

    private func persistBaseline(for change: SyncChange) throws {
        let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload)
        let baseline = SyncRemoteTextBaseline(entityType: .pinnedThought, entityID: payload.id,
            field: .pinnedText, text: payload.text, richTextContentData: nil, modifiedAt: payload.modifiedAt,
            originDeviceID: change.originDeviceID, isDeleted: payload.isDeleted)
        if let current = try checkedBaseline(payload.id),
           current == baseline || current.modifiedAt > baseline.modifiedAt
            || current.supersedes(baseline) { return }
        try conflictStore.saveRemoteBaselineChecked(baseline)
    }

    private func load(from readContext: ModelContext? = nil) throws -> (record: MacLegacyOutboundJournalRecord?, groups: [Group]) {
        try Self.decodeJournal(from: readContext ?? context)
    }

    private static func decodeJournal(from readContext: ModelContext) throws -> (record: MacLegacyOutboundJournalRecord?, groups: [Group]) {
        let records = try readContext.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>())
        guard records.count <= 1 else { throw AdmissionError.invalidJournal }
        guard let record = records.first else { return (nil, []) }
        guard record.key == MacLegacyOutboundJournalRecord.singletonKey else { throw AdmissionError.invalidJournal }
        let groups = try JSONDecoder().decode([Group].self, from: record.encodedGroups)
        var seen = Set<UUID>()
        for group in groups {
            guard !group.entries.isEmpty else { throw AdmissionError.invalidJournal }
            try validateTransferGroup(group)
            for entry in group.entries {
                let change = entry.change
                let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload)
                guard seen.insert(change.id).inserted, change.entityType == .marker,
                      change.entityID == payload.id.uuidString, payload.noteID == group.noteID,
                      payload.modifiedAt == change.updatedAt,
                      payload.isDeleted == (change.operation == .delete) else { throw AdmissionError.invalidJournal }
            }
        }
        return (record, groups)
    }

    private static func validateTransferGroup(_ group: Group) throws {
        guard let changes = group.transferBodyChanges else {
            guard group.transferBootstrapBaseline == nil, group.deliveryBatches == nil else { throw AdmissionError.invalidJournal }
            return
        }
        guard let baseline = group.transferBootstrapBaseline,
              group.entries.allSatisfy({ !$0.dispatched }) else { throw AdmissionError.invalidJournal }
        do {
            let transfer = try MyRAMPinnedTextTransfer(noteID: group.noteID,
                bodyChanges: changes, markerChanges: group.entries.map(\.change))
            try SyncPeerBootstrapSnapshotPersistence.validateTransferBaseline(baseline, for: transfer)
            if let batches = group.deliveryBatches {
                _ = try SyncConvergencePinnedTextTransferDelivery(transfer: transfer, batches: batches)
            }
        } catch { throw AdmissionError.invalidJournal }
    }

    private func save(record: MacLegacyOutboundJournalRecord?, groups: [Group]) throws {
        try save(record: record, encoded: JSONEncoder().encode(groups))
    }

    private func save(record: MacLegacyOutboundJournalRecord?, encoded: Data) throws {
        if let record {
            let original = record.encodedGroups
            record.encodedGroups = encoded
            do {
                try performSave()
            } catch {
                // Dispatch eligibility and ACK dequeue use this same boundary.
                // A failed save must not leak changed journal bytes into the
                // registered record, even when SwiftData clears hasChanges.
                if record.encodedGroups != original { record.encodedGroups = original }
                throw error
            }
        } else {
            context.insert(MacLegacyOutboundJournalRecord(encodedGroups: encoded))
            try performSave()
        }
    }
}
#endif
