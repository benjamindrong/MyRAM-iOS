import Foundation
import NearbySyncCore
import SwiftData

struct MyRAMSyncApplyResult: Equatable {
    var shouldRefreshActiveNote = false
    var deletedCurrentNoteID: UUID?
    var currentFolderReplacementID: UUID?
    var preservedConflicts: [SyncConflictVersion] = []
    var outcomes: [MyRAMSyncChangeOutcome] = []

    mutating func merge(_ other: MyRAMSyncApplyResult) {
        shouldRefreshActiveNote = shouldRefreshActiveNote || other.shouldRefreshActiveNote
        deletedCurrentNoteID = deletedCurrentNoteID ?? other.deletedCurrentNoteID
        currentFolderReplacementID = currentFolderReplacementID ?? other.currentFolderReplacementID
        preservedConflicts.append(contentsOf: other.preservedConflicts)
        outcomes.append(contentsOf: other.outcomes)
    }
}

enum MyRAMSyncChangeDisposition: Equatable {
    case applied
    case alreadySatisfiedOrSuperseded
    case preservedForReview
    case deferredMissingDependency
    case rejectedInvalidState
}

struct MyRAMSyncChangeOutcome: Equatable {
    let changeID: UUID
    let disposition: MyRAMSyncChangeDisposition

    var shouldAcknowledge: Bool {
        switch disposition {
        case .applied, .alreadySatisfiedOrSuperseded, .preservedForReview:
            true
        case .deferredMissingDependency, .rejectedInvalidState:
            false
        }
    }
}

@MainActor
final class MyRAMSyncChangeApplier {
    private let context: ModelContext
    private let conflictStore: SyncConflictStoring
    private let isTextApplicationUnsafe: (SyncConflictEntityType, UUID, SyncConflictField) -> Bool
    private(set) var syncConflicts: [SyncConflictVersion]
    private var newlyPreservedConflicts: [SyncConflictVersion] = []

    init(
        context: ModelContext,
        conflictStore: SyncConflictStoring,
        isTextApplicationUnsafe: @escaping (SyncConflictEntityType, UUID, SyncConflictField) -> Bool = { _, _, _ in false }
    ) {
        self.context = context
        self.conflictStore = conflictStore
        self.isTextApplicationUnsafe = isTextApplicationUnsafe
        syncConflicts = conflictStore.activeConflicts()
    }

    func refreshConflicts() {
        syncConflicts = conflictStore.activeConflicts()
    }

    func apply(
        _ changes: [SyncChange],
        activeNoteID: UUID?,
        currentNoteID: UUID?,
        currentFolderID: UUID?
    ) -> MyRAMSyncApplyResult {
        refreshConflicts()
        newlyPreservedConflicts = []
        var result = MyRAMSyncApplyResult()
        var pendingChanges = changes.sorted(by: syncApplyOrder)

        while !pendingChanges.isEmpty {
            var deferredChanges: [SyncChange] = []
            var madeProgress = false

            for change in pendingChanges {
                let changeResult = apply(
                    change,
                    activeNoteID: activeNoteID,
                    currentNoteID: currentNoteID,
                    currentFolderID: currentFolderID
                )
                if changeResult.disposition == .deferredMissingDependency {
                    deferredChanges.append(change)
                } else {
                    madeProgress = true
                    result.merge(changeResult.result)
                    result.outcomes.append(MyRAMSyncChangeOutcome(
                        changeID: change.id,
                        disposition: changeResult.disposition
                    ))
                }
            }

            guard madeProgress, !deferredChanges.isEmpty else {
                result.outcomes.append(contentsOf: deferredChanges.map {
                    MyRAMSyncChangeOutcome(changeID: $0.id, disposition: .deferredMissingDependency)
                })
                break
            }
            pendingChanges = deferredChanges
        }

        result.preservedConflicts = newlyPreservedConflicts

        return result
    }

    enum PinnedTextTransferAdmissionError: Error, Equatable {
        case autosaveEnabled
        case missingNote
        case conflictingMarker(UUID)
        case staleMarker(UUID)
        case destinationNotEstablished(UUID)
    }

