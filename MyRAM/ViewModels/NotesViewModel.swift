// NotesViewModel.swift
import NearbySyncCore
import AnchoredSequenceCore
import SwiftUI
import SwiftData
import UIKit

enum NotesListItem: Identifiable {
    case folder(Folder)
    case note(Note)

    var id: String {
        switch self {
        case .folder(let folder):
            return "folder-\(folder.id.uuidString)"
        case .note(let note):
            return "note-\(note.id.uuidString)"
        }
    }
}

enum PendingSyncRecoveryStatus: Equatable {
    case idle
    case running
    case succeeded
    case failed(String)

    var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }
}

private struct PreparedLocalNoteEdit {
    let titleChange: SyncConvergenceCapturedLocalChange?
    let bodyChanges: [SyncConvergenceCapturedLocalChange]
    let structuralMarkChange: SyncConvergenceCapturedLocalChange?
    let structuralSnapshot: NoteSequenceStateMutationSnapshot?
    let finalStructuralState: SyncTextSequenceState?
    let finalStructuralMarkState: SyncTextMarkState?

    var capturedChanges: [SyncConvergenceCapturedLocalChange] {
        (titleChange.map { [$0] } ?? [])
            + bodyChanges
            + (structuralMarkChange.map { [$0] } ?? [])
    }
}

private struct LegacyIncomingNoteSnapshot {
    let id: UUID
    let title: String
    let content: String
    let richTextContentData: Data?
    let isPinned: Bool?
    let createdAt: Date
    let modifiedAt: Date
    let deletedAt: Date?
    let folderID: UUID?
}

private struct LegacyIncomingIsolatedApplyResult {
    let syncConflicts: [SyncConflictVersion]
    let preservedConflicts: [SyncConflictVersion]
    let bufferedEffects: LegacyIncomingBufferedEffects
    let noteSnapshot: LegacyIncomingNoteSnapshot?
    let deletedCurrentNoteID: UUID?
    let currentFolderReplacementID: UUID?
    let shouldRefreshActiveNote: Bool
}

private enum LegacyIncomingIsolatedApplyFailure: Error {
    case nonAcknowledgeableOutcome
}

struct NoteEditorLifecycleSnapshot: Equatable {
    let noteID: UUID
    let title: String
    let body: String
    let richTextContentData: Data?
    let structuralFormattingProjection: NoteStructuralFormattingProjection?
    let generation: UUID
}

@MainActor
final class NoteEditorLifecyclePersistenceCore {
    typealias Persistence = @MainActor (NoteEditorLifecycleSnapshot) async -> Bool
    typealias Success = @MainActor (NoteEditorLifecycleSnapshot) -> Void

    private var pendingByNoteID: [UUID: NoteEditorLifecycleSnapshot] = [:]
    private var drainingNoteIDs: Set<UUID> = []
    private var durabilityWaitersByNoteID: [UUID: [CheckedContinuation<Bool, Never>]] = [:]
    private let persist: Persistence
    private let didPersist: Success

    init(
        persist: @escaping Persistence,
        didPersist: @escaping Success = { _ in }
    ) {
        self.persist = persist
        self.didPersist = didPersist
    }

    func accept(_ snapshot: NoteEditorLifecycleSnapshot) {
        pendingByNoteID[snapshot.noteID] = snapshot
        startDrainIfNeeded(noteID: snapshot.noteID)
    }

    @discardableResult
    func acceptIfOwned(_ snapshot: NoteEditorLifecycleSnapshot) -> Bool {
        guard pendingByNoteID[snapshot.noteID] != nil else { return false }
        accept(snapshot)
        return true
    }

    func retry(noteID: UUID) {
        startDrainIfNeeded(noteID: noteID)
    }

    func retryAll() {
        for noteID in pendingByNoteID.keys {
            startDrainIfNeeded(noteID: noteID)
        }
    }

    func awaitAllDurableCompletion() async -> Bool {
        let noteIDs = Array(pendingByNoteID.keys)
        retryAll()
        var durable = true
        for noteID in noteIDs {
            if await !awaitDurableCompletion(noteID: noteID) { durable = false }
        }
        return durable && pendingByNoteID.isEmpty
    }

    func awaitDurableCompletion(noteID: UUID) async -> Bool {
        if !drainingNoteIDs.contains(noteID) {
            return pendingByNoteID[noteID] == nil
        }
        return await withCheckedContinuation { continuation in
            durabilityWaitersByNoteID[noteID, default: []].append(continuation)
        }
    }

#if DEBUG
    func pendingGenerationForTesting(noteID: UUID) -> UUID? {
        pendingByNoteID[noteID]?.generation
    }

    func isDrainingForTesting(noteID: UUID) -> Bool {
        drainingNoteIDs.contains(noteID)
    }
#endif

    private func startDrainIfNeeded(noteID: UUID) {
        guard pendingByNoteID[noteID] != nil,
              drainingNoteIDs.insert(noteID).inserted else { return }
        Task { @MainActor [weak self] in
            await self?.drain(noteID: noteID)
        }
    }

    private func drain(noteID: UUID) async {
        defer {
            drainingNoteIDs.remove(noteID)
            let durable = pendingByNoteID[noteID] == nil
            let waiters = durabilityWaitersByNoteID.removeValue(forKey: noteID) ?? []
            for waiter in waiters {
                waiter.resume(returning: durable)
            }
        }
        while let snapshot = pendingByNoteID[noteID] {
            guard await persist(snapshot) else {
                if pendingByNoteID[noteID]?.generation != snapshot.generation {
                    continue
                }
                return
            }
            didPersist(snapshot)
            if pendingByNoteID[noteID]?.generation == snapshot.generation {
                pendingByNoteID.removeValue(forKey: noteID)
            }
        }
    }
}

@MainActor
final class NotesViewModel: ObservableObject {
    @Published var notes: [Note] = []
    @Published var folders: [Folder] = []
    @Published var currentNote: Note? = nil
    @Published var currentFolder: Folder? = nil
    @Published private(set) var syncConflicts: [SyncConflictVersion] = []
    @Published private(set) var syncConflictResolutionFailureCode: String?
    @Published private(set) var isResolvingSyncConflict = false
    @Published private(set) var activeEditorSyncUpdate: ActiveEditorSyncUpdate?
    @Published private(set) var syncBatchErrorMessage: String?
    @Published private(set) var pendingSyncRecoveryStatus: PendingSyncRecoveryStatus = .idle
    @Published private(set) var hasUndoableAction = false
    @Published private(set) var hasRedoableAction = false
    
    private static let recentlyDeletedRetention: TimeInterval = 7 * 24 * 60 * 60
    private static let syncTextQuietPeriod: TimeInterval = 2
    private let context: ModelContext
    private let syncController: MyRAMSyncControlling?
    private let syncConflictStore: SyncConflictStore
    private let pinnedTextOutboundOwner: MacLegacyOutboundOwner
    private let syncConflictService: MyRAMSyncConflictService
    private let saveContext: () throws -> Void
    private let saveLegacyIncomingApplyContext: (ModelContext) throws -> Void
    private let commitLegacyIncomingEffects: (LegacyIncomingBufferedEffects) throws -> Void
    private let syncBatchAccumulator: IPhoneSyncBatchAccumulator
    private let pendingIncomingBatches: FileBackedSyncBatchQueue
    private let anchoredRecoveryStore: FileBackedSyncBatchAnchoredRecoveryStore
    private let pendingLocalConvergenceBatches: FileBackedSyncConvergenceLocalObligationQueue
    private var refreshPendingSyncStatusForLocalConvergenceMutation: (() async -> Void)?
    private let bodyHashCapabilityEnabled: Bool
    private let noteIntelligenceService = NoteIntelligenceService()
    private var pinnedThoughtExpansionByNoteID: [UUID: Bool] = [:]
    private(set) var isApplyingRemoteSyncChange = false
    private var mountedActiveEditorNoteID: UUID?
    private var syncConvergenceRuntime: SyncConvergenceRuntime!
    private var activeEditorPresentationAcknowledgment: ActiveEditorPresentationAcknowledgment?
    private var recentTextEditByNoteID: [UUID: Date] = [:]
    private var didCompleteStartupModelInitialization = false
    private var syncBatchReadyTask: Task<Void, Never>?
    private var pendingConvergenceResumeTask: Task<Void, Never>?
    private var convergenceResumeRequested = false
    private var incomingConvergenceStatus = "notRun"
    private var nextSyncBatchCaptureID: UInt64 = 0
    private var syncBatchCaptureTasks: [UInt64: Task<Void, Never>] = [:]
    private lazy var editorLifecyclePersistence = NoteEditorLifecyclePersistenceCore(
        persist: { [weak self] snapshot in
            guard let self,
                  let note = self.fetchNote(withID: snapshot.noteID) else { return false }
            return await self.commitNoteEditCore(
                note,
                title: snapshot.title,
                content: snapshot.body,
                richTextContentData: snapshot.richTextContentData,
                structuralFormattingProjection: snapshot.structuralFormattingProjection,
                activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled,
                operationIDReserver: MyRAMSyncOperationIDAllocator.shared
            )
        },
        didPersist: { [weak self] snapshot in
            guard let self,
                  let note = self.fetchNote(withID: snapshot.noteID) else { return }
            self.recordNoteEdited(note)
            self.resumePendingConvergencePresentationIfNeeded()
        }
    )
    private var undoStack: [UndoAction] = [] {
        didSet {
            hasUndoableAction = !undoStack.isEmpty
        }
    }
    private var redoStack: [UndoAction] = [] {
        didSet {
            hasRedoableAction = !redoStack.isEmpty
        }
    }

    init(
        context: ModelContext,
        syncController: MyRAMSyncControlling? = nil,
        syncConflictStore: SyncConflictStore = SyncConflictStore(),
        bootstrapStructuralConflictFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        pendingIncomingBatchQueueFileURL: URL? = NotesViewModel.pendingIncomingBatchQueueFileURL(),
        pendingIncomingBatchQueueLimit: Int = 100,
        anchoredRecoveryStore: FileBackedSyncBatchAnchoredRecoveryStore? = nil,
        pendingLocalConvergenceBatchQueueFileURL: URL? = NotesViewModel.pendingLocalConvergenceBatchQueueFileURL(),
        pendingLocalConvergenceBatchQueueLimit: Int = 100,
        bodyHashCapabilityEnabled: Bool = true,
        syncBatchQuietWindow: TimeInterval = 3,
        resumesPendingConvergenceOnInit: Bool = true,
        defersModelInitializationUntilMigration: Bool = false,
        saveContext: (() throws -> Void)? = nil,
        saveLegacyIncomingApplyContext: ((ModelContext) throws -> Void)? = nil,
        commitLegacyIncomingEffects: ((LegacyIncomingBufferedEffects) throws -> Void)? = nil
    ) {
        let resolvedSaveContext = saveContext ?? { try context.save() }
        self.context = context
        isStartupSyncRecoveryPending = defersModelInitializationUntilMigration
        self.syncController = syncController
        self.syncConflictStore = syncConflictStore
        self.pinnedTextOutboundOwner = MacLegacyOutboundOwner(
            context: context, conflictStore: syncConflictStore,
            deviceID: (syncController as? MyRAMSyncController)?.currentDeviceID ?? MyRAMDeviceIdentity.currentDeviceID(),
            performSave: resolvedSaveContext
        )
        self.saveContext = resolvedSaveContext
        self.saveLegacyIncomingApplyContext = saveLegacyIncomingApplyContext ?? { try $0.save() }
        self.commitLegacyIncomingEffects = commitLegacyIncomingEffects ?? { effects in
            try Self.commitLegacyIncomingEffects(effects, to: syncConflictStore)
        }
        pendingIncomingBatches = FileBackedSyncBatchQueue(
            fileURL: pendingIncomingBatchQueueFileURL,
            limit: pendingIncomingBatchQueueLimit
        )
        self.anchoredRecoveryStore = anchoredRecoveryStore
            ?? Self.makeProductionAnchoredRecoveryStore()
        pendingLocalConvergenceBatches = FileBackedSyncConvergenceLocalObligationQueue(
            fileURL: pendingLocalConvergenceBatchQueueFileURL,
            limit: pendingLocalConvergenceBatchQueueLimit
        )
        self.bodyHashCapabilityEnabled = bodyHashCapabilityEnabled
        syncBatchAccumulator = IPhoneSyncBatchAccumulator(
            originDeviceID: UUID(uuidString: MyRAMDeviceIdentity.currentDeviceID()) ?? UUID(),
            quietWindow: syncBatchQuietWindow
        )
        syncConflictService = MyRAMSyncConflictService(
            context: context,
            store: syncConflictStore,
            bootstrapStructuralConflictFileURL: bootstrapStructuralConflictFileURL,
            saveOperation: { _ in try resolvedSaveContext() }
        )
        self.syncController?.onChangesReceived = { [weak self] changes in
            await self?.applyIncomingSyncChanges(changes) ?? changes.map {
                LegacyIncomingChangeResult(changeID: $0.id, disposition: .retryRequired)
            }
        }
        self.syncController?.onLocalChangesAcknowledged = { [weak self] changes in
            await self?.advanceSyncBaselines(forAcknowledgedLocalChanges: changes)
        }
        self.syncController?.onBatchReceived = { [weak self] batch in
            await self?.applyIncomingSyncBatch(batch) ?? .acknowledgementDeferred
        }
        self.syncController?.onDurablyCaptureIncomingBatch = { [weak self] batch in
            self?.durablyCaptureIncomingBatch(batch) ?? false
        }
        if let statusController = syncController as? MyRAMSyncConvergenceStatusConfiguring {
            statusController.pinnedTextOutboundOwner = pinnedTextOutboundOwner
            statusController.pinnedTextOutboundReady = { [weak self] in
                self.map { !$0.isStartupSyncRecoveryPending } ?? false
            }
            statusController.onPinnedTextTransferReceived = { [weak self] delivery, allowsNewIncorporation in
                guard let self, !self.isStartupSyncRecoveryPending else { return nil }
                return try await self.syncConvergenceRuntime.submitPinnedTextTransfer(delivery,
                    allowsNewIncorporation: allowsNewIncorporation,
                    isTextApplicationUnsafe: { [weak self] entityType, entityID, field in
                        self?.isIncomingTextUnsafe(entityType: entityType, entityID: entityID, field: field) ?? true
                    })
            }
            statusController.localConvergencePendingCountProvider = { [weak self] in
                self?.pendingLocalConvergenceBatches.pendingCount ?? 0
            }
            statusController.durableIncomingBatchesProvider = { [weak self] in
                self?.pendingIncomingBatches.pendingBatches ?? []
            }
            statusController.incomingConvergenceStatusProvider = { [weak self] in
                self?.incomingConvergenceStatus ?? "unavailable"
            }
            statusController.onFlushLocalConvergenceRequested = { [weak self] in
                await self?.resumePendingConvergencePresentation()
            }
            refreshPendingSyncStatusForLocalConvergenceMutation = { [weak statusController] in
                await statusController?.refreshPendingSyncStatus()
            }
        }
        if let bootstrapController = syncController as? MyRAMSyncBootstrapConfiguring {
            bootstrapController.bootstrapConflictLifecycleForReadOnlyDiagnostics = {
                [syncConflictStore] noteID in
                try syncConflictStore.bootstrapStructuralConflictRecordChecked(
                    noteID: noteID
                )?.lifecycle
            }
            bootstrapController.onPrepareLocalOwnershipForBootstrap = { [weak self] in
                guard let self else { return .retryablePending }
                return await self.prepareLocalOwnershipForBootstrap()
            }
            bootstrapController.localBootstrapOwnershipSnapshotProvider = { [weak self] in
                self?.pendingLocalConvergenceBatches.snapshot()
                    ?? FileBackedSyncBatchQueueSnapshot(
                        pendingBatches: [],
                        health: .readFailed("Local bootstrap ownership unavailable")
                    )
            }
            bootstrapController.removeLocalBootstrapOwnership = { [weak self] batchIDs in
                guard let self else {
                    throw FileBackedSyncConvergenceLocalObligationQueue.QueueError.unhealthyPersistence
                }
                try pendingLocalConvergenceBatches.removeObligationsForBootstrapAcknowledgement(withIDs: batchIDs)
            }
            bootstrapController.buildProtectedBootstrapSnapshot = { [pinnedTextOutboundOwner] in
                try pinnedTextOutboundOwner.buildProtectedBootstrapSnapshot()
            }
            bootstrapController.buildBootstrapSnapshot = { [context] in
                try SyncPeerBootstrapSnapshotPersistence.build(from: context)
            }
            bootstrapController.applyBootstrapSnapshot = { [context, pendingIncomingBatches, anchoredRecoveryStore = self.anchoredRecoveryStore] snapshot in
                try SyncPeerBootstrapSnapshotPersistence.apply(
                    snapshot,
                    to: context,
                    pendingIncomingBatches: pendingIncomingBatches,
                    anchoredRecoveryStore: anchoredRecoveryStore,
                    structuralConflictStore: self.syncConflictStore
                )
            }
            bootstrapController.onBootstrapPresentationRefresh = { [weak self] in
                guard let self else { return }
                let currentNoteID = currentNote?.id
                let currentFolderID = currentFolder?.id
                refreshCurrentFolderContent()
                currentNote = currentNoteID.flatMap(fetchNote(withID:))
                currentFolder = currentFolderID.flatMap(fetchFolder(withID:))
                syncConflicts = syncConflictStore.activeConflicts()
                if mountedActiveEditorNoteID == currentNoteID {
                    publishActiveEditorReload(
                        noteID: currentNoteID,
                        reason: .unsupportedIntegratedChange
                    )
                }
            }
            bootstrapController.onResumeIncomingAfterBootstrap = { [weak self] in
                await self?.resumePendingConvergencePresentation()
            }
        }
        syncConvergenceRuntime = SyncConvergenceRuntime(
            context: context,
            convergenceQueue: pendingIncomingBatches,
            localObligationQueue: pendingLocalConvergenceBatches,
            localBatchTransportAdapter: syncController as? SyncConvergenceLocalBatchTransportAdapter,
            presentationAdapter: NotesViewModelConvergencePresentationAdapter(viewModel: self),
            incomingLocalBoundaryAdapter: self,
            conflictStore: syncConflictStore,
            anchoredRecoveryPlatform: .iPhone,
            anchoredRecoveryStore: self.anchoredRecoveryStore
        )
        syncBatchReadyTask = Task { [weak self, syncBatchAccumulator] in
            let stream = await syncBatchAccumulator.readyBatches()
            for await result in stream {
                switch result {
                case .success(let collection):
                    await self?.handleReadyLocalObligations(collection)
                case .failure:
                    self?.syncBatchErrorMessage = Self.capturePreparationFailureMessage
                }
            }
        }
        syncConflicts = syncConflictService.activeConflicts()
        if !defersModelInitializationUntilMigration {
            completeStartupInitializationAfterMigration()
            if resumesPendingConvergenceOnInit {
                resumePendingConvergencePresentationIfNeeded()
            }
        }
    }

    private var isStartupSyncRecoveryPending = false

    // An unresolved local body/CRDT divergence must not be modified by editor,
    // list, attachment, folder, or undo actions. Both versions stay in place.
    private var startupQuarantinedNoteIDs: Set<UUID> = []

    func isolateDivergentNoteIDs(_ noteIDs: Set<UUID>) {
        startupQuarantinedNoteIDs = noteIDs
    }

    private func mayMutateNote(_ note: Note?) -> Bool {
        guard let note, startupQuarantinedNoteIDs.contains(note.id) else {
            return true
        }
        syncBatchErrorMessage = "This note is protected because its saved text and sync history disagree."
        return false
    }

    /// Offers read-only evidence; merely viewing an unresolved note cannot
    /// authorize a winner. An earlier immutable choice remains visible after
    /// relaunch and cannot silently be replaced.
    func inspectProtectedLocalDivergence(
        noteID: UUID,
        evidenceStore: NoteLocalDivergenceEvidenceStore
    ) async throws -> (
        snapshot: NoteLocalDivergenceSnapshot,
        selected: NoteLocalDivergenceResolutionChoice?,
        intent: NoteLocalDivergenceResolutionIntent?
    ) {
        guard startupQuarantinedNoteIDs.contains(noteID) else {
            throw NoteLocalDivergenceEvidenceStoreError.staleSnapshot
        }
        let inspection = try await evidenceStore.preparedInspection(for: noteID)
        if inspection?.completed == true, let current = try await NoteSequenceStateBootstrapMigrator(
            container: context.container
        ).validatedDivergenceSnapshot(noteID: noteID) {
            // A historical receipt cannot choose authority for a later incident.
            return (current, nil, inspection?.intent)
        }
        if let inspection {
            return (inspection.snapshot, inspection.intent.choice, inspection.intent)
        }
        if let current = try await NoteSequenceStateBootstrapMigrator(
            container: context.container
        ).validatedDivergenceSnapshot(noteID: noteID) {
            return (current, nil, nil)
        }
        throw NoteLocalDivergenceEvidenceStoreError.snapshotNotPreserved
    }

