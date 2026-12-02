#if os(macOS)
import Foundation
import NearbySyncCore
import SwiftData

/// Sole owner of the Mac marker journal. The model mutation and its immutable
/// outbound obligations are committed together, with no suspension in between.
@MainActor
final class MacLegacyOutboundOwner {
    enum AdmissionError: Error, Equatable {
        case dirtyContext, missingNote, stalePin, activeConflict
        case invalidJournal, invalidTimestamp, orderOverflow
    }

    struct PinPreimage: Equatable {
        let id: UUID
        let text: String
        let order: Int
        let isCollapsed: Bool
        let modifiedAt: Date

        init(_ pin: PinnedThought) {
            id = pin.id
            text = pin.text
            order = pin.order
            isCollapsed = pin.isCollapsed
            modifiedAt = pin.modifiedAt
        }
    }

    enum Mutation {
        case add(String)
        case edit(PinPreimage, String)
        case collapse(PinPreimage, Bool)
        case move(PinPreimage, up: Bool)
        case remove(PinPreimage)
    }

    private struct Entry: Codable {
        let change: SyncChange
        var dispatched = false
    }

    private struct Group: Codable {
        let noteID: UUID
        var entries: [Entry]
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
        try requireCleanContext()
        let noteDescriptor = FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID })
        guard let note = try context.fetch(noteDescriptor).first, note.deletedAt == nil else {
            throw AdmissionError.missingNote
        }
        let (record, groups) = try load()
        // SwiftData rollback clears its change tracking, but can leave live
        // registered model accessors holding staged values. Preserve the exact
        // committed preimages before touching any of those objects.
        let originalPins = note.pinnedThoughts
        let originalNoteDate = note.modifiedAt
        let originalFolder = note.folder
        let originalFolderDate = originalFolder?.modifiedAt
        let originalPinValues = originalPins.map { (pin: $0, value: PinPreimage($0)) }
        let ordered = originalPins.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        var entries: [Entry] = []
        var touchFolder = true
        var insertedPin: PinnedThought?

        func checkedPin(_ preimage: PinPreimage) throws -> PinnedThought {
            guard let pin = ordered.first(where: { $0.id == preimage.id }),
                  PinPreimage(pin) == preimage else { throw AdmissionError.stalePin }
            return pin
        }

        func stage(_ pin: PinnedThought, deleting: Bool = false) throws {
            guard !conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: pin.id, field: .pinnedText)
            else { throw AdmissionError.activeConflict }
            let baseline = try checkedBaseline(pin.id)
            let predecessor = groups.reversed().flatMap { $0.entries.reversed() }
                .first { $0.change.entityID == pin.id.uuidString }
            let predecessorPayload = try predecessor.map {
                try MyRAMSyncPayloadCoding.decodePinnedThought(from: $0.change.payload)
            }
            let floor = max(pin.modifiedAt, max(baseline?.modifiedAt ?? .distantPast,
                                                predecessorPayload?.modifiedAt ?? .distantPast))
            let timestamp = max(now(), Date(timeIntervalSinceReferenceDate: floor.timeIntervalSinceReferenceDate.nextUp))
            guard timestamp > floor, timestamp.timeIntervalSinceReferenceDate.isFinite else {
                throw AdmissionError.invalidTimestamp
            }
            pin.modifiedAt = timestamp
            let payload = MyRAMPinnedThoughtSyncPayload(thought: pin, isDeleted: deleting,
                baseText: predecessorPayload?.text ?? baseline?.text)
            let change = try MyRAMLegacySyncPayloadBuilder.change(entityType: .marker, entityID: pin.id,
                operation: deleting ? .delete : .upsert, payload: encodePayload(payload),
                updatedAt: timestamp, originDeviceID: deviceID)
            entries.append(Entry(change: change))
        }

        func renumber(_ pins: [PinnedThought]) throws {
            for (index, pin) in pins.enumerated() where pin.order != index {
                pin.order = index
                try stage(pin)
            }
        }

        do {
            switch mutation {
            case .add(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return false }
                let maxOrder = ordered.map(\.order).max() ?? -1
                guard maxOrder < Int.max else { throw AdmissionError.orderOverflow }
                // Insert an unlinked model before establishing its inverse relationship.
                let pin = PinnedThought(text: trimmed, order: maxOrder + 1)
                context.insert(pin)
                insertedPin = pin
                pin.note = note
                if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) {
                    note.pinnedThoughts.append(pin)
                }
                try stage(pin)
            case .edit(let preimage, let text):
                let pin = try checkedPin(preimage)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard pin.text != trimmed else { return false }
                pin.text = trimmed
                try stage(pin)
            case .collapse(let preimage, let collapsed):
                let pin = try checkedPin(preimage)
                guard pin.isCollapsed != collapsed else { return false }
                pin.isCollapsed = collapsed
                touchFolder = false
                try stage(pin)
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
                try stage(pin, deleting: true)
                note.pinnedThoughts.removeAll { $0.id == pin.id }
                context.delete(pin)
                try renumber(ordered.filter { $0.id != pin.id })
            }
            // The original ordering contract allows equal orders. A swap of
            // equal-order rows must still be represented if it changes their order.
            guard !entries.isEmpty else { return false }
            let date = now()
            note.modifiedAt = max(note.modifiedAt, date)
            if touchFolder, let folder = note.folder { folder.modifiedAt = max(folder.modifiedAt, date) }
            try save(record: record, groups: groups + [Group(noteID: noteID, entries: entries)])
            return true
        } catch {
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
                if pin.text != value.text { pin.text = value.text }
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
            throw error
        }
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
        guard let index = groups.firstIndex(where: { $0.noteID == noteID }) else { return [] }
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
        for groupIndex in updated.indices {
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
        for group in try load().groups {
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

    private func load() throws -> (record: MacLegacyOutboundJournalRecord?, groups: [Group]) {
        let records = try context.fetch(FetchDescriptor<MacLegacyOutboundJournalRecord>())
        guard records.count <= 1 else { throw AdmissionError.invalidJournal }
        guard let record = records.first else { return (nil, []) }
        guard record.key == MacLegacyOutboundJournalRecord.singletonKey else { throw AdmissionError.invalidJournal }
        let groups = try JSONDecoder().decode([Group].self, from: record.encodedGroups)
        var seen = Set<UUID>()
        for group in groups {
            guard !group.entries.isEmpty else { throw AdmissionError.invalidJournal }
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

    private func save(record: MacLegacyOutboundJournalRecord?, groups: [Group]) throws {
        let encoded = try JSONEncoder().encode(groups)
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