    /// Stage only the marker side of a validated transfer in the convergence
    /// transaction's context. The caller owns the body/mark effects, durable
    /// receipt and these buffered effects in the same transaction. A throw
    /// requires rollback of that entire transaction; this never saves or ACKs.
    static func stagePinnedTextTransferMarkers(
        _ transfer: MyRAMPinnedTextTransfer,
        context: ModelContext,
        conflictStore: SyncConflictStore,
        isTextApplicationUnsafe: @escaping (SyncConflictEntityType, UUID, SyncConflictField) -> Bool = { _, _, _ in false }
    ) throws -> LegacyIncomingBufferedEffects {
        guard !context.autosaveEnabled else { throw PinnedTextTransferAdmissionError.autosaveEnabled }
        let noteID = transfer.noteID
        let notes = try context.fetch(FetchDescriptor<Note>(predicate: #Predicate { $0.id == noteID }))
        guard notes.count == 1, let note = notes.first, note.deletedAt == nil else {
            throw PinnedTextTransferAdmissionError.missingNote
        }
        let matches = NoteSequenceStateExactText.matches
        let payloads = try transfer.markerChanges.map {
            try MyRAMSyncPayloadCoding.decodePinnedThought(from: $0.payload)
        }
        func currentPin(_ id: UUID) throws -> PinnedThought? {
            let pins = try context.fetch(FetchDescriptor<PinnedThought>(predicate: #Predicate { $0.id == id }))
            guard pins.count <= 1 else { throw PinnedTextTransferAdmissionError.staleMarker(id) }
            return pins.first
        }
        // Preflight the entire group, including every order update, before
        // staging a deletion. A legacy terminal disposition is not proof that
        // the text was incorporated at its intended destination.
        for (index, payload) in payloads.enumerated() {
            guard !conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: payload.id, field: .pinnedText),
                  !isTextApplicationUnsafe(.pinnedThought, payload.id, .pinnedText) else {
                throw PinnedTextTransferAdmissionError.conflictingMarker(payload.id)
            }
            let baseline = try conflictStore.remoteBaselineChecked(entityType: .pinnedThought,
                entityID: payload.id, field: .pinnedText)
            let pin = try currentPin(payload.id)
            if index == 0 && !payload.isDeleted {
                // A pin transfer creates a fresh marker. Duplicate transfers
                // must be recognized by the durable incorporation receipt,
                // not by guessing from a currently matching string.
                guard pin == nil, baseline == nil else {
                    throw PinnedTextTransferAdmissionError.staleMarker(payload.id)
                }
            } else {
                guard let pin, pin.note?.id == noteID,
                      matches(pin.text, payload.text), pin.modifiedAt <= payload.modifiedAt,
                      baseline?.isDeleted != true,
                      baseline.map({ $0.modifiedAt <= payload.modifiedAt }) ?? true else {
                    throw PinnedTextTransferAdmissionError.staleMarker(payload.id)
                }
            }
        }
        // A deletion renumbers the remaining pins in the legacy applier. Do
        // not let an incomplete transfer silently mutate an unrepresented row.
        if payloads[0].isDeleted {
            let remaining = note.pinnedThoughts.filter { $0.id != payloads[0].id }.sorted {
                if $0.order != $1.order { return $0.order < $1.order }
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
            for (index, pin) in remaining.enumerated() {
                let proposed = payloads.dropFirst().first { $0.id == pin.id }
                guard proposed.map({ $0.order == index }) ?? (pin.order == index) else {
                    throw PinnedTextTransferAdmissionError.destinationNotEstablished(pin.id)
                }
            }
        }
        let representedIDs = Set(payloads.map(\.id))
        var unrepresentedOrders: [UUID: Int] = [:]
        var seenPinIDs = Set<UUID>()
        for pin in note.pinnedThoughts {
            guard seenPinIDs.insert(pin.id).inserted else {
                throw PinnedTextTransferAdmissionError.staleMarker(pin.id)
            }
            if !representedIDs.contains(pin.id) { unrepresentedOrders[pin.id] = pin.order }
        }
        let buffered = BufferedSyncConflictStore(base: conflictStore)
        let applier = MyRAMSyncChangeApplier(context: context, conflictStore: buffered,
            isTextApplicationUnsafe: isTextApplicationUnsafe)
        let result = applier.apply(transfer.markerChanges, activeNoteID: nil, currentNoteID: nil, currentFolderID: nil)
        guard result.outcomes.count == payloads.count,
              Set(result.outcomes.map(\.changeID)) == Set(transfer.markerChanges.map(\.id)),
              result.preservedConflicts.isEmpty,
              buffered.effects.preservedConflicts.isEmpty else {
            throw PinnedTextTransferAdmissionError.destinationNotEstablished(payloads[0].id)
        }
        for payload in payloads {
            let pin = try currentPin(payload.id)
            if payload.isDeleted {
                guard pin == nil, !note.pinnedThoughts.contains(where: { $0.id == payload.id }) else {
                    throw PinnedTextTransferAdmissionError.destinationNotEstablished(payload.id)
                }
            } else {
                guard let pin, pin.note?.id == noteID, matches(pin.text, payload.text),
                      pin.order == payload.order, pin.isCollapsed == payload.isCollapsed,
                      pin.modifiedAt == payload.modifiedAt,
                      note.pinnedThoughts.contains(where: { $0.id == payload.id }) else {
                    throw PinnedTextTransferAdmissionError.destinationNotEstablished(payload.id)
                }
            }
            guard buffered.effects.remoteBaselines.contains(where: {
                $0.entityType == .pinnedThought && $0.entityID == payload.id && $0.field == .pinnedText
                    && matches($0.text, payload.text) && $0.modifiedAt == payload.modifiedAt
                    && ($0.isDeleted == true) == payload.isDeleted
            }) else { throw PinnedTextTransferAdmissionError.destinationNotEstablished(payload.id) }
        }
        for (id, order) in unrepresentedOrders {
            guard let pin = try currentPin(id), pin.note?.id == noteID, pin.order == order else {
                throw PinnedTextTransferAdmissionError.destinationNotEstablished(id)
            }
        }
        return buffered.effects
    }

    private func awaitsTransferMarkerBaselines(_ change: SyncChange) throws -> Bool {
        var noteIDs = Set<UUID>()
        switch change.entityType {
        case .item:
            let payload = try MyRAMSyncPayloadCoding.decodeNote(from: change.payload)
            noteIDs.insert(payload.id)
        case .marker:
            let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload)
            if let noteID = payload.noteID { noteIDs.insert(noteID) }
            if let existingNoteID = fetchPinnedThought(withID: payload.id)?.note?.id { noteIDs.insert(existingNoteID) }
        default:
            return false
        }
        for noteID in noteIDs {
            let descriptor = FetchDescriptor<IncorporatedPinnedTextTransfer>(predicate: #Predicate {
                $0.noteID == noteID
            })
            if try context.fetch(descriptor).contains(where: { $0.pendingMarkerBaselines != nil }) { return true }
        }
        return false
    }

    private func dependencyDisposition(for change: SyncChange) -> MyRAMSyncChangeDisposition? {
        switch change.entityType {
        case .collection:
            guard change.operation != .delete,
                  let payload = try? MyRAMSyncPayloadCoding.decodeFolder(from: change.payload),
                  let parentFolderID = payload.parentFolderID,
                  fetchFolder(withID: parentFolderID) == nil else { return nil }
            return .deferredMissingDependency

        case .item:
            guard change.operation != .delete,
                  let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload),
                  let folderID = payload.folderID,
                  fetchFolder(withID: folderID) == nil else { return nil }
            return .deferredMissingDependency

        case .marker:
            guard change.operation != .delete,
                  let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else { return nil }
            guard let noteID = payload.noteID else { return .deferredMissingDependency }
            return fetchNote(withID: noteID) == nil ? .deferredMissingDependency : nil

        case .attachment:
            guard change.operation != .delete,
                  let payload = try? MyRAMSyncPayloadCoding.decodePhotoAttachment(from: change.payload) else { return nil }
            guard let noteID = payload.noteID else { return .deferredMissingDependency }
            return fetchNote(withID: noteID) == nil ? .deferredMissingDependency : nil

        case .conflict:
            return nil
        }
    }

    private func noteDisposition(for change: SyncChange) -> MyRAMSyncChangeDisposition {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload) else {
            return .rejectedInvalidState
        }
        guard let existingNote = fetchNote(withID: payload.id) else {
            return change.operation == .delete ? .alreadySatisfiedOrSuperseded : .applied
        }
        if change.operation == .delete {
            return payload.deletedAt == nil || existingNote.modifiedAt > payload.modifiedAt
                ? .alreadySatisfiedOrSuperseded
                : .applied
        }
        return existingNote.modifiedAt > payload.modifiedAt ? .alreadySatisfiedOrSuperseded : .applied
    }

    private func folderDisposition(for change: SyncChange) -> MyRAMSyncChangeDisposition {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeFolder(from: change.payload) else {
            return .rejectedInvalidState
        }
        guard let existingFolder = fetchFolder(withID: payload.id) else {
            return change.operation == .delete && payload.isDeleted ? .alreadySatisfiedOrSuperseded : .applied
        }
        if change.operation == .delete && payload.isDeleted {
            return existingFolder.modifiedAt > payload.modifiedAt ? .alreadySatisfiedOrSuperseded : .applied
        }
        return existingFolder.modifiedAt > payload.modifiedAt ? .alreadySatisfiedOrSuperseded : .applied
    }

    private func pinnedThoughtDisposition(for change: SyncChange) -> MyRAMSyncChangeDisposition {
        guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else {
            return .rejectedInvalidState
        }
        if pinnedTextDeletionSupersedes(payload) { return .alreadySatisfiedOrSuperseded }
        guard let existingThought = fetchPinnedThought(withID: payload.id) else {
            return change.operation == .delete && payload.isDeleted ? .alreadySatisfiedOrSuperseded : .applied
        }
        if change.operation == .delete && payload.isDeleted {
            return existingThought.modifiedAt > payload.modifiedAt ? .alreadySatisfiedOrSuperseded : .applied
        }
        return existingThought.modifiedAt > payload.modifiedAt ? .alreadySatisfiedOrSuperseded : .applied
    }

    private func photoAttachmentDisposition(for change: SyncChange) -> MyRAMSyncChangeDisposition {
        guard let payload = try? MyRAMSyncPayloadCoding.decodePhotoAttachment(from: change.payload) else {
            return .rejectedInvalidState
        }
        guard fetchPhotoAttachment(withID: payload.id) != nil else {
            return (change.operation == .delete || payload.isDeleted) ? .alreadySatisfiedOrSuperseded : .applied
        }
        return .applied
    }

    private func conflictDisposition(for change: SyncChange) -> MyRAMSyncChangeDisposition {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(from: change.payload) else {
            return .rejectedInvalidState
        }
        switch payload.action {
        case .preserved:
            guard let conflict = payload.conflict,
                  !conflict.id.isLifecycleConflictID,
                  conflict.id == payload.conflictID else {
                return .rejectedInvalidState
            }
            return .preservedForReview
        case .resolved:
            guard let conflict = payload.conflict else {
                return payload.conflictID.isLifecycleConflictID ? .rejectedInvalidState : .applied
            }
            guard conflict.id == payload.conflictID else { return .rejectedInvalidState }
            return .applied
        }
    }