    private func localResolutionCoordinator(
        queueAdmin: PendingSyncQueueAdministrating
    ) -> PendingSyncRecoveryCoordinator {
        PendingSyncRecoveryCoordinator(
            queueAdmin: queueAdmin,
            localQueueSnapshot: { [weak self] in
                guard let self else {
                    return FileBackedSyncConvergenceLocalObligationQueueSnapshot(
                        obligations: [],
                        health: .readFailed("Local queue owner unavailable")
                    )
                }
                return FileBackedSyncConvergenceLocalObligationQueueSnapshot(
                    obligations: self.pendingLocalConvergenceBatches.pendingObligations,
                    health: self.pendingLocalConvergenceBatches.snapshot().health
                )
            },
            replaceLocalObligations: { [weak self] obligations in
                guard let self else {
                    throw PendingSyncRecoveryCoordinator.RecoveryError.rollbackFailed
                }
                try self.pendingLocalConvergenceBatches.replacePendingObligations(obligations)
            },
            flushReadyLocalBatches: { [] }
        )
    }

    /// Owner approval is durable, but it is not a note/queue commit. Even after
    /// successful preparation both versions remain untouched and sync stays
    /// suspended until a separate complete recovery protocol is verified.
    func prepareProtectedLocalDivergenceChoice(
        noteID: UUID,
        expectedSnapshot: NoteLocalDivergenceSnapshot,
        expectedIntent: NoteLocalDivergenceResolutionIntent?,
        choice: NoteLocalDivergenceResolutionChoice,
        queueAdmin: PendingSyncQueueAdministrating,
        evidenceStore: NoteLocalDivergenceEvidenceStore
    ) async throws {
        guard startupQuarantinedNoteIDs.contains(noteID) else {
            throw NoteLocalDivergenceEvidenceStoreError.staleSnapshot
        }
        // Saved-text selection creates unpublished anchored operations.
        // Reject before suspending sync or persisting an irreversible choice.
        guard choice == .keepAnchoredHistory else {
            throw NoteLocalDivergenceEvidenceStoreError.unsupportedResolutionChoice
        }
        queueAdmin.suspendOutboundForRecovery()
        guard await editorLifecyclePersistence.awaitAllDurableCompletion() else {
            throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
        }
        _ = try await capturePendingLocalBatchesForRecovery()
        let migrator = await NoteSequenceStateBootstrapMigrator(container: context.container)
        guard let snapshot = try await migrator.validatedDivergenceSnapshot(noteID: noteID) else {
            throw NoteLocalDivergenceEvidenceStoreError.staleSnapshot
        }

        guard snapshot == expectedSnapshot,
              try await evidenceStore.preparedResolution(for: noteID) == expectedIntent else {
            throw NoteLocalDivergenceEvidenceStoreError.staleSnapshot
        }

        // Persist the immutable note/formatting/CRDT preimage first. A failed
        // subsequent step leaves it retained, never replaced or discarded.
        _ = try await evidenceStore.preserve(snapshot, checkedBy: migrator)

        let coordinator = localResolutionCoordinator(queueAdmin: queueAdmin)
        let incoming = pendingIncomingBatches.snapshot()
        let ownership = try await coordinator.captureLocalResolutionQueueOwnership(
            incomingSnapshot: incoming
        )
        // Only make an immutable owner choice after every queue has passed
        // its health, admission and duplicate-identity checks.
        let preparation = try await evidenceStore.prepareOwnerSelectedResolution(
            snapshot: snapshot, expectedPreviousIntent: expectedIntent, choice: choice, checkedBy: migrator
        )
        let preparedIntent = preparation.intent
        _ = try await evidenceStore.prepareQueueOwnership(
            for: snapshot, intent: preparedIntent, ownership: ownership, checkedBy: migrator
        )
        _ = try await evidenceStore.prepareCommit(for: snapshot, intent: preparedIntent, checkedBy: migrator)
        try await coordinator.requireUnchangedLocalResolutionQueueOwnership(
            ownership, incomingSnapshot: pendingIncomingBatches.snapshot()
        )
        // No applyPreparedNoteCommit, queue replacement, journal cleanup or
        // resumeOutboundAfterRecovery: preparation never implies completion.
    }

    /// Complete only an anchored-history choice whose pending local effects
    /// are proven already represented in that exact history. Preserve all
    /// queue identities and acknowledgement ownership; remote, legacy and
    /// unresolved saved-body operations remain protected across restart.
    func completeProtectedLocalDivergence(
        noteID: UUID,
        expectedIntent: NoteLocalDivergenceResolutionIntent?,
        queueAdmin: PendingSyncQueueAdministrating,
        evidenceStore: NoteLocalDivergenceEvidenceStore
    ) async throws {
        guard startupQuarantinedNoteIDs.contains(noteID) else {
            throw NoteLocalDivergenceEvidenceStoreError.staleSnapshot
        }
        queueAdmin.suspendOutboundForRecovery()
        guard await editorLifecyclePersistence.awaitAllDurableCompletion() else {
            throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
        }
        _ = try await capturePendingLocalBatchesForRecovery()
        // An isolated SwiftData resolution cannot invalidate uncommitted
        // main-context changes. Flushes must be owned by their normal editor
        // lifecycle rather than silently rolled back by recovery.
        guard !context.hasChanges else {
            throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
        }

        guard let intent = try await evidenceStore.preparedResolution(for: noteID) else {
            throw NoteLocalDivergenceEvidenceStoreError.unresolvedResolutionIntent
        }
        guard intent == expectedIntent else {
            throw NoteLocalDivergenceEvidenceStoreError.conflictingResolution
        }
        guard let queue = try await evidenceStore.preparedQueueOwnership(for: noteID),
              queue.intent == intent,
              let snapshot = try await evidenceStore.snapshotForPreparedResolution(
                  noteID: noteID
              ) else {
            throw NoteLocalDivergenceEvidenceStoreError.unresolvedResolutionIntent
        }
        // An owner choice that creates new anchored operations cannot complete
        // through the no-write queue path. Reject it before even recording a
        // started note commit; otherwise SwiftData can advance while its
        // prepared operations remain unpublished across restart.
        guard let prepared = try await evidenceStore.preparedCommit(for: noteID),
              prepared.intent == intent else {
            throw NoteLocalDivergenceEvidenceStoreError.unresolvedResolutionIntent
        }
        guard intent.choice == .keepAnchoredHistory,
              prepared.capturedChanges.isEmpty else {
            throw NoteLocalDivergenceEvidenceStoreError.unresolvedCapturedResolutionChanges
        }
        let migrator = await NoteSequenceStateBootstrapMigrator(
            container: context.container
        )
        let selectedState = try await migrator.anchoredHistoryForPreparedResolution(
            snapshot
        )
        let coordinator = localResolutionCoordinator(queueAdmin: queueAdmin)
        try await coordinator.requireRepresentedLocalWorkForResolvedNote(
            noteID,
            expected: queue.ownership,
            selectedState: selectedState,
            savedTitle: snapshot.savedTitle,
            savedModifiedAt: snapshot.savedModifiedAt,
            incomingSnapshot: pendingIncomingBatches.snapshot()
        )
        _ = try await evidenceStore.commitPreparedNote(
            for: snapshot, intent: intent,
            checkedBy: migrator,
            recaptureQueueOwnership: { [weak self] in
                guard let self else {
                    throw PendingSyncRecoveryCoordinator.RecoveryError.staleLocalResolutionQueueOwnership
                }
                return try await coordinator.captureLocalResolutionQueueOwnership(
                    incomingSnapshot: self.pendingIncomingBatches.snapshot()
                )
            }
        )
        _ = try await evidenceStore.finalizePreparedQueuePreservingResolution(
            for: snapshot, intent: intent,
            checkedBy: migrator,
            verifyQueueOwnership: { [weak self] in
                guard let self else {
                    throw PendingSyncRecoveryCoordinator.RecoveryError.staleLocalResolutionQueueOwnership
                }
                try await coordinator.requireRepresentedLocalWorkForResolvedNote(
                    noteID,
                    expected: queue.ownership,
                    selectedState: selectedState,
                    savedTitle: snapshot.savedTitle,
                    savedModifiedAt: snapshot.savedModifiedAt,
                    incomingSnapshot: self.pendingIncomingBatches.snapshot()
                )
            }
        )
        // The note and structural pair were saved in a separate ModelContext.
        // Discard *only clean* main-context object registrations before using
        // them again; otherwise a stale cached Note could immediately recreate
        // the saved-body/CRDT mismatch on the next editor commit.
        guard !context.hasChanges else {
            throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
        }
        context.rollback()
        let completed = try await evidenceStore.preparedInspection(for: noteID)
        guard completed?.intent == intent, completed?.completed == true,
              let fresh = fetchNote(withID: noteID),
              prepared.intent == intent,
              fresh.content == prepared.finalBody,
              fresh.richTextContentData == nil else {
            throw NoteSequenceStateStoreError.verificationFailure
        }
        startupQuarantinedNoteIDs.remove(noteID)
        refreshCurrentFolderContent()
    }

    func completeStartupSyncRecovery() {
        isStartupSyncRecoveryPending = false
    }

    func completeStartupInitializationAfterMigration() {
        guard !didCompleteStartupModelInitialization else { return }
        didCompleteStartupModelInitialization = true
        refreshCurrentFolderContent()
        loadLastNote()
    }

#if DEBUG
    var didCompleteStartupModelInitializationForTesting: Bool {
        didCompleteStartupModelInitialization
    }
#endif

    deinit {
        syncBatchReadyTask?.cancel()
        pendingConvergenceResumeTask?.cancel()
    }

    func undoLastAction() {
        guard let action = undoStack.popLast() else { return }

        let succeeded: Bool
        switch action {
        case .noteCreation(let snapshot):
            undoNoteCreation(using: snapshot)
            succeeded = true
        case .folderCreation(let snapshot):
            undoFolderCreation(using: snapshot)
            succeeded = true
        case .noteMove(let snapshot):
            undoNoteMove(using: snapshot)
            succeeded = true
        case .noteDeletion(let snapshot):
            succeeded = undoNoteDeletion(using: snapshot)
        case .folderDeletion(let snapshot):
            succeeded = undoFolderDeletion(using: snapshot)
        }
        guard succeeded else {
            undoStack.append(action)
            return
        }
        redoStack.append(action)
        resumePendingConvergencePresentationIfNeeded()
    }

    func redoLastAction() {
        guard let action = redoStack.popLast() else { return }

        let succeeded: Bool
        switch action {
        case .noteCreation(let snapshot):
            succeeded = redoNoteCreation(using: snapshot)
        case .folderCreation(let snapshot):
            redoFolderCreation(using: snapshot)
            succeeded = true
        case .noteMove(let snapshot):
            redoNoteMove(using: snapshot)
            succeeded = true
        case .noteDeletion(let snapshot):
            redoNoteDeletion(using: snapshot)
            succeeded = true
        case .folderDeletion(let snapshot):
            redoFolderDeletion(using: snapshot)
            succeeded = true
        }
        guard succeeded else {
            redoStack.append(action)
            return
        }
        undoStack.append(action)
        resumePendingConvergencePresentationIfNeeded()
    }

    func refreshCurrentFolderContent() {
        let notesDescriptor = FetchDescriptor<Note>(
            predicate: #Predicate { note in
                note.deletedAt == nil
            },
            sortBy: [SortDescriptor(\.modifiedAt, order: .reverse)]
        )
        let foldersDescriptor = FetchDescriptor<Folder>(
            sortBy: [SortDescriptor(\.modifiedAt, order: .reverse)]
        )

        let allNotes = (try? context.fetch(notesDescriptor)) ?? []
        let allFolders = (try? context.fetch(foldersDescriptor)) ?? []

