import AnchoredSequenceCore
import Foundation
import SwiftData

enum SyncConvergenceRuntimeOutcome {
    case drained(appliedBatchIDs: Set<UUID>)
    case pending(Set<SyncConvergencePostCommitPendingWork>)
    case deferred(SyncConvergenceDeferredWork)
    case quarantined(SyncConvergenceQuarantinedWork)
    case alreadyDraining
    case blocked(SyncBatchDrainFailure)
}

enum SyncConvergenceLocalObligationCollectionAdmissionResult {
    case admitted
    case retryableCapacity
    case retryablePersistenceFailure
    case terminal(SyncConvergenceRuntimeOutcome)
}

struct SyncConvergenceDrainCompletion {
    let outcome: SyncConvergenceRuntimeOutcome
    let successfullyCompletedBatchIDs: Set<UUID>
}

@MainActor
protocol SyncConvergenceRemoteAcknowledgementRetaining: AnyObject {
    func retainCompletedRemoteBatchAcknowledgements(_ batchIDs: Set<SyncBatchID>)
}

enum SyncConvergenceRemoteBatchDisposition: Equatable, Sendable {
    case acknowledgementPermitted
    case acknowledgementDeferred
    case recoverableAnchorlessCompatibilityRejection
    case recoverableAnchoredStructuralRejection
}

enum SyncConvergenceRemoteBatchDispositionPolicy {
    static func disposition(
        for outcome: SyncConvergenceRuntimeOutcome,
        batchID: UUID
    ) -> SyncConvergenceRemoteBatchDisposition {
        switch outcome {
        case .drained(let appliedBatchIDs):
            return appliedBatchIDs.contains(batchID)
                ? .acknowledgementPermitted
                : .acknowledgementDeferred
        case .alreadyDraining, .pending, .blocked:
            return .acknowledgementDeferred
        case .quarantined(let work):
            for item in work.items where item.domain == .incoming && item.batchID == batchID {
                switch item.reason {
                case .anchoredTerminalStructuralFailure, .anchoredBootstrapConflict:
                    return .recoverableAnchoredStructuralRejection
                case .localEvidenceContinuityViolation, .localEvidenceIndexMismatch,
                     .localEvidenceInvalidOperation, .localEvidenceBaseHashMismatch,
                     .staleAuthoritativeState:
                    continue
                }
            }
            return .acknowledgementDeferred
        case .deferred(let work):
            for item in work.incoming where item.batchID == batchID {
                guard case .planning(let reason) = item.reason else { continue }
                switch reason {
                case .anchorlessMatchingBaseEvidenceUnavailable, .unreconstructableBase:
                    return .recoverableAnchorlessCompatibilityRejection
                case .unsupportedReconciliation, .historyPressure, .missingFolderDependency,
                     .structuralMarkDependency:
                    continue
                }
            }
            return .acknowledgementDeferred
        }
    }
}

protocol SyncConvergenceIncomingLocalBoundaryAdapter: AnyObject {
    @MainActor
    func prepareForIncomingBodyMutation(
        affecting noteIDs: Set<UUID>
    ) async -> SyncConvergenceIncomingLocalBoundaryPreparation
}

enum SyncConvergenceIncomingLocalBoundaryPreparation {
    case ready
    case localObligations(SyncPreparedLocalObligationCollection)
    case durablyAdmittedLocalObligations(noteIDs: Set<UUID>)
    case cannotProceed(SyncConvergenceRuntimeOutcome)
    case failed(SyncConvergenceIncomingLocalBoundaryFailure)
}

enum SyncConvergenceIncomingLocalBoundaryFailure: Equatable {
    case localCaptureFailed(noteID: UUID)
    case localPersistenceFailed(noteID: UUID)
    case boundaryInvariantViolation(noteID: UUID)
    case localStateChanged(noteID: UUID)
}

enum SyncConvergenceIncomingLocalBoundaryOutcome {
    case ready
    case evidenceRegistered(obligationID: UUID)
    case cannotProceed(SyncConvergenceRuntimeOutcome)
}

/// Captures the document-scale work performed while registering one or more local batches.
final class SyncConvergenceLocalEvidenceMetrics {
    private(set) var wholeBodyHashCount = 0
    private(set) var wholeBodyReconstructionCount = 0
    private(set) var retainedOperationRecordCount = 0
    private(set) var saveCount = 0
    private(set) var submittedBodyOperationCount = 0

    func reset() {
        wholeBodyHashCount = 0
        wholeBodyReconstructionCount = 0
        retainedOperationRecordCount = 0
        saveCount = 0
        submittedBodyOperationCount = 0
    }

    fileprivate func recordSubmittedBodyOperations(_ count: Int) { submittedBodyOperationCount += count }
    fileprivate func recordWholeBodyHash() { wholeBodyHashCount += 1 }
    fileprivate func recordWholeBodyReconstruction() { wholeBodyReconstructionCount += 1 }
    fileprivate func recordRetainedOperation() { retainedOperationRecordCount += 1 }
    fileprivate func recordSave() { saveCount += 1 }
}

@MainActor
final class SyncConvergenceRuntime {
    private let context: ModelContext
    private let container: ModelContainer
    private let convergenceQueue: FileBackedSyncBatchQueue
    private let localObligationQueue: FileBackedSyncConvergenceLocalObligationQueue
    private weak var localBatchTransportAdapter: SyncConvergenceLocalBatchTransportAdapter?
    private let presentationAdapter: SyncConvergencePresentationAdapter
    private let planner = SyncConvergencePlanner()
    private let incorporationExecutor = SyncConvergenceIncorporationExecutor()
    private lazy var postCommitExecutor = SyncConvergencePostCommitExecutor(
        store: SwiftDataSyncConvergencePostCommitStore(context: ModelContext(container)),
        queueCleanupAdapter: convergenceQueue,
        anchoredRecoveryAdapter: anchoredRecoveryStore,
        lifecycleConflictAdapter: conflictStore as? SyncConvergenceLifecycleConflictAdapter,
        presentationAdapter: presentationAdapter
    )
    private lazy var pendingPostCommitSource = SwiftDataSyncConvergencePostCommitStore(context: ModelContext(container))
    private var isDraining = false
    private var activeTransferComponentIDs: Set<UUID> = []
    private var drainRequestedWhileActive = false
    private var activeDrainWaiters: [CheckedContinuation<SyncConvergenceDrainCompletion, Never>] = []
    private var activeDrainSuccessfullyCompletedBatchIDs: Set<UUID> = []
    private var lastCompletedDrainCompletion: SyncConvergenceDrainCompletion?
    private var completedDrainGeneration: UInt64 = 0
    private let localEvidenceMetrics: SyncConvergenceLocalEvidenceMetrics?
    private weak var incomingLocalBoundaryAdapter: SyncConvergenceIncomingLocalBoundaryAdapter?
    private let conflictStore: SyncConflictStoring
    private let anchoredRecoveryStore: FileBackedSyncBatchAnchoredRecoveryStore?

    init(
        context: ModelContext,
        convergenceQueue: FileBackedSyncBatchQueue,
        localObligationQueue: FileBackedSyncConvergenceLocalObligationQueue,
        localBatchTransportAdapter: SyncConvergenceLocalBatchTransportAdapter?,
        presentationAdapter: SyncConvergencePresentationAdapter,
        incomingLocalBoundaryAdapter: SyncConvergenceIncomingLocalBoundaryAdapter? = nil,
        conflictStore: SyncConflictStoring = SyncConflictStore(),
        localEvidenceMetrics: SyncConvergenceLocalEvidenceMetrics? = nil,
        anchoredRecoveryPlatform: SyncBatchPlatform? = nil,
        anchoredRecoveryStore: FileBackedSyncBatchAnchoredRecoveryStore? = nil
    ) {
        self.context = context
        container = context.container
        self.convergenceQueue = convergenceQueue
        self.localObligationQueue = localObligationQueue
        self.localBatchTransportAdapter = localBatchTransportAdapter
        self.presentationAdapter = presentationAdapter
        self.incomingLocalBoundaryAdapter = incomingLocalBoundaryAdapter
        self.conflictStore = conflictStore
        self.localEvidenceMetrics = localEvidenceMetrics
        if let anchoredRecoveryStore {
            self.anchoredRecoveryStore = anchoredRecoveryStore
        } else if let anchoredRecoveryPlatform,
                  let fileURL = try? SyncBatchAnchoredRecoveryStoreFileLocation.fileURL(
                    for: anchoredRecoveryPlatform
                  ) {
            self.anchoredRecoveryStore = FileBackedSyncBatchAnchoredRecoveryStore(fileURL: fileURL)
        } else {
            self.anchoredRecoveryStore = nil
        }
    }