    private func apply(
        _ change: SyncChange,
        activeNoteID: UUID?,
        currentNoteID: UUID?,
        currentFolderID: UUID?
    ) -> (result: MyRAMSyncApplyResult, disposition: MyRAMSyncChangeDisposition) {
        // A contradictory operation/payload pair (e.g. operation == .delete but the
        // payload's deletion flag disagrees) must never reach a mutation function below,
        // not just be reported as rejected after the fact — those functions apply first
        // and compute disposition separately, so gating here is the only way to guarantee
        // "rejected" also means "not mutated".
        if case .invalid = MyRAMLegacySyncChangeValidator.validate(change) {
            return (MyRAMSyncApplyResult(), .rejectedInvalidState)
        }

        // A transfer receipt is saved before its external marker baselines.
        // Ordinary history must not resurrect a removed pin (or otherwise
        // mutate this note) in that durable, restart-recoverable interval.
        do {
            if try awaitsTransferMarkerBaselines(change) {
                return (MyRAMSyncApplyResult(), .deferredMissingDependency)
            }
        } catch {
            return (MyRAMSyncApplyResult(), .rejectedInvalidState)
        }

        if let dependencyDisposition = dependencyDisposition(for: change) {
            return (MyRAMSyncApplyResult(), dependencyDisposition)
        }

        // Once a note is protected, only its anchored lane may change the
        // body. A nonstale legacy full-body snapshot may be retried when the
        // corresponding anchored state arrives; it cannot rewrite that state
        // or be acknowledged merely because its timestamp is newer.
        if change.entityType == .item, change.operation == .upsert,
           let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload),
           let note = fetchNote(withID: payload.id), note.requiresAtomicPinnedTextBootstrap == true,
           note.modifiedAt <= payload.modifiedAt,
           !NoteSequenceStateExactText.matches(note.content, payload.content) {
            return (MyRAMSyncApplyResult(), .deferredMissingDependency)
        }