        if let currentFolder {
            notes = allNotes
                .filter { note in
                    let noteIsPinned = note.isPinned ?? false
                    let noteBelongsToCurrentFolder = note.folder?.id == currentFolder.id

                    // Pinned notes are global quick access; regular notes stay folder-scoped.
                    return noteIsPinned || noteBelongsToCurrentFolder
                }
                .sorted(by: sortNotes)
            folders = allFolders.filter { $0.parentFolder?.id == currentFolder.id }
        } else {
            notes = allNotes
                .filter { note in
                    let noteIsPinned = note.isPinned ?? false
                    let noteBelongsToRoot = note.folder == nil

                    // Root shows all pinned notes plus regular root notes.
                    return noteIsPinned || noteBelongsToRoot
                }
                .sorted(by: sortNotes)
            folders = allFolders.filter { $0.parentFolder == nil }
        }
    }

    func currentFolderListItems() -> [NotesListItem] {
        let pinnedNotes = notes.filter { $0.isPinned ?? false }
        let regularNotes = notes.filter { !($0.isPinned ?? false) }

        return pinnedNotes.map(NotesListItem.note)
            + folders.map(NotesListItem.folder)
            + regularNotes.map(NotesListItem.note)
    }

    func fetchRecentlyDeletedNotes(
        now: Date = .now,
        includeRetainedExpired: Bool = false,
        configuration: MyRAMSyncRuntimeConfiguration = .current()
    ) -> [Note] {
        let cutoff = now.addingTimeInterval(-Self.recentlyDeletedRetention)
        // UI expiry cannot authorize destroying shared deletion/sequence state.
        // Retain the tombstone and its children until sync has a safe GC owner.
        let descriptor = FetchDescriptor<Note>(
            predicate: #Predicate { $0.deletedAt != nil },
            sortBy: [SortDescriptor(\.deletedAt, order: .reverse)]
        )
        return ((try? context.fetch(descriptor)) ?? []).filter {
            guard let deletedAt = $0.deletedAt else { return false }
            return deletedAt >= cutoff
                || (includeRetainedExpired && configuration.allowsRetainedDeletedNoteInspection)
        }
    }

    func fetchSearchableNotes() -> [Note] {
        let descriptor = FetchDescriptor<Note>(
            predicate: #Predicate { note in
                note.deletedAt == nil
            },
            sortBy: [SortDescriptor(\.modifiedAt, order: .reverse)]
        )
        return ((try? context.fetch(descriptor)) ?? []).sorted(by: sortNotes)
    }

    private func loadLastNote() {
        guard let idString = UserDefaults.standard.string(forKey: "lastNoteID"),
              let uuid = UUID(uuidString: idString) else {
            return
        }

        let descriptor = FetchDescriptor<Note>(
            predicate: #Predicate { note in
                note.id == uuid && note.deletedAt == nil
            }
        )
        if let note = (try? context.fetch(descriptor))?.first {
            currentNote = note
            currentFolder = note.folder
            refreshCurrentFolderContent()
        }
    }

    @discardableResult
    func createNewNote() -> Note? {
        let note = Note()
        let previousFolderModifiedAt = currentFolder?.modifiedAt
        do {
            let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
                noteID: note.id,
                body: note.content
            )
            _ = try NoteSequenceStateFullBodyIntegration.insertNewNote(
                note,
                preparedState: prepared,
                in: context
            )
            note.folder = currentFolder
            currentFolder?.modifiedAt = .now
            try saveContext()
        } catch {
            context.rollback()
            if let previousFolderModifiedAt {
                currentFolder?.modifiedAt = previousFolderModifiedAt
            }
            syncBatchErrorMessage = "Unable to create the note."
            return nil
        }
        recordSyncBatchChange(SyncConvergenceCapturedLocalChange(
            change: IPhoneSyncBatchCaptureHook.noteCreated(note),
            evidence: nil
        ))
        if let currentFolder {
            recordFolderSyncChange(currentFolder)
        }
        recordUndoAction(.noteCreation(NoteCreationUndoSnapshot(
            noteID: note.id,
            folderID: note.folder?.id
        )))
        refreshCurrentFolderContent()
        selectNote(note)
        return note
    }

    @discardableResult
    func importMarkdownDocument(_ document: ImportedMarkdownDocument) throws -> Note {
        let note = Note(title: document.suggestedTitle, content: document.source)
        let previousFolderModifiedAt = currentFolder?.modifiedAt

        do {
            let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
                noteID: note.id,
                body: note.content
            )
            _ = try NoteSequenceStateFullBodyIntegration.insertNewNote(
                note,
                preparedState: prepared,
                in: context
            )
            note.folder = currentFolder
            currentFolder?.modifiedAt = .now
            try saveContext()
        } catch {
            context.rollback()
            if let previousFolderModifiedAt {
                currentFolder?.modifiedAt = previousFolderModifiedAt
            }
            throw error
        }

        recordSyncBatchChange(SyncConvergenceCapturedLocalChange(
            change: IPhoneSyncBatchCaptureHook.noteCreated(note),
            evidence: nil
        ))
        if let currentFolder {
            recordFolderSyncChange(currentFolder)
        }
        recordUndoAction(.noteCreation(NoteCreationUndoSnapshot(
            noteID: note.id,
            folderID: note.folder?.id
        )))
        refreshCurrentFolderContent()
        selectNote(note)
        return note
    }

    func createFolder(named name: String = "New Folder") {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = Folder(
            name: trimmedName.isEmpty ? "New Folder" : trimmedName,
            parentFolder: currentFolder
        )
        currentFolder?.modifiedAt = .now
        context.insert(folder)
        try? context.save()
        recordFolderSyncChange(folder)
        if let currentFolder {
            recordFolderSyncChange(currentFolder)
        }
        recordUndoAction(.folderCreation(FolderCreationUndoSnapshot(
            folderID: folder.id,
            name: folder.name,
            createdAt: folder.createdAt,
            modifiedAt: folder.modifiedAt,
            parentFolderID: folder.parentFolder?.id
        )))
        refreshCurrentFolderContent()
    }

    func renameFolder(_ folder: Folder, to newName: String) {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        folder.name = trimmedName
        folder.modifiedAt = .now
        try? context.save()
        recordFolderSyncChange(folder)
        refreshCurrentFolderContent()
    }

    func renameNote(_ note: Note, to newTitle: String) {
        guard note.deletedAt == nil, mayMutateNote(note) else { return }
        let oldTitle = note.title
        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTitle != oldTitle else { return }
        note.title = trimmedTitle
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        if let change = IPhoneSyncBatchCaptureHook.titleChanged(
            noteID: note.id,
            oldTitle: oldTitle,
            newTitle: trimmedTitle,
            modifiedAt: note.modifiedAt
        ) {
            recordSyncBatchChange(SyncConvergenceCapturedLocalChange(change: change, evidence: nil))
        }
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func setNotePinned(_ note: Note, isPinned: Bool) {
        guard note.deletedAt == nil, mayMutateNote(note) else { return }
        let currentPinned = note.isPinned ?? false
        guard currentPinned != isPinned else { return }
        note.isPinned = isPinned
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        recordNoteSyncChange(note)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func archiveNote(_ note: Note) {
        deleteNote(note)
    }

    func fetchAllFolders() -> [Folder] {
        let descriptor = FetchDescriptor<Folder>(
            sortBy: [SortDescriptor(\.name, order: .forward)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    func activeNoteCount(in folder: Folder) -> Int {
        var total = 0
        var queue: [Folder] = [folder]

        while let currentFolder = queue.first {
            queue.removeFirst()

            total += currentFolder.notes.reduce(into: 0) { count, note in
                if note.deletedAt == nil {
                    count += 1
                }
            }

            queue.append(contentsOf: currentFolder.childFolders)
        }

        return total
    }

    func openFolder(_ folder: Folder) {
        currentFolder = folder
        refreshCurrentFolderContent()
    }

    func navigateToParentFolder() {
        currentFolder = currentFolder?.parentFolder
        refreshCurrentFolderContent()
    }

    func deleteFolder(_ folder: Folder, preserveNotes: Bool = false) {
        let affected = allFoldersInSubtree(of: folder).flatMap(\.notes)
        guard affected.allSatisfy({ mayMutateNote($0) }) else { return }
        let activeFolder = currentFolder
        let shouldNavigateToParent = activeFolder.map { isDescendantOrSame($0, of: folder) } ?? false
        let targetFolder = shouldNavigateToParent ? folder.parentFolder : currentFolder
        let subtreeFolders = allFoldersInSubtree(of: folder)
        let subtreeFolderIDs = Set(subtreeFolders.map(\.id))
        let deletedFolderPayloads = subtreeFolders.map { MyRAMFolderSyncPayload(folder: $0, isDeleted: true) }
        let deletedAt = Date()
        let folderSnapshot = buildFolderDeletionSnapshot(
            for: subtreeFolders,
            folderIDs: subtreeFolderIDs,
            preserveNotes: preserveNotes
        )

        if !preserveNotes,
           let selectedFolderID = currentNote?.folder?.id,
           subtreeFolderIDs.contains(selectedFolderID) {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }

        for noteMove in folderSnapshot.noteMoves {
            guard let note = fetchNote(withID: noteMove.noteID) else { continue }
            note.folder?.modifiedAt = deletedAt
            note.folder = nil
            if !preserveNotes {
                note.deletedAt = deletedAt
            }
            note.modifiedAt = deletedAt
        }

        for folderToDelete in subtreeFolders.sorted(by: { depth(for: $0) > depth(for: $1) }) {
            context.delete(folderToDelete)
        }
        try? context.save()
        for noteMove in folderSnapshot.noteMoves {
            guard let note = fetchNote(withID: noteMove.noteID) else { continue }
            recordNoteSyncChange(note, operation: note.deletedAt == nil ? .upsert : .delete)
        }
        for payload in deletedFolderPayloads {
            recordFolderSyncDeletion(payload)
        }
        recordUndoAction(.folderDeletion(folderSnapshot))

        currentFolder = targetFolder
        refreshCurrentFolderContent()
    }

    func selectNote(_ note: Note?) {
        let previousNoteID = currentNote?.id
        if let previousNoteID, previousNoteID != note?.id {
            resolveActiveEditorPresentation(noteID: previousNoteID, result: .verifiedComplete)
        }
        currentNote = note
        UserDefaults.standard.set(note?.id.uuidString, forKey: "lastNoteID")
        resumePendingConvergencePresentationIfNeeded()
    }

    func noteSuggestionLabels(for note: Note) -> [String] {
        let descriptor = FetchDescriptor<Note>(
            predicate: #Predicate { item in
                item.deletedAt == nil
            }
        )
        let activeNotes = (try? context.fetch(descriptor)) ?? []
        return noteIntelligenceService.suggestionLabels(for: note, among: activeNotes)
    }

    func recordNoteOpened(_ note: Note) {
        noteIntelligenceService.recordNoteOpened(note)
    }

    func recordNoteEdited(_ note: Note) {
        noteIntelligenceService.recordNoteEdited(note)
    }

    func recordActiveNoteTextEdited(_ note: Note) {
        recentTextEditByNoteID[note.id] = Date()
    }

#if DEBUG
    func hasRecentTextEditForTesting(noteID: UUID) -> Bool {
        recentTextEditByNoteID[noteID] != nil
    }
#endif

    func refreshedNote(withID noteID: UUID) -> Note? {
        fetchNote(withID: noteID)
    }


    func editorUsesStructuralFormattingAuthority(for note: Note) -> Bool {
        structuralFormattingRecord(noteID: note.id)?.markFormatVersion
            == NoteStructuralFormattingPersistence.schemaVersion
    }

    func editorStructuralFormattingProjection(
        for note: Note
    ) -> NoteStructuralFormattingProjection? {
        guard let record = structuralFormattingRecord(noteID: note.id),
              record.markFormatVersion ==
                NoteStructuralFormattingPersistence.schemaVersion,
              let sequence = try? NoteSequenceStatePersistenceCodec
                .decodeStructurallyValidatedState(
                    record: record,
                    noteID: note.id
                ),
              let marks = try? NoteStructuralFormattingPersistence.decode(
                record: record,
                pairedWith: sequence
              ),
              let spans = try? marks.visibleProjection(in: sequence) else {
            return nil
        }

        return NoteStructuralFormattingProjection(
            plainText: sequence.visibleText,
            runs: spans.map {
                NoteStructuralFormattingProjectionRun(
                    startUTF16Offset: $0.startUTF16Offset,
                    utf16Length: $0.utf16Length,
                    assignments: $0.assignments
                )
            }
        )
    }

    func editorRichTextContentData(for note: Note) -> Data? {
        guard editorUsesStructuralFormattingAuthority(for: note) else {
            return note.richTextContentData
        }
        guard let projection = editorStructuralFormattingProjection(
            for: note
        ) else {
            // Schema 1 is authoritative. A corrupt structural state must never
            // fall back to presentation bytes that could hide the corruption.
            return nil
        }

        let attributed = EditorStructuralFormattingAdapter.render(
            projection: projection,
            baseBodyFont: EditorTypography.defaultTextFont,
            traitCollection: UITraitCollection.current
        )
        return RTFCoding.encode(attributed)
    }

    private func structuralFormattingRecord(
        noteID: UUID
    ) -> NoteSequenceStateRecord? {
        let requestedNoteID = noteID
        var descriptor = FetchDescriptor<NoteSequenceStateRecord>(
            predicate: #Predicate { $0.noteID == requestedNoteID }
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    @discardableResult
    func commitNoteEdit(
        _ note: Note,
        title: String,
        content: String,
        richTextContentData: Data? = nil
    ) -> Bool {
        guard mayMutateNote(note) else { return false }
        // Activated notes must commit body + anchored sequence in one transaction.
        // No caller is authorized to bypass this mode gate for legacy persistence.
        guard !SyncBatchAnchoredPayloadCapability.isEnabled else {
            syncBatchErrorMessage = "Unable to save the latest edit through the legacy editor path."
            return false
        }
        guard note.deletedAt == nil else { return false }
        let oldTitle = note.title
        let oldContent = note.content
        let oldRichTextContentData = note.richTextContentData
        let oldModifiedAt = note.modifiedAt
        let hasTitleOrBodyMutation = oldTitle != title
            || !NoteSequenceStateExactText.matches(oldContent, content)
        let hasPresentationCacheMutation = oldRichTextContentData != richTextContentData
        guard hasTitleOrBodyMutation || hasPresentationCacheMutation else { return true }
        let modifiedAt = Date.now
        let preparedEdit: PreparedLocalNoteEdit
        do {
            preparedEdit = try prepareLocalNoteEdit(
                noteID: note.id,
                oldTitle: oldTitle,
                newTitle: title,
                oldBody: oldContent,
                newBody: content,
                modifiedAt: modifiedAt
            )
        } catch {
            syncBatchErrorMessage = "Unable to capture local sync evidence for the latest edit."
            return false
        }
        note.title = title
        note.content = content
        note.richTextContentData = richTextContentData
        note.modifiedAt = hasTitleOrBodyMutation ? modifiedAt : oldModifiedAt
        do {
            try saveContext()
        } catch {
            note.title = oldTitle
            note.content = oldContent
            note.richTextContentData = oldRichTextContentData
            note.modifiedAt = oldModifiedAt
            syncBatchErrorMessage = "Unable to save the latest edit."
            return false
        }
        if oldTitle != title
            || !NoteSequenceStateExactText.matches(oldContent, content) {
            recordActiveNoteTextEdited(note)
        }
        recordPreparedLocalNoteEdit(preparedEdit)
        return true
    }

    @discardableResult
    func commitNoteEditForProduction(
        _ note: Note,
        title: String,
        content: String,
        richTextContentData: Data? = nil,
        structuralFormattingProjection: NoteStructuralFormattingProjection? = nil
    ) async -> Bool {
        await commitNoteEditCore(
            note,
            title: title,
            content: content,
            richTextContentData: richTextContentData,
            structuralFormattingProjection: structuralFormattingProjection,
            activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled,
            operationIDReserver: MyRAMSyncOperationIDAllocator.shared
        )
    }

    @discardableResult
    func acceptEditorLifecycleSnapshot(
        _ note: Note,
        title: String,
        content: String,
        richTextContentData: Data?,
        structuralFormattingProjection: NoteStructuralFormattingProjection? = nil,
        generation: UUID
    ) -> Bool {
        guard mayMutateNote(note) else { return false }
        let snapshot = NoteEditorLifecycleSnapshot(
            noteID: note.id,
            title: title,
            body: content,
            richTextContentData: richTextContentData,
            structuralFormattingProjection: structuralFormattingProjection,
            generation: generation
        )
        guard SyncBatchAnchoredPayloadCapability.isEnabled else {
            if editorLifecyclePersistence.acceptIfOwned(snapshot) {
                return true
            }
            let committed = commitNoteEdit(
                note,
                title: title,
                content: content,
                richTextContentData: richTextContentData
            )
            if committed {
                recordNoteEdited(note)
                resumePendingConvergencePresentationIfNeeded()
                return true
            }
            editorLifecyclePersistence.accept(snapshot)
            return true
        }
        editorLifecyclePersistence.accept(snapshot)
        return true
    }

    func retryAllEditorLifecyclePersistence() {
        editorLifecyclePersistence.retryAll()
    }

    func awaitEditorLifecyclePersistence(noteID: UUID) async -> Bool {
        return await editorLifecyclePersistence.awaitDurableCompletion(noteID: noteID)
    }

    @discardableResult
    func commitNoteEditCore(
        _ note: Note,
        title: String,
        content: String,
        richTextContentData: Data? = nil,
        structuralFormattingProjection: NoteStructuralFormattingProjection? = nil,
        activationEnabled: Bool,
        operationIDReserver: any SyncOperationIDReserving
    ) async -> Bool {
        guard mayMutateNote(note) else { return false }
        guard activationEnabled else {
            return commitNoteEdit(
                note,
                title: title,
                content: content,
                richTextContentData: richTextContentData
            )
        }
        guard note.deletedAt == nil else { return false }
        let oldTitle = note.title
        let oldContent = note.content
        let oldRichTextContentData = note.richTextContentData
        let oldModifiedAt = note.modifiedAt
        let modifiedAt = Date.now
        var stagedStructuralMutation: (
            snapshot: NoteSequenceStateMutationSnapshot,
            finalState: SyncTextSequenceState,
            finalMarkState: SyncTextMarkState
        )?
        let prepared: PreparedLocalNoteEdit
        do {
            prepared = try await prepareAnchoredLocalNoteEdit(
                note: note,
                newTitle: title,
                newBody: content,
                modifiedAt: modifiedAt,
                structuralFormattingProjection: structuralFormattingProjection,
                operationIDReserver: operationIDReserver
            )
            let hasTitleOrBodyMutation = !prepared.capturedChanges.isEmpty
            let hasStructuralFormattingMutation =
                prepared.structuralSnapshot?.markState != prepared.finalStructuralMarkState
            let hasPresentationCacheMutation = structuralFormattingProjection != nil
                && oldRichTextContentData != richTextContentData
            guard hasTitleOrBodyMutation || hasStructuralFormattingMutation
                || hasPresentationCacheMutation else {
                // The editor can flush an identical snapshot after a prior successful
                // save. With no authoritative mutation there is no sync operation
                // to carry a new modifiedAt, so keep the committed timestamp.
                return true
            }
            note.title = title
            note.modifiedAt = (hasTitleOrBodyMutation || hasStructuralFormattingMutation)
                ? modifiedAt : oldModifiedAt
            if let snapshot = prepared.structuralSnapshot,
               let finalState = prepared.finalStructuralState,
               let finalMarkState = prepared.finalStructuralMarkState {
                let staged = try NoteSequenceStateFullBodyIntegration
                    .stageSuppliedStateAndStructuralFormattingMutation(
                        of: note,
                        expected: snapshot,
                        newBody: content,
                        finalState: finalState,
                        finalMarkState: finalMarkState,
                        in: context
                    )
                if staged.textChanged || staged.markChanged {
                    stagedStructuralMutation = (snapshot, finalState, finalMarkState)
                }
                if structuralFormattingProjection != nil {
                    // The editor produced this cache from its canonical structural
                    // projection; unsupported attributed input has already been stripped.
                    note.richTextContentData = richTextContentData
                } else if staged.textChanged || staged.markChanged {
                    // Without a canonical platform projection, stale presentation
                    // bytes must not survive an authority mutation.
                    note.richTextContentData = nil
                } else {
                    note.richTextContentData = oldRichTextContentData
                }
            }
            try saveContext()
        } catch {
            // A global context rollback would erase unrelated pending changes.
            // Restore only this editor's staged authority, as the macOS editor does.
            if let stagedStructuralMutation {
                do {
                    try NoteSequenceStateFullBodyIntegration
                        .restoreSuppliedStateAndStructuralFormattingMutationAfterFailedSave(
                            of: note,
                            expected: stagedStructuralMutation.snapshot,
                            failedFinalState: stagedStructuralMutation.finalState,
                            failedFinalMarkState: stagedStructuralMutation.finalMarkState,
                            in: context
                        )
                } catch {
                    // An unprovable restore cannot be allowed into a later save.
                    // In this exceptional case, discard the entire context transaction.
                    context.rollback()
                    startupQuarantinedNoteIDs.insert(note.id)
                    syncBatchErrorMessage = "The failed edit could not be safely restored. Reopen MyRAM before editing this note."
                    return false
                }
            }
            note.title = oldTitle
            note.content = oldContent
            note.richTextContentData = oldRichTextContentData
            note.modifiedAt = oldModifiedAt
            syncBatchErrorMessage = "Unable to save the latest edit."
            return false
        }
        if oldTitle != title
            || !NoteSequenceStateExactText.matches(oldContent, content) {
            recordActiveNoteTextEdited(note)
        }
        recordPreparedLocalNoteEdit(prepared)
        return true
    }

    /// The editor first makes its draft durable and supplies the exact displayed
    /// body and ownership check. Publication happens in the atomic owner's
    /// synchronous post-save callback, not in an ordinary editor mutation.
    @discardableResult
    func commitPinnedTextTransfer(
        noteID: UUID, expectedBody: String, request: MacLegacyOutboundOwner.TransferRequest,
        operationIDReserver: any SyncOperationIDReserving = MyRAMSyncOperationIDAllocator.shared,
        validateEditor: () -> Bool = { true }, didCommit: (Note) -> Void = { _ in }
    ) async throws -> Bool {
        guard !isStartupSyncRecoveryPending, !isApplyingRemoteSyncChange,
              let note = fetchNote(withID: noteID), note.deletedAt == nil,
              mayMutateNote(note) else {
            throw MacLegacyOutboundOwner.AdmissionError.missingNote
        }
        let changed = try await pinnedTextOutboundOwner.captureAndCommitTransfer(
            noteID: noteID, expectedBody: expectedBody, request: request,
            operationIDReserver: operationIDReserver,
            validateEditor: {
                !self.isStartupSyncRecoveryPending && !self.isApplyingRemoteSyncChange &&
                    self.mayMutateNote(note) && validateEditor()
            }, didCommit: didCommit
        )
        if changed {
            recordActiveNoteTextEdited(note)
            recordNoteEdited(note)
            refreshCurrentFolderContent()
            // Publication is requested only after the complete durable group
            // has been committed. The transport consumes the existing journal.
            (syncController as? PendingSyncQueueAdministrating)?.flushAllOutboundWork()
        }
        // Do not enqueue body/marker changes or an ordinary note snapshot.
        // The single SwiftData transaction already owns every component.
        return changed
    }

    func addPinnedThought(to note: Note, text: String = "") -> PinnedThought? {
        guard note.deletedAt == nil, mayMutateNote(note) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextOrder = ((note.pinnedThoughts.map(\.order).max()) ?? -1) + 1
        let thought = PinnedThought(text: trimmed, order: nextOrder, note: note)
        context.insert(thought)
        note.pinnedThoughts.append(thought)
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        recordPinnedThoughtSyncChange(thought)
        recordNoteSyncChange(note)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
        return thought
    }

    func updatePinnedThought(_ thought: PinnedThought, text: String) {
        guard mayMutateNote(thought.note) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard thought.text != trimmed else { return }
        thought.text = trimmed
        thought.modifiedAt = .now
        thought.note?.modifiedAt = .now
        thought.note?.folder?.modifiedAt = .now
        try? context.save()
        recordPinnedThoughtSyncChange(thought)
        if let note = thought.note {
            recordNoteSyncChange(note)
        }
        if let folder = thought.note?.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func setPinnedThoughtCollapsed(_ thought: PinnedThought, isCollapsed: Bool) {
        guard mayMutateNote(thought.note) else { return }
        guard thought.isCollapsed != isCollapsed else { return }
        thought.isCollapsed = isCollapsed
        thought.modifiedAt = .now
        thought.note?.modifiedAt = .now
        try? context.save()
        recordPinnedThoughtSyncChange(thought)
        if let note = thought.note {
            recordNoteSyncChange(note)
        }
        refreshCurrentFolderContent()
    }

    func isPinnedThoughtsSectionExpanded(for note: Note) -> Bool {
        pinnedThoughtExpansionByNoteID[note.id] ?? false
    }

    func setPinnedThoughtsSectionExpanded(_ isExpanded: Bool, for note: Note) {
        pinnedThoughtExpansionByNoteID[note.id] = isExpanded
    }

    func movePinnedThought(_ thought: PinnedThought, direction: PinnedThoughtMoveDirection) {
        guard let note = thought.note, mayMutateNote(note) else { return }
        var orderedThoughts = sortedPinnedThoughts(for: note)
        guard let currentIndex = orderedThoughts.firstIndex(where: { $0.id == thought.id }) else { return }
        let targetIndex: Int
        switch direction {
        case .up:
            targetIndex = currentIndex - 1
        case .down:
            targetIndex = currentIndex + 1
        }
        guard orderedThoughts.indices.contains(targetIndex) else { return }
        orderedThoughts.swapAt(currentIndex, targetIndex)
        for (index, orderedThought) in orderedThoughts.enumerated() {
            orderedThought.order = index
            orderedThought.modifiedAt = .now
        }
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        for orderedThought in orderedThoughts {
            recordPinnedThoughtSyncChange(orderedThought)
        }
        recordNoteSyncChange(note)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func movePinnedThought(_ thought: PinnedThought, before targetThought: PinnedThought) {
        guard let note = thought.note,
              mayMutateNote(note),
              targetThought.note?.id == note.id,
              thought.id != targetThought.id else { return }
        var orderedThoughts = sortedPinnedThoughts(for: note)
        guard let currentIndex = orderedThoughts.firstIndex(where: { $0.id == thought.id }),
              let targetIndex = orderedThoughts.firstIndex(where: { $0.id == targetThought.id }) else { return }
        let movedThought = orderedThoughts.remove(at: currentIndex)
        let adjustedTargetIndex = currentIndex < targetIndex ? targetIndex - 1 : targetIndex
        orderedThoughts.insert(movedThought, at: adjustedTargetIndex)
        for (index, orderedThought) in orderedThoughts.enumerated() {
            orderedThought.order = index
            orderedThought.modifiedAt = .now
        }
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        for orderedThought in orderedThoughts {
            recordPinnedThoughtSyncChange(orderedThought)
        }
        recordNoteSyncChange(note)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func movePinnedThought(_ thought: PinnedThought, toIndex targetIndex: Int) {
        guard let note = thought.note, mayMutateNote(note) else { return }
        var orderedThoughts = sortedPinnedThoughts(for: note)
        guard let currentIndex = orderedThoughts.firstIndex(where: { $0.id == thought.id }) else { return }
        let clampedTargetIndex = min(max(targetIndex, 0), orderedThoughts.count)
        guard clampedTargetIndex != currentIndex,
              clampedTargetIndex != currentIndex + 1 else { return }

        let movedThought = orderedThoughts.remove(at: currentIndex)
        let adjustedTargetIndex = clampedTargetIndex > currentIndex
            ? clampedTargetIndex - 1
            : clampedTargetIndex

        orderedThoughts.insert(movedThought, at: adjustedTargetIndex)
        for (index, orderedThought) in orderedThoughts.enumerated() {
            orderedThought.order = index
            orderedThought.modifiedAt = .now
        }
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        for orderedThought in orderedThoughts {
            recordPinnedThoughtSyncChange(orderedThought)
        }
        recordNoteSyncChange(note)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func unpinThought(_ thought: PinnedThought) {
        deletePinnedParagraph(thought)
    }

    func deletePinnedParagraph(_ thought: PinnedThought) {
        let note = thought.note
        guard mayMutateNote(note) else { return }
        let originalModifiedAt = thought.modifiedAt
        var snapshot: SyncConflictStoreSnapshot?
        let deletionPayload: MyRAMPinnedThoughtSyncPayload
        do {
            try saveContext()
            snapshot = try syncConflictStore.snapshot()
            thought.modifiedAt = .now
            deletionPayload = MyRAMPinnedThoughtSyncPayload(thought: thought, isDeleted: true)
            if !hasActivePinnedTextConflict(thought) {
                try syncConflictStore.saveRemoteBaselineChecked(SyncRemoteTextBaseline(
                    entityType: .pinnedThought, entityID: thought.id, field: .pinnedText,
                    text: thought.text, richTextContentData: nil,
                    modifiedAt: thought.modifiedAt, originDeviceID: nil, isDeleted: true
                ))
            }
        } catch {
            thought.modifiedAt = originalModifiedAt
            if let snapshot {
                do { try syncConflictStore.restore(snapshot) } catch {
                    syncBatchErrorMessage = "Unable to restore pinned text deletion metadata."
                    return
                }
            }
            syncBatchErrorMessage = "Unable to preserve the pinned text deletion."
            return
        }
        note?.pinnedThoughts.removeAll { $0.id == thought.id }
        context.delete(thought)
        reorderPinnedThoughts(for: note)
        note?.modifiedAt = .now
        note?.folder?.modifiedAt = .now
        do {
            try saveContext()
        } catch {
            context.rollback()
            if let snapshot {
                do { try syncConflictStore.restore(snapshot) } catch {
                    syncBatchErrorMessage = "Unable to restore pinned text deletion metadata."
                    return
                }
            }
            syncBatchErrorMessage = "Unable to delete the pinned text."
            return
        }
        recordPinnedThoughtSyncDeletion(deletionPayload)
        if let note { recordNoteSyncChange(note) }
        if let folder = note?.folder { recordFolderSyncChange(folder) }
        refreshCurrentFolderContent()
    }

    func sortedPinnedThoughts(for note: Note) -> [PinnedThought] {
        note.pinnedThoughts.sorted {
            if $0.order != $1.order {
                return $0.order < $1.order
            }
            return $0.createdAt < $1.createdAt
        }
    }

    func activeSyncConflicts(for note: Note) -> [SyncConflictVersion] {
        syncConflictService.activeConflicts(for: note, in: syncConflicts)
    }

    func localText(forSyncConflict conflict: SyncConflictVersion) -> String {
        switch conflict.field {
        case .noteTitle:
            return fetchNote(withID: conflict.entityID)?.title ?? conflict.localText
        case .noteContent:
            return fetchNote(withID: conflict.entityID)?.content ?? conflict.localText
        case .folderTitle:
            return fetchFolder(withID: conflict.entityID)?.name ?? conflict.localText
        case .pinnedText:
            return fetchPinnedThought(withID: conflict.entityID)?.text ?? conflict.localText
        }
    }

    func syncConflictForCurrentReview(_ conflict: SyncConflictVersion) -> SyncConflictVersion {
        do {
            let current = try syncConflictService.conflictForCurrentReviewChecked(conflict)
            syncConflicts = syncConflictService.activeConflicts()
            syncConflictResolutionFailureCode = nil
            return current
        } catch {
            syncConflictResolutionFailureCode = Self.redactedConflictResolutionFailureCode(error)
            return conflict
        }
    }

    func markSyncConflictReviewed(_ conflict: SyncConflictVersion, completion: @escaping (Bool) -> Void = { _ in }) {
        performCheckedSyncConflictResolution(conflict, action: .keepLocal, completion: completion)
    }

    func restoreSyncConflict(_ conflict: SyncConflictVersion, completion: @escaping (Bool) -> Void = { _ in }) {
        performCheckedSyncConflictResolution(conflict, action: .acceptIncoming, completion: completion)
    }

    func saveMergedSyncConflict(_ conflict: SyncConflictVersion, mergedText: String, completion: @escaping (Bool) -> Void = { _ in }) {
        performCheckedSyncConflictResolution(conflict, action: .merged(mergedText), completion: completion)
    }

    func discardSyncConflict(_ conflict: SyncConflictVersion) {
        performCheckedSyncConflictResolution(conflict, action: .keepLocal)
    }

    private enum CheckedSyncConflictAction {
        case keepLocal
        case acceptIncoming
        case merged(String)
    }

    private func performCheckedSyncConflictResolution(
        _ conflict: SyncConflictVersion,
        action: CheckedSyncConflictAction,
        completion: @escaping (Bool) -> Void = { _ in }
    ) {
        guard !isResolvingSyncConflict else {
            completion(false)
            return
        }
        isResolvingSyncConflict = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { isResolvingSyncConflict = false }
            syncConflictResolutionFailureCode = nil
            let publisher: ((MyRAMSyncConflictPayload) async throws -> Void)? = syncController.map { controller in
                { payload in try await controller.publishConflictResolutionChecked(payload) }
            }
            let result: SyncConflictRestoreResult
            do {
                switch action {
                case .keepLocal:
                    result = try await syncConflictService.keepLocalChecked(
                        conflict,
                        activeNoteID: currentNote?.id,
                        publishResolution: publisher
                    )
                case .acceptIncoming:
                    result = try await syncConflictService.acceptIncomingChecked(
                        conflict,
                        activeNoteID: currentNote?.id,
                        publishResolution: publisher
                    )
                case .merged(let text):
                    result = try await syncConflictService.saveMergedTextChecked(
                        conflict,
                        text: text,
                        activeNoteID: currentNote?.id,
                        publishResolution: publisher
                    )
                }
            } catch {
                syncConflicts = syncConflictService.activeConflicts()
                syncConflictResolutionFailureCode = Self.redactedConflictResolutionFailureCode(error)
                completion(false)
                return
            }
            syncConflicts = result.conflicts
            if result.shouldRefreshActiveNote {
                publishActiveEditorReload(noteID: conflict.entityID, reason: .unsupportedIntegratedChange)
            }
            refreshCurrentFolderContent()
            if let bootstrapController = syncController as? MyRAMSyncBootstrapConfiguring {
                await bootstrapController.resumeBootstrapAfterConflictResolution()
            }
            resumePendingConvergencePresentationIfNeeded()
            syncConflictResolutionFailureCode = nil
            completion(true)
        }
    }

    func clearSyncConflictResolutionFailure() {
        syncConflictResolutionFailureCode = nil
    }

    static func redactedConflictResolutionFailureCode(_ error: Error) -> String {
        if let failure = error as? MyRAMSyncConflictResolutionError {
            return String(describing: failure)
        }
        if let failure = error as? SyncBootstrapStructuralConflictStoreError {
            return "structuralStore." + String(describing: failure)
        }
        if let failure = error as? NoteSequenceStateStoreError {
            // Associated values can contain entire note bodies or identities.
            switch failure {
            case .visibleBodyChanged: return "localHistory.visibleBodyChanged"
            case .corruptState: return "localHistory.corruptState"
            case .corruptMarkState: return "localHistory.corruptMarkState"
            case .expectedRowButRowIsMissing: return "localHistory.missingRow"
            case .staleRevision: return "localHistory.staleRevision"
            case .staleMarkRevision: return "localHistory.staleMarkRevision"
            default: return "localHistory.validationFailed"
            }
        }
        return "resolutionFailed"
    }

    func addPhotoAttachment(to note: Note, imageData: Data) {
        guard note.deletedAt == nil, mayMutateNote(note) else { return }
        let attachment = NotePhotoAttachment(imageData: imageData, note: note)
        context.insert(attachment)
        note.photoAttachments.append(attachment)
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        recordNoteSyncChange(note)
        recordPhotoAttachmentSyncChange(attachment, updatedAt: note.modifiedAt)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    private func reorderPinnedThoughts(for note: Note?) {
        guard let note else { return }
        let orderedThoughts = sortedPinnedThoughts(for: note)
        for (index, thought) in orderedThoughts.enumerated() {
            thought.order = index
        }
    }

    func removePhotoAttachment(_ attachment: NotePhotoAttachment, from note: Note) {
        guard note.deletedAt == nil, mayMutateNote(note) else { return }
        let deletionPayload = MyRAMPhotoAttachmentSyncPayload(attachment: attachment, isDeleted: true)
        note.photoAttachments.removeAll { $0.id == attachment.id }
        context.delete(attachment)
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        recordNoteSyncChange(note)
        recordPhotoAttachmentSyncDeletion(deletionPayload, updatedAt: note.modifiedAt)
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

    func deleteNote(_ note: Note) {
        guard mayMutateNote(note) else { return }
        let snapshot = NoteDeletionUndoSnapshot(
            noteID: note.id,
            previousDeletedAt: note.deletedAt,
            previousFolderID: note.folder?.id
        )
        note.deletedAt = .now
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        recordSyncBatchChange(SyncConvergenceCapturedLocalChange(
            change: IPhoneSyncBatchCaptureHook.lifecycleChanged(note),
            evidence: nil
        ))
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        recordUndoAction(.noteDeletion(snapshot))
        refreshCurrentFolderContent()
        if currentNote?.id == note.id {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }
    }

    func moveNote(_ note: Note, to destinationFolder: Folder?) {
        guard note.deletedAt == nil, mayMutateNote(note) else { return }
        if note.folder?.id == destinationFolder?.id { return }
        let previousFolderID = note.folder?.id
        let destinationFolderID = destinationFolder?.id

        note.folder?.modifiedAt = .now
        destinationFolder?.modifiedAt = .now
        note.folder = destinationFolder
        note.modifiedAt = .now
        try? context.save()
        recordNoteSyncChange(note)
        if let previousFolder = previousFolderID.flatMap(fetchFolder(withID:)) {
            recordFolderSyncChange(previousFolder)
        }
        if let destinationFolder {
            recordFolderSyncChange(destinationFolder)
        }
        recordUndoAction(.noteMove(NoteMoveUndoSnapshot(
            noteID: note.id,
            sourceFolderID: previousFolderID,
            destinationFolderID: destinationFolderID
        )))
        refreshCurrentFolderContent()
    }

    func restoreNote(_ note: Note) {
        guard mayMutateNote(note) else { return }
        do {
            _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                for: note,
                in: context
            )
            note.deletedAt = nil
            note.modifiedAt = .now
            note.folder?.modifiedAt = .now
            try saveContext()
        } catch {
            context.rollback()
            syncBatchErrorMessage = "Unable to restore the note."
            return
        }
        recordSyncBatchChange(SyncConvergenceCapturedLocalChange(
            change: IPhoneSyncBatchCaptureHook.lifecycleChanged(note),
            evidence: nil
        ))
        // Restoration changes the parent's lifecycle, not the retained children's
        // edit identities or timestamps. Send each child through its existing
        // ordinary sync owner so a peer missing that retained state can recover it.
        for pinnedText in sortedPinnedThoughts(for: note) {
            recordPinnedThoughtSyncChange(pinnedText)
        }
        if let folder = note.folder {
            recordFolderSyncChange(folder)
        }
        refreshCurrentFolderContent()
    }

#if DEBUG
    func generateDemoNotes() {
        let selectedDemoNoteID = currentNote?.id
        DebugDemoDataGenerator.generateDemoNotes(in: context)
        currentFolder = nil
        if let selectedDemoNoteID, DebugDemoDataGenerator.demoNoteIDs.contains(selectedDemoNoteID) {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }
        refreshCurrentFolderContent()
    }

    func clearDemoNotes() {
        DebugDemoDataGenerator.clearDemoNotes(in: context)
        if let currentNote, DebugDemoDataGenerator.demoNoteIDs.contains(currentNote.id) {
            self.currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }
        refreshCurrentFolderContent()
    }
#endif

    func permanentlyDeleteNote(_ note: Note) {
        guard mayMutateNote(note) else { return }
        let noteID = note.id
        do {
            try NoteSequenceStateFullBodyIntegration
                .permanentlyDeleteNoteAndStructuralAuthority(
                    note,
                    in: context
                )
        } catch {
            syncBatchErrorMessage =
                "Unable to permanently delete the note and its structural state."
            return
        }

        removeUndoHistoryReferencingDeletedNote(noteID: noteID)
        do {
            try pendingLocalConvergenceBatches
                .removeTerminalStructuralMarkObligations(for: noteID)
        } catch {
            syncBatchErrorMessage =
                "The note was deleted, but pending formatting cleanup must retry."
        }
        refreshCurrentFolderContent()
        if currentNote?.id == noteID {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }
    }

    private func sortNotes(_ lhs: Note, _ rhs: Note) -> Bool {
        let lhsPinned = lhs.isPinned ?? false
        let rhsPinned = rhs.isPinned ?? false
        if lhsPinned != rhsPinned {
            return lhsPinned && !rhsPinned
        }
        if lhs.modifiedAt != rhs.modifiedAt {
            return lhs.modifiedAt > rhs.modifiedAt
        }
        return lhs.createdAt > rhs.createdAt
    }

    private func recordUndoAction(_ action: UndoAction) {
        redoStack.removeAll()
        undoStack.append(action)
    }

    private func undoNoteCreation(using snapshot: NoteCreationUndoSnapshot) {
        guard let note = fetchNote(withID: snapshot.noteID), mayMutateNote(note) else {
            refreshCurrentFolderContent()
            return
        }

        note.deletedAt = .now
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        refreshCurrentFolderContent()
        if currentNote?.id == note.id {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }
    }

    private func redoNoteCreation(using snapshot: NoteCreationUndoSnapshot) -> Bool {
        guard let note = fetchNote(withID: snapshot.noteID) else {
            refreshCurrentFolderContent()
            return true
        }

        do {
            _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                for: note,
                in: context
            )
            note.deletedAt = nil
            note.folder = snapshot.folderID.flatMap(fetchFolder(withID:))
            note.modifiedAt = .now
            note.folder?.modifiedAt = .now
            try saveContext()
        } catch {
            context.rollback()
            syncBatchErrorMessage = "Unable to redo note creation."
            return false
        }
        refreshCurrentFolderContent()
        return true
    }

    private func undoFolderCreation(using snapshot: FolderCreationUndoSnapshot) {
        guard let folder = fetchFolder(withID: snapshot.folderID) else {
            refreshCurrentFolderContent()
            return
        }

        let parentFolder = folder.parentFolder
        for childFolder in Array(folder.childFolders) {
            childFolder.parentFolder = parentFolder
            childFolder.modifiedAt = .now
        }
        for note in Array(folder.notes) {
            note.folder = parentFolder
            note.modifiedAt = .now
        }
        parentFolder?.modifiedAt = .now

        if currentFolder?.id == folder.id {
            currentFolder = parentFolder
        }

        context.delete(folder)
        try? context.save()
        refreshCurrentFolderContent()
    }

    private func redoFolderCreation(using snapshot: FolderCreationUndoSnapshot) {
        if fetchFolder(withID: snapshot.folderID) != nil {
            refreshCurrentFolderContent()
            return
        }

        let folder = Folder(
            name: snapshot.name,
            parentFolder: snapshot.parentFolderID.flatMap(fetchFolder(withID:))
        )
        folder.id = snapshot.folderID
        folder.createdAt = snapshot.createdAt
        folder.modifiedAt = snapshot.modifiedAt
        context.insert(folder)
        folder.parentFolder?.modifiedAt = .now
        try? context.save()
        refreshCurrentFolderContent()
    }

    private func undoNoteMove(using snapshot: NoteMoveUndoSnapshot) {
        applyNoteMove(
            noteID: snapshot.noteID,
            destinationFolderID: snapshot.sourceFolderID
        )
    }

    private func redoNoteMove(using snapshot: NoteMoveUndoSnapshot) {
        applyNoteMove(
            noteID: snapshot.noteID,
            destinationFolderID: snapshot.destinationFolderID
        )
    }

    private func applyNoteMove(noteID: UUID, destinationFolderID: UUID?) {
        guard let note = fetchNote(withID: noteID),
              note.deletedAt == nil, mayMutateNote(note) else {
            refreshCurrentFolderContent()
            return
        }

        let destinationFolder = destinationFolderID.flatMap(fetchFolder(withID:))
        note.folder?.modifiedAt = .now
        destinationFolder?.modifiedAt = .now
        note.folder = destinationFolder
        note.modifiedAt = .now
        try? context.save()
        refreshCurrentFolderContent()
    }

    private func undoNoteDeletion(using snapshot: NoteDeletionUndoSnapshot) -> Bool {
        guard let note = fetchNote(withID: snapshot.noteID) else {
            refreshCurrentFolderContent()
            return true
        }

        do {
            _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                for: note,
                in: context
            )
            note.deletedAt = snapshot.previousDeletedAt
            note.folder = snapshot.previousFolderID.flatMap(fetchFolder(withID:))
            note.modifiedAt = .now
            note.folder?.modifiedAt = .now
            try saveContext()
        } catch {
            context.rollback()
            syncBatchErrorMessage = "Unable to undo note deletion."
            return false
        }
        refreshCurrentFolderContent()
        return true
    }

    private func redoNoteDeletion(using snapshot: NoteDeletionUndoSnapshot) {
        guard let note = fetchNote(withID: snapshot.noteID), mayMutateNote(note) else {
            refreshCurrentFolderContent()
            return
        }

        note.deletedAt = .now
        note.modifiedAt = .now
        note.folder?.modifiedAt = .now
        try? context.save()
        refreshCurrentFolderContent()
        if currentNote?.id == note.id {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }
    }

    private func undoFolderDeletion(using snapshot: FolderDeletionUndoSnapshot) -> Bool {
        let notesToRestore = snapshot.noteMoves.compactMap {
            fetchNote(withID: $0.noteID)
        }
        guard notesToRestore.allSatisfy({ mayMutateNote($0) }) else { return false }
        do {
            for note in notesToRestore {
                _ = try NoteSequenceStateFullBodyIntegration.ensureCurrentBodyState(
                    for: note,
                    in: context
                )
            }
        } catch {
            context.rollback()
            syncBatchErrorMessage = "Unable to undo folder deletion."
            return false
        }
        var recreatedFolders: [UUID: Folder] = [:]

        for folderRecord in snapshot.folders.sorted(by: { $0.depth < $1.depth }) {
            let parentFolder = folderRecord.parentFolderID.flatMap { parentID in
                recreatedFolders[parentID] ?? fetchFolder(withID: parentID)
            }
            let folder = Folder(name: folderRecord.name, parentFolder: parentFolder)
            folder.id = folderRecord.id
            folder.createdAt = folderRecord.createdAt
            folder.modifiedAt = folderRecord.modifiedAt
            context.insert(folder)
            recreatedFolders[folder.id] = folder
        }

        for noteMove in snapshot.noteMoves {
            guard let note = fetchNote(withID: noteMove.noteID) else { continue }
            note.folder = noteMove.originalFolderID.flatMap { folderID in
                recreatedFolders[folderID] ?? fetchFolder(withID: folderID)
            }
            note.deletedAt = noteMove.previousDeletedAt
            note.modifiedAt = .now
        }

        do {
            try saveContext()
        } catch {
            context.rollback()
            syncBatchErrorMessage = "Unable to undo folder deletion."
            return false
        }
        refreshCurrentFolderContent()
        return true
    }

    private func redoFolderDeletion(using snapshot: FolderDeletionUndoSnapshot) {
        guard !snapshot.noteMoves.contains(where: {
            startupQuarantinedNoteIDs.contains($0.noteID)
        }) else {
            syncBatchErrorMessage = "A protected note prevents this folder action."
            return
        }
        let deletedAt = Date()
        let folderIDs = Set(snapshot.folders.map(\.id))
        let rootFolderRecord = snapshot.folders.min { $0.depth < $1.depth }
        let targetFolder = rootFolderRecord?.parentFolderID.flatMap(fetchFolder(withID:))

        if let currentFolder, folderIDs.contains(currentFolder.id) {
            self.currentFolder = targetFolder
        }

        if !snapshot.preserveNotes,
           let selectedFolderID = currentNote?.folder?.id,
           folderIDs.contains(selectedFolderID) {
            currentNote = nil
            UserDefaults.standard.removeObject(forKey: "lastNoteID")
        }

        for noteMove in snapshot.noteMoves {
            guard let note = fetchNote(withID: noteMove.noteID) else { continue }
            note.folder?.modifiedAt = deletedAt
            note.folder = nil
            note.deletedAt = snapshot.preserveNotes ? noteMove.previousDeletedAt : deletedAt
            note.modifiedAt = deletedAt
        }

        for folderRecord in snapshot.folders.sorted(by: { $0.depth > $1.depth }) {
            guard let folder = fetchFolder(withID: folderRecord.id) else { continue }
            context.delete(folder)
        }

        try? context.save()
        refreshCurrentFolderContent()
    }

    private func buildFolderDeletionSnapshot(
        for folders: [Folder],
        folderIDs: Set<UUID>,
        preserveNotes: Bool
    ) -> FolderDeletionUndoSnapshot {
        let folderSnapshots = folders.map {
            FolderUndoSnapshot(
                id: $0.id,
                name: $0.name,
                createdAt: $0.createdAt,
                modifiedAt: $0.modifiedAt,
                parentFolderID: $0.parentFolder?.id,
                depth: depth(for: $0)
            )
        }

        let allNotes = (try? context.fetch(FetchDescriptor<Note>())) ?? []
        let noteMoves = allNotes
            .filter { note in
                guard let folderID = note.folder?.id else { return false }
                return folderIDs.contains(folderID)
            }
            .map {
                NoteFolderUndoSnapshot(
                    noteID: $0.id,
                    originalFolderID: $0.folder?.id,
                    previousDeletedAt: $0.deletedAt
                )
            }

        return FolderDeletionUndoSnapshot(
            folders: folderSnapshots,
            noteMoves: noteMoves,
            preserveNotes: preserveNotes
        )
    }

    private func depth(for folder: Folder) -> Int {
        var depth = 0
        var cursor = folder.parentFolder
        while cursor != nil {
            depth += 1
            cursor = cursor?.parentFolder
        }
        return depth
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

    private func recordNoteSyncChange(_ note: Note, operation: SyncOperation = .upsert) {
        guard !isApplyingRemoteSyncChange,
              !hasActiveNoteTextConflict(note),
              let payload = try? MyRAMSyncPayloadCoding.encode(
                MyRAMLegacySyncPayloadBuilder.notePayload(note: note, conflictStore: syncConflictStore)
              ) else { return }

        syncController?.recordLocalChange(
            entityType: .item,
            entityID: note.id.uuidString,
            operation: operation,
            payload: payload,
            updatedAt: note.modifiedAt
        )
    }

    private func prepareLocalNoteEdit(
        noteID: UUID,
        oldTitle: String,
        newTitle: String,
        oldBody: String,
        newBody: String,
        modifiedAt: Date
    ) throws -> PreparedLocalNoteEdit {
        let titleChange = IPhoneSyncBatchCaptureHook.titleChanged(
            noteID: noteID,
            oldTitle: oldTitle,
            newTitle: newTitle,
            modifiedAt: modifiedAt
        ).map { SyncConvergenceCapturedLocalChange(change: $0, evidence: nil) }

        let bodyChanges = try SyncBatchNoteChangeCapture.capturedBodyChanges(
            noteID: noteID,
            oldBody: oldBody,
            newBody: newBody,
            modifiedAt: modifiedAt,
            bodyHashCapabilityEnabled: bodyHashCapabilityEnabled
        )

        return PreparedLocalNoteEdit(
            titleChange: titleChange,
            bodyChanges: bodyChanges,
            structuralMarkChange: nil,
            structuralSnapshot: nil,
            finalStructuralState: nil,
            finalStructuralMarkState: nil
        )
    }

    private func prepareAnchoredLocalNoteEdit(
        note: Note,
        newTitle: String,
        newBody: String,
        modifiedAt: Date,
        structuralFormattingProjection: NoteStructuralFormattingProjection?,
        operationIDReserver: any SyncOperationIDReserving
    ) async throws -> PreparedLocalNoteEdit {
        let snapshot = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
            for: note,
            in: context
        )
        let titleChange = IPhoneSyncBatchCaptureHook.titleChanged(
            noteID: note.id,
            oldTitle: note.title,
            newTitle: newTitle,
            modifiedAt: modifiedAt
        ).map { SyncConvergenceCapturedLocalChange(change: $0, evidence: nil) }
        let capture = try await SyncBatchAnchoredLocalCapture.capture(
            noteID: note.id,
            oldBody: snapshot.body,
            newBody: newBody,
            modifiedAt: modifiedAt,
            initialState: snapshot.state,
            operationIDReserver: operationIDReserver
        )
        let finalMarkState: SyncTextMarkState
        let structuralMarkChange: SyncConvergenceCapturedLocalChange?
        if let structuralFormattingProjection {
            let formattingEdit = try await NoteStructuralFormattingEditPlanner.prepare(
                sequence: capture.finalState,
                currentMarkState: snapshot.markState,
                desiredProjection: structuralFormattingProjection,
                operationIDReserver: operationIDReserver
            )
            finalMarkState = formattingEdit.finalMarkState
            if formattingEdit.emittedOperations.isEmpty {
                structuralMarkChange = nil
            } else {
                structuralMarkChange = SyncConvergenceCapturedLocalChange(
                    change: .noteStructuralMarksChanged(
                        SyncBatchNoteStructuralMarksChangedChange(
                            noteID: note.id,
                            operations: formattingEdit.emittedOperations,
                            modifiedAt: modifiedAt
                        )
                    ),
                    evidence: nil
                )
            }
        } else {
            finalMarkState = snapshot.markState
            structuralMarkChange = nil
        }

        return PreparedLocalNoteEdit(
            titleChange: titleChange,
            bodyChanges: capture.capturedChanges,
            structuralMarkChange: structuralMarkChange,
            structuralSnapshot: snapshot,
            finalStructuralState: capture.finalState,
            finalStructuralMarkState: finalMarkState
        )
    }

    private func recordPreparedLocalNoteEdit(_ edit: PreparedLocalNoteEdit) {
        recordSyncBatchChanges(edit.capturedChanges)
    }

    private func legacyIncomingBodyMutationNoteIDs(in changes: [SyncChange]) -> Set<UUID> {
        Set(changes.compactMap { change in
            guard change.entityType == .item,
                  let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload) else {
                return nil
            }
            return payload.id
        })
    }

    private static func bodyMutationNoteIDs(in batch: SyncBatch) -> Set<UUID> {
        Set(batch.changes.compactMap { change -> UUID? in
            switch change {
            case .noteCreated(let payload):
                return payload.noteID
            case .noteBodyTextInserted(let payload):
                return payload.noteID
            case .noteBodyTextDeleted(let payload):
                return payload.noteID
            case .noteBodyTextInsertedAnchored(let payload):
                return payload.noteID
            case .noteBodyTextDeletedAnchored(let payload):
                return payload.noteID
            case .noteBodyReconciled(let payload):
                return payload.noteID
            case .noteTitleChanged, .noteStructuralMarksChanged, .noteLifecycleChanged:
                return nil
            }
        })
    }

    private func recordSyncBatchChange(_ capturedChange: SyncConvergenceCapturedLocalChange) {
        recordSyncBatchChanges([capturedChange])
    }

    private func recordSyncBatchChanges(
        _ capturedChanges: [SyncConvergenceCapturedLocalChange]
    ) {
        guard !isApplyingRemoteSyncChange, !capturedChanges.isEmpty else { return }
        nextSyncBatchCaptureID &+= 1
        let captureID = nextSyncBatchCaptureID
        let task = Task { [weak self, syncBatchAccumulator] in
            await syncBatchAccumulator.record(capturedChanges)
            if let issue = await syncBatchAccumulator.takeLastSequenceReservationIssue() {
                self?.syncBatchErrorMessage = SyncBatchSequenceIssueDescription.message(for: issue)
            }
            self?.syncBatchCaptureTasks[captureID] = nil
        }
        syncBatchCaptureTasks[captureID] = task
    }

    private func recordFolderSyncChange(_ folder: Folder) {
        guard !isApplyingRemoteSyncChange,
              let payload = try? MyRAMSyncPayloadCoding.encode(MyRAMFolderSyncPayload(folder: folder)) else { return }

        syncController?.recordLocalChange(
            entityType: .collection,
            entityID: folder.id.uuidString,
            payload: payload,
            updatedAt: folder.modifiedAt
        )
    }

    private func recordFolderSyncDeletion(_ payload: MyRAMFolderSyncPayload) {
        guard !isApplyingRemoteSyncChange,
              let data = try? MyRAMSyncPayloadCoding.encode(payload) else { return }

        syncController?.recordLocalChange(
            entityType: .collection,
            entityID: payload.id.uuidString,
            operation: .delete,
            payload: data,
            updatedAt: payload.modifiedAt
        )
    }

    private func recordPinnedThoughtSyncChange(_ thought: PinnedThought) {
        guard !isApplyingRemoteSyncChange,
              !hasActivePinnedTextConflict(thought),
              let payload = try? MyRAMSyncPayloadCoding.encode(
                MyRAMLegacySyncPayloadBuilder.pinnedThoughtPayload(
                    thought: thought,
                    conflictStore: syncConflictStore
                )
              ) else { return }
        syncController?.recordLocalChange(
            entityType: .marker,
            entityID: thought.id.uuidString,
            payload: payload,
            updatedAt: thought.modifiedAt
        )
    }

    private func recordPinnedThoughtSyncDeletion(_ payload: MyRAMPinnedThoughtSyncPayload) {
        guard !isApplyingRemoteSyncChange,
              !syncConflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: payload.id, field: .pinnedText),
              let data = try? MyRAMSyncPayloadCoding.encode(payload) else { return }

        syncController?.recordLocalChange(
            entityType: .marker,
            entityID: payload.id.uuidString,
            operation: .delete,
            payload: data,
            updatedAt: payload.modifiedAt
        )
    }

    private func hasActiveNoteTextConflict(_ note: Note) -> Bool {
        return syncConflictStore.hasActiveConflict(entityType: .note, entityID: note.id, field: .noteTitle)
            || syncConflictStore.hasActiveConflict(entityType: .note, entityID: note.id, field: .noteContent)
    }

    private func hasActivePinnedTextConflict(_ thought: PinnedThought) -> Bool {
        syncConflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: thought.id, field: .pinnedText)
    }

    private func recordPhotoAttachmentSyncChange(_ attachment: NotePhotoAttachment, updatedAt: Date) {
        guard !isApplyingRemoteSyncChange,
              let payload = try? MyRAMSyncPayloadCoding.encode(MyRAMPhotoAttachmentSyncPayload(attachment: attachment)) else { return }

        syncController?.recordLocalChange(
            entityType: .attachment,
            entityID: attachment.id.uuidString,
            payload: payload,
            updatedAt: updatedAt
        )
    }

    private func recordPhotoAttachmentSyncDeletion(_ payload: MyRAMPhotoAttachmentSyncPayload, updatedAt: Date) {
        guard !isApplyingRemoteSyncChange,
              let data = try? MyRAMSyncPayloadCoding.encode(payload) else { return }

        syncController?.recordLocalChange(
            entityType: .attachment,
            entityID: payload.id.uuidString,
            operation: .delete,
            payload: data,
            updatedAt: updatedAt
        )
    }

    private func recordSyncConflictPreserved(_ conflict: SyncConflictVersion) {
        recordSyncConflictMetadata(MyRAMSyncConflictPayload(action: .preserved, conflict: conflict, updatedAt: conflict.preservedAt))
    }

    private func recordSyncConflictResolution(
        _ conflict: SyncConflictVersion,
        resolvedText: String,
        baseText: String
    ) {
        recordSyncConflictMetadata(
            MyRAMSyncConflictPayload(
                action: .resolved,
                conflict: conflict,
                resolvedText: resolvedText,
                baseText: baseText
            )
        )
    }

    private func saveResolvedVersionAsSyncBase(
        _ conflict: SyncConflictVersion,
        resolvedText: String,
        result: SyncConflictRestoreResult
    ) {
        // Conflict resolution establishes the chosen text as the next shared
        // baseline; otherwise the first normal edit after resolution is
        // compared against the stale pre-conflict text.
        switch conflict.field {
        case .noteTitle:
            guard let note = result.note else { return }
            syncConflictStore.saveNoteTitleBaseline(
                noteID: conflict.entityID,
                title: resolvedText,
                modifiedAt: note.modifiedAt,
                originDeviceID: nil
            )

        case .noteContent:
            guard let note = result.note else { return }
            syncConflictStore.saveNoteContentBaseline(
                noteID: conflict.entityID,
                content: resolvedText,
                richTextContentData: note.richTextContentData,
                modifiedAt: note.modifiedAt,
                originDeviceID: nil
            )

        case .folderTitle:
            break

        case .pinnedText:
            guard let pinnedThought = result.pinnedThought else { return }
            syncConflictStore.savePinnedTextBaseline(
                thoughtID: conflict.entityID,
                text: resolvedText,
                modifiedAt: pinnedThought.modifiedAt,
                originDeviceID: nil
            )
        }
    }

    private func recordSyncConflictMetadata(_ payload: MyRAMSyncConflictPayload) {
        guard let data = try? MyRAMSyncPayloadCoding.encode(payload) else { return }
        syncController?.recordLocalChange(
            entityType: .conflict,
            entityID: payload.conflictID.uuidString,
            payload: data,
            updatedAt: payload.updatedAt
        )
    }

    func advanceSyncBaselines(forAcknowledgedLocalChanges changes: [SyncChange]) async {
        for change in changes where change.operation == .upsert {
            switch change.entityType {
            case .item:
                guard let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload) else { continue }
                syncConflictStore.saveNoteTitleBaseline(
                    noteID: payload.id,
                    title: payload.title,
                    modifiedAt: payload.modifiedAt,
                    originDeviceID: change.originDeviceID
                )
                syncConflictStore.saveNoteContentBaseline(
                    noteID: payload.id,
                    content: payload.content,
                    richTextContentData: payload.richTextContentData,
                    modifiedAt: payload.modifiedAt,
                    originDeviceID: change.originDeviceID
                )

            case .marker:
                guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else { continue }
                syncConflictStore.savePinnedTextBaseline(
                    thoughtID: payload.id,
                    text: payload.text,
                    modifiedAt: payload.modifiedAt,
                    originDeviceID: change.originDeviceID
                )

            case .collection, .attachment, .conflict:
                continue
            }
        }
    }

    func applyIncomingSyncChanges(_ changes: [SyncChange]) async -> [LegacyIncomingChangeResult] {
        guard !changes.isEmpty else { return [] }
        let activeNoteID = currentNote?.id
        isApplyingRemoteSyncChange = true
        defer { isApplyingRemoteSyncChange = false }
        var dispositions: [LegacyIncomingChangeResult] = []
        var didApplyFolderChange = false

        for change in changes {
            guard !context.hasChanges else {
                dispositions.append(LegacyIncomingChangeResult(changeID: change.id, disposition: .retryRequired))
                continue
            }

            if let boundaryOutcome = await finalizePendingLocalObligationForLegacyIncomingChangesIfNeeded(
                beforeIncomingBodyMutationFor: legacyIncomingBodyMutationNoteIDs(in: [change])
            ) {
                await handleConvergenceRuntimeOutcome(boundaryOutcome)
                dispositions.append(LegacyIncomingChangeResult(
                    changeID: change.id,
                    disposition: Self.legacyDisposition(forBoundaryOutcome: boundaryOutcome)
                ))
                continue
            }

            guard !context.hasChanges else {
                dispositions.append(LegacyIncomingChangeResult(changeID: change.id, disposition: .retryRequired))
                continue
            }

            let applyResult: LegacyIncomingIsolatedApplyResult
            do {
                applyResult = try applyLegacyIncomingChangeInIsolatedContext(
                    change,
                    activeNoteID: activeNoteID,
                    currentNoteID: currentNote?.id,
                    currentFolderID: currentFolder?.id
                )
            } catch {
                dispositions.append(LegacyIncomingChangeResult(changeID: change.id, disposition: .retryRequired))
                continue
            }

            do {
                try commitLegacyIncomingEffects(applyResult.bufferedEffects)
                try refreshMainContextAfterLegacyIncomingApply(change, noteSnapshot: applyResult.noteSnapshot)
            } catch {
                dispositions.append(LegacyIncomingChangeResult(changeID: change.id, disposition: .retryRequired))
                continue
            }
            let committedSyncConflicts = syncConflictStore.activeConflicts()

            // Only after durable persistence succeeds do any observable side
            // effects fire: conflict publication, current note/folder state,
            // UserDefaults, folder refresh, and the editor reload.
            syncConflicts = committedSyncConflicts
            applyResult.preservedConflicts.forEach(recordSyncConflictPreserved)

            if applyResult.deletedCurrentNoteID != nil {
                currentNote = nil
                UserDefaults.standard.removeObject(forKey: "lastNoteID")
            }
            if let replacementFolderID = applyResult.currentFolderReplacementID {
                currentFolder = fetchFolder(withID: replacementFolderID)
            }

            refreshCurrentFolderContent()
            if applyResult.shouldRefreshActiveNote {
                publishActiveEditorReload(noteID: activeNoteID, reason: .unsupportedIntegratedChange)
            }
            dispositions.append(LegacyIncomingChangeResult(changeID: change.id, disposition: .applied))
            if change.entityType == .collection {
                didApplyFolderChange = true
            }
        }
        if didApplyFolderChange {
            resumePendingConvergencePresentationIfNeeded()
        }
        return dispositions
    }

    private func applyLegacyIncomingChangeInIsolatedContext(
        _ change: SyncChange,
        activeNoteID: UUID?,
        currentNoteID: UUID?,
        currentFolderID: UUID?
    ) throws -> LegacyIncomingIsolatedApplyResult {
        let isolatedContext = ModelContext(context.container)
        try verifyLegacyIncomingPersistedRowsAreVisible(change, in: isolatedContext)
        try refreshIsolatedNoteFromMainContextIfNeeded(for: change, in: isolatedContext)
        let bufferedConflictStore = BufferedSyncConflictStore(base: syncConflictStore)
        let applier = MyRAMSyncChangeApplier(
            context: isolatedContext,
            conflictStore: bufferedConflictStore,
            isTextApplicationUnsafe: { [weak self] entityType, entityID, field in
                self?.isIncomingTextUnsafe(entityType: entityType, entityID: entityID, field: field) ?? false
            }
        )
        let result = applier.apply(
            [change],
            activeNoteID: activeNoteID,
            currentNoteID: currentNoteID,
            currentFolderID: currentFolderID
        )
        guard result.outcomes.first?.shouldAcknowledge == true else {
            isolatedContext.rollback()
            throw LegacyIncomingIsolatedApplyFailure.nonAcknowledgeableOutcome
        }
        var noteSnapshot = try legacyIncomingNoteSnapshot(for: change, in: isolatedContext)
        if let cleanBaseSnapshot = try cleanBaseLegacyIncomingNoteSnapshot(for: change),
           result.preservedConflicts.isEmpty {
            // Some SwiftData contexts keep a stale row after boundary admission.
            // When the clean main note exactly matches the incoming base, this is
            // the same apply decision the isolated applier would make from fresh state.
            noteSnapshot = cleanBaseSnapshot
            try applyLegacyIncomingNoteSnapshot(cleanBaseSnapshot, in: isolatedContext, savesContext: false)
            bufferedConflictStore.saveNoteTitleBaseline(
                noteID: cleanBaseSnapshot.id,
                title: cleanBaseSnapshot.title,
                modifiedAt: cleanBaseSnapshot.modifiedAt,
                originDeviceID: change.originDeviceID
            )
            bufferedConflictStore.saveNoteContentBaseline(
                noteID: cleanBaseSnapshot.id,
                content: cleanBaseSnapshot.content,
                richTextContentData: cleanBaseSnapshot.richTextContentData,
                modifiedAt: cleanBaseSnapshot.modifiedAt,
                originDeviceID: change.originDeviceID
            )
        }
        try saveLegacyIncomingApplyContext(isolatedContext)
        return LegacyIncomingIsolatedApplyResult(
            syncConflicts: applier.syncConflicts,
            preservedConflicts: result.preservedConflicts,
            bufferedEffects: bufferedConflictStore.effects,
            noteSnapshot: noteSnapshot,
            deletedCurrentNoteID: result.deletedCurrentNoteID,
            currentFolderReplacementID: result.currentFolderReplacementID,
            shouldRefreshActiveNote: result.shouldRefreshActiveNote
        )
    }

    private func verifyLegacyIncomingPersistedRowsAreVisible(_ change: SyncChange, in context: ModelContext) throws {
        switch change.entityType {
        case .collection:
            guard let payload = try? MyRAMSyncPayloadCoding.decodeFolder(from: change.payload) else { throw CocoaError(.fileReadCorruptFile) }
            let isolatedFolder = try fetchFolder(withID: payload.id, in: context)
            if change.operation == .delete {
                guard isolatedFolder != nil else { throw CocoaError(.fileNoSuchFile) }
            } else if try fetchFolder(withID: payload.id, in: self.context) != nil, isolatedFolder == nil {
                throw CocoaError(.fileNoSuchFile)
            }

        case .item:
            guard let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload) else { throw CocoaError(.fileReadCorruptFile) }
            let isolatedNote = try fetchNote(withID: payload.id, in: context)
            if change.operation == .delete {
                guard isolatedNote != nil else { throw CocoaError(.fileNoSuchFile) }
            } else if try fetchNote(withID: payload.id, in: self.context) != nil, isolatedNote == nil {
                throw CocoaError(.fileNoSuchFile)
            }

        case .marker:
            guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else { throw CocoaError(.fileReadCorruptFile) }
            let isolatedThought = try fetchPinnedThought(withID: payload.id, in: context)
            if change.operation == .delete || payload.isDeleted {
                guard isolatedThought != nil else { throw CocoaError(.fileNoSuchFile) }
            } else if try fetchPinnedThought(withID: payload.id, in: self.context) != nil, isolatedThought == nil {
                throw CocoaError(.fileNoSuchFile)
            }
            if let noteID = payload.noteID {
                guard try fetchNote(withID: noteID, in: context) != nil else { throw CocoaError(.fileNoSuchFile) }
            }

        case .attachment:
            guard let payload = try? MyRAMSyncPayloadCoding.decodePhotoAttachment(from: change.payload) else { throw CocoaError(.fileReadCorruptFile) }
            let isolatedAttachment = try fetchPhotoAttachment(withID: payload.id, in: context)
            if change.operation == .delete || payload.isDeleted {
                guard isolatedAttachment != nil else { throw CocoaError(.fileNoSuchFile) }
            } else if try fetchPhotoAttachment(withID: payload.id, in: self.context) != nil, isolatedAttachment == nil {
                throw CocoaError(.fileNoSuchFile)
            } else if let noteID = payload.noteID {
                guard try fetchNote(withID: noteID, in: context) != nil else { throw CocoaError(.fileNoSuchFile) }
            }

        case .conflict:
            return
        }
    }

    private static func commitLegacyIncomingEffects(
        _ effects: LegacyIncomingBufferedEffects,
        to store: SyncConflictStore
    ) throws {
        try store.commitLegacyIncomingEffectsChecked(effects)
    }

    private func refreshMainContextAfterLegacyIncomingApply(
        _ change: SyncChange,
        noteSnapshot: LegacyIncomingNoteSnapshot?
    ) throws {
        if let noteSnapshot {
            try applyLegacyIncomingNoteSnapshot(noteSnapshot, in: context)
        }
        switch change.entityType {
        case .collection:
            if let payload = try? MyRAMSyncPayloadCoding.decodeFolder(from: change.payload) {
                _ = try fetchFolder(withID: payload.id, in: context)
                if let parentID = payload.parentFolderID {
                    _ = try fetchFolder(withID: parentID, in: context)
                }
            }
        case .item:
            break
        case .marker:
            if let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) {
                _ = try fetchPinnedThought(withID: payload.id, in: context)
                if let noteID = payload.noteID {
                    _ = try fetchNote(withID: noteID, in: context)
                }
            }
        case .attachment:
            if let payload = try? MyRAMSyncPayloadCoding.decodePhotoAttachment(from: change.payload) {
                _ = try fetchPhotoAttachment(withID: payload.id, in: context)
                if let noteID = payload.noteID {
                    _ = try fetchNote(withID: noteID, in: context)
                }
            }
        case .conflict:
            if let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(from: change.payload),
               let conflict = payload.conflict {
                switch conflict.entityType {
                case .note:
                    _ = try fetchNote(withID: conflict.entityID, in: context)
                case .folder:
                    _ = try fetchFolder(withID: conflict.entityID, in: context)
                case .pinnedThought:
                    _ = try fetchPinnedThought(withID: conflict.entityID, in: context)
                }
            }
        }
    }

    private func cleanBaseLegacyIncomingNoteSnapshot(for change: SyncChange) throws -> LegacyIncomingNoteSnapshot? {
        guard change.entityType == .item,
              let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload),
              let mainNote = try fetchNote(withID: payload.id, in: context),
              mainNote.title == payload.baseTitle,
              mainNote.content == payload.baseContent,
              mainNote.richTextContentData == payload.baseRichTextContentData else {
            return nil
        }
        return LegacyIncomingNoteSnapshot(
            id: payload.id,
            title: payload.title,
            content: payload.content,
            richTextContentData: payload.richTextContentData,
            isPinned: payload.isPinned,
            createdAt: payload.createdAt,
            modifiedAt: payload.modifiedAt,
            deletedAt: payload.deletedAt,
            folderID: payload.folderID
        )
    }

    private func refreshIsolatedNoteFromMainContextIfNeeded(
        for change: SyncChange,
        in isolatedContext: ModelContext
    ) throws {
        guard change.entityType == .item,
              let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload),
              let mainNote = try fetchNote(withID: payload.id, in: context),
              try fetchNote(withID: payload.id, in: isolatedContext) != nil else {
            return
        }
        isolatedContext.rollback()
        let snapshot = LegacyIncomingNoteSnapshot(
            id: mainNote.id,
            title: mainNote.title,
            content: mainNote.content,
            richTextContentData: mainNote.richTextContentData,
            isPinned: mainNote.isPinned,
            createdAt: mainNote.createdAt,
            modifiedAt: mainNote.modifiedAt,
            deletedAt: mainNote.deletedAt,
            folderID: mainNote.folder?.id
        )
        try applyLegacyIncomingNoteSnapshot(snapshot, in: isolatedContext, savesContext: false)
    }

    private func legacyIncomingNoteSnapshot(
        for change: SyncChange,
        in context: ModelContext
    ) throws -> LegacyIncomingNoteSnapshot? {
        let noteID: UUID?
        switch change.entityType {
        case .item:
            noteID = (try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload))?.id
        case .conflict:
            guard let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(
                from: change.payload
            ), payload.action == .resolved,
            payload.conflict?.field == .noteContent else {
                return nil
            }
            noteID = payload.conflict?.entityID
        case .collection, .marker, .attachment:
            noteID = nil
        }
        guard let noteID,
              let note = try fetchNote(withID: noteID, in: context) else {
            return nil
        }
        return LegacyIncomingNoteSnapshot(
            id: note.id,
            title: note.title,
            content: note.content,
            richTextContentData: note.richTextContentData,
            isPinned: note.isPinned,
            createdAt: note.createdAt,
            modifiedAt: note.modifiedAt,
            deletedAt: note.deletedAt,
            folderID: note.folder?.id
        )
    }

    private func applyLegacyIncomingNoteSnapshot(
        _ snapshot: LegacyIncomingNoteSnapshot,
        in context: ModelContext,
        savesContext: Bool = true
    ) throws {
        let folder = try snapshot.folderID.flatMap {
            try fetchFolder(withID: $0, in: context)
        }
        let existingNote = try fetchNote(withID: snapshot.id, in: context)
        let note: Note
        if let existingNote {
            note = existingNote
            _ = try NoteSequenceStateFullBodyIntegration.replaceBody(
                of: note,
                with: snapshot.content,
                in: context
            )
        } else {
            note = Note(
                title: snapshot.title,
                content: snapshot.content
            )
            note.id = snapshot.id
            let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
                noteID: snapshot.id,
                body: snapshot.content
            )
            _ = try NoteSequenceStateFullBodyIntegration.insertNewNote(
                note,
                preparedState: prepared,
                in: context
            )
        }
        note.title = snapshot.title
        note.richTextContentData = snapshot.richTextContentData
        note.isPinned = snapshot.isPinned
        note.createdAt = snapshot.createdAt
        note.modifiedAt = snapshot.modifiedAt
        note.deletedAt = snapshot.deletedAt
        note.folder = folder
        if savesContext, context.hasChanges {
            try context.save()
        }
    }

    private func fetchNote(withID noteID: UUID, in context: ModelContext) throws -> Note? {
        let descriptor = FetchDescriptor<Note>(
            predicate: #Predicate { note in
                note.id == noteID
            }
        )
        return try context.fetch(descriptor).first
    }

    private func fetchFolder(withID folderID: UUID, in context: ModelContext) throws -> Folder? {
        let descriptor = FetchDescriptor<Folder>(
            predicate: #Predicate { folder in
                folder.id == folderID
            }
        )
        return try context.fetch(descriptor).first
    }

    private func fetchPinnedThought(withID thoughtID: UUID, in context: ModelContext) throws -> PinnedThought? {
        let descriptor = FetchDescriptor<PinnedThought>(
            predicate: #Predicate { thought in
                thought.id == thoughtID
            }
        )
        return try context.fetch(descriptor).first
    }

    private func fetchPhotoAttachment(withID attachmentID: UUID, in context: ModelContext) throws -> NotePhotoAttachment? {
        let descriptor = FetchDescriptor<NotePhotoAttachment>(
            predicate: #Predicate { attachment in
                attachment.id == attachmentID
            }
        )
        return try context.fetch(descriptor).first
    }

    func applyIncomingSyncBatch(_ batch: SyncBatch) async -> SyncConvergenceRemoteBatchDisposition {
        guard syncConvergenceRuntime.permitsOrdinaryRemoteBatch(batch.id) else { return .acknowledgementDeferred }
        guard (try? SyncBatchAnchoredPayloadPolicy.validateInbound(batch)) != nil else {
            return .acknowledgementDeferred
        }
        guard !batch.changes.isEmpty else { return .acknowledgementPermitted }
        guard !isStartupSyncRecoveryPending else {
            incomingConvergenceStatus = "startupRecoveryPending"
            return .acknowledgementDeferred
        }
        registerRetainedIncomingAcknowledgementRoutes()
        let completion = await syncConvergenceRuntime.submitRemoteBatchAwaitingDrainOwnership(batch)
        let outcome = completion.outcome
        await handleConvergenceRuntimeOutcome(outcome)
        if completion.successfullyCompletedBatchIDs.contains(batch.id) {
            return .acknowledgementPermitted
        }
        return SyncConvergenceRemoteBatchDispositionPolicy.disposition(
            for: outcome,
            batchID: batch.id
        )
    }

    /// Durably persists an incoming batch's raw bytes, independent of whatever
    /// `applyIncomingSyncBatch` later does with them. Capture occurs before
    /// convergence and is necessary but not sufficient for acknowledgement: the
    /// convergence disposition controls whether acknowledgement is permitted.
    /// Deferred or rejected work can therefore leave the sender's durable copy
    /// available for later redelivery.
    func durablyCaptureIncomingBatch(_ batch: SyncBatch) -> Bool {
        guard syncConvergenceRuntime.permitsOrdinaryRemoteBatch(batch.id) else { return false }
        guard (try? SyncBatchAnchoredPayloadPolicy.validateInbound(batch)) != nil else {
            return false
        }
        guard !batch.changes.isEmpty else { return true }
        do {
            try pendingIncomingBatches.enqueueIncoming(batch)
            return true
        } catch {
            return false
        }
    }

    func localConvergenceQueueSnapshot() -> FileBackedSyncBatchQueueSnapshot {
        pendingLocalConvergenceBatches.snapshot()
    }

    var hasMountedActiveEditor: Bool {
        mountedActiveEditorNoteID != nil
    }

    func replaceLocalConvergenceBatches(_ batches: [SyncBatch]) async throws {
        try batches.forEach(SyncBatchAnchoredPayloadPolicy.validateRecovery)
        try pendingLocalConvergenceBatches.replacePendingBatches(batches)
        await refreshPendingSyncStatusForLocalConvergenceMutation?()
    }

    private enum PreparedLocalAdmissionError: Error {
        case retryable
        case terminal
    }

    private static let capturePreparationFailureMessage =
        "Nearby sync cannot prepare pending local changes. Local edits remain retained; sync recovery is blocked."

    private func durablyAdmitPreparedLocalCollection(
        _ collection: SyncPreparedLocalObligationCollection
    ) async -> SyncConvergenceLocalObligationCollectionAdmissionResult {
        let result = await syncConvergenceRuntime
            .admitLocalObligationCollection(collection)
        switch result {
        case .admitted:
            guard await syncBatchAccumulator.commitPreparedCollection(
                token: collection.token
            ) else {
                return .terminal(.blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queuePersistence
                    )
                ))
            }
        case .retryableCapacity, .retryablePersistenceFailure, .terminal:
            await syncBatchAccumulator.reportPreparedCollectionAdmissionResult(
                token: collection.token,
                result: result
            )
        }
        return result
    }

    func capturePendingLocalBatchesForRecovery() async throws -> Set<SyncBatchID> {
        var capturedBatchIDs: Set<SyncBatchID> = []
        // Recovery needs durable capture ownership, independently of whether
        // suspended transport can drain. Never route work just to inspect it.
        for _ in 0..<3 {
            let captureBoundary = nextSyncBatchCaptureID
            let tasks = syncBatchCaptureTasks
                .filter { $0.key <= captureBoundary }
                .sorted { $0.key < $1.key }
                .map(\.value)
            for task in tasks { await task.value }
            let pending: SyncPreparedLocalObligationCollection?
            do {
                pending = try await syncBatchAccumulator.takePendingCollectionNow()
            } catch {
                syncBatchErrorMessage = Self.capturePreparationFailureMessage
                throw error
            }
            if let collection = pending {
                switch await durablyAdmitPreparedLocalCollection(collection) {
                case .admitted:
                    capturedBatchIDs.formUnion(collection.batchIDs)
                case .retryableCapacity, .retryablePersistenceFailure:
                    throw PreparedLocalAdmissionError.retryable
                case .terminal(let outcome):
                    await handleConvergenceRuntimeOutcome(outcome)
                    throw PreparedLocalAdmissionError.terminal
                }
            }
            if captureBoundary == nextSyncBatchCaptureID { return capturedBatchIDs }
        }
        throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
    }

    private func prepareLocalOwnershipForBootstrap()
        async -> SyncBootstrapLocalOwnershipPreparationResult
    {
        let captureBoundary = nextSyncBatchCaptureID
        let pendingCaptureTasks = syncBatchCaptureTasks
            .filter { $0.key <= captureBoundary }
            .sorted { $0.key < $1.key }
            .map(\.value)
        for task in pendingCaptureTasks {
            await task.value
        }

        let pending: SyncPreparedLocalObligationCollection?
        do {
            pending = try await syncBatchAccumulator.takePendingCollectionNow()
        } catch {
            syncBatchErrorMessage = Self.capturePreparationFailureMessage
            return .terminal(.blocked(SyncBatchDrainFailure(
                batchID: await syncBatchAccumulator.pendingBatchID(),
                kind: .invalidMergePlan
            )))
        }
        if let collection = pending {
            switch await durablyAdmitPreparedLocalCollection(collection) {
            case .admitted:
                break
            case .retryableCapacity, .retryablePersistenceFailure:
                return .retryablePending
            case .terminal(let outcome):
                await handleConvergenceRuntimeOutcome(outcome)
                return .terminal(outcome)
            }
        }

        registerRetainedIncomingAcknowledgementRoutes()
        let outcome = await syncConvergenceRuntime.resumePendingWork()
        await handleConvergenceRuntimeOutcome(outcome)
        switch outcome {
        case .blocked(let failure) where failure.kind == .queueCapacity:
            // The bootstrap snapshot freezes both queues, including local
            // obligations waiting for unsent capacity or a peer baseline.
            break
        case .blocked, .quarantined:
            return .terminal(outcome)
        case .pending, .alreadyDraining:
            return .retryablePending
        case .drained, .deferred:
            break
        }

        let remaining: SyncPreparedLocalObligationCollection?
        do {
            remaining = try await syncBatchAccumulator.takePendingCollectionNow()
        } catch {
            syncBatchErrorMessage = Self.capturePreparationFailureMessage
            return .terminal(.blocked(SyncBatchDrainFailure(
                batchID: await syncBatchAccumulator.pendingBatchID(),
                kind: .invalidMergePlan
            )))
        }
        guard captureBoundary == nextSyncBatchCaptureID,
              remaining == nil else {
            return .retryablePending
        }
        return .ready
    }