    /// Ordinary receipt/capture and ACK admission share the same durable
    /// authority. A failed lookup cannot authorize independent delivery.
    func permitsOrdinaryRemoteBatch(_ batchID: UUID) -> Bool {
        guard !activeTransferComponentIDs.contains(batchID) else { return false }
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: ModelContext(container))
        do { return try !transaction.ownsTransferComponent(batchID: batchID) }
        catch { return false }
    }

    /// The sender owns retry until the entire receipt is complete. Do not
    /// enqueue its constituents in the ordinary incoming queue, even on retry.
    /// The same drain owner serializes local evidence, incorporation and
    /// component post-commit work; only this entry returns a transfer ACK.
    func submitPinnedTextTransfer(
        _ delivery: SyncConvergencePinnedTextTransferDelivery,
        allowsNewIncorporation: Bool,
        isTextApplicationUnsafe: @escaping (SyncConflictEntityType, UUID, SyncConflictField) -> Bool
    ) async throws -> SyncConvergencePinnedTextTransferAcknowledgement? {
        guard !isDraining else { return nil }
        guard let transferConflicts = conflictStore as? SyncConflictStore else {
            throw SyncConvergencePinnedTextTransferError.unsafeNote
        }
        let activationEnabled = SyncBatchAnchoredPayloadCapability.isEnabled
        for batch in delivery.batches {
            try SyncBatchAnchoredPayloadPolicy.validateConvergenceCore(batch, activationEnabled: activationEnabled)
        }
        beginOwnedDrain()
        activeTransferComponentIDs = Set(delivery.batches.map(\.id))
        var outcome: SyncConvergenceRuntimeOutcome = .drained(appliedBatchIDs: [])
        defer { _ = finishOwnedDrain(outcome) }
        do {
            let receiptContext = ModelContext(container)
            receiptContext.autosaveEnabled = false
            let receiptTransaction = SwiftDataSyncConvergencePersistenceTransaction(context: receiptContext)
            if try !receiptTransaction.hasTransferReceipt(matching: delivery) {
                // A reconnect may lose the earlier bootstrap ACK even though the
                // complete transfer was committed. Receipt replay is safe before
                // bootstrap; a new incorporation is not.
                guard allowsNewIncorporation else { return nil }
                guard [PersistedQueueHealth.healthy, .fileMissing].contains(convergenceQueue.snapshot().health),
                      [PersistedQueueHealth.healthy, .fileMissing].contains(localObligationQueue.snapshot().health) else {
                    throw SyncConvergencePinnedTextTransferError.unsafeNote
                }
                // A component must never have an independent durable queue owner.
                guard delivery.batches.allSatisfy({ !convergenceQueue.contains($0.id) && !localObligationQueue.contains($0.id) }) else {
                    throw SyncConvergencePinnedTextTransferError.independentlyIncorporatedComponent
                }
                outcome = await performOwnedDrain(activationEnabled: activationEnabled)
                guard case .drained = outcome else { return nil }
                switch await satisfyIncomingLocalBoundary(batchID: delivery.bodyBatchID,
                                                          noteIDs: [delivery.transfer.noteID]) {
                case .ready: break
                case .evidenceRegistered:
                    outcome = await performOwnedDrain(activationEnabled: activationEnabled)
                    return nil
                case .cannotProceed(let blocked):
                    outcome = blocked
                    return nil
                }
                // Recheck after the asynchronous local boundary. No suspension
                // is permitted between these checks and the atomic save.
                guard !context.hasChanges,
                      !convergenceQueue.pendingBatches.contains(where: {
                          Self.affectedNoteIDs(in: $0).contains(delivery.transfer.noteID) ||
                              activeTransferComponentIDs.contains($0.id)
                      }),
                      !localObligationQueue.pendingObligations.contains(where: {
                          Self.affectedNoteIDs(in: $0.batch).contains(delivery.transfer.noteID) ||
                              activeTransferComponentIDs.contains($0.id)
                      }) else {
                    outcome = .blocked(SyncBatchDrainFailure(batchID: delivery.bodyBatchID, kind: .staleAuthoritativeState))
                    return nil
                }
                let transferContext = ModelContext(container)
                transferContext.autosaveEnabled = false
                _ = try incorporationExecutor.incorporatePinnedTextTransfer(
                    delivery, transaction: .init(context: transferContext),
                    conflictStore: transferConflicts, committedAt: Date(),
                    activationEnabled: activationEnabled,
                    planningInput: { try self.makePlanningInput(for: $0, in: transferContext) },
                    isTextApplicationUnsafe: isTextApplicationUnsafe
                )
            }
            let baselineContext = ModelContext(container)
            baselineContext.autosaveEnabled = false
            try SwiftDataSyncConvergencePersistenceTransaction(context: baselineContext)
                .materializeTransferMarkerBaselines(delivery, conflictStore: transferConflicts)
            outcome = await performOwnedDrain(activationEnabled: activationEnabled)
            let completionContext = ModelContext(container)
            completionContext.autosaveEnabled = false
            return try SwiftDataSyncConvergencePersistenceTransaction(context: completionContext)
                .completedTransferAcknowledgement(delivery)
        } catch {
            outcome = .blocked(SyncBatchDrainFailure(batchID: delivery.bodyBatchID, kind: .persistence))
            throw error
        }
    }

    func submitRemoteBatch(_ batch: SyncBatch) async -> SyncConvergenceRuntimeOutcome {
        await submitRemoteBatchCore(
            batch,
            activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled
        )
    }

    func submitRemoteBatchAwaitingDrainOwnership(
        _ batch: SyncBatch
    ) async -> SyncConvergenceDrainCompletion {
        let startingGeneration = completedDrainGeneration
        let outcome = await submitRemoteBatch(batch)
        if case .alreadyDraining = outcome,
           let completion = await awaitActiveDrainCompletion() {
            return completion
        }
        if completedDrainGeneration != startingGeneration,
           let completion = lastCompletedDrainCompletion {
            return completion
        }
        return SyncConvergenceDrainCompletion(outcome: outcome, successfullyCompletedBatchIDs: [])
    }

#if DEBUG
    func submitRemoteBatchForTesting(
        _ batch: SyncBatch,
        activationEnabled: Bool
    ) async -> SyncConvergenceRuntimeOutcome {
        await submitRemoteBatchCore(batch, activationEnabled: activationEnabled)
    }