        switch change.entityType {
        case .collection:
            return (
                MyRAMSyncApplyResult(currentFolderReplacementID: applyIncomingFolderChange(
                    change,
                    currentFolderID: currentFolderID
                )),
                folderDisposition(for: change)
            )
        case .item:
            do {
                return (
                    try applyIncomingNoteChange(
                        change,
                        activeNoteID: activeNoteID,
                        currentNoteID: currentNoteID
                    ),
                    noteDisposition(for: change)
                )
            } catch {
                return (MyRAMSyncApplyResult(), .rejectedInvalidState)
            }
        case .marker:
            let shouldRefresh = applyIncomingPinnedThoughtChange(change, activeNoteID: activeNoteID)
            return (
                MyRAMSyncApplyResult(shouldRefreshActiveNote: shouldRefresh),
                pinnedThoughtDisposition(for: change)
            )
        case .attachment:
            let shouldRefresh = applyIncomingPhotoAttachmentChange(change, activeNoteID: activeNoteID)
            return (
                MyRAMSyncApplyResult(shouldRefreshActiveNote: shouldRefresh),
                photoAttachmentDisposition(for: change)
            )
        case .conflict:
            do {
                let shouldRefresh = try applyIncomingConflictChange(change)
                return (
                    MyRAMSyncApplyResult(shouldRefreshActiveNote: shouldRefresh),
                    conflictDisposition(for: change)
                )
            } catch {
                return (MyRAMSyncApplyResult(), .rejectedInvalidState)
            }
        }
    }

    private func syncApplyOrder(_ lhs: SyncChange, _ rhs: SyncChange) -> Bool {
        if lhs.isResolvedConflictMetadata != rhs.isResolvedConflictMetadata {
            return lhs.isResolvedConflictMetadata
        }
        if lhs.entityType.applyPriority == rhs.entityType.applyPriority {
            return lhs.updatedAt < rhs.updatedAt
        }
        return lhs.entityType.applyPriority < rhs.entityType.applyPriority
    }

    private func applyIncomingNoteChange(
        _ change: SyncChange,
        activeNoteID: UUID?,
        currentNoteID: UUID?
    ) throws -> MyRAMSyncApplyResult {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload) else {
            return MyRAMSyncApplyResult()
        }

        if change.operation == .delete {
            guard let note = fetchNote(withID: payload.id),
                  payload.deletedAt != nil,
                  note.modifiedAt <= payload.modifiedAt else { return MyRAMSyncApplyResult() }
            if shouldFreezeIncomingNotePayload(note: note, payload: payload, originDeviceID: change.originDeviceID) {
                preserveIncomingNoteTextConflictsIfNeeded(note: note, payload: payload, originDeviceID: change.originDeviceID)
                return MyRAMSyncApplyResult(shouldRefreshActiveNote: activeNoteID == payload.id)
            }
            if try preserveNoteDeleteConflictsIfNeeded(
                note: note,
                payload: payload,
                originDeviceID: change.originDeviceID
            ) {
                return MyRAMSyncApplyResult(shouldRefreshActiveNote: activeNoteID == payload.id)
            }
            note.deletedAt = payload.deletedAt
            note.modifiedAt = payload.modifiedAt
            return MyRAMSyncApplyResult(
                shouldRefreshActiveNote: activeNoteID == payload.id,
                deletedCurrentNoteID: currentNoteID == payload.id ? payload.id : nil
            )
        }

        let existingNote = fetchNote(withID: payload.id)
        let note = existingNote ?? Note(
            title: payload.title,
            content: payload.content
        )
        let isNewNote = existingNote == nil
        if existingNote == nil {
            note.id = payload.id
            let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
                noteID: payload.id,
                body: payload.content
            )
            _ = try NoteSequenceStateFullBodyIntegration.insertNewNote(
                note,
                preparedState: prepared,
                in: context
            )
        } else if note.modifiedAt > payload.modifiedAt {
            return MyRAMSyncApplyResult()
        }

        if !isNewNote,
           shouldFreezeIncomingNotePayload(note: note, payload: payload, originDeviceID: change.originDeviceID) {
            preserveIncomingNoteTextConflictsIfNeeded(note: note, payload: payload, originDeviceID: change.originDeviceID)
            return MyRAMSyncApplyResult(shouldRefreshActiveNote: activeNoteID == payload.id)
        }

        try applyTextPayload(
            to: note,
            payload: payload,
            isNewEntity: existingNote == nil,
            originDeviceID: change.originDeviceID
        )
        note.isPinned = payload.isPinned
        note.createdAt = payload.createdAt
        note.modifiedAt = isNewNote ? payload.modifiedAt : max(note.modifiedAt, payload.modifiedAt)
        note.deletedAt = payload.deletedAt
        note.folder = payload.folderID.flatMap(fetchFolder(withID:))
        return MyRAMSyncApplyResult(shouldRefreshActiveNote: activeNoteID == payload.id)
    }

    private func applyIncomingFolderChange(_ change: SyncChange, currentFolderID: UUID?) -> UUID? {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeFolder(from: change.payload) else { return nil }

        if change.operation == .delete && payload.isDeleted {
            guard let folder = fetchFolder(withID: payload.id),
                  folder.modifiedAt <= payload.modifiedAt else { return nil }
            if preserveFolderDeleteConflictIfNeeded(folder: folder, payload: payload) {
                return nil
            }
            let replacementFolderID = currentFolderID == folder.id ? folder.parentFolder?.id : nil
            context.delete(folder)
            return replacementFolderID
        }

        let existingFolder = fetchFolder(withID: payload.id)
        let folder = existingFolder ?? Folder(name: payload.name)
        let isNewFolder = existingFolder == nil
        if existingFolder == nil {
            folder.id = payload.id
            context.insert(folder)
        } else if folder.modifiedAt > payload.modifiedAt {
            return nil
        }

        if preserveFolderTitleConflictIfNeeded(folder: folder, payload: payload) {
            return nil
        }
        folder.createdAt = payload.createdAt
        folder.modifiedAt = isNewFolder ? payload.modifiedAt : max(folder.modifiedAt, payload.modifiedAt)
        folder.parentFolder = payload.parentFolderID.flatMap(fetchFolder(withID:))
        return nil
    }

    private func applyIncomingPinnedThoughtChange(_ change: SyncChange, activeNoteID: UUID?) -> Bool {
        guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else { return false }

        guard !pinnedTextDeletionSupersedes(payload) else { return false }
        if change.operation == .delete && payload.isDeleted {
            guard let thought = fetchPinnedThought(withID: payload.id) else {
                savePinnedTextBaseline(thoughtID: payload.id, payload: payload, originDeviceID: change.originDeviceID)
                return false
            }
            guard thought.modifiedAt <= payload.modifiedAt else { return false }
            if shouldFreezeIncomingPinnedThoughtPayload(thought: thought, payload: payload, originDeviceID: change.originDeviceID) {
                preserveIncomingPinnedTextConflictIfNeeded(
                    thought: thought,
                    payload: payload,
                    originDeviceID: change.originDeviceID
                )
                return activeNoteID == thought.note?.id
            }
            if preservePinnedThoughtDeleteConflictIfNeeded(
                thought: thought,
                payload: payload,
                originDeviceID: change.originDeviceID
            ) {
                return activeNoteID == thought.note?.id
            }
            savePinnedTextBaseline(thoughtID: thought.id, payload: payload, originDeviceID: change.originDeviceID)
            let note = thought.note
            note?.pinnedThoughts.removeAll { $0.id == thought.id }
            context.delete(thought)
            reorderPinnedThoughts(for: note)
            return activeNoteID == note?.id
        }

        let existingThought = fetchPinnedThought(withID: payload.id)
        let thought = existingThought ?? PinnedThought(text: payload.text, order: payload.order)
        let isNewThought = existingThought == nil
        if existingThought == nil {
            thought.id = payload.id
            context.insert(thought)
            savePinnedTextBaseline(thoughtID: thought.id, payload: payload, originDeviceID: change.originDeviceID)
        } else if thought.modifiedAt > payload.modifiedAt {
            return false
        }

        if !isNewThought,
           shouldFreezeIncomingPinnedThoughtPayload(thought: thought, payload: payload, originDeviceID: change.originDeviceID) {
            preserveIncomingPinnedTextConflictIfNeeded(
                thought: thought,
                payload: payload,
                originDeviceID: change.originDeviceID
            )
            return activeNoteID == thought.note?.id || activeNoteID == payload.noteID
        }

        if preservePinnedTextConflictIfNeeded(thought: thought, payload: payload, originDeviceID: change.originDeviceID) {
            return activeNoteID == thought.note?.id || activeNoteID == payload.noteID
        }

        let previousNoteID = thought.note?.id
        let destinationNote = payload.noteID.flatMap(fetchNote(withID:))
        if previousNoteID != destinationNote?.id {
            thought.note?.pinnedThoughts.removeAll { $0.id == thought.id }
        }
        // Formatting belongs to the exact text it was authored for, so after a
        // merged text none is adopted. A sender without formatting support
        // omits it; that is not a request to clear this text's formatting.
        if let formatting = payload.formatting { thought.adoptFormatting(formatting) }
        thought.order = payload.order
        thought.isCollapsed = payload.isCollapsed
        thought.createdAt = payload.createdAt
        thought.modifiedAt = isNewThought ? payload.modifiedAt : max(thought.modifiedAt, payload.modifiedAt)
        thought.note = destinationNote
        savePinnedTextBaseline(thoughtID: thought.id, payload: payload, originDeviceID: change.originDeviceID)
        if let destinationNote,
           !destinationNote.pinnedThoughts.contains(where: { $0.id == thought.id }) {
            destinationNote.pinnedThoughts.append(thought)
        }
        return activeNoteID == previousNoteID || activeNoteID == destinationNote?.id
    }

    private func applyIncomingPhotoAttachmentChange(_ change: SyncChange, activeNoteID: UUID?) -> Bool {
        guard let payload = try? MyRAMSyncPayloadCoding.decodePhotoAttachment(from: change.payload) else { return false }

        if change.operation == .delete || payload.isDeleted {
            guard let attachment = fetchPhotoAttachment(withID: payload.id) else { return false }
            let note = attachment.note
            note?.photoAttachments.removeAll { $0.id == attachment.id }
            context.delete(attachment)
            return activeNoteID == note?.id
        }

        guard let destinationNote = payload.noteID.flatMap(fetchNote(withID:)) else { return false }
        let previousAttachment = fetchPhotoAttachment(withID: payload.id)
        let attachment = previousAttachment ?? NotePhotoAttachment(
            imageData: payload.imageData,
            note: destinationNote
        )

        if attachment.id != payload.id {
            attachment.id = payload.id
            context.insert(attachment)
        } else if attachment.note?.id != destinationNote.id {
            attachment.note?.photoAttachments.removeAll { $0.id == attachment.id }
        }

        attachment.imageData = payload.imageData
        attachment.createdAt = payload.createdAt
        attachment.note = destinationNote
        if !destinationNote.photoAttachments.contains(where: { $0.id == attachment.id }) {
            destinationNote.photoAttachments.append(attachment)
        }
        return activeNoteID == destinationNote.id
    }

    private func applyTextPayload(
        to note: Note,
        payload: MyRAMNoteSyncPayload,
        isNewEntity: Bool,
        originDeviceID: String
    ) throws {
        if isNewEntity {
            // First sight of a remote note establishes the remote baseline. The
            // user's later local edits are compared against this before conflicting.
            note.title = payload.title
            note.content = payload.content
            note.richTextContentData = hasStructuralMarkAuthority(noteID: note.id)
                ? nil
                : payload.richTextContentData
            saveNoteTitleBaseline(note: note, payload: payload, originDeviceID: originDeviceID)
            saveNoteContentBaseline(note: note, payload: payload, originDeviceID: originDeviceID)
            return
        }

        try applyOrPreserveNoteText(
            note: note,
            payload: payload,
            originDeviceID: originDeviceID
        )
    }

    private func shouldFreezeIncomingNotePayload(
        note: Note,
        payload: MyRAMNoteSyncPayload,
        originDeviceID: String
    ) -> Bool {
        if hasActiveNoteTextConflict(noteID: note.id) {
            return true
        }

        if note.title != payload.title,
           noteTitleResolution(note: note, payload: payload, originDeviceID: originDeviceID).freezesOrdinaryPayload {
            return true
        }

        if noteContentDiffers(note: note, payload: payload),
           noteContentResolution(note: note, payload: payload, originDeviceID: originDeviceID).freezesOrdinaryPayload {
            return true
        }

        return false
    }

    private func preserveIncomingNoteTextConflictsIfNeeded(
        note: Note,
        payload: MyRAMNoteSyncPayload,
        originDeviceID: String
    ) {
        if note.title != payload.title,
           noteTitleResolution(note: note, payload: payload, originDeviceID: originDeviceID) == .conflict {
            preserveSyncConflict(
                entityType: .note,
                entityID: note.id,
                noteID: note.id,
                field: .noteTitle,
                localText: note.title,
                remoteText: payload.title,
                remoteModifiedAt: payload.modifiedAt
            )
        }

        if noteContentDiffers(note: note, payload: payload),
           noteContentResolution(note: note, payload: payload, originDeviceID: originDeviceID) == .conflict {
            preserveSyncConflict(
                entityType: .note,
                entityID: note.id,
                noteID: note.id,
                field: .noteContent,
                localText: note.content,
                remoteText: payload.content,
                remoteRichTextContentData: hasStructuralMarkAuthority(noteID: note.id)
                    ? nil
                    : payload.richTextContentData,
                remoteModifiedAt: payload.modifiedAt
            )
        }
    }

    private func noteContentDiffers(
        note: Note,
        payload: MyRAMNoteSyncPayload
    ) -> Bool {
        if hasStructuralMarkAuthority(noteID: note.id) {
            return !NoteSequenceStateExactText.matches(
                note.content,
                payload.content
            )
        }
        return note.content != payload.content
            || note.richTextContentData != payload.richTextContentData
    }

    private func usesStructuralPlainTextAuthority(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField
    ) -> Bool {
        entityType == .note
            && field == .noteContent
            && hasStructuralMarkAuthority(noteID: entityID)
    }

    private func hasStructuralMarkAuthority(noteID: UUID) -> Bool {
        let requestedNoteID = noteID
        var descriptor = FetchDescriptor<NoteSequenceStateRecord>(
            predicate: #Predicate { $0.noteID == requestedNoteID }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor).first?.markFormatVersion)
            == NoteStructuralFormattingPersistence.schemaVersion
    }

    private func hasActiveNoteTextConflict(noteID: UUID) -> Bool {
        conflictStore.hasActiveConflict(entityType: .note, entityID: noteID, field: .noteTitle)
            || conflictStore.hasActiveConflict(entityType: .note, entityID: noteID, field: .noteContent)
    }

    // Sync text is intentionally local-first. An incoming device event may create
    // text for a brand-new entity, but it must not replace, remove, or delete
    // existing editable text. When incoming note titles, note body text, folder
    // titles, or pinned text diverge from local state, keep the user's current
    // text untouched and save the remote version for non-blocking review.
    private func applyOrPreserveNoteText(
        note: Note,
        payload: MyRAMNoteSyncPayload,
        originDeviceID: String
    ) throws {
        let titleResolution: RemoteTextResolution?
        if note.title != payload.title {
            titleResolution = gatedRemoteTextResolution(
                entityType: .note,
                entityID: note.id,
                field: .noteTitle,
                localText: note.title,
                localData: nil,
                remoteBaseText: payload.baseTitle,
                remoteBaseData: nil,
                remoteText: payload.title,
                remoteData: nil,
                originDeviceID: originDeviceID
            )
        } else {
            titleResolution = nil
        }

        let contentResolution: RemoteTextResolution?
        if noteContentDiffers(note: note, payload: payload) {
            contentResolution = gatedRemoteTextResolution(
                entityType: .note,
                entityID: note.id,
                field: .noteContent,
                localText: note.content,
                localData: note.richTextContentData,
                remoteBaseText: payload.baseContent,
                remoteBaseData: payload.baseRichTextContentData,
                remoteText: payload.content,
                remoteData: payload.richTextContentData,
                originDeviceID: originDeviceID
            )
        } else {
            contentResolution = nil
        }

        // State integration is the only throwing work and must finish before title,
        // rich-text, baseline, or conflict effects become observable.
        switch contentResolution {
        case .apply(let text):
            _ = try NoteSequenceStateFullBodyIntegration.replaceBody(
                of: note,
                with: text,
                in: context
            )
        case nil:
            _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                for: note,
                in: context
            )
        case .deferIncoming, .conflict:
            break
        }

        switch titleResolution {
        case .apply(let text):
            note.title = text
            saveNoteTitleBaseline(note: note, payload: payload, originDeviceID: originDeviceID)
        case .deferIncoming:
            break
        case .conflict:
            preserveSyncConflict(
                entityType: .note,
                entityID: note.id,
                noteID: note.id,
                field: .noteTitle,
                localText: note.title,
                remoteText: payload.title,
                remoteModifiedAt: payload.modifiedAt
            )
        case nil:
            saveNoteTitleBaseline(note: note, payload: payload, originDeviceID: originDeviceID)
        }

        switch contentResolution {
        case .apply(let text):
            if hasStructuralMarkAuthority(noteID: note.id) {
                note.richTextContentData = nil
            } else {
                note.richTextContentData = text == payload.content
                    ? payload.richTextContentData
                    : note.richTextContentData
            }
            saveNoteContentBaseline(note: note, payload: payload, originDeviceID: originDeviceID)
        case .deferIncoming:
            break
        case .conflict:
            preserveSyncConflict(
                entityType: .note,
                entityID: note.id,
                noteID: note.id,
                field: .noteContent,
                localText: note.content,
                remoteText: payload.content,
                remoteRichTextContentData: hasStructuralMarkAuthority(noteID: note.id)
                    ? nil
                    : payload.richTextContentData,
                remoteModifiedAt: payload.modifiedAt
            )
        case nil:
            saveNoteContentBaseline(note: note, payload: payload, originDeviceID: originDeviceID)
        }
    }

    private func noteTitleResolution(
        note: Note,
        payload: MyRAMNoteSyncPayload,
        originDeviceID: String
    ) -> RemoteTextResolution {
        gatedRemoteTextResolution(
            entityType: .note,
            entityID: note.id,
            field: .noteTitle,
            localText: note.title,
            localData: nil,
            remoteBaseText: payload.baseTitle,
            remoteBaseData: nil,
            remoteText: payload.title,
            remoteData: nil,
            originDeviceID: originDeviceID
        )
    }

    private func noteContentResolution(
        note: Note,
        payload: MyRAMNoteSyncPayload,
        originDeviceID: String
    ) -> RemoteTextResolution {
        gatedRemoteTextResolution(
            entityType: .note,
            entityID: note.id,
            field: .noteContent,
            localText: note.content,
            localData: note.richTextContentData,
            remoteBaseText: payload.baseContent,
            remoteBaseData: payload.baseRichTextContentData,
            remoteText: payload.content,
            remoteData: payload.richTextContentData,
            originDeviceID: originDeviceID
        )
    }

    private func gatedRemoteTextResolution(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField,
        localText: String,
        localData: Data?,
        remoteBaseText: String? = nil,
        remoteBaseData: Data? = nil,
        remoteText: String,
        remoteData: Data?,
        originDeviceID: String
    ) -> RemoteTextResolution {
        if conflictStore.hasActiveConflict(entityType: entityType, entityID: entityID, field: field) {
            return .conflict
        }

        if isTextApplicationUnsafe(entityType, entityID, field),
           isSameBaselineRemoteText(
            entityType: entityType,
            entityID: entityID,
            field: field,
            remoteBaseText: remoteBaseText,
            remoteBaseData: remoteBaseData,
            originDeviceID: originDeviceID
           ) {
            return hasLocalTextDivergedFromRemoteBase(
                entityType: entityType,
                entityID: entityID,
                field: field,
                localText: localText,
                localData: localData,
                remoteBaseText: remoteBaseText,
                remoteBaseData: remoteBaseData,
                originDeviceID: originDeviceID
            ) ? .conflict : .deferIncoming
        }

        let resolution = remoteTextResolution(
            entityType: entityType,
            entityID: entityID,
            field: field,
            localText: localText,
            localData: localData,
            remoteBaseText: remoteBaseText,
            remoteBaseData: remoteBaseData,
            remoteText: remoteText,
            remoteData: remoteData,
            originDeviceID: originDeviceID
        )
        if case .apply(let text) = resolution,
           text != localText,
           isTextApplicationUnsafe(entityType, entityID, field) {
            return .conflict
        }
        return resolution
    }

    private func isSameBaselineRemoteText(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField,
        remoteBaseText: String?,
        remoteBaseData: Data?,
        originDeviceID: String
    ) -> Bool {
        selectedBaseline(
            entityType: entityType,
            entityID: entityID,
            field: field,
            remoteBaseText: remoteBaseText,
            remoteBaseData: remoteBaseData,
            originDeviceID: originDeviceID
        ).matchesIncomingBase
    }

    private func hasLocalTextDivergedFromRemoteBase(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField,
        localText: String,
        localData: Data?,
        remoteBaseText: String?,
        remoteBaseData: Data?,
        originDeviceID: String
    ) -> Bool {
        selectedBaseline(
            entityType: entityType,
            entityID: entityID,
            field: field,
            remoteBaseText: remoteBaseText,
            remoteBaseData: remoteBaseData,
            originDeviceID: originDeviceID
        ).localHasDiverged(
            text: localText,
            data: usesStructuralPlainTextAuthority(
                entityType: entityType,
                entityID: entityID,
                field: field
            ) ? nil : localData
        )
    }

    private func remoteTextResolution(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField,
        localText: String,
        localData: Data?,
        remoteBaseText: String? = nil,
        remoteBaseData: Data? = nil,
        remoteText: String,
        remoteData: Data?,
        originDeviceID: String
    ) -> RemoteTextResolution {
        let stripsPresentationData = usesStructuralPlainTextAuthority(
            entityType: entityType,
            entityID: entityID,
            field: field
        )
        let authoritativeLocalData = stripsPresentationData ? nil : localData
        let authoritativeRemoteData = stripsPresentationData ? nil : remoteData
        let baseline = selectedBaseline(
            entityType: entityType,
            entityID: entityID,
            field: field,
            remoteBaseText: remoteBaseText,
            remoteBaseData: remoteBaseData,
            originDeviceID: originDeviceID
        )

        if authoritativeLocalData != baseline.data
            || authoritativeRemoteData != baseline.data {
            if localText == baseline.text {
                return .apply(remoteText)
            }
            return .conflict
        }

        switch SyncThreeWayTextMergePolicy.merge(base: baseline.text, local: localText, remote: remoteText) {
        case .apply(let text, _):
            return .apply(text)
        case .noOp:
            return .apply(localText)
        case .conflict:
            return .conflict
        }
    }

    private func selectedBaseline(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField,
        remoteBaseText: String?,
        remoteBaseData: Data?,
        originDeviceID: String
    ) -> SyncTextSelectedBaseline {
        let stripsPresentationData = usesStructuralPlainTextAuthority(
            entityType: entityType,
            entityID: entityID,
            field: field
        )
        let tracked = conflictStore.remoteBaseline(
            entityType: entityType,
            entityID: entityID,
            field: field
        )
        let normalizedTracked: SyncRemoteTextBaseline?
        if stripsPresentationData, let tracked {
            normalizedTracked = SyncRemoteTextBaseline(
                entityType: tracked.entityType,
                entityID: tracked.entityID,
                field: tracked.field,
                text: tracked.text,
                richTextContentData: nil,
                modifiedAt: tracked.modifiedAt,
                originDeviceID: tracked.originDeviceID
            )
        } else {
            normalizedTracked = tracked
        }

        return SyncTextBaselineSelector.select(
            trackedBaseline: normalizedTracked?.syncTextBaseline,
            incomingBaseText: remoteBaseText,
            incomingBaseData: stripsPresentationData ? nil : remoteBaseData,
            incomingOriginDeviceID: originDeviceID
        )
    }

    private func canApplyRemoteText(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField,
        localText: String,
        localData: Data?,
        remoteBaseText: String? = nil,
        remoteBaseData: Data? = nil,
        originDeviceID: String
    ) -> Bool {
        let baseline = conflictStore.remoteBaseline(entityType: entityType, entityID: entityID, field: field)
        return remoteTextResolution(
            entityType: entityType,
            entityID: entityID,
            field: field,
            localText: localText,
            localData: localData,
            remoteBaseText: remoteBaseText,
            remoteBaseData: remoteBaseData,
            remoteText: baseline?.text ?? remoteBaseText ?? localText,
            remoteData: baseline?.richTextContentData ?? remoteBaseData,
            originDeviceID: originDeviceID
        ) != .conflict
    }

    private func saveNoteTitleBaseline(note: Note, payload: MyRAMNoteSyncPayload, originDeviceID: String) {
        conflictStore.saveNoteTitleBaseline(
            noteID: note.id,
            title: payload.title,
            modifiedAt: payload.modifiedAt,
            originDeviceID: originDeviceID
        )
    }

    private func saveNoteContentBaseline(note: Note, payload: MyRAMNoteSyncPayload, originDeviceID: String) {
        conflictStore.saveNoteContentBaseline(
            noteID: note.id,
            content: payload.content,
            richTextContentData: hasStructuralMarkAuthority(noteID: note.id)
                ? nil
                : payload.richTextContentData,
            modifiedAt: payload.modifiedAt,
            originDeviceID: originDeviceID
        )
    }

    private func pinnedTextDeletionSupersedes(_ payload: MyRAMPinnedThoughtSyncPayload) -> Bool {
        guard let baseline = conflictStore.remoteBaseline(
            entityType: .pinnedThought, entityID: payload.id, field: .pinnedText
        ), baseline.isDeleted == true else { return false }
        return baseline.modifiedAt > payload.modifiedAt
            || (baseline.modifiedAt == payload.modifiedAt && !payload.isDeleted)
    }

    private func savePinnedTextBaseline(
        thoughtID: UUID,
        payload: MyRAMPinnedThoughtSyncPayload,
        originDeviceID: String
    ) {
        conflictStore.saveRemoteBaseline(SyncRemoteTextBaseline(
            entityType: .pinnedThought, entityID: thoughtID, field: .pinnedText,
            text: payload.text, richTextContentData: nil,
            modifiedAt: payload.modifiedAt, originDeviceID: originDeviceID,
            isDeleted: payload.isDeleted ? true : nil
        ))
    }

    private func applyIncomingConflictChange(_ change: SyncChange) throws -> Bool {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(from: change.payload) else { return false }
        switch payload.action {
        case .preserved:
            guard let conflict = payload.conflict,
                  conflict.id == payload.conflictID,
                  !conflict.id.isLifecycleConflictID else {
                throw SyncLifecycleConflictStoreError.invalidDeferredResolution
            }
            syncConflicts = conflictStore.preserve(normalizedIncomingConflict(conflict))
            return true
        case .resolved:
            if let conflict = payload.conflict, conflict.id.isLifecycleConflictID {
                guard conflict.id == payload.conflictID,
                      conflict.entityType == .note,
                      conflict.entityID == conflict.noteID,
                      payload.resolvedText != nil,
                      let bufferedStore = conflictStore as? BufferedSyncConflictStore else {
                    throw SyncLifecycleConflictStoreError.invalidDeferredResolution
                }
                try bufferedStore.stageRemoteLifecycleResolution(conflict)
            }
            // Resolved metadata carries the winning text. Apply that winner
            // before clearing the local review row so peers converge.
            if let conflict = payload.conflict,
               let resolvedText = payload.resolvedText {
                guard try applyResolvedConflictText(
                    conflict,
                    resolvedText: resolvedText,
                    baseText: payload.baseText
                ) else {
                    return false
                }
            }
            if let conflict = payload.conflict, conflict.id.isLifecycleConflictID {
                return true
            }
            if let conflict = payload.conflict {
                syncConflicts = conflictStore.removeResolvedConflict(conflict)
            } else {
                syncConflicts = conflictStore.removeConflict(id: payload.conflictID)
            }
            return true
        }
    }

    private func applyResolvedConflictText(
        _ conflict: SyncConflictVersion,
        resolvedText: String,
        baseText: String?
    ) throws -> Bool {
        guard let localText = currentText(for: conflict) else {
            return true
        }

        switch SyncThreeWayTextMergePolicy.merge(base: baseText, local: localText, remote: resolvedText) {
        case .apply(let text, _):
            try applyResolvedText(text, conflict: conflict)
            return true
        case .noOp:
            if conflict.field == .noteContent,
               let note = fetchNote(withID: conflict.entityID) {
                _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                    for: note,
                    in: context
                )
            }
            saveResolvedTextBaseline(resolvedText, conflict: conflict)
            return true
        case .conflict:
            try applyResolvedText(resolvedText, conflict: conflict)
            return true
        }
    }

    private func applyResolvedText(
        _ text: String,
        conflict: SyncConflictVersion
    ) throws {
        switch conflict.field {
        case .noteTitle:
            guard let note = fetchNote(withID: conflict.entityID) else { return }
            note.title = text
            note.modifiedAt = Date()
            saveResolvedTextBaseline(text, conflict: conflict)

        case .noteContent:
            guard let note = fetchNote(withID: conflict.entityID) else { return }
            let previousContent = note.content
            _ = try NoteSequenceStateFullBodyIntegration.replaceBody(
                of: note,
                with: text,
                in: context
            )
            if hasStructuralMarkAuthority(noteID: note.id) {
                note.richTextContentData = nil
            } else if text == conflict.remoteText {
                note.richTextContentData = sanitizedConflictRichTextData(
                    conflict.remoteRichTextContentData,
                    plainText: conflict.remoteText
                )
            } else if previousContent != text {
                note.richTextContentData = nil
            }
            note.modifiedAt = Date()
            saveResolvedTextBaseline(text, conflict: conflict)

        case .folderTitle:
            guard let folder = fetchFolder(withID: conflict.entityID) else { return }
            folder.name = text
            folder.modifiedAt = Date()

        case .pinnedText:
            guard let thought = fetchPinnedThought(withID: conflict.entityID) else { return }
            thought.setText(text, formatting: thought.formatting)
            thought.modifiedAt = Date()
            thought.note?.modifiedAt = thought.modifiedAt
            saveResolvedTextBaseline(text, conflict: conflict)
        }
    }

    private func saveResolvedTextBaseline(_ text: String, conflict: SyncConflictVersion) {
        // Resolved metadata is terminal for this text value. Even when the
        // visible text already matches, the baseline must advance or the next
        // ordinary edit will compare against the stale pre-conflict version.
        switch conflict.field {
        case .noteTitle:
            guard let note = fetchNote(withID: conflict.entityID) else { return }
            conflictStore.saveNoteTitleBaseline(
                noteID: note.id,
                title: text,
                modifiedAt: note.modifiedAt,
                originDeviceID: nil
            )

        case .noteContent:
            guard let note = fetchNote(withID: conflict.entityID) else { return }
            conflictStore.saveNoteContentBaseline(
                noteID: note.id,
                content: text,
                richTextContentData: hasStructuralMarkAuthority(noteID: note.id)
                    ? nil
                    : note.richTextContentData,
                modifiedAt: note.modifiedAt,
                originDeviceID: nil
            )

        case .folderTitle:
            break

        case .pinnedText:
            guard let thought = fetchPinnedThought(withID: conflict.entityID) else { return }
            conflictStore.savePinnedTextBaseline(
                thoughtID: thought.id,
                text: text,
                modifiedAt: thought.modifiedAt,
                originDeviceID: nil
            )
        }
    }

    private func sanitizedConflictRichTextData(_ richTextData: Data?, plainText: String) -> Data? {
        #if os(iOS)
        return RichTextContentCodec.sanitizedConflictRichTextData(richTextData, plainText: plainText)
        #else
        guard let richTextData,
              let attributedText = try? NSAttributedString(
                data: richTextData,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
              ),
              let compatibleText = attributedText.myramCompatibleConflictText(matching: plainText) else { return nil }
        return RTFCoding.encode(NSMutableAttributedString(attributedString: compatibleText))
        #endif
    }

    private func preserveFolderTitleConflictIfNeeded(folder: Folder, payload: MyRAMFolderSyncPayload) -> Bool {
        guard folder.name != payload.name else { return false }
        preserveSyncConflict(
            entityType: .folder,
            entityID: folder.id,
            noteID: nil,
            field: .folderTitle,
            localText: folder.name,
            remoteText: payload.name,
            remoteModifiedAt: payload.modifiedAt
        )
        return true
    }

    private func preservePinnedTextConflictIfNeeded(
        thought: PinnedThought,
        payload: MyRAMPinnedThoughtSyncPayload,
        originDeviceID: String
    ) -> Bool {
        guard thought.text != payload.text else { return false }
        switch gatedRemoteTextResolution(
            entityType: .pinnedThought,
            entityID: thought.id,
            field: .pinnedText,
            localText: thought.text,
            localData: nil,
            remoteBaseText: payload.baseText,
            remoteBaseData: nil,
            remoteText: payload.text,
            remoteData: nil,
            originDeviceID: originDeviceID
        ) {
        case .apply(let text):
            thought.setText(text, formatting: thought.formatting)
            savePinnedTextBaseline(thoughtID: thought.id, payload: payload, originDeviceID: originDeviceID)
            return false
        case .deferIncoming:
            return false
        case .conflict:
            break
        }
        preserveSyncConflict(
            entityType: .pinnedThought,
            entityID: thought.id,
            noteID: thought.note?.id ?? payload.noteID,
            field: .pinnedText,
            localText: thought.text,
            remoteText: payload.text,
            remoteModifiedAt: payload.modifiedAt
        )
        return true
    }

    private func shouldFreezeIncomingPinnedThoughtPayload(
        thought: PinnedThought,
        payload: MyRAMPinnedThoughtSyncPayload,
        originDeviceID: String
    ) -> Bool {
        if conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: thought.id, field: .pinnedText) {
            return true
        }
        guard thought.text != payload.text else { return false }
        return pinnedTextResolution(
            thought: thought,
            payload: payload,
            originDeviceID: originDeviceID
        ).freezesOrdinaryPayload
    }

    private func preserveIncomingPinnedTextConflictIfNeeded(
        thought: PinnedThought,
        payload: MyRAMPinnedThoughtSyncPayload,
        originDeviceID: String
    ) {
        guard thought.text != payload.text,
              pinnedTextResolution(
                thought: thought,
                payload: payload,
                originDeviceID: originDeviceID
              ) == .conflict else { return }
        preserveSyncConflict(
            entityType: .pinnedThought,
            entityID: thought.id,
            noteID: thought.note?.id ?? payload.noteID,
            field: .pinnedText,
            localText: thought.text,
            remoteText: payload.text,
            remoteModifiedAt: payload.modifiedAt
        )
    }

    private func pinnedTextResolution(
        thought: PinnedThought,
        payload: MyRAMPinnedThoughtSyncPayload,
        originDeviceID: String
    ) -> RemoteTextResolution {
        gatedRemoteTextResolution(
            entityType: .pinnedThought,
            entityID: thought.id,
            field: .pinnedText,
            localText: thought.text,
            localData: nil,
            remoteBaseText: payload.baseText,
            remoteBaseData: nil,
            remoteText: payload.text,
            remoteData: nil,
            originDeviceID: originDeviceID
        )
    }

    private func preserveNoteDeleteConflictsIfNeeded(
        note: Note,
        payload: MyRAMNoteSyncPayload,
        originDeviceID: String
    ) throws -> Bool {
        // A remote delete should not be blocked just because the sender included
        // newer text. It is a conflict only when local text diverged from the
        // last remote baseline.
        let titleDiverged = note.title != payload.title
            && !canApplyRemoteText(
                entityType: .note,
                entityID: note.id,
                field: .noteTitle,
                localText: note.title,
                localData: nil,
                remoteBaseText: payload.baseTitle,
                remoteBaseData: nil,
                originDeviceID: originDeviceID
            )
        let bodyDiverged = (note.content != payload.content || note.richTextContentData != payload.richTextContentData)
            && !canApplyRemoteText(
                entityType: .note,
                entityID: note.id,
                field: .noteContent,
                localText: note.content,
                localData: note.richTextContentData,
                remoteBaseText: payload.baseContent,
                remoteBaseData: payload.baseRichTextContentData,
                originDeviceID: originDeviceID
            )
        guard titleDiverged || bodyDiverged else { return false }
        try applyOrPreserveNoteText(
            note: note,
            payload: payload,
            originDeviceID: originDeviceID
        )
        return true
    }

    private func preserveFolderDeleteConflictIfNeeded(folder: Folder, payload: MyRAMFolderSyncPayload) -> Bool {
        preserveFolderTitleConflictIfNeeded(folder: folder, payload: payload)
    }

    private func preservePinnedThoughtDeleteConflictIfNeeded(
        thought: PinnedThought,
        payload: MyRAMPinnedThoughtSyncPayload,
        originDeviceID: String
    ) -> Bool {
        preservePinnedTextConflictIfNeeded(
            thought: thought,
            payload: payload,
            originDeviceID: originDeviceID
        )
    }

    private func preserveSyncConflict(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        noteID: UUID?,
        field: SyncConflictField,
        localText: String,
        remoteText: String,
        remoteRichTextContentData: Data? = nil,
        remoteModifiedAt: Date
    ) {
        let now = Date()
        guard let preservedConflict = SyncTextConflictPolicy.conflictIfTextDiverged(
            entityType: entityType.syncEntityType,
            entityID: entityID.uuidString,
            fieldID: field.rawValue,
            localText: localText,
            remoteText: remoteText,
            remoteData: remoteRichTextContentData,
            remoteUpdatedAt: remoteModifiedAt,
            preservedAt: now
        ) else { return }

        let conflict = SyncConflictVersion(
            entityType: entityType,
            entityID: entityID,
            noteID: noteID,
            field: field,
            localText: localText,
            remoteText: remoteText,
            remoteRichTextContentData: remoteRichTextContentData,
            remoteModifiedAt: remoteModifiedAt,
            preservedAt: preservedConflict.preservedAt,
            expiresAt: preservedConflict.expiresAt
        )
        let conflictsBeforePreserve = syncConflicts
        syncConflicts = conflictStore.preserve(conflict)
        if syncConflicts != conflictsBeforePreserve {
            newlyPreservedConflicts.append(conflict)
        }
    }

    private func normalizedIncomingConflict(_ conflict: SyncConflictVersion) -> SyncConflictVersion {
        guard let currentLocalText = currentText(for: conflict) else {
            return conflict
        }
        let normalizedConflict = SyncTextConflictVersion(
            id: conflict.id,
            entityType: conflict.entityType.syncEntityType,
            entityID: conflict.entityID.uuidString,
            fieldID: conflict.field.rawValue,
            contextID: conflict.noteID?.uuidString,
            localText: conflict.localText,
            remoteText: conflict.remoteText,
            remoteData: conflict.remoteRichTextContentData,
            remoteUpdatedAt: conflict.remoteModifiedAt,
            preservedAt: conflict.preservedAt,
            expiresAt: conflict.expiresAt
        ).normalizedForPeerPreservedConflict(currentLocalText: currentLocalText)

        return SyncConflictVersion(
            id: normalizedConflict.id,
            entityType: conflict.entityType,
            entityID: conflict.entityID,
            noteID: conflict.noteID,
            field: conflict.field,
            localText: normalizedConflict.localText,
            remoteText: normalizedConflict.remoteText,
            remoteRichTextContentData: normalizedConflict.remoteData,
            remoteModifiedAt: normalizedConflict.remoteUpdatedAt,
            preservedAt: normalizedConflict.preservedAt,
            expiresAt: normalizedConflict.expiresAt
        )
    }

    private func currentText(for conflict: SyncConflictVersion) -> String? {
        switch conflict.field {
        case .noteTitle:
            return fetchNote(withID: conflict.entityID)?.title
        case .noteContent:
            return fetchNote(withID: conflict.entityID)?.content
        case .folderTitle:
            return fetchFolder(withID: conflict.entityID)?.name
        case .pinnedText:
            return fetchPinnedThought(withID: conflict.entityID)?.text
        }
    }

    private func reorderPinnedThoughts(for note: Note?) {
        guard let note else { return }
        let sorted = note.pinnedThoughts.sorted {
            if $0.order != $1.order {
                return $0.order < $1.order
            }
            return $0.createdAt < $1.createdAt
        }
        for (index, thought) in sorted.enumerated() {
            thought.order = index
        }
    }

    private func fetchNote(withID noteID: UUID) -> Note? {
        let descriptor = FetchDescriptor<Note>(
            predicate: #Predicate { note in
                note.id == noteID
            }
        )
        return (try? context.fetch(descriptor))?.first
    }

    private func fetchFolder(withID folderID: UUID) -> Folder? {
        let descriptor = FetchDescriptor<Folder>(
            predicate: #Predicate { folder in
                folder.id == folderID
            }
        )
        return (try? context.fetch(descriptor))?.first
    }

    private func fetchPinnedThought(withID thoughtID: UUID) -> PinnedThought? {
        let descriptor = FetchDescriptor<PinnedThought>(
            predicate: #Predicate { thought in
                thought.id == thoughtID
            }
        )
        return (try? context.fetch(descriptor))?.first
    }

    private func fetchPhotoAttachment(withID attachmentID: UUID) -> NotePhotoAttachment? {
        let descriptor = FetchDescriptor<NotePhotoAttachment>(
            predicate: #Predicate { attachment in
                attachment.id == attachmentID
            }
        )
        return (try? context.fetch(descriptor))?.first
    }
}