#if DEBUG
    func prepareLocalOwnershipForBootstrapForTesting()
        async -> SyncBootstrapLocalOwnershipPreparationResult
    {
        await prepareLocalOwnershipForBootstrap()
    }
#endif

    func resetPendingSync(
        syncController: MyRAMSyncController,
        prepareEditorState: @escaping () async throws -> Void
    ) async {
        guard !pendingSyncRecoveryStatus.isRunning else { return }
        pendingSyncRecoveryStatus = .running
        let coordinator = PendingSyncRecoveryCoordinator(
            queueAdmin: syncController,
            localQueueSnapshot: { [weak self] in
                self.map { FileBackedSyncConvergenceLocalObligationQueueSnapshot(
                    obligations: $0.pendingLocalConvergenceBatches.pendingObligations,
                    health: $0.pendingLocalConvergenceBatches.snapshot().health
                ) } ?? FileBackedSyncConvergenceLocalObligationQueueSnapshot(
                    obligations: [], health: .readFailed("Local queue owner unavailable")
                )
            },
            replaceLocalObligations: { [weak self] obligations in
                guard let self else { throw PendingSyncRecoveryCoordinator.RecoveryError.rollbackFailed }
                try self.pendingLocalConvergenceBatches.replacePendingObligations(obligations)
                await self.refreshPendingSyncStatusForLocalConvergenceMutation?()
            },
            flushReadyLocalBatches: { [weak self] in
                guard let self else {
                    throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
                }
                return try await self.capturePendingLocalBatchesForRecovery()
            }
        )

        do {
            try await coordinator.resetPendingSync(
                prepareDurableState: {
                    try await prepareEditorState()
                    try context.save()
                },
                buildReplacement: { legacy, unsent, local, recoveryTimestamp in
                    try SyncRecoveryStateBuilder.build(
                        context: context,
                        conflictStore: syncConflictStore,
                        legacySnapshot: legacy,
                        unsentBatches: unsent,
                        localConvergenceBatches: local,
                        currentDeviceID: syncController.currentDeviceID,
                        recoveryTimestamp: recoveryTimestamp
                    )
                }
            )
            pendingSyncRecoveryStatus = .succeeded
        } catch {
            pendingSyncRecoveryStatus = .failed(Self.recoveryMessage(for: error))
        }
    }

    func rollbackIfNeededOnLaunch(
        syncController: MyRAMSyncController,
        journalStore: PendingSyncRecoveryJournalStore = PendingSyncRecoveryJournalStore()
    ) async throws {
        // Finish captures before queue rollback; the mounted editor is disabled
        // for this transaction, and incoming presentation remains suspended.
        guard await editorLifecyclePersistence.awaitAllDurableCompletion() else {
            throw PendingSyncRecoveryCoordinator.RecoveryError.pendingLocalEditsNotDurable
        }
        _ = try await capturePendingLocalBatchesForRecovery()
        let coordinator = PendingSyncRecoveryCoordinator(
            queueAdmin: syncController,
            localQueueSnapshot: { [weak self] in
                self.map { FileBackedSyncConvergenceLocalObligationQueueSnapshot(
                    obligations: $0.pendingLocalConvergenceBatches.pendingObligations,
                    health: $0.pendingLocalConvergenceBatches.snapshot().health
                ) } ?? FileBackedSyncConvergenceLocalObligationQueueSnapshot(
                    obligations: [], health: .readFailed("Local queue owner unavailable")
                )
            },
            replaceLocalObligations: { [weak self] obligations in
                guard let self else { throw PendingSyncRecoveryCoordinator.RecoveryError.rollbackFailed }
                try self.pendingLocalConvergenceBatches.replacePendingObligations(obligations)
                await self.refreshPendingSyncStatusForLocalConvergenceMutation?()
            },
            flushReadyLocalBatches: { [] },
            journalStore: journalStore
        )
        try await coordinator.rollbackIfNeededOnLaunch()
    }

    private static func recoveryMessage(for error: Error) -> String {
        switch error {
        case PendingSyncRecoveryCoordinator.RecoveryError.unhealthyLegacyQueue:
            return "Reset is blocked because the legacy pending queue is unreadable."
        case PendingSyncRecoveryCoordinator.RecoveryError.unhealthyUnsentBatchQueue:
            return "Reset is blocked because the unsent batch queue is unreadable."
        case PendingSyncRecoveryCoordinator.RecoveryError.unhealthyLocalObligationQueue:
            return "Reset is blocked because the pending local batch queue is unreadable."
        case SyncRecoveryStateBuilderError.activeConflict:
            return "Resolve the active sync conflict before resetting pending sync."
        case SyncRecoveryStateBuilderError.unsupportedPendingLegacyConflictMetadata:
            return "Resolve the active sync conflict before resetting pending sync."
        case SyncRecoveryStateBuilderError.missingCurrentNoteReferencedByUnsentBatch,
             SyncRecoveryStateBuilderError.missingCurrentNoteReferencedByLocalObligation,
             SyncRecoveryStateBuilderError.missingCurrentEntity,
             SyncRecoveryStateBuilderError.invalidLegacyEntityID,
             SyncRecoveryStateBuilderError.targetCoverageMismatch:
            return "Reset is blocked because some queued sync work cannot be safely represented."
        case PendingSyncRecoveryCoordinator.RecoveryError.capturedBatchesNotDurable:
            return "Reset is blocked because the latest edit was not saved into the pending sync queue."
        case PendingSyncRecoveryCoordinator.RecoveryError.rollbackFailed:
            return "Reset failed and rollback could not finish. Restart MyRAM before syncing again."
        default:
            return "Reset Pending Sync failed without changing local notes."
        }
    }

    private func handleReadyLocalObligations(
        _ collection: SyncPreparedLocalObligationCollection
    ) async {
        guard syncController?.applicationSyncEnabled != false else { return }
        switch await durablyAdmitPreparedLocalCollection(collection) {
        case .admitted:
            await resumePendingConvergencePresentation()
        case .retryableCapacity, .retryablePersistenceFailure:
            syncBatchErrorMessage =
                "Nearby sync is waiting to durably save the latest local changes."
            await refreshPendingSyncStatusForLocalConvergenceMutation?()
        case .terminal(let outcome):
            await handleConvergenceRuntimeOutcome(outcome)
        }
    }

    func resumePendingConvergencePresentationIfNeeded() {
        guard syncController?.applicationSyncEnabled != false else { return }
        convergenceResumeRequested = true
        guard pendingConvergenceResumeTask == nil else { return }
        pendingConvergenceResumeTask = Task { [weak self] in
            while !Task.isCancelled, self?.convergenceResumeRequested == true {
                self?.convergenceResumeRequested = false
                await self?.resumePendingConvergencePresentation()
            }
            self?.pendingConvergenceResumeTask = nil
        }
    }

    private func registerRetainedIncomingAcknowledgementRoutes() {
        (syncController as? MyRAMSyncConvergenceStatusConfiguring)?
            .registerRetainedIncomingAcknowledgementRoutes()
    }

    private func resumePendingConvergencePresentation() async {
        guard !isStartupSyncRecoveryPending else {
            incomingConvergenceStatus = "startupRecoveryPending"
            return
        }
        guard syncController?.applicationSyncEnabled != false else { return }
        registerRetainedIncomingAcknowledgementRoutes()
        let outcome = await syncConvergenceRuntime.resumePendingWork()
        await handleConvergenceRuntimeOutcome(outcome)
    }

    private func handleConvergenceRuntimeOutcome(_ outcome: SyncConvergenceRuntimeOutcome) async {
        switch outcome {
        case .drained:
            incomingConvergenceStatus = "drained"
            syncBatchErrorMessage = nil
        case .pending:
            incomingConvergenceStatus = "postCommitPending"
        case .deferred(let deferred):
            incomingConvergenceStatus = "deferred:incoming=\(deferred.incoming.count),local=\(deferred.localObligations.count),postCommit=\(deferred.postCommit.count)"
            if let message = Self.syncErrorMessage(for: deferred) {
                syncBatchErrorMessage = message
            }
        case .quarantined:
            incomingConvergenceStatus = "quarantined"
            syncBatchErrorMessage = "Pending local sync evidence needs recovery before this note can continue syncing."
        case .alreadyDraining:
            break
        case .blocked(let failure):
            incomingConvergenceStatus = "blocked:\(failure.kind)"
            syncBatchErrorMessage = SyncBatchDrainFailureClassifier.userMessage(for: failure)
        }
        await refreshPendingSyncStatusForLocalConvergenceMutation?()
    }

    static func syncErrorMessage(for deferred: SyncConvergenceDeferredWork) -> String? {
        let items = deferred.incoming + deferred.localObligations + deferred.postCommit
        for item in items {
            switch item.reason {
            case .planning(let reason):
                switch reason {
            case .anchorlessMatchingBaseEvidenceUnavailable:
                return SyncBatchDrainFailureClassifier.userMessage(
                    for: SyncBatchDrainFailure(batchID: item.batchID, kind: .anchorlessBaseUnavailable)
                )
            case .unreconstructableBase:
                return SyncBatchDrainFailureClassifier.userMessage(
                    for: SyncBatchDrainFailure(batchID: item.batchID, kind: .mismatchedBase)
                )
            case .unsupportedReconciliation, .historyPressure, .missingFolderDependency,
                 .structuralMarkDependency:
                continue
                }
            case .anchoredDependency(_), .legacyLocalEvidenceStale,
                 .transportUnavailable, .postCommitPending:
                continue
            }
        }
        return nil
    }

    func acknowledgeActiveEditorSyncUpdate(
        id updateID: UUID,
        noteID: UUID,
        result: SyncConvergencePostCommitAdapterResult
    ) {
        guard let acknowledgment = activeEditorPresentationAcknowledgment,
              acknowledgment.updateID == updateID,
              acknowledgment.noteID == noteID else { return }
        activeEditorPresentationAcknowledgment = nil
        if activeEditorSyncUpdate?.id == updateID,
           activeEditorSyncUpdate?.noteID == noteID {
            activeEditorSyncUpdate = nil
        }
        acknowledgment.complete(result)
    }

    func registerActiveEditor(noteID: UUID) {
        mountedActiveEditorNoteID = noteID
        editorLifecyclePersistence.retry(noteID: noteID)
        resumePendingConvergencePresentationIfNeeded()
    }

    func unregisterActiveEditor(noteID: UUID) {
        guard mountedActiveEditorNoteID == noteID else { return }
        mountedActiveEditorNoteID = nil
        let result: SyncConvergencePostCommitAdapterResult = currentNote?.id == noteID ? .stillPending : .verifiedComplete
        resolveActiveEditorPresentation(noteID: noteID, result: result)
    }

    private func resolveActiveEditorPresentation(
        noteID: UUID,
        result: SyncConvergencePostCommitAdapterResult
    ) {
        guard let acknowledgment = activeEditorPresentationAcknowledgment,
              acknowledgment.noteID == noteID else { return }
        acknowledgeActiveEditorSyncUpdate(id: acknowledgment.updateID, noteID: noteID, result: result)
    }

    func publishConvergencePresentationUpdate(
        _ update: ActiveEditorSyncUpdate,
        incorporationIdentity: SyncConvergencePersistedIncorporationIdentity
    ) async -> SyncConvergencePostCommitAdapterResult {
        guard currentNote?.id == update.noteID else { return .verifiedComplete }
        guard mountedActiveEditorNoteID == update.noteID else { return .verifiedComplete }
        if activeEditorPresentationAcknowledgment != nil {
            return .stillPending
        }

        return await withCheckedContinuation { continuation in
            activeEditorPresentationAcknowledgment = ActiveEditorPresentationAcknowledgment(
                updateID: update.id,
                noteID: update.noteID,
                incorporationIdentity: incorporationIdentity,
                continuation: continuation
            )
            activeEditorSyncUpdate = update
        }
    }

    fileprivate func noteProjection(id noteID: UUID) -> SyncConvergenceProjectedNote? {
        refreshedNote(withID: noteID).map {
            SyncConvergenceProjectedNote(
                noteID: $0.id,
                folderID: $0.folder?.id,
                title: $0.title,
                body: $0.content,
                createdAt: $0.createdAt,
                modifiedAt: $0.modifiedAt
            )
        }
    }

    private func publishActiveEditorReload(noteID: UUID?, reason: ActiveEditorReloadReason) {
        guard let noteID,
              currentNote?.id == noteID else { return }
        activeEditorSyncUpdate = ActiveEditorSyncUpdate(
            noteID: noteID,
            disposition: .reload(reason)
        )
    }

    nonisolated private static func pendingIncomingBatchQueueFileURL() -> URL? {
        SyncBatchQueueFileLocation.pendingIncoming(for: .iPhone)
    }

    nonisolated private static func pendingLocalConvergenceBatchQueueFileURL() -> URL? {
        SyncBatchQueueFileLocation.pendingLocalConvergence(for: .iPhone)
    }

    nonisolated private static func makeProductionAnchoredRecoveryStore()
        -> FileBackedSyncBatchAnchoredRecoveryStore
    {
        do {
            return FileBackedSyncBatchAnchoredRecoveryStore(
                fileURL: try SyncBatchAnchoredRecoveryStoreFileLocation.fileURL(for: .iPhone)
            )
        } catch {
            preconditionFailure("The iPhone anchored recovery store requires Application Support.")
        }
    }

    private func isIncomingTextUnsafe(
        entityType: SyncConflictEntityType,
        entityID: UUID,
        field: SyncConflictField
    ) -> Bool {
        guard let activeNoteID = currentNote?.id else { return false }
        let affectedNoteID: UUID?
        switch (entityType, field) {
        case (.note, .noteTitle), (.note, .noteContent):
            affectedNoteID = entityID
        case (.pinnedThought, .pinnedText):
            affectedNoteID = fetchPinnedThought(withID: entityID)?.note?.id
        case (.folder, .folderTitle):
            affectedNoteID = nil
        default:
            affectedNoteID = nil
        }
        guard affectedNoteID == activeNoteID else { return false }
        guard let lastEditAt = recentTextEditByNoteID[activeNoteID] else { return false }
        return Date().timeIntervalSince(lastEditAt) < Self.syncTextQuietPeriod
    }

    private func removeUndoHistoryReferencingDeletedNote(noteID: UUID) {
        undoStack.removeAll { action in
            switch action {
            case .noteCreation(let snapshot):
                return snapshot.noteID == noteID
            case .folderCreation:
                return false
            case .noteMove(let snapshot):
                return snapshot.noteID == noteID
            case .noteDeletion(let snapshot):
                return snapshot.noteID == noteID
            case .folderDeletion(let snapshot):
                return snapshot.noteMoves.contains { $0.noteID == noteID }
            }
        }
        redoStack.removeAll { action in
            switch action {
            case .noteCreation(let snapshot):
                return snapshot.noteID == noteID
            case .folderCreation:
                return false
            case .noteMove(let snapshot):
                return snapshot.noteID == noteID
            case .noteDeletion(let snapshot):
                return snapshot.noteID == noteID
            case .folderDeletion(let snapshot):
                return snapshot.noteMoves.contains { $0.noteID == noteID }
            }
        }
    }

    private func isDescendantOrSame(_ folder: Folder, of ancestor: Folder) -> Bool {
        var cursor: Folder? = folder
        while let current = cursor {
            if current.id == ancestor.id {
                return true
            }
            cursor = current.parentFolder
        }
        return false
    }

    private func allFoldersInSubtree(of rootFolder: Folder) -> [Folder] {
        var result: [Folder] = []
        var queue: [Folder] = [rootFolder]

        while let next = queue.first {
            queue.removeFirst()
            result.append(next)
            queue.append(contentsOf: next.childFolders)
        }

        return result
    }

    func exportNotesForSharing(
        _ notesToExport: [Note],
        nowProvider: () -> Date = Date.init
    ) throws -> [URL] {
        let nonDeletedNotes = notesToExport.filter { $0.deletedAt == nil }
        guard !nonDeletedNotes.isEmpty else {
            throw NoteExportError.noNotesSelected
        }

        let exportTime = nowProvider()
        // Export committed structural authority, never potentially stale RTF.
        let formattingByNoteID = try Dictionary(uniqueKeysWithValues:
            nonDeletedNotes.map { note in
                (note.id, try detachedFormattingRuns(for: note))
            }
        )
        return try Self.writeStructuredExportJSON(
            notes: nonDeletedNotes,
            exportedAt: exportTime,
            formattingByNoteID: formattingByNoteID
        )
    }

    @discardableResult
    func importNotes(from exportURL: URL) async throws -> [Note] {
        let didStartAccessing = exportURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                exportURL.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: exportURL)
        let manifest: ExportManifest
        do {
            manifest = try JSONDecoder().decode(ExportManifest.self, from: data)
        } catch {
            throw NoteImportError.invalidFile
        }

        guard manifest.format == "myram-note-export",
              manifest.version == 1 || manifest.version == 2 else {
            throw NoteImportError.unsupportedFormat
        }

        // Reserve fresh detached mark identities before staging any SwiftData
        // models. No await is permitted between insertion and the single save.
        var preparedImports: [PreparedDetachedImport] = []
        for record in manifest.notes where record.deletedAt == nil {
            let note = Note(title: record.title, content: record.content)
            let sequence = try NoteSequenceStateBootstrapPersistence.prepareInitialState(
                noteID: note.id,
                body: note.content
            )
            let formatting: PreparedStructuralFormattingEdit
            if manifest.version == 2 {
                guard let runs = record.formattingRuns else {
                    throw NoteImportError.invalidFile
                }
                let projection = try Self.detachedFormattingProjection(
                    runs: runs,
                    body: record.content
                )
                formatting = try await NoteStructuralFormattingEditPlanner.prepare(
                    sequence: sequence.state,
                    currentMarkState: .empty,
                    desiredProjection: projection,
                    operationIDReserver: MyRAMSyncOperationIDAllocator.shared
                )
            } else {
                // V1 is plain text; a mislabeled mark payload cannot be discarded.
                guard record.formattingRuns == nil else {
                    throw NoteImportError.invalidFile
                }
                formatting = PreparedStructuralFormattingEdit(
                    finalMarkState: .empty,
                    emittedOperations: []
                )
            }
            preparedImports.append(PreparedDetachedImport(
                record: record,
                note: note,
                sequence: sequence,
                marks: formatting.finalMarkState,
                operations: formatting.emittedOperations
            ))
        }
        guard !preparedImports.isEmpty else {
            throw NoteImportError.noImportableNotes
        }

        let importedNotes: [Note]
        do {
            importedNotes = try preparedImports.map {
                try importNote(
                    from: $0.record,
                    note: $0.note,
                    sequence: $0.sequence,
                    marks: $0.marks
                )
            }
            try saveContext()
        } catch {
            context.rollback()
            throw error
        }
        let markOperations = Dictionary(uniqueKeysWithValues:
            preparedImports.map { ($0.note.id, $0.operations) }
        )
        publishImportedGraph(
            importedNotes,
            markOperationsByNoteID: markOperations
        )
        refreshCurrentFolderContent()
        selectNote(importedNotes[0])
        return importedNotes
    }

    nonisolated static func buildNoteExportText(
        for note: Note,
        exportedAt: Date = Date(),
        dateFormatter: (Date) -> String = NotesViewModel.defaultDateFormatter
    ) -> String {
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled"
            : note.title
        let body = note.content.isEmpty ? "(No content)" : note.content
        let pinnedThoughts = note.pinnedThoughts
            .sorted {
                if $0.order != $1.order {
                    return $0.order < $1.order
                }
                return $0.createdAt < $1.createdAt
            }
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let pinnedThoughtLines = pinnedThoughts.isEmpty
            ? ["Pinned:", "(None)"]
            : ["Pinned:"] + pinnedThoughts.map { "- \($0)" }

        let exportLines: [String] = [
            "MyRAM Notes Export",
            "Exported: \(dateFormatter(exportedAt))",
            "",
            "Title: \(title)",
            "Created: \(dateFormatter(note.createdAt))",
            "Modified: \(dateFormatter(note.modifiedAt))",
            ""
        ] + pinnedThoughtLines + [
            "",
            "Body:",
            body,
            ""
        ]
        return exportLines.joined(separator: "\n")
    }

    nonisolated static func makeExportFilename(notes: [Note], now: Date) -> String {
        let timestamp = makeExportTimestamp(now)
        if notes.count == 1, let note = notes.first {
            let stem = makeSafeFileStem(from: note.title, fallback: "Note")
            return "MyRAM-\(stem)-\(timestamp).myram"
        }
        return "MyRAM-Notes-\(timestamp).myram"
    }

    nonisolated private static func writeStructuredExportJSON(
        notes: [Note],
        exportedAt: Date,
        formattingByNoteID: [UUID: [ExportManifestFormattingRun]]
    ) throws -> [URL] {
        let exportRoot = try makeExportDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        var manifestNotes: [ExportManifestNote] = []
        var attachmentURLs: [URL] = []
        var usedAttachmentFilenames: Set<String> = []
        var textURLs: [URL] = []
        var usedTextFilenames: Set<String> = []

        for (index, note) in notes.enumerated() {
            let sortedAttachments = note.photoAttachments.sorted { $0.createdAt < $1.createdAt }
            var manifestAttachments: [ExportManifestAttachment] = []
            let textBaseName = makeSafeFileStem(from: note.title, fallback: "Note-\(index + 1)")
            let textFilename = "\(uniqueFilename(baseName: textBaseName, used: &usedTextFilenames)).txt"
            let textURL = exportRoot.appendingPathComponent(textFilename)
            let noteText = buildNoteExportText(for: note, exportedAt: exportedAt)
            guard let noteTextData = noteText.data(using: .utf8) else {
                throw NoteExportError.failedToEncodeText
            }
            try noteTextData.write(to: textURL, options: .atomic)
            textURLs.append(textURL)

            for attachment in sortedAttachments {
                let mimeType = inferredMimeType(for: attachment.imageData)
                let fileExtension = inferredImageFileExtension(for: attachment.imageData)
                let baseName = "\(note.id.uuidString)-\(attachment.id.uuidString)"
                let uniqueFileStem = uniqueFilename(baseName: baseName, used: &usedAttachmentFilenames)
                let filename = "\(uniqueFileStem).\(fileExtension)"
                let attachmentURL = exportRoot.appendingPathComponent(filename)
                try attachment.imageData.write(to: attachmentURL, options: .atomic)
                attachmentURLs.append(attachmentURL)

                manifestAttachments.append(
                    ExportManifestAttachment(
                        id: attachment.id.uuidString,
                        createdAt: iso8601Timestamp(from: attachment.createdAt),
                        mimeType: mimeType,
                        filename: filename,
                        data: attachment.imageData.base64EncodedString()
                    )
                )
            }

            manifestNotes.append(
                ExportManifestNote(
                    id: note.id.uuidString,
                    title: note.title,
                    content: note.content,
                    pinnedThoughts: sortedPinnedThoughtExportItems(for: note),
                    createdAt: iso8601Timestamp(from: note.createdAt),
                    modifiedAt: iso8601Timestamp(from: note.modifiedAt),
                    deletedAt: note.deletedAt.map(iso8601Timestamp(from:)),
                    folderPath: folderPathSegments(for: note.folder),
                    attachments: manifestAttachments,
                    formattingRuns: formattingByNoteID[note.id]
                )
            )
        }

        let manifest = ExportManifest(
            format: "myram-note-export",
            version: 2,
            exportedAt: iso8601Timestamp(from: exportedAt),
            notes: manifestNotes
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let manifestData = try? encoder.encode(manifest) else {
            throw NoteExportError.failedToEncodeManifest
        }

        let exportFilename = makeExportFilename(notes: notes, now: exportedAt)
        let exportURL = exportRoot.appendingPathComponent(exportFilename)
        if fileManager.fileExists(atPath: exportURL.path) {
            try fileManager.removeItem(at: exportURL)
        }
        try manifestData.write(to: exportURL, options: .atomic)
        return [exportURL]
            + textURLs.sorted { $0.lastPathComponent < $1.lastPathComponent }
            + attachmentURLs.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    nonisolated private static func sortedPinnedThoughtExportItems(for note: Note) -> [ExportManifestPinnedThought] {
        note.pinnedThoughts
            .sorted {
                if $0.order != $1.order {
                    return $0.order < $1.order
                }
                return $0.createdAt < $1.createdAt
            }
            .map {
                ExportManifestPinnedThought(
                    id: $0.id.uuidString,
                    text: $0.text,
                    order: $0.order,
                    isCollapsed: $0.isCollapsed,
                    createdAt: iso8601Timestamp(from: $0.createdAt),
                    modifiedAt: iso8601Timestamp(from: $0.modifiedAt)
                )
            }
    }

    private func importNote(
        from noteRecord: ExportManifestNote,
        note: Note,
        sequence: PreparedInitialNoteSequenceState,
        marks: SyncTextMarkState
    ) throws -> Note {
        let folder = folder(forPath: noteRecord.folderPath)
        note.createdAt = Self.date(from: noteRecord.createdAt) ?? .now
        note.modifiedAt = Self.date(from: noteRecord.modifiedAt) ?? .now
        _ = try NoteSequenceStateFullBodyIntegration.insertNewNote(
            note,
            preparedState: sequence,
            initialMarkState: marks,
            in: context
        )
        note.folder = folder

        let pinnedThoughts = noteRecord.pinnedThoughts.sorted {
            if $0.order != $1.order {
                return $0.order < $1.order
            }
            return $0.createdAt < $1.createdAt
        }

        for thoughtRecord in pinnedThoughts {
            let thought = PinnedThought(
                text: thoughtRecord.text,
                order: thoughtRecord.order,
                note: note
            )
            thought.isCollapsed = thoughtRecord.isCollapsed
            thought.createdAt = Self.date(from: thoughtRecord.createdAt) ?? note.createdAt
            thought.modifiedAt = Self.date(from: thoughtRecord.modifiedAt) ?? note.modifiedAt
            context.insert(thought)
            note.pinnedThoughts.append(thought)
        }

        for attachmentRecord in noteRecord.attachments {
            guard let imageData = Data(base64Encoded: attachmentRecord.data) else { continue }
            let attachment = NotePhotoAttachment(imageData: imageData, note: note)
            attachment.createdAt = Self.date(from: attachmentRecord.createdAt) ?? note.createdAt
            context.insert(attachment)
            note.photoAttachments.append(attachment)
        }

        folder?.modifiedAt = .now
        return note
    }

    private func publishImportedGraph(
        _ importedNotes: [Note],
        markOperationsByNoteID: [UUID: [SyncTextMarkOperation]]
    ) {
        var publishedFolderIDs: Set<UUID> = []

        for note in importedNotes {
            var ancestors: [Folder] = []
            var folder = note.folder
            while let currentFolder = folder {
                ancestors.append(currentFolder)
                folder = currentFolder.parentFolder
            }
            for currentFolder in ancestors.reversed()
            where publishedFolderIDs.insert(currentFolder.id).inserted {
                recordFolderSyncChange(currentFolder)
            }
        }

        for note in importedNotes {
            // One capture boundary owns creation and dependent formatting.
            // The Slice 2 planner assigns separate durable V1/V2 and V3 IDs.
            var capturedChanges = [SyncConvergenceCapturedLocalChange(
                change: IPhoneSyncBatchCaptureHook.noteCreated(note),
                evidence: nil
            )]
            if let operations = markOperationsByNoteID[note.id],
               !operations.isEmpty {
                capturedChanges.append(SyncConvergenceCapturedLocalChange(
                    change: .noteStructuralMarksChanged(
                        SyncBatchNoteStructuralMarksChangedChange(
                            noteID: note.id,
                            operations: operations,
                            modifiedAt: note.modifiedAt
                        )
                    ),
                    evidence: nil
                ))
            }
            recordSyncBatchChanges(capturedChanges)
            for pinnedText in note.pinnedThoughts {
                recordPinnedThoughtSyncChange(pinnedText)
            }
            for attachment in note.photoAttachments {
                recordPhotoAttachmentSyncChange(attachment, updatedAt: note.modifiedAt)
            }
        }
    }

    private func detachedFormattingRuns(
        for note: Note
    ) throws -> [ExportManifestFormattingRun] {
        let noteID = note.id
        var descriptor = FetchDescriptor<NoteSequenceStateRecord>(
            predicate: #Predicate { $0.noteID == noteID }
        )
        descriptor.fetchLimit = 2
        let records = try context.fetch(descriptor)
        guard records.count == 1,
              let record = records.first,
              record.markFormatVersion == NoteStructuralFormattingPersistence.schemaVersion else {
            throw NoteExportError.structuralFormattingUnavailable
        }
        do {
            let sequence = try NoteSequenceStatePersistenceCodec
                .decodeStructurallyValidatedState(record: record, noteID: note.id)
            guard NoteSequenceStateExactText.matches(sequence.visibleText, note.content) else {
                throw NoteExportError.structuralFormattingUnavailable
            }
            let marks = try NoteStructuralFormattingPersistence.decode(
                record: record,
                pairedWith: sequence
            )
            return try marks.visibleProjection(in: sequence).map { span in
                ExportManifestFormattingRun(
                    startUTF16Offset: span.startUTF16Offset,
                    utf16Length: span.utf16Length,
                    assignments: Dictionary(uniqueKeysWithValues:
                        SyncTextMarkKey.allCases.map {
                            ($0.rawValue, span.assignments[$0] ?? .clear)
                        }
                    )
                )
            }
        } catch {
            throw NoteExportError.structuralFormattingUnavailable
        }
    }

    private static func detachedFormattingProjection(
        runs: [ExportManifestFormattingRun],
        body: String
    ) throws -> NoteStructuralFormattingProjection {
        let knownKeys = Set(SyncTextMarkKey.allCases.map(\.rawValue))
        var projectedRuns: [NoteStructuralFormattingProjectionRun] = []
        projectedRuns.reserveCapacity(runs.count)
        for run in runs {
            guard Set(run.assignments.keys) == knownKeys else {
                throw NoteImportError.invalidFile
            }
            let assignments = Dictionary(uniqueKeysWithValues:
                run.assignments.compactMap { key, value -> (SyncTextMarkKey, SyncTextMarkAssignment)? in
                    guard let key = SyncTextMarkKey(rawValue: key) else { return nil }
                    return (key, value)
                }
            )
            projectedRuns.append(NoteStructuralFormattingProjectionRun(
                startUTF16Offset: run.startUTF16Offset,
                utf16Length: run.utf16Length,
                assignments: assignments
            ))
        }
        return NoteStructuralFormattingProjection(
            plainText: body,
            runs: projectedRuns
        )
    }

    private func folder(forPath path: [String]) -> Folder? {
        var parent: Folder?

        for rawSegment in path {
            let name = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }

            if let existingFolder = fetchFolders().first(where: { folder in
                folder.name == name && folder.parentFolder?.id == parent?.id
            }) {
                parent = existingFolder
                continue
            }

            let folder = Folder(name: name, parentFolder: parent)
            context.insert(folder)
            folders.append(folder)
            parent = folder
        }

        return parent
    }

    private func fetchFolders() -> [Folder] {
        let descriptor = FetchDescriptor<Folder>()
        return (try? context.fetch(descriptor)) ?? []
    }

    nonisolated private static func writeSingleNoteExport(note: Note, exportedAt: Date) throws -> URL {
        let exportText = buildNoteExportText(for: note, exportedAt: exportedAt)
        guard let utf8Data = exportText.data(using: .utf8) else {
            throw NoteExportError.failedToEncodeText
        }

        let exportDirectory = try makeExportDirectory()
        let filename = "\(makeSafeFileStem(from: note.title, fallback: "Note"))-\(makeExportTimestamp(exportedAt)).txt"
        let exportURL = exportDirectory.appendingPathComponent(filename)
        try utf8Data.write(to: exportURL, options: .atomic)
        return exportURL
    }

    nonisolated private static func writeMultipleNoteExportArchive(notes: [Note], exportedAt: Date) throws -> URL {
        let exportRoot = try makeExportDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notesDirectory = exportRoot.appendingPathComponent("Notes", isDirectory: true)
        let fileManager = FileManager.default

        try fileManager.createDirectory(at: notesDirectory, withIntermediateDirectories: true)

        var usedFilenames: Set<String> = []
        for (index, note) in notes.enumerated() {
            let baseName = makeSafeFileStem(from: note.title, fallback: "Note-\(index + 1)")
            let uniqueName = uniqueFilename(baseName: baseName, used: &usedFilenames)
            let noteText = buildNoteExportText(for: note, exportedAt: exportedAt)

            guard let utf8Data = noteText.data(using: .utf8) else {
                throw NoteExportError.failedToEncodeText
            }

            let fileURL = notesDirectory.appendingPathComponent("\(uniqueName).txt")
            try utf8Data.write(to: fileURL, options: .atomic)
        }

        let zipFilename = "MyRAM-Notes-\(makeExportTimestamp(exportedAt)).zip"
        let zipURL = exportRoot.appendingPathComponent(zipFilename)
        if fileManager.fileExists(atPath: zipURL.path) {
            try fileManager.removeItem(at: zipURL)
        }
        let filesToArchive = try fileManager.contentsOfDirectory(
            at: notesDirectory,
            includingPropertiesForKeys: nil
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }

        let archiveEntries: [(name: String, data: Data)] = try filesToArchive.map { url in
            let fileData = try Data(contentsOf: url)
            return ("Notes/\(url.lastPathComponent)", fileData)
        }

        try writeZipArchive(entries: archiveEntries, to: zipURL)
        return zipURL
    }

    nonisolated private static func makeExportDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MyRAMExports", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    nonisolated private static func makeExportTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    nonisolated private static func makeSafeFileStem(from rawTitle: String, fallback: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(40)
        let safe = String(mapped).trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? fallback : safe
    }

    nonisolated private static func folderPathSegments(for folder: Folder?) -> [String] {
        var segments: [String] = []
        var cursor = folder
        while let current = cursor {
            segments.append(current.name)
            cursor = current.parentFolder
        }
        return segments.reversed()
    }

    nonisolated private static func inferredMimeType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3,
           bytes[0] == 0xFF,
           bytes[1] == 0xD8,
           bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 8,
           bytes[0] == 0x89,
           bytes[1] == 0x50,
           bytes[2] == 0x4E,
           bytes[3] == 0x47,
           bytes[4] == 0x0D,
           bytes[5] == 0x0A,
           bytes[6] == 0x1A,
           bytes[7] == 0x0A {
            return "image/png"
        }
        if bytes.count >= 6,
           bytes[0] == 0x47,
           bytes[1] == 0x49,
           bytes[2] == 0x46,
           bytes[3] == 0x38 {
            return "image/gif"
        }
        if bytes.count >= 12,
           bytes[0] == 0x52,
           bytes[1] == 0x49,
           bytes[2] == 0x46,
           bytes[3] == 0x46,
           bytes[8] == 0x57,
           bytes[9] == 0x45,
           bytes[10] == 0x42,
           bytes[11] == 0x50 {
            return "image/webp"
        }
        if bytes.count >= 12,
           bytes[4] == 0x66,
           bytes[5] == 0x74,
           bytes[6] == 0x79,
           bytes[7] == 0x70 {
            return "image/heic"
        }
        return "application/octet-stream"
    }

    nonisolated private static func inferredImageFileExtension(for data: Data) -> String {
        let mimeType = inferredMimeType(for: data)
        switch mimeType {
        case "image/jpeg":
            return "jpg"
        case "image/png":
            return "png"
        case "image/gif":
            return "gif"
        case "image/webp":
            return "webp"
        case "image/heic":
            return "heic"
        default:
            return "bin"
        }
    }

    nonisolated private static func iso8601Timestamp(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    nonisolated private static func date(from timestamp: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: timestamp)
    }

    nonisolated private static func uniqueFilename(baseName: String, used: inout Set<String>) -> String {
        if !used.contains(baseName) {
            used.insert(baseName)
            return baseName
        }

        var index = 2
        while used.contains("\(baseName)-\(index)") {
            index += 1
        }
        let unique = "\(baseName)-\(index)"
        used.insert(unique)
        return unique
    }

    nonisolated private static func writeZipArchive(
        entries: [(name: String, data: Data)],
        to url: URL
    ) throws {
        var archiveData = Data()
        var centralDirectoryData = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            guard nameData.count <= Int(UInt16.max),
                  entry.data.count <= Int(UInt32.max),
                  archiveData.count <= Int(UInt32.max) else {
                throw NoteExportError.failedToCreateArchive
            }

            let crc32 = crc32(for: entry.data)
            let fileSize = UInt32(entry.data.count)
            let localHeaderOffset = UInt32(archiveData.count)

            appendUInt32(0x04034B50, to: &archiveData)
            appendUInt16(20, to: &archiveData)
            appendUInt16(0, to: &archiveData)
            appendUInt16(0, to: &archiveData)
            appendUInt16(0, to: &archiveData)
            appendUInt16(0, to: &archiveData)
            appendUInt32(crc32, to: &archiveData)
            appendUInt32(fileSize, to: &archiveData)
            appendUInt32(fileSize, to: &archiveData)
            appendUInt16(UInt16(nameData.count), to: &archiveData)
            appendUInt16(0, to: &archiveData)
            archiveData.append(nameData)
            archiveData.append(entry.data)

            appendUInt32(0x02014B50, to: &centralDirectoryData)
            appendUInt16(20, to: &centralDirectoryData)
            appendUInt16(20, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt32(crc32, to: &centralDirectoryData)
            appendUInt32(fileSize, to: &centralDirectoryData)
            appendUInt32(fileSize, to: &centralDirectoryData)
            appendUInt16(UInt16(nameData.count), to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt16(0, to: &centralDirectoryData)
            appendUInt32(0, to: &centralDirectoryData)
            appendUInt32(localHeaderOffset, to: &centralDirectoryData)
            centralDirectoryData.append(nameData)
        }

        guard archiveData.count <= Int(UInt32.max),
              centralDirectoryData.count <= Int(UInt32.max),
              entries.count <= Int(UInt16.max) else {
            throw NoteExportError.failedToCreateArchive
        }

        let centralDirectoryOffset = UInt32(archiveData.count)
        let centralDirectorySize = UInt32(centralDirectoryData.count)
        let entryCount = UInt16(entries.count)
        archiveData.append(centralDirectoryData)

        appendUInt32(0x06054B50, to: &archiveData)
        appendUInt16(0, to: &archiveData)
        appendUInt16(0, to: &archiveData)
        appendUInt16(entryCount, to: &archiveData)
        appendUInt16(entryCount, to: &archiveData)
        appendUInt32(centralDirectorySize, to: &archiveData)
        appendUInt32(centralDirectoryOffset, to: &archiveData)
        appendUInt16(0, to: &archiveData)

        try archiveData.write(to: url, options: .atomic)
    }

    nonisolated private static func crc32(for data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crc32LookupTable[index]
        }
        return crc ^ 0xFFFF_FFFF
    }

    nonisolated private static let crc32LookupTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            if (crc & 1) == 1 {
                crc = (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >>= 1
            }
        }
        return crc
    }

    nonisolated private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    nonisolated private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    nonisolated static func defaultDateFormatter(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

extension NotesViewModel: SyncConvergenceIncomingLocalBoundaryAdapter {
    private static func legacyDisposition(
        forBoundaryOutcome outcome: SyncConvergenceRuntimeOutcome
    ) -> LegacyIncomingCandidateDisposition {
        if case .quarantined = outcome {
            return .quarantined
        }
        return .retryRequired
    }

    private func finalizePendingLocalObligationForLegacyIncomingChangesIfNeeded(
        beforeIncomingBodyMutationFor noteIDs: Set<UUID>
    ) async -> SyncConvergenceRuntimeOutcome? {
        let queuedOutcome = await syncConvergenceRuntime.admitQueuedLocalObligationsForIncomingMutation(affecting: noteIDs)
        if case .cannotProceed(let outcome) = queuedOutcome {
            return outcome
        }

        for noteID in noteIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard await syncBatchAccumulator.containsPendingBodyChange(for: noteID) else { continue }
            let collection: SyncPreparedLocalObligationCollection
            do {
                guard let prepared = try await syncBatchAccumulator.takePendingCollectionIfAffecting(
                    noteID: noteID
                ) else { return nil }
                collection = prepared
            } catch {
                syncBatchErrorMessage = Self.capturePreparationFailureMessage
                return .blocked(SyncBatchDrainFailure(
                    batchID: await syncBatchAccumulator.pendingBatchID(),
                    kind: .invalidMergePlan
                ))
            }
            switch await durablyAdmitPreparedLocalCollection(collection) {
            case .admitted:
                let affectedNoteIDs = Set(
                    collection.obligations.flatMap { $0.changes.map(\.noteID) }
                )
                let outcome = await syncConvergenceRuntime
                    .admitQueuedLocalObligationsForIncomingMutation(
                        affecting: affectedNoteIDs
                    )
                if case .cannotProceed(let runtimeOutcome) = outcome {
                    return runtimeOutcome
                }
            case .retryableCapacity:
                return .blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queueCapacity
                    )
                )
            case .retryablePersistenceFailure:
                return .blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queuePersistence
                    )
                )
            case .terminal(let outcome):
                return outcome
            }
        }
        return nil
    }

    func prepareForIncomingBodyMutation(
        affecting noteIDs: Set<UUID>
    ) async -> SyncConvergenceIncomingLocalBoundaryPreparation {
        for noteID in noteIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard await syncBatchAccumulator.containsPendingBodyChange(for: noteID) else { continue }
            let collection: SyncPreparedLocalObligationCollection
            do {
                guard let prepared = try await syncBatchAccumulator.takePendingCollectionIfAffecting(
                    noteID: noteID
                ) else {
                    return .failed(.boundaryInvariantViolation(noteID: noteID))
                }
                collection = prepared
            } catch {
                syncBatchErrorMessage = Self.capturePreparationFailureMessage
                return .cannotProceed(.blocked(SyncBatchDrainFailure(
                    batchID: await syncBatchAccumulator.pendingBatchID(),
                    kind: .invalidMergePlan
                )))
            }
            switch await durablyAdmitPreparedLocalCollection(collection) {
            case .admitted:
                return .durablyAdmittedLocalObligations(
                    noteIDs: Set(
                        collection.obligations.flatMap {
                            $0.changes.map(\.noteID)
                        }
                    )
                )
            case .retryableCapacity:
                return .cannotProceed(.blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queueCapacity
                    )
                ))
            case .retryablePersistenceFailure:
                return .cannotProceed(.blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queuePersistence
                    )
                ))
            case .terminal(let outcome):
                return .cannotProceed(outcome)
            }
        }
        return .ready
    }
}