#endif

    private func submitRemoteBatchCore(
        _ batch: SyncBatch,
        activationEnabled: Bool
    ) async -> SyncConvergenceRuntimeOutcome {
        guard permitsOrdinaryRemoteBatch(batch.id) else {
            return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .invalidMergePlan))
        }
        do {
            try SyncBatchAnchoredPayloadPolicy.validateConvergenceCore(
                batch,
                activationEnabled: activationEnabled
            )
        } catch {
            return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .invalidMergePlan))
        }
        guard !batch.changes.isEmpty else { return .drained(appliedBatchIDs: []) }
        if !convergenceQueue.contains(batch.id) {
            do {
                try convergenceQueue.enqueueIncomingCore(
                    batch,
                    activationEnabled: activationEnabled
                )
            } catch {
                return .blocked(SyncBatchDrainFailureClassifier.classify(error, batchID: batch.id))
            }
        }
        return await drain(activationEnabled: activationEnabled)
    }

    func submitLocalBatch(_ batch: SyncBatch) async -> SyncConvergenceRuntimeOutcome {
        do {
            try SyncBatchAnchoredPayloadPolicy.validateConvergence(batch)
        } catch {
            return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .invalidMergePlan))
        }
        return await submitLocalObligation(SyncConvergenceLocalObligation(legacyBatch: batch))
    }

    func submitLocalObligation(_ obligation: SyncConvergenceLocalObligation) async -> SyncConvergenceRuntimeOutcome {
        guard let collection = SyncPreparedLocalObligationCollection([obligation]) else {
            preconditionFailure("A single local obligation must form a non-empty collection")
        }
        return await submitLocalObligations(collection)
    }

    func submitLocalObligations(
        _ collection: SyncPreparedLocalObligationCollection
    ) async -> SyncConvergenceRuntimeOutcome {
        switch await admitLocalObligationCollection(collection) {
        case .admitted:
            return await resumePendingWork()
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

    func admitLocalObligationCollection(
        _ collection: SyncPreparedLocalObligationCollection
    ) async -> SyncConvergenceLocalObligationCollectionAdmissionResult {
        for obligation in collection.obligations {
            do {
                try SyncBatchAnchoredPayloadPolicy.validateConvergence(
                    obligation.batch
                )
                if case .captured = obligation.evidence {
                    _ = try SyncConvergenceLocalEvidenceCapture.validate(
                        obligation: obligation
                    )
                }
            } catch let evidenceError as SyncConvergenceLocalEvidenceCaptureError {
                return .terminal(.quarantined(
                    SyncConvergenceQuarantinedWork(items: [
                        SyncConvergenceQuarantinedItem(
                            domain: .localObligation,
                            batchID: obligation.id,
                            affectedNoteIDs: Self.affectedNoteIDs(in: obligation.batch),
                            originDeviceID: obligation.batch.originDeviceID,
                            reason: Self.quarantineReason(for: evidenceError)
                        )
                    ])
                ))
            } catch {
                return .terminal(.blocked(
                    SyncBatchDrainFailureClassifier.classify(
                        error,
                        batchID: obligation.id
                    )
                ))
            }
        }

        do {
            try localObligationQueue.enqueueAtomically(collection.obligations)
            return .admitted
        } catch FileBackedSyncConvergenceLocalObligationQueue.QueueError.capacityExceeded {
            let relief: SyncConvergenceLocalObligationPassOutcome
            do {
                relief = try await satisfyLocalObligations()
            } catch {
                return .terminal(.blocked(
                    SyncBatchDrainFailureClassifier.classify(
                        error,
                        batchID: collection.primary.id
                    )
                ))
            }
            switch relief {
            case .complete, .deferred:
                do {
                    try localObligationQueue.enqueueAtomically(
                        collection.obligations
                    )
                    return .admitted
                } catch FileBackedSyncConvergenceLocalObligationQueue.QueueError.capacityExceeded {
                    return .retryableCapacity
                } catch FileBackedSyncConvergenceLocalObligationQueue.QueueError.persistenceFailed {
                    return .retryablePersistenceFailure
                } catch {
                    return .terminal(.blocked(
                        SyncBatchDrainFailureClassifier.classify(
                            error,
                            batchID: collection.primary.id
                        )
                    ))
                }
            case .quarantined(let quarantined):
                return .terminal(.quarantined(
                    SyncConvergenceQuarantinedWork(items: quarantined)
                ))
            case .blocked(let failure):
                return .terminal(.blocked(failure))
            }
        } catch FileBackedSyncConvergenceLocalObligationQueue.QueueError.persistenceFailed {
            return .retryablePersistenceFailure
        } catch {
            return .terminal(.blocked(
                SyncBatchDrainFailureClassifier.classify(
                    error,
                    batchID: collection.primary.id
                )
            ))
        }
    }

    func admitPendingLocalObligationForIncomingMutation(
        _ obligation: SyncConvergenceLocalObligation
    ) async -> SyncConvergenceIncomingLocalBoundaryOutcome {
        guard let collection = SyncPreparedLocalObligationCollection([obligation]) else {
            preconditionFailure("A single local obligation must form a non-empty collection")
        }
        return await admitLocalObligationsForIncomingBoundary(collection)
    }

    func admitPendingLocalObligationsForIncomingMutation(
        _ collection: SyncPreparedLocalObligationCollection
    ) async -> SyncConvergenceIncomingLocalBoundaryOutcome {
        await admitLocalObligationsForIncomingBoundary(collection)
    }

    func admitQueuedLocalObligationsForIncomingMutation(
        affecting noteIDs: Set<UUID>
    ) async -> SyncConvergenceIncomingLocalBoundaryOutcome {
        var registeredIDs: Set<UUID> = []
        for noteID in noteIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            for obligation in localObligationQueue.pendingObligations(
                affecting: noteID
            ) where registeredIDs.insert(obligation.id).inserted {
                do {
                    _ = try admitQueuedLocalObligation(obligation)
                } catch let evidenceError as SyncConvergenceLocalEvidenceCaptureError {
                    return .cannotProceed(.quarantined(
                        SyncConvergenceQuarantinedWork(items: [
                            SyncConvergenceQuarantinedItem(
                                domain: .localObligation,
                                batchID: obligation.id,
                                affectedNoteIDs: Self.affectedNoteIDs(
                                    in: obligation.batch
                                ),
                                originDeviceID: obligation.batch.originDeviceID,
                                reason: Self.quarantineReason(for: evidenceError)
                            )
                        ])
                    ))
                } catch let failure as SyncConvergenceTransactionFailure {
                    return .cannotProceed(.blocked(
                        Self.drainFailure(
                            for: failure,
                            batchID: obligation.id
                        )
                    ))
                } catch {
                    return .cannotProceed(.blocked(
                        SyncBatchDrainFailureClassifier.classify(
                            error,
                            batchID: obligation.id
                        )
                    ))
                }
            }
        }
        return registeredIDs.first.map {
            .evidenceRegistered(obligationID: $0)
        } ?? .ready
    }

    func resumePendingWork() async -> SyncConvergenceRuntimeOutcome {
        await drain(activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled)
    }

#if DEBUG
    func resumePendingWorkForTesting(
        activationEnabled: Bool
    ) async -> SyncConvergenceRuntimeOutcome {
        await drain(activationEnabled: activationEnabled)
    }
#endif

    private func drain(activationEnabled: Bool) async -> SyncConvergenceRuntimeOutcome {
        guard !isDraining else {
            drainRequestedWhileActive = true
            return .alreadyDraining
        }
        beginOwnedDrain()
        let outcome = await performOwnedDrain(activationEnabled: activationEnabled)
        return finishOwnedDrain(outcome)
    }

    private func beginOwnedDrain() {
        isDraining = true
        lastCompletedDrainCompletion = nil
        activeDrainSuccessfullyCompletedBatchIDs = []
    }

    private func finishOwnedDrain(_ proposedOutcome: SyncConvergenceRuntimeOutcome) -> SyncConvergenceRuntimeOutcome {
        var outcome = proposedOutcome
        // All completion exits, including restart-driven post-commit recovery,
        // publish only ordinary identities. Group-owned IDs remain in durable
        // history but are never exposed as independent ACK candidates.
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: ModelContext(container))
        do {
            activeDrainSuccessfullyCompletedBatchIDs = try Set(activeDrainSuccessfullyCompletedBatchIDs.filter {
                try !transaction.ownsTransferComponent(batchID: $0)
            })
            if case .drained(let applied) = outcome {
                outcome = .drained(appliedBatchIDs: try Set(applied.filter {
                    try !transaction.ownsTransferComponent(batchID: $0)
                }))
            }
        } catch {
            activeDrainSuccessfullyCompletedBatchIDs = []
            outcome = .blocked(SyncBatchDrainFailure(batchID: nil, kind: .persistence))
        }
        if !activeDrainSuccessfullyCompletedBatchIDs.isEmpty {
            (localBatchTransportAdapter as? SyncConvergenceRemoteAcknowledgementRetaining)?
                .retainCompletedRemoteBatchAcknowledgements(activeDrainSuccessfullyCompletedBatchIDs)
        }
        activeTransferComponentIDs = []
        isDraining = false
        let completion = SyncConvergenceDrainCompletion(
            outcome: outcome,
            successfullyCompletedBatchIDs: activeDrainSuccessfullyCompletedBatchIDs
        )
        completedDrainGeneration &+= 1
        lastCompletedDrainCompletion = completion
        let waiters = activeDrainWaiters
        activeDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: completion)
        }
        return outcome
    }

    func awaitActiveDrainCompletion() async -> SyncConvergenceDrainCompletion? {
        guard isDraining else { return lastCompletedDrainCompletion }
        return await withCheckedContinuation { continuation in
            activeDrainWaiters.append(continuation)
        }
    }

    private func performOwnedDrain(
        activationEnabled: Bool
    ) async -> SyncConvergenceRuntimeOutcome {
        var appliedBatchIDs: Set<UUID> = []

        repeat {
            drainRequestedWhileActive = false
            var localDeferredItems: [SyncConvergenceDeferredItem] = []

            do {
                switch try await satisfyLocalObligations() {
                case .complete:
                    break
                case .deferred(let deferred):
                    localDeferredItems = deferred
                case .quarantined(let quarantined):
                    return .quarantined(SyncConvergenceQuarantinedWork(items: quarantined))
                case .blocked(let failure):
                    return .blocked(failure)
                }
            } catch {
                return .blocked(SyncBatchDrainFailureClassifier.classify(error))
            }

            let pendingRequests: [SyncConvergencePostCommitRequest]
            do {
                pendingRequests = try pendingPostCommitSource.loadPendingPostCommitRequests()
            } catch {
                return .blocked(SyncBatchDrainFailure(batchID: nil, kind: .corruptHistory))
            }
            var blockedNoteIDs: Set<UUID> = []
            var anchoredDependenciesByNoteID: [UUID: Set<SyncOperationID>] = [:]
            var deferredItems: [SyncConvergenceDeferredItem] = []
            var quarantinedItems: [SyncConvergenceQuarantinedItem] = []
            for request in pendingRequests {
                guard request.affectedNoteIDs.isDisjoint(with: blockedNoteIDs) else { continue }
                let outcome = await postCommitExecutor.execute(request, activationEnabled: activationEnabled)
                if let terminal = Self.handlePostCommitOutcome(
                    outcome,
                    for: request,
                    blockedNoteIDs: &blockedNoteIDs,
                    deferredItems: &deferredItems
                ) {
                    MyRAMSyncBenchmarkTelemetry.shared.record(
                        .batchAcknowledgementDeferred,
                        batchID: request.sourceBatchID.uuidString,
                        outcome: "pendingPostCommitDrain",
                        detail: String(describing: terminal)
                    )
                    return terminal
                }
                if case .complete = outcome {
                    activeDrainSuccessfullyCompletedBatchIDs.insert(request.sourceBatchID)
                }
            }

            var attemptedBatchIDs: Set<UUID> = []
            var madeIncomingProgress = false

            while let candidateIndex = SyncConvergenceDrainPassScheduler.nextEligibleIndex(
                candidates: incomingCandidates(),
                attemptedBatchIDs: attemptedBatchIDs,
                blockedNoteIDs: blockedNoteIDs,
                // Incoming dependency ordering is note-scoped; disjoint same-origin work may continue.
                blockedOrigins: [],
                anchoredDependenciesByNoteID: anchoredDependenciesByNoteID
            ) {
                let batch = convergenceQueue.pendingBatches[candidateIndex]
                do {
                    try SyncBatchAnchoredPayloadPolicy.validateConvergenceCore(
                        batch,
                        activationEnabled: activationEnabled
                    )
                } catch {
                    return .blocked(SyncBatchDrainFailure(
                        batchID: batch.id,
                        kind: .invalidMergePlan
                    ))
                }
                switch await satisfyIncomingLocalBoundary(
                    batchID: batch.id,
                    noteIDs: Self.bodyMutationNoteIDs(in: batch)
                ) {
                case .ready:
                    break
                case .evidenceRegistered:
                    drainRequestedWhileActive = true
                    continue
                case .cannotProceed(.blocked(let failure))
                    where failure.kind == .staleAuthoritativeState:
                    attemptedBatchIDs.insert(batch.id)
                    Self.quarantineStaleIncoming(
                        batch,
                        noteID: nil,
                        blockedNoteIDs: &blockedNoteIDs,
                        quarantinedItems: &quarantinedItems
                    )
                    continue
                case .cannotProceed(let outcome):
                    return outcome
                }
                attemptedBatchIDs.insert(batch.id)
                let input: SyncConvergencePlanningInput
                do {
                    input = try makePlanningInput(for: batch)
                } catch let failure as SyncConvergenceTransactionFailure {
                    if case .staleAuthoritativeState(let noteID) = failure {
                        Self.quarantineStaleIncoming(
                            batch,
                            noteID: noteID,
                            blockedNoteIDs: &blockedNoteIDs,
                            quarantinedItems: &quarantinedItems
                        )
                        continue
                    }
                    return .blocked(Self.drainFailure(for: failure, batchID: batch.id))
                } catch {
                    return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .unexpected))
                }
                let planning = planner.planCore(
                    input: input,
                    activationEnabled: activationEnabled
                )
                switch planning {
                case .planned(let incorporationInput):
                    if !incorporationInput.plan.historyPlan.pressureNotes.isEmpty {
                        do {
                            _ = try compactCompletedIncorporationHistory(
                                affecting: incorporationInput.plan.historyPlan.pressureNotes
                            )
                        } catch let failure as SyncConvergenceTransactionFailure {
                            return .blocked(Self.drainFailure(for: failure, batchID: batch.id))
                        } catch {
                            return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .persistence))
                        }
                    }
                    let incorporation = incorporationExecutor.incorporate(
                        input: incorporationInput,
                        transaction: SwiftDataSyncConvergencePersistenceTransaction(context: context),
                        committedAt: .now
                    )
                    switch incorporation {
                    case .incorporated(let result):
                        madeIncomingProgress = true
                        let postCommit = await postCommitExecutor.execute(
                            SyncConvergencePostCommitRequest(result: result),
                            activationEnabled: activationEnabled
                        )
                        if let terminal = Self.handlePostCommitOutcome(
                            postCommit,
                            for: SyncConvergencePostCommitRequest(result: result),
                            blockedNoteIDs: &blockedNoteIDs,
                            deferredItems: &deferredItems
                        ) {
                            return terminal
                        }
                        if case .complete = postCommit {
                            appliedBatchIDs.insert(result.batchID)
                            activeDrainSuccessfullyCompletedBatchIDs.insert(result.batchID)
                        }
                    case .alreadyIncorporated(let result):
                        madeIncomingProgress = true
                        let postCommit = await postCommitExecutor.execute(
                            SyncConvergencePostCommitRequest(result: result),
                            activationEnabled: activationEnabled
                        )
                        if let terminal = Self.handlePostCommitOutcome(
                            postCommit,
                            for: SyncConvergencePostCommitRequest(result: result),
                            blockedNoteIDs: &blockedNoteIDs,
                            deferredItems: &deferredItems
                        ) {
                            return terminal
                        }
                        if case .complete = postCommit {
                            appliedBatchIDs.insert(result.batchID)
                            activeDrainSuccessfullyCompletedBatchIDs.insert(result.batchID)
                        }
                    case .failedBeforeCommit(let failure), .failedAndRolledBack(let failure):
                        if case .staleAuthoritativeState(let noteID) = failure {
                            Self.quarantineStaleIncoming(
                                batch,
                                noteID: noteID,
                                blockedNoteIDs: &blockedNoteIDs,
                                quarantinedItems: &quarantinedItems
                            )
                            continue
                        }
                        return .blocked(Self.drainFailure(for: failure, batchID: batch.id))
                    }
                case .alreadyIncorporated(let cleanupPlan):
                    do {
                        let cleanupBatchIDs = cleanupPlan.batchIDs.isEmpty ? [batch.id] : Array(cleanupPlan.batchIDs)
                        for cleanupBatchID in cleanupBatchIDs {
                            switch try pendingPostCommitSource.loadPostCommitStatus(forBatchID: cleanupBatchID) {
                            case .pending(let request), .tombstone(let request):
                                let outcome = await postCommitExecutor.execute(request, activationEnabled: activationEnabled)
                                if let terminal = Self.handlePostCommitOutcome(
                                    outcome,
                                    for: request,
                                    blockedNoteIDs: &blockedNoteIDs,
                                    deferredItems: &deferredItems
                                ) {
                                    return terminal
                                }
                                if case .complete = outcome {
                                    appliedBatchIDs.insert(cleanupBatchID)
                                    activeDrainSuccessfullyCompletedBatchIDs.insert(cleanupBatchID)
                                }
                            case .completed:
                                try convergenceQueue.removeBatches(withIDs: [cleanupBatchID])
                                guard !convergenceQueue.contains(cleanupBatchID) else {
                                    return .blocked(SyncBatchDrainFailure(batchID: cleanupBatchID, kind: .persistence))
                                }
                                madeIncomingProgress = true
                                appliedBatchIDs.insert(cleanupBatchID)
                                activeDrainSuccessfullyCompletedBatchIDs.insert(cleanupBatchID)
                            case .missing:
                                return .blocked(SyncBatchDrainFailure(batchID: cleanupBatchID, kind: .persistence))
                            }
                        }
                    } catch {
                        return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .persistence))
                    }
                case .deferred(.historyPressure(let noteID, let blockingBatchID)):
                    do {
                        let compacted = try compactCompletedIncorporationHistory(affecting: [noteID])
                        if !compacted.isEmpty {
                            attemptedBatchIDs.remove(batch.id)
                            madeIncomingProgress = true
                            continue
                        }
                    } catch let failure as SyncConvergenceTransactionFailure {
                        return .blocked(Self.drainFailure(for: failure, batchID: batch.id))
                    } catch {
                        return .blocked(SyncBatchDrainFailure(batchID: batch.id, kind: .persistence))
                    }
                    let affectedNoteIDs = Self.affectedNoteIDs(in: batch)
                    blockedNoteIDs.formUnion(affectedNoteIDs)
                    deferredItems.append(SyncConvergenceDeferredItem(
                        domain: .incoming,
                        batchID: batch.id,
                        affectedNoteIDs: affectedNoteIDs,
                        reason: .planning(.historyPressure(noteID: noteID, blockingBatchID: blockingBatchID))
                    ))
                case .deferred(let reason):
                    let affectedNoteIDs = Self.affectedNoteIDs(in: batch)
                    blockedNoteIDs.formUnion(affectedNoteIDs)
                    if case .structuralMarkDependency(
                        let noteID,
                        _,
                        let operationID
                    ) = reason {
                        anchoredDependenciesByNoteID[noteID, default: []]
                            .insert(operationID)
                    }
                    deferredItems.append(SyncConvergenceDeferredItem(
                        domain: .incoming,
                        batchID: batch.id,
                        affectedNoteIDs: affectedNoteIDs,
                        reason: .planning(reason)
                    ))
                case .anchoredDeferred(let anchoredDeferred):
                    guard persistAnchoredRecoveryTransitions(
                        anchoredDeferred.recoveryTransitions
                    ) else {
                        return .blocked(SyncBatchDrainFailure(
                            batchID: batch.id,
                            kind: .persistence
                        ))
                    }
                    let affectedNoteIDs = Self.affectedNoteIDs(in: batch)
                    blockedNoteIDs.formUnion(affectedNoteIDs)
                    anchoredDependenciesByNoteID[anchoredDeferred.noteID, default: []]
                        .insert(anchoredDeferred.dependency.operationID)
                    deferredItems.append(SyncConvergenceDeferredItem(
                        domain: .incoming,
                        batchID: batch.id,
                        affectedNoteIDs: affectedNoteIDs,
                        reason: .anchoredDependency(anchoredDeferred.dependency)
                    ))
                case .anchoredQuarantined(let anchoredQuarantined):
                    guard persistAnchoredRecoveryTransitions(
                        anchoredQuarantined.recoveryTransitions
                    ) else {
                        return .blocked(SyncBatchDrainFailure(
                            batchID: batch.id,
                            kind: .persistence
                        ))
                    }
                    let affectedNoteIDs = Self.affectedNoteIDs(in: batch)
                    blockedNoteIDs.formUnion(affectedNoteIDs)
                    let reason: SyncConvergenceQuarantineReason
                    switch anchoredQuarantined.evidence {
                    case .terminal(let failure):
                        reason = .anchoredTerminalStructuralFailure(failure)
                    case .bootstrapConflict(let conflict):
                        reason = .anchoredBootstrapConflict(conflict)
                    }
                    quarantinedItems.append(SyncConvergenceQuarantinedItem(
                        domain: .incoming,
                        batchID: batch.id,
                        affectedNoteIDs: affectedNoteIDs,
                        originDeviceID: batch.originDeviceID,
                        reason: reason
                    ))
                case .failedBeforeCommit(let failure):
                    if case .staleAuthoritativeState(let noteID) = failure {
                        Self.quarantineStaleIncoming(
                            batch,
                            noteID: noteID,
                            blockedNoteIDs: &blockedNoteIDs,
                            quarantinedItems: &quarantinedItems
                        )
                        continue
                    }
                    return .blocked(Self.drainFailure(for: failure, batchID: batch.id))
                }
            }

            if madeIncomingProgress {
                drainRequestedWhileActive = true
            } else if !quarantinedItems.isEmpty {
                return .quarantined(SyncConvergenceQuarantinedWork(items: quarantinedItems))
            } else if !deferredItems.isEmpty || !localDeferredItems.isEmpty {
                return .deferred(SyncConvergenceDeferredWork(
                    incoming: deferredItems.filter { $0.domain == .incoming },
                    localObligations: localDeferredItems,
                    postCommit: deferredItems.filter { $0.domain == .postCommit }
                ))
            }
        } while drainRequestedWhileActive
        return .drained(appliedBatchIDs: appliedBatchIDs)
    }

    private static func quarantineStaleIncoming(
        _ batch: SyncBatch,
        noteID: UUID?,
        blockedNoteIDs: inout Set<UUID>,
        quarantinedItems: inout [SyncConvergenceQuarantinedItem]
    ) {
        // A SyncBatch is atomic across all of its notes. Quarantine the whole batch
        // even when the stale precondition identifies only one note, while allowing
        // the scheduler to continue with work that is fully disjoint from the batch.
        let affectedNoteIDs = Self.affectedNoteIDs(in: batch)
        blockedNoteIDs.formUnion(affectedNoteIDs)
        quarantinedItems.append(SyncConvergenceQuarantinedItem(
            domain: .incoming,
            batchID: batch.id,
            affectedNoteIDs: affectedNoteIDs,
            originDeviceID: batch.originDeviceID,
            reason: .staleAuthoritativeState(noteID: noteID)
        ))
    }

    /// Defers presentation-only work by note while preserving globally blocking durability failures.
    static func handlePostCommitOutcome(
        _ outcome: SyncConvergencePostCommitOutcome,
        for request: SyncConvergencePostCommitRequest,
        blockedNoteIDs: inout Set<UUID>,
        deferredItems: inout [SyncConvergenceDeferredItem]
    ) -> SyncConvergenceRuntimeOutcome? {
        switch outcome {
        case .complete:
            return nil
        case .pending(let blocking, let outstanding) where blocking == .presentationRefresh:
            blockedNoteIDs.formUnion(request.affectedNoteIDs)
            deferredItems.append(SyncConvergenceDeferredItem(
                domain: .postCommit,
                batchID: request.sourceBatchID,
                affectedNoteIDs: request.affectedNoteIDs,
                reason: .postCommitPending(outstanding)
            ))
            return nil
        case .pending(_, let outstanding):
            return .pending(outstanding)
        case .failedBeforeWork:
            return .blocked(SyncBatchDrainFailure(batchID: request.sourceBatchID, kind: .persistence))
        }
    }

    private enum SyncConvergenceLocalObligationPassOutcome {
        case complete
        case deferred([SyncConvergenceDeferredItem])
        case quarantined([SyncConvergenceQuarantinedItem])
        case blocked(SyncBatchDrainFailure)
    }

    private enum SyncConvergenceLocalAdmissionResult {
        case evidenceRegistered(obligationID: UUID)
    }

    private func satisfyLocalObligations() async throws -> SyncConvergenceLocalObligationPassOutcome {
        var attemptedBatchIDs: Set<UUID> = []
        var blockedNoteIDs: Set<UUID> = []
        var blockedOrigins: Set<UUID> = []
        var deferredItems: [SyncConvergenceDeferredItem] = []
        var quarantinedItems: [SyncConvergenceQuarantinedItem] = []

        while let candidateIndex = SyncConvergenceDrainPassScheduler.nextEligibleIndex(
            candidates: localCandidates(),
            attemptedBatchIDs: attemptedBatchIDs,
            blockedNoteIDs: blockedNoteIDs,
            blockedOrigins: blockedOrigins
        ) {
            let obligation = localObligationQueue.pendingObligations[candidateIndex]
            attemptedBatchIDs.insert(obligation.id)
            do {
                try SyncBatchAnchoredPayloadPolicy.validateConvergence(obligation.batch)
            } catch {
                return .blocked(SyncBatchDrainFailure(
                    batchID: obligation.id,
                    kind: .invalidMergePlan
                ))
            }
            do {
                _ = try admitQueuedLocalObligation(obligation)
            } catch SyncConvergenceTransactionFailure.staleAuthoritativeState {
                guard case .legacyMissing = obligation.evidence else {
                    return .blocked(SyncBatchDrainFailure(batchID: obligation.id, kind: .staleAuthoritativeState))
                }
                let affectedNoteIDs = Self.affectedNoteIDs(in: obligation.batch)
                blockedNoteIDs.formUnion(affectedNoteIDs)
                blockedOrigins.insert(obligation.batch.originDeviceID)
                deferredItems.append(SyncConvergenceDeferredItem(
                    domain: .localObligation,
                    batchID: obligation.id,
                    affectedNoteIDs: affectedNoteIDs,
                    reason: .legacyLocalEvidenceStale
                ))
                continue
            } catch let evidenceError as SyncConvergenceLocalEvidenceCaptureError {
                let affectedNoteIDs = Self.affectedNoteIDs(in: obligation.batch)
                blockedNoteIDs.formUnion(affectedNoteIDs)
                blockedOrigins.insert(obligation.batch.originDeviceID)
                quarantinedItems.append(SyncConvergenceQuarantinedItem(
                    domain: .localObligation,
                    batchID: obligation.id,
                    affectedNoteIDs: affectedNoteIDs,
                    originDeviceID: obligation.batch.originDeviceID,
                    reason: Self.quarantineReason(for: evidenceError)
                ))
                continue
            } catch let failure as SyncConvergenceTransactionFailure {
                return .blocked(Self.drainFailure(for: failure, batchID: obligation.id))
            }

            guard let localBatchTransportAdapter else {
                let affectedNoteIDs = Self.affectedNoteIDs(in: obligation.batch)
                blockedNoteIDs.formUnion(affectedNoteIDs)
                blockedOrigins.insert(obligation.batch.originDeviceID)
                deferredItems.append(SyncConvergenceDeferredItem(
                    domain: .localObligation,
                    batchID: obligation.id,
                    affectedNoteIDs: affectedNoteIDs,
                    reason: .transportUnavailable
                ))
                continue
            }
            do {
                try await localBatchTransportAdapter.acceptLocalBatch(obligation.batch)
                try localObligationQueue.removeObligations(withIDs: [obligation.id])
                guard !localObligationQueue.contains(obligation.id) else {
                    return .blocked(SyncBatchDrainFailure(batchID: obligation.id, kind: .queuePersistence))
                }
            } catch {
                return .blocked(SyncBatchDrainFailureClassifier.classify(error, batchID: obligation.id))
            }
        }
        if !quarantinedItems.isEmpty {
            return .quarantined(quarantinedItems)
        }
        return deferredItems.isEmpty ? .complete : .deferred(deferredItems)
    }

    private func satisfyIncomingLocalBoundary(
        batchID: UUID,
        noteIDs: Set<UUID>
    ) async -> SyncConvergenceIncomingLocalBoundaryOutcome {
        guard !noteIDs.isEmpty, let incomingLocalBoundaryAdapter else { return .ready }

        switch await incomingLocalBoundaryAdapter.prepareForIncomingBodyMutation(affecting: noteIDs) {
        case .ready:
            return .ready
        case .localObligations(let collection):
            return await admitLocalObligationsForIncomingBoundary(collection)
        case .durablyAdmittedLocalObligations(let noteIDs):
            return await admitQueuedLocalObligationsForIncomingMutation(
                affecting: noteIDs
            )
        case .cannotProceed(let outcome):
            return .cannotProceed(outcome)
        case .failed(let failure):
            return .cannotProceed(.blocked(Self.drainFailure(for: failure, batchID: batchID)))
        }
    }

    private static func drainFailure(
        for failure: SyncConvergenceIncomingLocalBoundaryFailure,
        batchID: UUID
    ) -> SyncBatchDrainFailure {
        let kind: SyncBatchDrainFailureKind
        switch failure {
        case .localCaptureFailed:
            kind = .localBoundaryCapture
        case .localPersistenceFailed:
            kind = .localBoundaryPersistence
        case .boundaryInvariantViolation:
            kind = .localBoundaryInvariant
        case .localStateChanged:
            kind = .staleAuthoritativeState
        }
        return SyncBatchDrainFailure(batchID: batchID, kind: kind)
    }

    private func admitLocalObligationsForIncomingBoundary(
        _ collection: SyncPreparedLocalObligationCollection
    ) async -> SyncConvergenceIncomingLocalBoundaryOutcome {
        do {
            for obligation in collection.obligations {
                try SyncBatchAnchoredPayloadPolicy.validateConvergence(obligation.batch)
                if case .captured = obligation.evidence {
                    _ = try SyncConvergenceLocalEvidenceCapture.validate(obligation: obligation)
                }
            }
            try localObligationQueue.enqueueAtomically(collection.obligations)
            for obligation in collection.obligations {
                _ = try admitQueuedLocalObligation(obligation)
            }
            return .evidenceRegistered(obligationID: collection.primary.id)
        } catch let evidenceError as SyncConvergenceLocalEvidenceCaptureError {
            let obligation = collection.primary
            return .cannotProceed(.quarantined(SyncConvergenceQuarantinedWork(items: [
                SyncConvergenceQuarantinedItem(
                    domain: .localObligation,
                    batchID: obligation.id,
                    affectedNoteIDs: Self.affectedNoteIDs(in: obligation.batch),
                    originDeviceID: obligation.batch.originDeviceID,
                    reason: Self.quarantineReason(for: evidenceError)
                )
            ])))
        } catch let failure as SyncConvergenceTransactionFailure {
            return .cannotProceed(
                .blocked(Self.drainFailure(for: failure, batchID: collection.primary.id))
            )
        } catch {
            return .cannotProceed(
                .blocked(
                    SyncBatchDrainFailureClassifier.classify(
                        error,
                        batchID: collection.primary.id
                    )
                )
            )
        }
    }

    private func makePlanningInput(for batch: SyncBatch, in planningContext: ModelContext? = nil) throws -> SyncConvergencePlanningInput {
        let planningContext = planningContext ?? context
        let queued = convergenceQueue.pendingBatches.enumerated().map {
            SyncConvergenceQueuedBatch(batch: $0.element, queuePosition: $0.offset)
        }
        let noteIDs = Self.affectedNoteIDs(in: [batch] + convergenceQueue.pendingBatches)
        let anchoredNoteIDs = Set(batch.changes.compactMap { change -> UUID? in
            switch change {
            case .noteBodyTextInsertedAnchored(let inserted):
                return inserted.noteID
            case .noteBodyTextDeletedAnchored(let deleted):
                return deleted.noteID
            case .noteStructuralMarksChanged(let marks):
                return marks.noteID
            default:
                return nil
            }
        })
        let anchoredSequenceSnapshots = try loadAnchoredSequenceSnapshots(
            noteIDs: anchoredNoteIDs, in: planningContext
        )
        let anchoredRecoverySnapshot: SyncBatchAnchoredRecoveryStoreSnapshot?
        if anchoredNoteIDs.isEmpty {
            anchoredRecoverySnapshot = nil
        } else {
            anchoredRecoverySnapshot = anchoredRecoveryStore?.snapshot()
        }

        return SyncConvergencePlanningInput(
            incomingBatch: batch,
            currentNotes: try loadCurrentNotes(noteIDs: noteIDs, in: planningContext),
            currentFolderIDs: try loadCurrentFolderIDs(in: planningContext),
            retainedSnapshots: try loadRetainedSnapshots(noteIDs: noteIDs, in: planningContext),
            retainedLocalOperations: try loadRetainedOperations(noteIDs: noteIDs, source: .local, in: planningContext),
            retainedRemoteOperations: try loadRetainedOperations(noteIDs: noteIDs, source: .remote, in: planningContext),
            queuedBatches: queued,
            persistedTitleWinners: try loadTitleWinners(noteIDs: noteIDs, in: planningContext),
            incorporatedBatches: try loadIncorporatedBatches(batchIDs: Set(queued.map(\.batch.id)).union([batch.id]), in: planningContext),
            incorporatedTombstones: try loadIncorporatedTombstones(batchIDs: Set(queued.map(\.batch.id)).union([batch.id]), in: planningContext),
            historyStates: try loadHistoryStates(noteIDs: noteIDs, in: planningContext),
            anchoredSequenceSnapshots: anchoredSequenceSnapshots,
            anchoredRecoverySnapshot: anchoredRecoverySnapshot,
            candidateQueuePosition: queued.first(where: { $0.batch.id == batch.id })?.queuePosition
        )
    }

    private func compactCompletedIncorporationHistory(
        affecting noteIDs: Set<UUID>
    ) throws -> Set<UUID> {
        let protectedBatchIDs = Set(convergenceQueue.pendingBatches.map(\.id))
            .union(localObligationQueue.pendingBatches.map(\.id))
        return try SwiftDataSyncConvergencePersistenceTransaction(context: context)
            .compactCompletedIncorporationHistory(
                affecting: noteIDs,
                protectedBatchIDs: protectedBatchIDs
            )
    }

    private func loadAnchoredSequenceSnapshots(
        noteIDs: Set<UUID>, in context: ModelContext
    ) throws -> [NoteSequenceStateMutationSnapshot] {
        var snapshots: [NoteSequenceStateMutationSnapshot] = []
        for noteID in noteIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            var descriptor = FetchDescriptor<Note>(
                predicate: #Predicate { $0.id == noteID }
            )
            descriptor.fetchLimit = 1
            guard let note = try context.fetch(descriptor).first else {
                continue
            }
            snapshots.append(
                try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(
                    for: note,
                    in: context
                )
            )
        }
        return snapshots
    }

    private func persistAnchoredRecoveryTransitions(
        _ transitions: [SyncBatchAnchoredRecoveryStoreTransition]
    ) -> Bool {
        guard let anchoredRecoveryStore else { return false }
        return anchoredRecoveryStore.applyAnchoredRecoveryTransitions(transitions)
            == .verifiedComplete
    }

    private func incomingCandidates() -> [SyncConvergenceQueueCandidate] {
        convergenceQueue.pendingBatches.enumerated().map { index, batch in
            SyncConvergenceQueueCandidate(
                batchID: batch.id,
                originDeviceID: batch.originDeviceID,
                affectedNoteIDs: Self.affectedNoteIDs(in: batch),
                queuePosition: index,
                anchoredOperationIDs: Self.anchoredOperationIDs(in: batch)
            )
        }
    }

    private func localCandidates() -> [SyncConvergenceQueueCandidate] {
        localObligationQueue.pendingObligations.enumerated().map { index, obligation in
            SyncConvergenceQueueCandidate(
                batchID: obligation.id,
                originDeviceID: obligation.batch.originDeviceID,
                affectedNoteIDs: Self.affectedNoteIDs(in: obligation.batch),
                queuePosition: index
            )
        }
    }

    private func registerLocalEvidence(for obligation: SyncConvergenceLocalObligation) throws {
        let batch = obligation.batch
        try SyncBatchAnchoredPayloadPolicy.validateOffsetReplay(batch)
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
#if DEBUG
        localEvidenceMetrics?.recordSubmittedBodyOperations(
            batch.changes.filter(SyncConvergenceLocalEvidenceCapture.isBodyTextOperation).count
        )
#endif
        switch obligation.evidence {
        case .captured:
            try registerCapturedLocalBodyEvidence(for: obligation, transaction: transaction)
        case .legacyMissing:
            try recoverLegacyLocalBodyEvidence(for: batch, transaction: transaction)
        }
        try registerLocalTitleEvidence(for: batch, transaction: transaction)
        try transaction.save()
#if DEBUG
        localEvidenceMetrics?.recordSave()
#endif
    }

    private func admitQueuedLocalObligation(
        _ obligation: SyncConvergenceLocalObligation
    ) throws -> SyncConvergenceLocalAdmissionResult {
        if case .captured = obligation.evidence {
            _ = try SyncConvergenceLocalEvidenceCapture.validate(obligation: obligation)
        }
        try registerLocalEvidence(for: obligation)
        try verifyRegisteredLocalEvidence(for: obligation)
        return .evidenceRegistered(obligationID: obligation.id)
    }

    private func verifyRegisteredLocalEvidence(for obligation: SyncConvergenceLocalObligation) throws {
        let capturedChanges = try SyncConvergenceLocalEvidenceCapture.validate(obligation: obligation)
        guard !capturedChanges.isEmpty else { return }
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
        for (operationIndex, capturedChange) in capturedChanges.enumerated() {
            guard SyncConvergenceLocalEvidenceCapture.isBodyTextOperation(capturedChange.change) else { continue }
            guard let evidence = capturedChange.evidence else {
                throw SyncConvergenceTransactionFailure.invalidMergePlan(
                    noteID: capturedChange.change.noteID
                )
            }
            let expectedRecord = try retainedOperationRecord(
                batch: obligation.batch,
                change: capturedChange.change,
                operationIndex: operationIndex,
                baseHash: evidence.preBodyHash,
                resultHash: evidence.postBodyHash
            )
            let identity = SyncConvergenceRetainedOperationIdentity(
                batchID: obligation.id,
                operationIndex: operationIndex
            )
            guard let registeredRecord = try transaction.loadRetainedOperation(identity: identity),
                  registeredRecord.source == .local,
                  registeredRecord.operation == expectedRecord else {
                throw SyncConvergenceTransactionFailure.inconsistentIncorporationState(noteID: evidence.noteID)
            }
        }
    }

    private func registerCapturedLocalBodyEvidence(
        for obligation: SyncConvergenceLocalObligation,
        transaction: SwiftDataSyncConvergencePersistenceTransaction
    ) throws {
        let capturedChanges = try SyncConvergenceLocalEvidenceCapture.validate(obligation: obligation)
        let batch = obligation.batch

        for (operationIndex, capturedChange) in capturedChanges.enumerated() {
            guard SyncConvergenceLocalEvidenceCapture.isBodyTextOperation(capturedChange.change) else { continue }
            guard let evidence = capturedChange.evidence else {
                throw SyncConvergenceTransactionFailure.invalidMergePlan(
                    noteID: capturedChange.change.noteID
                )
            }
            let record = try retainedOperationRecord(
                batch: batch,
                change: capturedChange.change,
                operationIndex: operationIndex,
                baseHash: evidence.preBodyHash,
                resultHash: evidence.postBodyHash
            )
            let identity = SyncConvergenceRetainedOperationIdentity(batchID: batch.id, operationIndex: operationIndex)
            if let existing = try transaction.loadRetainedOperation(identity: identity) {
                guard existing.source == .local,
                      existing.operation == record else {
                    throw SyncConvergenceTransactionFailure.inconsistentIncorporationState(noteID: evidence.noteID)
                }
                continue
            }
            try transaction.insertRetainedOperation(record, source: .local)
#if DEBUG
            localEvidenceMetrics?.recordRetainedOperation()
#endif
        }
    }

    private func recoverLegacyLocalBodyEvidence(
        for batch: SyncBatch,
        transaction: SwiftDataSyncConvergencePersistenceTransaction
    ) throws {
        var indexedBodyChanges: [(Int, SyncBatchChange)] = []
        for (index, change) in batch.changes.enumerated() {
            switch change {
            case .noteBodyTextInserted, .noteBodyTextDeleted:
                indexedBodyChanges.append((index, change))
            case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored:
                throw SyncConvergenceTransactionFailure.invalidMergePlan(noteID: change.noteID)
            case .noteCreated, .noteTitleChanged, .noteBodyReconciled,
                 .noteStructuralMarksChanged, .noteLifecycleChanged:
                continue
            }
        }
        guard !indexedBodyChanges.isEmpty else { return }

        for (noteID, changes) in Dictionary(grouping: indexedBodyChanges, by: { $0.1.noteID }).sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard var currentBody = try transaction.loadNote(id: noteID)?.body else {
                continue
            }
            var recordsByIndex: [Int: SyncConvergenceRetainedOperationRecord] = [:]
            for (operationIndex, change) in changes.reversed() {
#if DEBUG
                localEvidenceMetrics?.recordWholeBodyHash()
#endif
                let resultHash = SyncBatchContentHash.sha256Hex(for: currentBody)
#if DEBUG
                localEvidenceMetrics?.recordWholeBodyReconstruction()
#endif
                let previousBody = try bodyBeforeApplying(change, currentBody: currentBody)
#if DEBUG
                localEvidenceMetrics?.recordWholeBodyHash()
#endif
                let baseHash = SyncBatchContentHash.sha256Hex(for: previousBody)
                try validateLocalBaseHash(change, reconstructedBaseHash: baseHash)
                recordsByIndex[operationIndex] = try retainedOperationRecord(
                    batch: batch,
                    change: change,
                    operationIndex: operationIndex,
                    baseHash: baseHash,
                    resultHash: resultHash
                )
                currentBody = previousBody
            }

            for operationIndex in recordsByIndex.keys.sorted() {
                let identity = SyncConvergenceRetainedOperationIdentity(batchID: batch.id, operationIndex: operationIndex)
                if let existing = try transaction.loadRetainedOperation(identity: identity) {
                    guard existing.source == .local,
                          existing.operation == recordsByIndex[operationIndex] else {
                        throw SyncConvergenceTransactionFailure.inconsistentIncorporationState(noteID: noteID)
                    }
                    continue
                }
                try transaction.insertRetainedOperation(recordsByIndex[operationIndex]!, source: .local)
#if DEBUG
                localEvidenceMetrics?.recordRetainedOperation()
#endif
            }
        }
    }

    private func registerLocalTitleEvidence(
        for batch: SyncBatch,
        transaction: SwiftDataSyncConvergencePersistenceTransaction
    ) throws {
        for (operationIndex, change) in batch.changes.enumerated() {
            guard case .noteTitleChanged(let titleChange) = change else { continue }
            let replayKey = CanonicalReplayKeyPayload(
                replayKey: SyncBatchReplayKey(batch: batch, change: change, operationIndex: operationIndex)
            )
            let currentWinner = try transaction.loadTitleWinner(noteID: titleChange.noteID)
            if let currentWinner,
               try ValidatedCanonicalReplayKey(replayKey) < ValidatedCanonicalReplayKey(currentWinner.canonicalReplayKey) {
                continue
            }
            try transaction.insertOrUpdateTitleWinner(SyncConvergenceTitleWinnerRecord(
                noteID: titleChange.noteID,
                title: titleChange.title,
                canonicalReplayKey: replayKey,
                operationIdentity: OperationIdentityPayload(
                    batchID: batch.id,
                    originDeviceID: batch.originDeviceID,
                    operationIndex: operationIndex,
                    operationKind: Self.operationKind(for: change),
                    canonicalReplayKey: replayKey
                ),
                updatedAt: .now
            ))
        }
    }

    private func retainedOperationRecord(
        batch: SyncBatch,
        change: SyncBatchChange,
        operationIndex: Int,
        baseHash: String,
        resultHash: String
    ) throws -> SyncConvergenceRetainedOperationRecord {
        let replayKey = CanonicalReplayKeyPayload(
            replayKey: SyncBatchReplayKey(batch: batch, change: change, operationIndex: operationIndex)
        )
        switch change {
        case .noteBodyTextInserted(let inserted):
            return SyncConvergenceRetainedOperationRecord(
                noteID: inserted.noteID,
                batchID: batch.id,
                originDeviceID: batch.originDeviceID,
                operationIndex: operationIndex,
                operationKind: .insert,
                utf16Offset: inserted.utf16Offset,
                utf16Length: nil,
                text: inserted.text,
                expectedText: nil,
                baseContentHash: baseHash,
                resultContentHash: resultHash,
                canonicalReplayKey: replayKey,
                modifiedAt: inserted.modifiedAt
            )
        case .noteBodyTextDeleted(let deleted):
            return SyncConvergenceRetainedOperationRecord(
                noteID: deleted.noteID,
                batchID: batch.id,
                originDeviceID: batch.originDeviceID,
                operationIndex: operationIndex,
                operationKind: .delete,
                utf16Offset: deleted.utf16Offset,
                utf16Length: deleted.utf16Length,
                text: nil,
                expectedText: deleted.expectedText,
                baseContentHash: baseHash,
                resultContentHash: resultHash,
                canonicalReplayKey: replayKey,
                modifiedAt: deleted.modifiedAt
            )
        case .noteBodyTextInsertedAnchored(let inserted):
            return SyncConvergenceRetainedOperationRecord(
                noteID: inserted.noteID,
                batchID: batch.id,
                originDeviceID: batch.originDeviceID,
                operationIndex: operationIndex,
                operationKind: .insert,
                utf16Offset: inserted.utf16Offset,
                utf16Length: nil,
                text: inserted.text,
                expectedText: nil,
                baseContentHash: baseHash,
                resultContentHash: resultHash,
                canonicalReplayKey: replayKey,
                modifiedAt: inserted.modifiedAt
            )
        case .noteBodyTextDeletedAnchored(let deleted):
            return SyncConvergenceRetainedOperationRecord(
                noteID: deleted.noteID,
                batchID: batch.id,
                originDeviceID: batch.originDeviceID,
                operationIndex: operationIndex,
                operationKind: .delete,
                utf16Offset: deleted.utf16Offset,
                utf16Length: deleted.utf16Length,
                text: nil,
                expectedText: deleted.expectedText,
                baseContentHash: baseHash,
                resultContentHash: resultHash,
                canonicalReplayKey: replayKey,
                modifiedAt: deleted.modifiedAt
            )
        case .noteCreated, .noteTitleChanged, .noteBodyReconciled,
                 .noteStructuralMarksChanged, .noteLifecycleChanged:
            throw SyncConvergenceTransactionFailure.invalidMergePlan(noteID: change.noteID)
        }
    }

    private func bodyBeforeApplying(_ change: SyncBatchChange, currentBody: String) throws -> String {
        switch change {
        case .noteBodyTextInserted(let inserted):
            guard let range = currentBody.syncBatchSafeUTF16Range(
                location: inserted.utf16Offset,
                length: inserted.text.utf16.count
            ),
                  (currentBody as NSString).substring(with: range) == inserted.text else {
                throw SyncConvergenceTransactionFailure.staleAuthoritativeState(noteID: inserted.noteID)
            }
            let mutable = NSMutableString(string: currentBody)
            mutable.deleteCharacters(in: range)
            return String(mutable)
        case .noteBodyTextDeleted(let deleted):
            guard let expectedText = deleted.expectedText,
                  currentBody.syncBatchSafeUTF16Range(location: deleted.utf16Offset, length: 0) != nil else {
                throw SyncConvergenceTransactionFailure.staleAuthoritativeState(noteID: deleted.noteID)
            }
            let mutable = NSMutableString(string: currentBody)
            mutable.insert(expectedText, at: deleted.utf16Offset)
            return String(mutable)
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyReconciled,
             .noteStructuralMarksChanged, .noteLifecycleChanged:
            throw SyncConvergenceTransactionFailure.invalidMergePlan(noteID: change.noteID)
        }
    }

    private func validateLocalBaseHash(_ change: SyncBatchChange, reconstructedBaseHash: String) throws {
        let declared: String?
        let noteID: UUID
        switch change {
        case .noteBodyTextInserted(let inserted):
            declared = inserted.baseContentHash
            noteID = inserted.noteID
        case .noteBodyTextDeleted(let deleted):
            declared = deleted.baseContentHash
            noteID = deleted.noteID
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored:
            throw SyncConvergenceTransactionFailure.invalidMergePlan(noteID: change.noteID)
        case .noteCreated, .noteTitleChanged, .noteBodyReconciled,
                 .noteStructuralMarksChanged, .noteLifecycleChanged:
            return
        }
        if let declared, declared != reconstructedBaseHash {
            throw SyncConvergenceTransactionFailure.staleAuthoritativeState(noteID: noteID)
        }
    }

    private func loadCurrentNotes(noteIDs: Set<UUID>, in context: ModelContext) throws -> [SyncConvergenceProjectedNote] {
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
        return try noteIDs.compactMap { noteID in
            try transaction.loadNote(id: noteID).map {
                SyncConvergenceProjectedNote(
                    noteID: $0.noteID,
                    folderID: $0.folderID,
                    title: $0.title,
                    body: $0.body,
                    createdAt: $0.createdAt,
                    modifiedAt: $0.modifiedAt
                )
            }
        }
    }

    private func loadCurrentFolderIDs(in context: ModelContext) throws -> Set<UUID> {
        Set(try context.fetch(FetchDescriptor<Folder>()).map(\.id))
    }

    private func loadTitleWinners(noteIDs: Set<UUID>, in context: ModelContext) throws -> [SyncConvergenceTitleWinnerProjection] {
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
        return try noteIDs.compactMap { try transaction.loadTitleWinner(noteID: $0) }
    }

    private func loadIncorporatedBatches(batchIDs: Set<UUID>, in context: ModelContext) throws -> [SyncConvergenceIncorporatedBatchProjection] {
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
        return try batchIDs.compactMap { batchID -> SyncConvergenceIncorporatedBatchProjection? in
            guard let root = try transaction.loadIncorporatedBatch(batchID: batchID) else {
                return nil
            }
            return SyncConvergenceIncorporatedBatchProjection(
                batchID: root.batchID,
                noteID: nil,
                canonicalPayloadDigest: root.canonicalPayloadDigest,
                canonicalPayloadDigestFormatVersion: root.canonicalPayloadDigestFormatVersion,
                cleanupPlan: SyncConvergenceCleanupPlan(
                    batchIDs: [root.batchID],
                    retryQueueCleanup: false,
                    retryLegacyCleanup: false,
                    retryPresentationRefresh: false
                )
            )
        }
    }

    private func loadIncorporatedTombstones(batchIDs: Set<UUID>, in context: ModelContext) throws -> [SyncConvergenceIncorporatedBatchProjection] {
        let transaction = SwiftDataSyncConvergencePersistenceTransaction(context: context)
        return try batchIDs.compactMap { batchID -> SyncConvergenceIncorporatedBatchProjection? in
            guard let tombstone = try transaction.loadTombstone(batchID: batchID) else {
                return nil
            }
            return SyncConvergenceIncorporatedBatchProjection(
                batchID: tombstone.batchID,
                noteID: nil,
                canonicalPayloadDigest: tombstone.canonicalPayloadDigest,
                canonicalPayloadDigestFormatVersion: tombstone.canonicalPayloadDigestFormatVersion,
                cleanupPlan: SyncConvergenceCleanupPlan(
                    batchIDs: [tombstone.batchID],
                    retryQueueCleanup: false,
                    retryLegacyCleanup: false,
                    retryPresentationRefresh: false
                )
            )
        }
    }

    private func loadRetainedSnapshots(noteIDs: Set<UUID>, in context: ModelContext) throws -> [SyncConvergenceRetainedSnapshot] {
        try noteIDs.flatMap { noteID -> [SyncConvergenceRetainedSnapshot] in
            let descriptor = FetchDescriptor<NoteContentSnapshot>(
                predicate: #Predicate { $0.noteID == noteID },
                sortBy: [SortDescriptor(\.generation)]
            )
            return try context.fetch(descriptor).map {
                SyncConvergenceRetainedSnapshot(
                    noteID: $0.noteID,
                    contentHash: $0.contentHash,
                    body: $0.body,
                    generation: $0.generation
                )
            }
        }
    }

    private func loadRetainedOperations(
        noteIDs: Set<UUID>,
        source: SyncConvergenceRetainedOperationSource,
        in context: ModelContext
    ) throws -> [SyncConvergenceRetainedOperation] {
        try noteIDs.flatMap { noteID -> [SyncConvergenceRetainedOperation] in
            let sourceRaw = source.rawValue
            let descriptor = FetchDescriptor<RetainedBodyOperation>(
                predicate: #Predicate { $0.noteID == noteID && $0.sourceRaw == sourceRaw },
                sortBy: [SortDescriptor(\.modifiedAt)]
            )
            return try context.fetch(descriptor).map { model in
                guard let kind = SyncConvergencePlannedBodyOperation.Kind(rawValue: model.operationKindRaw) else {
                    throw SyncConvergenceTransactionFailure.corruptHistory(noteID: model.noteID)
                }
                let replayKey = try CanonicalReplayKeyPayload.decodeEvidenceData(model.canonicalReplayKeyPayloadData)
                return SyncConvergenceRetainedOperation(
                    noteID: model.noteID,
                    batchID: model.batchID,
                    originDeviceID: model.originDeviceID,
                    operationIndex: model.operationIndex,
                    operationKind: kind,
                    utf16Offset: model.utf16Offset,
                    utf16Length: model.utf16Length,
                    text: model.text,
                    expectedText: model.expectedText,
                    baseContentHash: model.baseContentHash,
                    resultContentHash: model.resultContentHash,
                    canonicalReplayKey: replayKey
                )
            }
        }
    }

    private func loadHistoryStates(noteIDs: Set<UUID>, in context: ModelContext) throws -> [SyncConvergenceHistoryAccountingProjection] {
        try noteIDs.map { noteID in
            let snapshots = try context.fetch(FetchDescriptor<NoteContentSnapshot>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let retainedOperations = try context.fetch(FetchDescriptor<RetainedBodyOperation>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let provenance = try context.fetch(FetchDescriptor<ExplicitDeleteProvenance>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let diagnostics = try context.fetch(FetchDescriptor<ConvergenceNoteDiagnosticState>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let blockingReferences = try context.fetch(FetchDescriptor<ConvergenceBlockingBatchReference>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let roots = try context.fetch(FetchDescriptor<IncorporatedBatchNoteEffect>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let incorporatedBatchIDs = Set(roots.map(\.batchID))
            let incorporatedRoots = try incorporatedBatchIDs.map { batchID in
                let descriptor = FetchDescriptor<IncorporatedSyncBatch>(
                    predicate: #Predicate { $0.batchID == batchID }
                )
                guard let root = try context.fetch(descriptor).first else {
                    throw SyncConvergenceTransactionFailure.corruptHistory(noteID: noteID)
                }
                return root
            }
            for root in incorporatedRoots {
                let affectedNoteIDs = try SyncConvergenceAffectedNotesPayloadV1
                    .decodeData(root.affectedNotesPayloadData)
                    .noteIDs
                guard affectedNoteIDs.contains(noteID) else {
                    throw SyncConvergenceTransactionFailure.corruptHistory(noteID: noteID)
                }
            }
            let operationIdentities = try context.fetch(FetchDescriptor<IncorporatedBatchOperationIdentity>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let resultEvidence = try context.fetch(FetchDescriptor<IncorporatedBatchResultEvidence>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let incorporationBlockingReferences = try context.fetch(FetchDescriptor<IncorporationBlockingReference>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let contradictions = try context.fetch(FetchDescriptor<IncorporationContradictionDiagnostic>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let compactionStates = try context.fetch(FetchDescriptor<NoteHistoryCompactionState>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let reconciliationEpisodes = try context.fetch(FetchDescriptor<ReconciliationEpisode>(
                predicate: #Predicate { $0.noteID == noteID }
            ))
            let persistedCleanupBytes = compactionStates.reduce(0) { $0 + $1.cleanupEvidenceBytes }
            let activeReconciliationEpisodes = reconciliationEpisodes.filter { $0.completedAtBitPattern == nil }
            let completedReconciliationEpisodes = reconciliationEpisodes.filter { $0.completedAtBitPattern != nil }
            let reconciliationEvidenceBytes = reconciliationEpisodes.reduce(0) {
                $0 + $1.logicalGroupingPayloadData.count
            }
            return SyncConvergenceHistoryAccountingProjection(
                noteID: noteID,
                snapshotCount: snapshots.count,
                retainedOperationCount: retainedOperations.count,
                snapshotBytes: snapshots.reduce(0) { $0 + $1.bodyUTF8ByteCount },
                retainedOperationBytes: retainedOperations.reduce(0) { $0 + $1.payloadUTF8ByteCount },
                explicitDeleteProvenanceCount: provenance.count,
                explicitDeleteProvenanceBytes: provenance.reduce(0) { $0 + $1.payloadByteCount },
                fullIncorporationEvidenceBytes: fullIncorporationEvidenceBytes(
                    roots: incorporatedRoots,
                    noteEffects: roots,
                    operationIdentities: operationIdentities,
                    resultEvidence: resultEvidence
                ),
                diagnosticEvidenceBytes: diagnostics.reduce(0) { $0 + $1.diagnosticEvidencePayloadData.count }
                    + blockingReferences.reduce(0) { $0 + $1.payloadUTF8ByteCount }
                    + incorporationBlockingReferences.reduce(0) { $0 + $1.payloadUTF8ByteCount }
                    + contradictions.reduce(0) { $0 + $1.payloadUTF8ByteCount },
                cleanupEvidenceBytes: persistedCleanupBytes,
                completedReconciliationEpisodeCount: completedReconciliationEpisodes.count,
                activeReconciliationEpisodeCount: activeReconciliationEpisodes.count,
                reconciliationEvidenceBytes: reconciliationEvidenceBytes
            )
        }
    }

#if DEBUG
    /// Exposes the production history projection to structural scalability tests.
    func loadHistoryStatesForTesting(noteIDs: Set<UUID>) throws -> [SyncConvergenceHistoryAccountingProjection] {
        try loadHistoryStates(noteIDs: noteIDs, in: context)
    }
#endif

    private func fullIncorporationEvidenceBytes(
        roots: [IncorporatedSyncBatch],
        noteEffects: [IncorporatedBatchNoteEffect],
        operationIdentities: [IncorporatedBatchOperationIdentity],
        resultEvidence: [IncorporatedBatchResultEvidence]
    ) -> Int {
        roots.reduce(0) {
            $0
                + $1.affectedNotesPayloadData.count
                + $1.authoritativeChildBytes
                + ($1.postCommitWorkPayloadData?.count ?? 0)
                + $1.postCommitStatePayloadData.count
        }
        + noteEffects.reduce(0) {
            $0
                + ($1.preTitleKeyPayloadData?.count ?? 0)
                + ($1.postTitleKeyPayloadData?.count ?? 0)
        }
        + operationIdentities.reduce(0) { $0 + $1.payloadUTF8ByteCount }
        + resultEvidence.reduce(0) { $0 + $1.payloadUTF8ByteCount }
    }

    private static func affectedNoteIDs(in batch: SyncBatch) -> Set<UUID> {
        Set(batch.changes.map(\.noteID))
    }

    private static func affectedNoteIDs(in batches: [SyncBatch]) -> Set<UUID> {
        Set(batches.flatMap { $0.changes.map(\.noteID) })
    }

    private static func anchoredOperationIDs(in batch: SyncBatch) -> Set<SyncOperationID> {
        Set(batch.changes.compactMap { change -> SyncOperationID? in
            switch change {
            case .noteBodyTextInsertedAnchored(let inserted):
                return inserted.payload.operationID
            case .noteBodyTextDeletedAnchored(let deleted):
                return deleted.payload.operationID
            case .noteCreated(let created):
                return try? SyncTextLegacyBootstrap.makeDescriptor(
                    noteID: created.noteID,
                    body: created.body
                ).operationID
            case .noteTitleChanged, .noteBodyTextInserted,
                 .noteBodyTextDeleted, .noteBodyReconciled,
                 .noteStructuralMarksChanged, .noteLifecycleChanged:
                return nil
            }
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
            case .noteLifecycleChanged(let payload):
                return payload.noteID
            case .noteTitleChanged, .noteStructuralMarksChanged:
                return nil
            }
        })
    }

    private static func operationKind(for change: SyncBatchChange) -> String {
        switch change {
        case .noteCreated:
            return "create"
        case .noteTitleChanged:
            return "title"
        case .noteBodyTextInserted:
            return "insert"
        case .noteBodyTextDeleted:
            return "delete"
        case .noteBodyTextInsertedAnchored:
            return "anchoredInsert"
        case .noteBodyTextDeletedAnchored:
            return "anchoredDelete"
        case .noteBodyReconciled:
            return "reconcile"
        case .noteStructuralMarksChanged:
            return "structuralMarks"
        case .noteLifecycleChanged:
            return "lifecycle"
        }
    }

    private static func drainFailure(
        for failure: SyncConvergenceTransactionFailure,
        batchID: UUID
    ) -> SyncBatchDrainFailure {
        let kind: SyncBatchDrainFailureKind
        switch failure {
        case .swiftDataFetch, .swiftDataSave:
            kind = .persistence
        case .corruptHistory:
            kind = .corruptHistory
        case .invalidMergePlan:
            kind = .invalidMergePlan
        case .inconsistentIncorporationState:
            kind = .inconsistentIncorporationState
        case .staleAuthoritativeState:
            kind = .staleAuthoritativeState
        case .unprovenTextLoss:
            kind = .unprovenTextLoss
        case .unsupportedDigestFormat:
            kind = .unsupportedDigestFormat
        case .unexpected:
            kind = .unexpected
        }
        return SyncBatchDrainFailure(batchID: batchID, kind: kind)
    }

    private static func quarantineReason(
        for error: SyncConvergenceLocalEvidenceCaptureError
    ) -> SyncConvergenceQuarantineReason {
        switch error {
        case .continuityViolation:
            return .localEvidenceContinuityViolation
        case .indexedChangeMismatch:
            return .localEvidenceIndexMismatch
        case .invalidBodyOperation, .missingBodyEvidence:
            return .localEvidenceInvalidOperation
        case .mismatchedBaseHash:
            return .localEvidenceBaseHashMismatch
        }
    }

}

#if os(iOS)
final class NotesViewModelConvergencePresentationAdapter: SyncConvergencePresentationAdapter {
    private weak var viewModel: NotesViewModel?

    init(viewModel: NotesViewModel) {
        self.viewModel = viewModel
    }

    @MainActor
    func refreshPresentation(for request: SyncConvergencePresentationRequest) async -> SyncConvergencePostCommitAdapterResult {
        guard let viewModel else { return .verifiedComplete }
        // Keep the visible notes list current even for notes that aren't the open editor note.
        viewModel.refreshCurrentFolderContent()
        guard viewModel.currentNote?.id == request.noteID else { return .verifiedComplete }
        guard request.routing == .none || request.routing == .noteRemoved || request.committedBodyHash == request.committedPostBodyHash else {
            return .verifiedComplete
        }

        let disposition: ActiveEditorSyncDisposition
        switch request.routing {
        case .noteRemoved:
            viewModel.currentNote = nil
            return .verifiedComplete
        case .incremental:
            let mutations = request.incrementalOperations.compactMap(AppliedEditorMutation.init(postCommitOperation:))
            guard mutations.count == request.incrementalOperations.count else { return .failed }
            disposition = .apply(AppliedEditorMutationBatch(
                noteID: request.noteID,
                mutations: mutations,
                authoritativeBody: request.committedNote.body
            ))
        case .structuralRefresh:
            disposition = .reload(.authoritativeConvergencePresentation)
        case .wholeNoteFallback:
            guard let receipt = request.rewriteSafetyReceipt,
                  receipt.noteID == request.noteID,
                  receipt.priorBodyHash == request.expectedPreBodyHash,
                  receipt.candidateBodyHash == request.committedPostBodyHash else {
                return .stillPending
            }
            disposition = .reload(.authoritativeConvergencePresentation)
        case .none:
            disposition = .metadataOnly
        }

        let update = ActiveEditorSyncUpdate(
            id: request.incorporationIdentity.batchID,
            noteID: request.noteID,
            metadata: ActiveEditorMetadataUpdate(title: request.committedTitle),
            disposition: disposition,
            expectedPreBodyHash: request.routing == .wholeNoteFallback ? request.expectedPreBodyHash : nil
        )
        return await viewModel.publishConvergencePresentationUpdate(
            update,
            incorporationIdentity: request.incorporationIdentity
        )
    }
}
#endif

private extension AppliedEditorMutation {
    init?(postCommitOperation operation: SyncConvergencePostCommitWorkPayloadV1.IncrementalOperationPayload) {
        switch operation.kind {
        case .insert:
            guard let text = operation.text else { return nil }
            self = .bodyInsertion(
                AppliedEditorBodyInsertion(
                    noteID: operation.noteID,
                    utf16Offset: operation.utf16Offset,
                    text: text,
                    modifiedAt: operation.operationIdentity.canonicalReplayKey.modifiedAt
                )
            )
        case .delete:
            guard let utf16Length = operation.utf16Length,
                  let expectedText = operation.expectedText else { return nil }
            self = .bodyDeletion(
                AppliedEditorBodyDeletion(
                    noteID: operation.noteID,
                    range: NSRange(location: operation.utf16Offset, length: utf16Length),
                    deletedText: expectedText,
                    modifiedAt: operation.operationIdentity.canonicalReplayKey.modifiedAt
                )
            )
        }
    }
}