private extension SyncEntityType {
    var applyPriority: Int {
        switch self {
        case .collection:
            0
        case .item:
            1
        case .marker:
            2
        case .attachment:
            3
        case .conflict:
            4
        }
    }
}

private extension SyncChange {
    var isResolvedConflictMetadata: Bool {
        guard entityType == .conflict,
              let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(from: payload) else {
            return false
        }
        return payload.action == .resolved
    }
}

private extension SyncConflictEntityType {
    var syncEntityType: SyncEntityType {
        switch self {
        case .note:
            .item
        case .folder:
            .collection
        case .pinnedThought:
            .marker
        }
    }
}

extension NSAttributedString {
    func myramCompatibleConflictText(matching plainText: String) -> NSAttributedString? {
        guard string != plainText else { return self }
        let nsString = string as NSString
        let nsPlainLength = (plainText as NSString).length
        guard nsString.length > nsPlainLength else { return nil }
        guard nsString.substring(to: nsPlainLength) == plainText else { return nil }

        let extraTrailingText = nsString.substring(from: nsPlainLength)
        guard extraTrailingText.isMyRAMDocumentBoundaryWhitespace else { return nil }

        let mutable = NSMutableAttributedString(attributedString: self)
        mutable.deleteCharacters(
            in: NSRange(location: nsPlainLength, length: nsString.length - nsPlainLength)
        )
        guard mutable.string == plainText else { return nil }
        return mutable
    }
}

extension String {
    var isMyRAMDocumentBoundaryWhitespace: Bool {
        self == "\n"
            || (!isEmpty && unicodeScalars.allSatisfy { CharacterSet.whitespaces.contains($0) })
    }
}

private enum RemoteTextResolution: Equatable {
    case apply(String)
    case deferIncoming
    case conflict

    var freezesOrdinaryPayload: Bool {
        switch self {
        case .apply:
            false
        case .deferIncoming, .conflict:
            true
        }
    }
}