private extension ModelContext {
    func hasPendingChanges(for modelType: Note.Type, id: UUID) -> Bool {
        hasPendingModelChange { (note: Note) in note.id == id }
    }

    func hasPendingChanges(for modelType: Folder.Type, id: UUID) -> Bool {
        hasPendingModelChange { (folder: Folder) in folder.id == id }
    }

    func hasPendingChanges(for modelType: PinnedThought.Type, id: UUID) -> Bool {
        hasPendingModelChange { (thought: PinnedThought) in thought.id == id }
    }

    func hasPendingChanges(for modelType: NotePhotoAttachment.Type, id: UUID) -> Bool {
        hasPendingModelChange { (attachment: NotePhotoAttachment) in attachment.id == id }
    }

    private func hasPendingModelChange<T: PersistentModel>(_ matches: (T) -> Bool) -> Bool {
        (insertedModelsArray + changedModelsArray + deletedModelsArray).contains {
            guard let model = $0 as? T else { return false }
            return matches(model)
        }
    }
}

private struct ActiveEditorPresentationAcknowledgment {
    let updateID: UUID
    let noteID: UUID
    let incorporationIdentity: SyncConvergencePersistedIncorporationIdentity
    let continuation: CheckedContinuation<SyncConvergencePostCommitAdapterResult, Never>

    func complete(_ result: SyncConvergencePostCommitAdapterResult) {
        continuation.resume(returning: result)
    }
}

enum PinnedThoughtMoveDirection {
    case up
    case down
}

private enum UndoAction {
    case noteCreation(NoteCreationUndoSnapshot)
    case folderCreation(FolderCreationUndoSnapshot)
    case noteMove(NoteMoveUndoSnapshot)
    case noteDeletion(NoteDeletionUndoSnapshot)
    case folderDeletion(FolderDeletionUndoSnapshot)
}

private struct NoteCreationUndoSnapshot {
    let noteID: UUID
    let folderID: UUID?
}

private struct FolderCreationUndoSnapshot {
    let folderID: UUID
    let name: String
    let createdAt: Date
    let modifiedAt: Date
    let parentFolderID: UUID?
}

private struct NoteMoveUndoSnapshot {
    let noteID: UUID
    let sourceFolderID: UUID?
    let destinationFolderID: UUID?
}

private struct NoteDeletionUndoSnapshot {
    let noteID: UUID
    let previousDeletedAt: Date?
    let previousFolderID: UUID?
}

private struct FolderDeletionUndoSnapshot {
    let folders: [FolderUndoSnapshot]
    let noteMoves: [NoteFolderUndoSnapshot]
    let preserveNotes: Bool
}

private struct FolderUndoSnapshot {
    let id: UUID
    let name: String
    let createdAt: Date
    let modifiedAt: Date
    let parentFolderID: UUID?
    let depth: Int
}

private struct NoteFolderUndoSnapshot {
    let noteID: UUID
    let originalFolderID: UUID?
    let previousDeletedAt: Date?
}

private struct ExportManifest: Codable {
    let format: String
    let version: Int
    let exportedAt: String
    let notes: [ExportManifestNote]
}

private struct ExportManifestNote: Codable {
    let id: String
    let title: String
    let content: String
    let pinnedThoughts: [ExportManifestPinnedThought]
    let createdAt: String
    let modifiedAt: String
    let deletedAt: String?
    let folderPath: [String]
    let attachments: [ExportManifestAttachment]
    // V2 carries canonical visible marks, never source-device element IDs.
    let formattingRuns: [ExportManifestFormattingRun]?
}

private struct ExportManifestFormattingRun: Codable, Sendable {
    let startUTF16Offset: Int
    let utf16Length: Int
    let assignments: [String: SyncTextMarkAssignment]
}

private struct PreparedDetachedImport {
    let record: ExportManifestNote
    let note: Note
    let sequence: PreparedInitialNoteSequenceState
    let marks: SyncTextMarkState
    let operations: [SyncTextMarkOperation]
}

private struct ExportManifestPinnedThought: Codable {
    let id: String
    let text: String
    let order: Int
    let isCollapsed: Bool
    let createdAt: String
    let modifiedAt: String
}

private struct ExportManifestAttachment: Codable {
    let id: String
    let createdAt: String
    let mimeType: String
    let filename: String
    let data: String
}

enum NoteExportError: LocalizedError {
    case noNotesSelected
    case structuralFormattingUnavailable
    case failedToEncodeText
    case failedToEncodeManifest
    case failedToCreateArchive

    var errorDescription: String? {
        switch self {
        case .noNotesSelected:
            "No notes were selected to export."
        case .structuralFormattingUnavailable:
            "The note's structural formatting is unavailable; export was stopped to prevent formatting loss."
        case .failedToEncodeText:
            "The note export could not be encoded as UTF-8."
        case .failedToEncodeManifest:
            "The note export manifest could not be encoded as JSON."
        case .failedToCreateArchive:
            "The selected notes could not be zipped for export."
        }
    }
}

enum NoteImportError: LocalizedError {
    case invalidFile
    case unsupportedFormat
    case noImportableNotes

    var errorDescription: String? {
        switch self {
        case .invalidFile:
            "The selected file is not a valid MyRAM export."
        case .unsupportedFormat:
            "This MyRAM export format is not supported."
        case .noImportableNotes:
            "The selected MyRAM export does not contain any importable notes."
        }
    }
}
