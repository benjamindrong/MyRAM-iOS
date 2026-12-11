import AnchoredSequenceCore
import CryptoKit
import Foundation

struct SyncConvergenceValidatedPlanToken: Equatable {
    fileprivate init() {}

    #if DEBUG
    /// Test-support only: mints an unchecked token so regression tests can construct
    /// malformed validated plans directly, exercising incorporation-time defenses that
    /// planner-level `validate()` would otherwise reject before this point. Gated to
    /// DEBUG so this bypass can never ship in a release build; production code must
    /// still go through `SyncConvergencePlanner.plan()` to obtain a token.
    static func unvalidatedForTesting() -> SyncConvergenceValidatedPlanToken {
        SyncConvergenceValidatedPlanToken()
    }
    #endif
}

struct SyncConvergencePlanner {
    func evidenceRequest(for batch: SyncBatch) -> SyncConvergenceEvidenceRequest {
        SyncConvergenceEvidenceSelector().request(for: batch)
    }

    func plan(input: SyncConvergencePlanningInput) -> SyncConvergencePlanningOutcome {
        planCore(
            input: input,
            activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled
        )
    }

    func planCore(
        input: SyncConvergencePlanningInput,
        activationEnabled: Bool
    ) -> SyncConvergencePlanningOutcome {
        do {
            try SyncBatchAnchoredPayloadPolicy.validateConvergenceCore(
                input.incomingBatch,
                activationEnabled: activationEnabled
            )
        } catch SyncBatchAnchoredPayloadPolicyError.anchoredPayloadDisabled(_, let noteID) {
            return .failedBeforeCommit(.invalidMergePlan(noteID: noteID))
        } catch {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }

        let currentDigest: String
        do {
            currentDigest = try SyncConvergenceCanonicalBatchDigest.digest(
                for: input.incomingBatch,
                formatVersion: SyncConvergenceCanonicalBatchDigest.supportedFormatVersion
            )
        } catch {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        if let duplicateOutcome = classifyDuplicate(input: input) {
            return duplicateOutcome
        }

        if let unsupported = input.incomingBatch.changes.firstUnsupportedReconciliation {
            return .deferred(.unsupportedReconciliation(noteID: unsupported.noteID, batchID: input.incomingBatch.id))
        }

        var noteStates = Dictionary(uniqueKeysWithValues: input.currentNotes.map { ($0.noteID, $0) })
        var notePlans: [UUID: PartialNotePlan] = [:]
        var operationIdentities: [OperationIdentityPayload] = []
        var resultEvidence: [SyncConvergenceResultEvidence] = []
        var retainedAdditions: [SyncConvergencePlannedBodyOperation] = []
        var snapshotAdditions: [SyncConvergenceSnapshotAddition] = []
        var routings: [UUID: SyncConvergencePresentationRouting] = [:]
        var processedBodyNoteIDs: Set<UUID> = []
        var processedStructuralMarkNoteIDs: Set<UUID> = []
        // A batch can contain multiple title changes for one note. Preserve
        // one aggregate title effect and one result-evidence row, while the
        // incorporation identity list retains every source operation.
        var titleEvidenceIndexByNoteID: [UUID: Int] = [:]
        var projectedTitleWinners: [UUID: SyncConvergenceTitleWinnerProjection] = [:]
        let queueSelection = SyncConvergenceEvidenceSelector().selectQueuedBatches(
            for: input.incomingBatch,
            queuedBatches: input.queuedBatches,
            candidateQueuePosition: input.candidateQueuePosition
        )

        for (operationIndex, change) in input.incomingBatch.changes.enumerated() {
            switch change {
            case .noteCreated(let created):
                let identity = operationIdentity(
                    for: change,
                    in: input.incomingBatch,
                    operationIndex: operationIndex,
                    kind: "creation"
                )
                let existing = noteStates[created.noteID]
                let initialHash = SyncBatchContentHash.sha256Hex(for: created.body)
                if let existing {
                    guard existing.title == created.title,
                          existing.body == created.body,
                          existing.folderID == created.folderID else {
                        return .failedBeforeCommit(.inconsistentIncorporationState(noteID: created.noteID))
                    }
                    let effect = creationEffect(
                        verdict: .idempotent,
                        change: created,
                        initialBodyHash: initialHash,
                        identity: identity
                    )
                    notePlans[created.noteID, default: PartialNotePlan(noteID: created.noteID)].creationEffect = effect
                } else {
                    if let folderID = created.folderID,
                       !input.currentFolderIDs.contains(folderID) {
                        return .deferred(.missingFolderDependency(
                            noteID: created.noteID,
                            batchID: input.incomingBatch.id,
                            folderID: folderID
                        ))
                    }
                    let projected = SyncConvergenceProjectedNote(
                        noteID: created.noteID,
                        folderID: created.folderID,
                        title: created.title,
                        body: created.body,
                        createdAt: created.createdAt,
                        modifiedAt: created.modifiedAt
                    )
                    noteStates[created.noteID] = projected
                    notePlans[created.noteID, default: PartialNotePlan(noteID: created.noteID)].creationEffect = creationEffect(
                        verdict: .create,
                        change: created,
                        initialBodyHash: initialHash,
                        identity: identity
                    )
                }
                operationIdentities.append(identity)
                resultEvidence.append(
                    SyncConvergenceResultEvidence(
                        batchID: input.incomingBatch.id,
                        noteID: created.noteID,
                        kind: .creation,
                        preHash: nil,
                        postHash: initialHash,
                        canonicalReplayKey: identity.canonicalReplayKey
                    )
                )
                routings[created.noteID] = routings[created.noteID] ?? SyncConvergencePresentationRouting.none

            case .noteTitleChanged(let titleChange):
                let candidateIdentity = operationIdentity(
                    for: change,
                    in: input.incomingBatch,
                    operationIndex: operationIndex,
                    kind: "title"
                )
                let previous = notePlans[titleChange.noteID]?.titleEffect
                guard let current = noteStates[titleChange.noteID] else {
                    let effect = unknownTitleNoopEffect(
                        change: titleChange,
                        identity: candidateIdentity,
                        batchID: input.incomingBatch.id
                    )
                    notePlans[titleChange.noteID, default: PartialNotePlan(noteID: titleChange.noteID)].titleEffect = effect
                    operationIdentities.append(candidateIdentity)
                    if let index = titleEvidenceIndexByNoteID[titleChange.noteID] {
                        resultEvidence[index] = effect.resultEvidence
                    } else {
                        titleEvidenceIndexByNoteID[titleChange.noteID] = resultEvidence.count
                        resultEvidence.append(effect.resultEvidence)
                    }
                    continue
                }
                // A missing-note compatibility no-op cannot become a real title
                // mutation later in the same batch without a fresh precondition.
                guard previous?.verdict != .compatibilityNoopMissingNote else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: titleChange.noteID))
                }
                let winnerAuthority = projectedTitleWinners[titleChange.noteID].map { [$0] }
                    ?? input.persistedTitleWinners.filter { $0.noteID == titleChange.noteID }
                let titleResult = SyncTitleWinnerPlanner().plan(
                    noteID: titleChange.noteID,
                    priorTitle: current.title,
                    persistedWinners: winnerAuthority,
                    candidateTitle: titleChange.title,
                    candidateIdentity: candidateIdentity
                )
                switch titleResult {
                case .success(let effect):
                    if effect.verdict == .apply || effect.verdict == .idempotent {
                        projectedTitleWinners[titleChange.noteID] = SyncConvergenceTitleWinnerProjection(
                            noteID: titleChange.noteID,
                            title: effect.resultingTitle,
                            canonicalReplayKey: candidateIdentity.canonicalReplayKey,
                            operationIdentity: candidateIdentity
                        )
                        noteStates[titleChange.noteID] = SyncConvergenceProjectedNote(
                            noteID: current.noteID,
                            folderID: current.folderID,
                            title: effect.resultingTitle,
                            body: current.body,
                            createdAt: current.createdAt,
                            modifiedAt: titleChange.modifiedAt
                        )
                    }
                    let aggregate = previous.map { foldTitleEffect($0, with: effect) } ?? effect
                    notePlans[titleChange.noteID, default: PartialNotePlan(noteID: titleChange.noteID)].titleEffect = aggregate
                    routings[titleChange.noteID] = routings[titleChange.noteID] ?? SyncConvergencePresentationRouting.none
                    operationIdentities.append(candidateIdentity)
                    if let index = titleEvidenceIndexByNoteID[titleChange.noteID] {
                        resultEvidence[index] = aggregate.resultEvidence
                    } else {
                        titleEvidenceIndexByNoteID[titleChange.noteID] = resultEvidence.count
                        resultEvidence.append(aggregate.resultEvidence)
                    }
                case .failure(let failure):
                    return .failedBeforeCommit(failure)
                }

            case .noteBodyTextInserted, .noteBodyTextDeleted:
                let noteID = change.noteID
                guard !processedBodyNoteIDs.contains(noteID) else {
                    continue
                }
                processedBodyNoteIDs.insert(noteID)
                let indexedChanges = input.incomingBatch.changes.enumerated()
                    .filter { _, candidate in
                        candidate.noteID == noteID && candidate.isBodyTextOperation
                    }
                    .map { (operationIndex: $0.offset, change: $0.element) }
                let bodyResult = planBodyChanges(
                    indexedChanges,
                    noteID: noteID,
                    current: noteStates[noteID],
                    input: input,
                    queueSelection: queueSelection
                )
                switch bodyResult {
                case .success(let planned):
                    let current = noteStates[noteID]
                    noteStates[noteID] = SyncConvergenceProjectedNote(
                        noteID: noteID,
                        folderID: current?.folderID,
                        title: current?.title ?? "",
                        body: planned.finalBody,
                        createdAt: current?.createdAt ?? input.incomingBatch.createdAt,
                        modifiedAt: change.modifiedAtForReplayOrdering
                    )
                    notePlans[noteID, default: PartialNotePlan(noteID: noteID)].bodyEffect = planned.effect
                    operationIdentities.append(contentsOf: planned.operationIdentities)
                    resultEvidence.append(planned.resultEvidence)
                    retainedAdditions.append(contentsOf: planned.retainedAdditions)
                    snapshotAdditions.append(contentsOf: planned.snapshotAdditions)
                    routings[noteID] = planned.routing
                case .deferred(let reason):
                    return .deferred(reason)
                case .failed(let failure):
                    return .failedBeforeCommit(failure)
                }

            case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored:
                let noteID = change.noteID
                guard !processedBodyNoteIDs.contains(noteID) else { continue }
                processedBodyNoteIDs.insert(noteID)
                let indexedChanges = input.incomingBatch.changes.enumerated()
                    .filter { _, candidate in
                        guard candidate.noteID == noteID else { return false }
                        switch candidate {
                        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored: return true
                        default: return false
                        }
                    }
                    .map { (operationIndex: $0.offset, change: $0.element) }

                let expectedSnapshot: NoteSequenceStateMutationSnapshot
                if let persisted = input.anchoredSequenceSnapshots.first(where: { $0.noteID == noteID }) {
                    expectedSnapshot = persisted
                } else if let creation = notePlans[noteID]?.creationEffect, creation.verdict == .create {
                    do {
                        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: noteID, body: creation.body)
                        expectedSnapshot = .init(noteID: noteID, body: creation.body, revision: 0, state: prepared.state)
                    } catch { return .failedBeforeCommit(.invalidMergePlan(noteID: noteID)) }
                } else {
                    return .failedBeforeCommit(.staleAuthoritativeState(noteID: noteID))
                }
                guard let recoverySnapshot = input.anchoredRecoverySnapshot else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: noteID))
                }
                do {
                    switch try SyncConvergenceAnchoredBatchPlanner().plan(
                        indexedChanges: indexedChanges,
                        batch: input.incomingBatch,
                        expectedSnapshot: expectedSnapshot,
                        recoverySnapshot: recoverySnapshot
                    ) {
                    case .success(let anchoredPlan):
                        let current = noteStates[noteID]
                        noteStates[noteID] = .init(
                            noteID: noteID,
                            folderID: current?.folderID,
                            title: current?.title ?? "",
                            body: anchoredPlan.finalBody,
                            createdAt: current?.createdAt ?? input.incomingBatch.createdAt,
                            modifiedAt: anchoredPlan.latestModifiedAt
                        )
                        notePlans[noteID, default: PartialNotePlan(noteID: noteID)].bodyEffect = .anchoredStructural(anchoredPlan)
                        operationIdentities.append(contentsOf: anchoredPlan.operationIdentities)
                        resultEvidence.append(anchoredPlan.resultEvidence)
                        let routing: SyncConvergencePresentationRouting =
                            anchoredPlan.finalBody == expectedSnapshot.body
                                ? .none
                                : .structuralRefresh
                        routings[noteID] = routing
                    case .deferred(let deferred): return .anchoredDeferred(deferred)
                    case .quarantined(let quarantined): return .anchoredQuarantined(quarantined)
                    }
                } catch { return .failedBeforeCommit(.invalidMergePlan(noteID: noteID)) }

            case .noteStructuralMarksChanged:
                let noteID = change.noteID
                guard !processedStructuralMarkNoteIDs.contains(noteID) else {
                    continue
                }
                processedStructuralMarkNoteIDs.insert(noteID)
                let indexedChanges = input.incomingBatch.changes.enumerated()
                    .compactMap { operationIndex, candidate
                        -> (operationIndex: Int, change: SyncBatchNoteStructuralMarksChangedChange)? in
                        guard candidate.noteID == noteID,
                              case .noteStructuralMarksChanged(let markChange) = candidate else {
                            return nil
                        }
                        return (operationIndex, markChange)
                    }

                switch planStructuralMarkChanges(
                    indexedChanges,
                    noteID: noteID,
                    input: input
                ) {
                case .success(let effect):
                    notePlans[noteID, default: PartialNotePlan(noteID: noteID)]
                        .structuralMarkEffect = effect
                    operationIdentities.append(contentsOf: effect.operationIdentities)
                    resultEvidence.append(effect.resultEvidence)
                    routings[noteID] = effect.didChangeApplicationState
                        ? .structuralRefresh
                        : SyncConvergencePresentationRouting.none
                case .deferred(let reason):
                    return .deferred(reason)
                case .failed(let failure):
                    return .failedBeforeCommit(failure)
                }

            case .noteBodyReconciled:
                break

            case .noteLifecycleChanged(let lifecycle):
                let identity = operationIdentity(
                    for: change,
                    in: input.incomingBatch,
                    operationIndex: operationIndex,
                    kind: "lifecycle"
                )
                let matchesBase = noteStates[lifecycle.noteID].map {
                    SyncBatchContentHash.sha256Hex(for: $0.title) == lifecycle.baseTitleHash &&
                    SyncBatchContentHash.sha256Hex(for: $0.body) == lifecycle.baseBodyHash
                } ?? false
                let evidence = SyncConvergenceResultEvidence(
                    batchID: input.incomingBatch.id,
                    noteID: lifecycle.noteID,
                    kind: .lifecycle,
                    preHash: lifecycle.baseBodyHash,
                    postHash: lifecycle.baseBodyHash,
                    canonicalReplayKey: identity.canonicalReplayKey
                )
                notePlans[lifecycle.noteID, default: PartialNotePlan(noteID: lifecycle.noteID)].lifecycleEffect = SyncConvergenceLifecycleEffect(
                    verdict: matchesBase ? .apply : .preserveLiveNote,
                    noteID: lifecycle.noteID,
                    deletedAt: lifecycle.deletedAt,
                    modifiedAt: lifecycle.modifiedAt,
                    title: lifecycle.title,
                    body: lifecycle.body,
                    baseTitleHash: lifecycle.baseTitleHash,
                    baseBodyHash: lifecycle.baseBodyHash,
                    operationIdentity: identity,
                    resultEvidence: evidence
                )
                operationIdentities.append(identity)
                resultEvidence.append(evidence)
                // A delete that actually applies always wins and closes the editor, even over a
                // co-occurring body/title effect in this same batch (e.g. an edit bundled with a
                // delete) — the note is going away, so pushing incremental content to it is wrong.
                // Otherwise (a conflict that preserves the live note, or a successful restore) the
                // lifecycle change does not itself require any specific routing, so a co-occurring
                // effect's routing (e.g. .incremental from a body edit bundled into the same
                // batch) must not be clobbered back down to .none.
                routings[lifecycle.noteID] = (matchesBase && lifecycle.deletedAt != nil)
                    ? .noteRemoved
                    : (routings[lifecycle.noteID] ?? .none)
            }
        }

        let plannedAffectedNoteIDs = Set(notePlans.keys)
        let projectedFullEvidenceBytes: Int
        do {
            projectedFullEvidenceBytes = try SyncConvergenceProjectedIncorporationEvidence(
                batch: input.incomingBatch,
                affectedNoteIDs: plannedAffectedNoteIDs,
                operationIdentities: operationIdentities,
                resultEvidence: resultEvidence
            ).canonicalEncodedByteCount()
        } catch {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        let isAppliedEquivalentRecoveryCleanup = !notePlans.isEmpty &&
            notePlans.values.allSatisfy { partial in
                guard partial.creationEffect == nil,
                      partial.structuralMarkEffect == nil,
                      partial.titleEffect == nil,
                      partial.lifecycleEffect == nil,
                      case .anchoredStructural(let anchored)? = partial.bodyEffect else {
                    return false
                }
                return !anchored.didChangeApplicationState &&
                    anchored.reviewedNoApplicationChangeReason == .appliedEquivalentRecovery
            }
        let historyResult = SyncConvergenceHistoryPolicy().plan(
            affectedNoteIDs: plannedAffectedNoteIDs,
            currentStates: input.historyStates,
            retainedOperationAdditions: retainedAdditions,
            snapshotAdditions: snapshotAdditions,
            fullIncorporationEvidenceBytes: projectedFullEvidenceBytes,
            permitsSoftPressureEvidenceGrowth: isAppliedEquivalentRecoveryCleanup
        )
        switch historyResult {
        case .success(let historyPlan):
            let cleanupPlan = SyncConvergenceCleanupPlan(
                batchIDs: Set([input.incomingBatch.id]).union(queueSelection.eligibleEvidenceBatches.map(\.batch.id)),
                retryQueueCleanup: input.candidateQueuePosition != nil || !queueSelection.eligibleEvidenceBatches.isEmpty,
                retryLegacyCleanup: false,
                retryPresentationRefresh: !routings.isEmpty
            )
            let plan = SyncConvergenceBatchPlan(
                batchID: input.incomingBatch.id,
                originDeviceID: input.incomingBatch.originDeviceID,
                canonicalPayloadDigest: currentDigest,
                canonicalPayloadDigestFormatVersion: SyncConvergenceCanonicalBatchDigest.supportedFormatVersion,
                affectedNotePlans: notePlans.values
                    .map { $0.finalPlan() }
                    .sorted { $0.noteID.uuidString < $1.noteID.uuidString },
                incorporationEvidence: SyncConvergenceIncorporationPlan(
                    operationIdentities: operationIdentities,
                    resultEvidence: resultEvidence
                ),
                historyPlan: historyPlan,
                cleanupPlan: cleanupPlan,
                presentationPlan: SyncConvergencePresentationPlan(noteRoutings: routings)
            )
            if let failure = SyncConvergencePlanValidator().validate(
                plan,
                input: input,
                queueSelection: queueSelection,
                projectedFullIncorporationEvidenceBytes: projectedFullEvidenceBytes
            ) {
                return failure
            }
            return .planned(ValidatedSyncConvergenceIncorporationInput(
                validatedPlanToken: SyncConvergenceValidatedPlanToken(),
                plan: plan,
                sourceBatch: input.incomingBatch,
                sourceSchemaVersion: 1,
                projectedFullIncorporationEvidenceBytes: projectedFullEvidenceBytes
            ))
        case .deferred(let reason):
            return .deferred(reason)
        case .failed(let failure):
            return .failedBeforeCommit(failure)
        }
    }

    private func classifyDuplicate(
        input: SyncConvergencePlanningInput
    ) -> SyncConvergencePlanningOutcome? {
        let records = (input.incorporatedBatches + input.incorporatedTombstones)
            .filter { $0.batchID == input.incomingBatch.id }
        guard !records.isEmpty else {
            return nil
        }
        var cleanupPlan = SyncConvergenceCleanupPlan(
            batchIDs: [],
            retryQueueCleanup: false,
            retryLegacyCleanup: false,
            retryPresentationRefresh: false
        )
        for record in records {
            guard input.supportedDigestFormatVersions.contains(record.canonicalPayloadDigestFormatVersion) else {
                return .failedBeforeCommit(.unsupportedDigestFormat(
                    noteID: record.noteID,
                    batchID: record.batchID,
                    formatVersion: record.canonicalPayloadDigestFormatVersion
                ))
            }
            let incomingDigest: String
            do {
                incomingDigest = try SyncConvergenceCanonicalBatchDigest.digest(
                    for: input.incomingBatch,
                    formatVersion: record.canonicalPayloadDigestFormatVersion
                )
            } catch SyncConvergenceCanonicalBatchDigest.Error.unsupportedFormatVersion(let version) {
                return .failedBeforeCommit(.unsupportedDigestFormat(
                    noteID: record.noteID,
                    batchID: record.batchID,
                    formatVersion: version
                ))
            } catch {
                return .failedBeforeCommit(.invalidMergePlan(noteID: record.noteID))
            }
            guard record.canonicalPayloadDigest == incomingDigest else {
                return .failedBeforeCommit(.inconsistentIncorporationState(noteID: record.noteID))
            }
            cleanupPlan = cleanupPlan.merging(record.cleanupPlan)
        }
        return .alreadyIncorporated(cleanupPlan)
    }

    private func creationEffect(
        verdict: SyncConvergenceCreationEffect.Verdict,
        change: SyncBatchNoteCreatedChange,
        initialBodyHash: String,
        identity: OperationIdentityPayload
    ) -> SyncConvergenceCreationEffect {
        SyncConvergenceCreationEffect(
            verdict: verdict,
            noteID: change.noteID,
            folderID: change.folderID,
            title: change.title,
            body: change.body,
            createdAt: change.createdAt,
            modifiedAt: change.modifiedAt,
            initialBodyHash: initialBodyHash,
            operationIdentity: identity,
            resultEvidence: SyncConvergenceResultEvidence(
                batchID: UUID(uuidString: identity.batchIDLowercase) ?? change.noteID,
                noteID: change.noteID,
                kind: .creation,
                preHash: nil,
                postHash: initialBodyHash,
                canonicalReplayKey: identity.canonicalReplayKey
            )
        )
    }

    /// Fold consecutive or interleaved same-note title changes without losing
    /// their original durable precondition. Per-operation identities remain in
    /// the incorporation evidence; only the note-level effect is aggregated.
    private func foldTitleEffect(
        _ previous: SyncConvergenceTitleEffect,
        with next: SyncConvergenceTitleEffect
    ) -> SyncConvergenceTitleEffect {
        let verdict: SyncConvergenceTitleVerdict
        if previous.verdict == .apply || next.verdict == .apply {
            verdict = .apply
        } else if previous.verdict == .idempotent || next.verdict == .idempotent {
            verdict = .idempotent
        } else {
            verdict = .ignoreOlder
        }
        let selected = (next.verdict == .apply || next.verdict == .idempotent)
            ? next
            : previous
        return SyncConvergenceTitleEffect(
            priorTitle: previous.priorTitle,
            priorWinningKey: previous.priorWinningKey,
            candidateTitle: selected.candidateTitle,
            candidateOperationIdentity: selected.candidateOperationIdentity,
            candidateCanonicalKey: selected.candidateCanonicalKey,
            verdict: verdict,
            resultingTitle: next.resultingTitle,
            resultingWinningKey: next.resultingWinningKey,
            resultEvidence: next.resultEvidence
        )
    }

    private func unknownTitleNoopEffect(
        change: SyncBatchNoteTitleChangedChange,
        identity: OperationIdentityPayload,
        batchID: UUID
    ) -> SyncConvergenceTitleEffect {
        let evidence = SyncConvergenceResultEvidence(
            batchID: batchID,
            noteID: change.noteID,
            kind: .title,
            preHash: nil,
            postHash: nil,
            canonicalReplayKey: identity.canonicalReplayKey
        )
        return SyncConvergenceTitleEffect(
            priorTitle: "",
            priorWinningKey: nil,
            candidateTitle: change.title,
            candidateOperationIdentity: identity,
            candidateCanonicalKey: identity.canonicalReplayKey,
            verdict: .compatibilityNoopMissingNote,
            resultingTitle: "",
            resultingWinningKey: nil,
            resultEvidence: evidence
        )
    }

    private func planBodyChanges(
        _ indexedChanges: [(operationIndex: Int, change: SyncBatchChange)],
        noteID: UUID,
        current: SyncConvergenceProjectedNote?,
        input: SyncConvergencePlanningInput,
        queueSelection: SyncConvergenceQueueSelection
    ) -> BodyPlanningResult {
        guard !indexedChanges.isEmpty else {
            return .failed(.invalidMergePlan(noteID: noteID))
        }
        var workingNote: SyncConvergenceProjectedNote
        if let current {
            workingNote = current
        } else if indexedChanges.allSatisfy({ $0.change.baseContentHash == nil }) {
            return unknownLegacyBodyNoop(
                indexedChanges,
                noteID: noteID,
                batchID: input.incomingBatch.id,
                input: input
            )
        } else {
            let declaredHash = indexedChanges.compactMap { $0.change.baseContentHash }.first ?? ""
            return .deferred(.unreconstructableBase(
                noteID: noteID,
                batchID: input.incomingBatch.id,
                baseContentHash: declaredHash
            ))
        }

        let initialBody = workingNote.body
        let initialHash = SyncBatchContentHash.sha256Hex(for: initialBody)
        var sequentialResults: [PlannedBodyResult] = []
        var idempotentIdentities: [OperationIdentityPayload] = []
        let retainedByIdentityKey = Dictionary(
            (input.retainedLocalOperations + input.retainedRemoteOperations)
                .filter { $0.noteID == noteID }
                .map { ($0.identityKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for indexedChange in indexedChanges {
            let identity = operationIdentity(
                for: indexedChange.change,
                in: input.incomingBatch,
                operationIndex: indexedChange.operationIndex,
                kind: indexedChange.change.operationKind
            )
            // An operation already present in retained history was consumed as union
            // evidence by an earlier plan; identical evidence is idempotent and must
            // not apply a second time through the legacy or matching-base paths.
            if let retainedMatch = retainedByIdentityKey["\(identity.batchIDLowercase)|\(identity.operationIndex)"] {
                guard retainedMatch.syncBatchChange == indexedChange.change else {
                    return .failed(.inconsistentIncorporationState(noteID: noteID))
                }
                idempotentIdentities.append(identity)
                continue
            }
            let compatibility = SyncBatchAnchorlessCompatibilityEvaluator.evaluate(
                change: indexedChange.change,
                authoritativeBody: workingNote.body
            )
            let eligibility: SyncBatchAnchorlessReplayEligibility
            switch compatibility {
            case .eligible(let validatedEligibility):
                eligibility = validatedEligibility
            case .unavailableEvidence:
                return .deferred(.anchorlessMatchingBaseEvidenceUnavailable(
                    noteID: noteID,
                    batchID: input.incomingBatch.id
                ))
            case .divergentBase(_, let declaredBaseContentHash, _):
                return planReconstructedBodyChanges(
                    indexedChanges,
                    noteID: noteID,
                    requiredBaseHash: declaredBaseContentHash,
                    initialBody: initialBody,
                    current: workingNote,
                    input: input,
                    queueSelection: queueSelection
                )
            case .notAnchorlessBodyOperation:
                return .failed(.invalidMergePlan(noteID: noteID))
            }
            let result = planSequentialBodyChange(
                indexedChange.change,
                eligibility: eligibility,
                operationIndex: indexedChange.operationIndex,
                current: workingNote,
                input: input
            )
            switch result {
            case .success(let planned):
                workingNote = SyncConvergenceProjectedNote(
                    noteID: workingNote.noteID,
                    folderID: workingNote.folderID,
                    title: workingNote.title,
                    body: planned.finalBody,
                    createdAt: workingNote.createdAt,
                    modifiedAt: indexedChange.change.modifiedAtForReplayOrdering
                )
                sequentialResults.append(planned)
            case .deferred(let reason):
                return .deferred(reason)
            case .failed(let failure):
                return .failed(failure)
            }
        }

        let finalHash = SyncBatchContentHash.sha256Hex(for: workingNote.body)
        let operationIdentities = (sequentialResults.flatMap(\.operationIdentities) + idempotentIdentities)
            .uniquedByIdentityKey()
        let retainedAdditions = sequentialResults.flatMap(\.retainedAdditions)
        let evidence = SyncConvergenceResultEvidence(
            batchID: input.incomingBatch.id,
            noteID: noteID,
            kind: .body,
            preHash: initialHash,
            postHash: finalHash,
            canonicalReplayKey: operationIdentities.last?.canonicalReplayKey
        )
        let routing: SyncConvergencePresentationRouting = retainedAdditions.isEmpty ? .none : .incremental
        let effect: SyncConvergenceBodyEffect = .matchingBaseIncremental(MatchingBaseBodyPlan(
            noteID: noteID,
            initialBody: initialBody,
            initialBodyHash: initialHash,
            operations: retainedAdditions,
            finalBody: workingNote.body,
            finalBodyHash: finalHash,
            resultEvidence: evidence
        ))

        return .success(PlannedBodyResult(
            effect: effect,
            finalBody: workingNote.body,
            operationIdentities: operationIdentities,
            resultEvidence: evidence,
            retainedAdditions: retainedAdditions,
            snapshotAdditions: [],
            routing: routing
        ))
    }

    private func planReconstructedBodyChanges(
        _ indexedChanges: [(operationIndex: Int, change: SyncBatchChange)],
        noteID: UUID,
        requiredBaseHash: String,
        initialBody: String,
        current: SyncConvergenceProjectedNote,
        input: SyncConvergencePlanningInput,
        queueSelection: SyncConvergenceQueueSelection
    ) -> BodyPlanningResult {
        let reconstruction = SyncBaseReconstructor().reconstruct(
            noteID: noteID,
            requiredBaseHash: requiredBaseHash,
            snapshots: input.retainedSnapshots,
            retainedOperations: input.retainedLocalOperations + input.retainedRemoteOperations
        )
        let base: ReconstructedBase
        switch reconstruction {
        case .exactSnapshot(let reconstructed), .reconstructed(let reconstructed):
            base = reconstructed
        case .unavailable:
            return .deferred(.unreconstructableBase(
                noteID: noteID,
                batchID: input.incomingBatch.id,
                baseContentHash: requiredBaseHash
            ))
        case .failed(let failure):
            return .failed(failure)
        }

        let incomingOperations = indexedChanges.map {
            SyncConvergenceBodyOperation(
                change: $0.change,
                identity: operationIdentity(
                    for: $0.change,
                    in: input.incomingBatch,
                    operationIndex: $0.operationIndex,
                    kind: $0.change.operationKind
                )
            )
        }
        let queuedOperations = queuedBodyOperations(
            from: queueSelection.eligibleEvidenceBatches,
            noteID: noteID
        )
        let union = SyncOperationUnionBuilder().build(
            retained: input.retainedLocalOperations + input.retainedRemoteOperations,
            current: queuedOperations + incomingOperations,
            noteID: noteID,
            excludingIdentityKeys: base.consumedOperationIdentityKeys
        )
        switch union {
        case .success(let operations):
            let alreadyRetainedIdentityKeys = Set(
                (input.retainedLocalOperations + input.retainedRemoteOperations).map(\.identityKey)
            )
            return SyncOperationReplayEngine().planReconstructed(
                operations: operations,
                base: base,
                projectedCurrent: SyncConvergenceProjectedNote(
                    noteID: current.noteID,
                    folderID: current.folderID,
                    title: current.title,
                    body: initialBody,
                    createdAt: current.createdAt,
                    modifiedAt: current.modifiedAt
                ),
                batchID: input.incomingBatch.id,
                alreadyRetainedIdentityKeys: alreadyRetainedIdentityKeys
            )
        case .failure(let failure):
            return .failed(failure)
        }
    }

    private func unknownLegacyBodyNoop(
        _ indexedChanges: [(operationIndex: Int, change: SyncBatchChange)],
        noteID: UUID,
        batchID: UUID,
        input: SyncConvergencePlanningInput
    ) -> BodyPlanningResult {
        let identities = indexedChanges.map { indexedChange in
            let identity = operationIdentity(
                for: indexedChange.change,
                in: input.incomingBatch,
                operationIndex: indexedChange.operationIndex,
                kind: indexedChange.change.operationKind
            )
            return identity
        }
        let evidence = SyncConvergenceResultEvidence(
            batchID: batchID,
            noteID: noteID,
            kind: .body,
            preHash: nil,
            postHash: nil,
            canonicalReplayKey: identities.last?.canonicalReplayKey
        )
        return .success(PlannedBodyResult(
            effect: .compatibilityNoopMissingNote(MissingNoteBodyNoopPlan(
                noteID: noteID,
                operationIdentities: identities,
                resultEvidence: evidence
            )),
            finalBody: "",
            operationIdentities: identities,
            resultEvidence: evidence,
            retainedAdditions: [],
            snapshotAdditions: [],
            routing: .none
        ))
    }

    private func planSequentialBodyChange(
        _ change: SyncBatchChange,
        eligibility: SyncBatchAnchorlessReplayEligibility,
        operationIndex: Int,
        current: SyncConvergenceProjectedNote,
        input: SyncConvergencePlanningInput
    ) -> BodyPlanningResult {
        let replayEngine = SyncOperationReplayEngine()
        let identity = operationIdentity(
            for: change,
            in: input.incomingBatch,
            operationIndex: operationIndex,
            kind: change.operationKind
        )
        return replayEngine.planMatchingBase(
            change,
            eligibility: eligibility,
            identity: identity,
            current: current,
            batchID: input.incomingBatch.id
        )
    }

    private func queuedBodyOperations(
        from queuedBatches: [SyncConvergenceQueuedBatch],
        noteID: UUID
    ) -> [SyncConvergenceBodyOperation] {
        queuedBatches.flatMap { queuedBatch in
            queuedBatch.batch.changes.enumerated().compactMap { operationIndex, change in
                guard change.noteID == noteID, change.isBodyTextOperation else {
                    return nil
                }
                return SyncConvergenceBodyOperation(
                    change: change,
                    identity: operationIdentity(
                        for: change,
                        in: queuedBatch.batch,
                        operationIndex: operationIndex,
                        kind: change.operationKind
                    )
                )
            }
        }
    }

    private func planStructuralMarkChanges(
        _ indexedChanges: [
            (operationIndex: Int, change: SyncBatchNoteStructuralMarksChangedChange)
        ],
        noteID: UUID,
        input: SyncConvergencePlanningInput
    ) -> StructuralMarkPlanningResult {
        guard !indexedChanges.isEmpty else {
            return .failed(.invalidMergePlan(noteID: noteID))
        }

        guard let expectedSnapshot = input.anchoredSequenceSnapshots.first(
            where: { $0.noteID == noteID }
        ) else {
            // Formatting can never establish a note or sequence baseline. If the
            // referenced sequence identity is not present yet, defer until the
            // supplying creation/anchored batch becomes durable.
            guard !input.currentNotes.contains(where: { $0.noteID == noteID }),
                  let dependency = firstStructuralMarkDependency(
                    in: indexedChanges.flatMap { $0.change.operations },
                    representedOperationIDs: []
                  ) else {
                return .failed(.staleAuthoritativeState(noteID: noteID))
            }
            return .deferred(.structuralMarkDependency(
                noteID: noteID,
                batchID: input.incomingBatch.id,
                operationID: dependency
            ))
        }

        guard input.currentNotes.contains(where: { $0.noteID == noteID }) else {
            return .failed(.staleAuthoritativeState(noteID: noteID))
        }

        let representedOperationIDs = Set(
            expectedSnapshot.state.runs.map(\.operationID)
        )
        let operations = indexedChanges.flatMap { $0.change.operations }
        guard !operations.isEmpty else {
            return .failed(.invalidMergePlan(noteID: noteID))
        }
        if let dependency = firstStructuralMarkDependency(
            in: operations,
            representedOperationIDs: representedOperationIDs
        ) {
            return .deferred(.structuralMarkDependency(
                noteID: noteID,
                batchID: input.incomingBatch.id,
                operationID: dependency
            ))
        }

        do {
            let incoming = try SyncTextMarkState(operations: operations)
            let finalMarkState = try expectedSnapshot.markState.merging(with: incoming)
            try finalMarkState.validating(against: expectedSnapshot.state)

            let identities = indexedChanges.map { indexed in
                operationIdentity(
                    for: .noteStructuralMarksChanged(indexed.change),
                    in: input.incomingBatch,
                    operationIndex: indexed.operationIndex,
                    kind: "structuralMarks"
                )
            }
            guard let lastIdentity = identities.last,
                  let latestModifiedAt = indexedChanges.map { $0.change.modifiedAt }.max()
            else {
                return .failed(.invalidMergePlan(noteID: noteID))
            }

            let preDigest = try SyncConvergenceStructuralMarkDigest.digest(
                expectedSnapshot.markState,
                sequence: expectedSnapshot.state
            )
            let postDigest = try SyncConvergenceStructuralMarkDigest.digest(
                finalMarkState,
                sequence: expectedSnapshot.state
            )
            let evidence = SyncConvergenceResultEvidence(
                batchID: input.incomingBatch.id,
                noteID: noteID,
                kind: .structuralMarks,
                preHash: preDigest,
                postHash: postDigest,
                canonicalReplayKey: lastIdentity.canonicalReplayKey
            )
            return .success(SyncConvergenceStructuralMarkEffect(
                noteID: noteID,
                expectedSnapshot: expectedSnapshot,
                finalMarkState: finalMarkState,
                operationIdentities: identities,
                latestModifiedAt: latestModifiedAt,
                preMarkDigest: preDigest,
                postMarkDigest: postDigest,
                resultEvidence: evidence
            ))
        } catch {
            return .failed(.invalidMergePlan(noteID: noteID))
        }
    }

    private func firstStructuralMarkDependency(
        in operations: [SyncTextMarkOperation],
        representedOperationIDs: Set<SyncOperationID>
    ) -> SyncOperationID? {
        let referenced = Set(operations.flatMap { operation in
            [
                operation.startAnchor.leftElementID?.operationID,
                operation.startAnchor.rightElementID?.operationID,
                operation.endAnchor.leftElementID?.operationID,
                operation.endAnchor.rightElementID?.operationID
            ].compactMap { $0 }
        })
        return referenced
            .filter { !representedOperationIDs.contains($0) }
            .sorted {
                if $0.deviceID != $1.deviceID {
                    return $0.deviceID.uuidString < $1.deviceID.uuidString
                }
                return $0.localCounter < $1.localCounter
            }
            .first
    }

    private func operationIdentity(
        for change: SyncBatchChange,
        in batch: SyncBatch,
        operationIndex: Int,
        kind: String
    ) -> OperationIdentityPayload {
        let replayKey = CanonicalReplayKeyPayload(
            replayKey: SyncBatchReplayKey(batch: batch, change: change, operationIndex: operationIndex)
        )
        return OperationIdentityPayload(
            batchID: batch.id,
            originDeviceID: batch.originDeviceID,
            operationIndex: operationIndex,
            operationKind: kind,
            canonicalReplayKey: replayKey
        )
    }
}

private enum SyncConvergenceStructuralMarkDigest {
    static func digest(
        _ state: SyncTextMarkState,
        sequence: SyncTextSequenceState
    ) throws -> String {
        let bytes = try NoteStructuralFormattingPersistence.encode(
            state: state,
            pairedWith: sequence
        )
        return SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

enum SyncConvergenceCanonicalBatchDigest {
    static let supportedFormatVersion = 1

    enum Error: Swift.Error, Equatable {
        case unsupportedFormatVersion(Int)
        case invalidPayload(String)
    }

    static func digest(for batch: SyncBatch, formatVersion: Int = supportedFormatVersion) throws -> String {
        let bytes = try canonicalBytes(for: batch, formatVersion: formatVersion)
        let digest = SHA256.hash(data: bytes)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func canonicalBytes(for batch: SyncBatch, formatVersion: Int = supportedFormatVersion) throws -> Data {
        guard formatVersion == supportedFormatVersion else {
            throw Error.unsupportedFormatVersion(formatVersion)
        }
        var encoder = CanonicalPayloadDigestFormatV1()
        try encoder.appendBatch(batch)
        return encoder.data
    }
}

struct CanonicalPayloadDigestFormatV1 {
    private enum Domain {
        static let batch: UInt32 = 0x4d595231
        static let absent: UInt8 = 0x00
        static let present: UInt8 = 0x01
        static let legacyOrder: UInt32 = 0x00000001
        static let sequencedOrder: UInt32 = 0x00000002
        static let creation: UInt32 = 0x00000001
        static let title: UInt32 = 0x00000002
        static let insert: UInt32 = 0x00000003
        static let delete: UInt32 = 0x00000004
        static let reconciliation: UInt32 = 0x00000005
        static let lifecycle: UInt32 = 0x00000006
        static let anchoredInsert: UInt32 = 0x00000007
        static let anchoredDelete: UInt32 = 0x00000008
        static let structuralMarks: UInt32 = 0x00000009
        static let committedResultSchemaVersion: UInt32 = 0x00000001
        static let committedBodyResult: UInt32 = 0x00000001
        static let committedTitleResult: UInt32 = 0x00000002
        static let committedCreationResult: UInt32 = 0x00000003
        static let committedReconciliationResult: UInt32 = 0x00000004
        static let committedStructuralMarksResult: UInt32 = 0x00000005
    }

    private(set) var data = Data()

    mutating func appendBatch(_ batch: SyncBatch) throws {
        appendUInt32(Domain.batch)
        appendUInt32(UInt32(SyncConvergenceCanonicalBatchDigest.supportedFormatVersion))
        try appendUUID(batch.id)
        try appendUUID(batch.originDeviceID)
        appendUInt64(SyncConvergenceDateBits.bitPattern(for: batch.createdAt))
        appendOptionalUInt64(batch.batchSequence)
        appendUInt64(UInt64(batch.changes.count))
        for (index, change) in batch.changes.enumerated() {
            appendUInt64(UInt64(index))
            switch change {
            case .noteCreated(let created):
                appendUInt32(Domain.creation)
                try appendUUID(created.noteID)
                appendString(created.title)
                appendString(created.body)
                try appendOptionalUUID(created.folderID)
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: created.createdAt))
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: created.modifiedAt))
            case .noteTitleChanged(let titleChange):
                appendUInt32(Domain.title)
                try appendUUID(titleChange.noteID)
                appendString(titleChange.title)
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: titleChange.modifiedAt))
            case .noteBodyTextInserted(let insert):
                appendUInt32(Domain.insert)
                try appendUUID(insert.noteID)
                try appendInt(insert.utf16Offset, field: "utf16Offset")
                appendString(insert.text)
                appendOptionalString(insert.baseContentHash)
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: insert.modifiedAt))
            case .noteBodyTextDeleted(let delete):
                appendUInt32(Domain.delete)
                try appendUUID(delete.noteID)
                try appendInt(delete.utf16Offset, field: "utf16Offset")
                try appendInt(delete.utf16Length, field: "utf16Length")
                appendOptionalString(delete.expectedText)
                appendOptionalString(delete.baseContentHash)
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: delete.modifiedAt))
            case .noteBodyTextInsertedAnchored(let anchoredInsert):
                appendUInt32(Domain.anchoredInsert)
                appendString(try SyncConvergenceStableEncoding.encode(anchoredInsert).base64EncodedString())
            case .noteBodyTextDeletedAnchored(let anchoredDelete):
                appendUInt32(Domain.anchoredDelete)
                appendString(try SyncConvergenceStableEncoding.encode(anchoredDelete).base64EncodedString())
            case .noteBodyReconciled(let reconciliation):
                appendUInt32(Domain.reconciliation)
                try appendUUID(reconciliation.noteID)
                appendString(reconciliation.replacementBody)
                appendString(reconciliation.replacementContentHash)
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: reconciliation.modifiedAt))
            case .noteStructuralMarksChanged(let marks):
                appendUInt32(Domain.structuralMarks)
                try appendUUID(marks.noteID)
                appendString(
                    try SyncConvergenceStableEncoding.encode(marks)
                        .base64EncodedString()
                )
                appendUInt64(
                    SyncConvergenceDateBits.bitPattern(for: marks.modifiedAt)
                )
            case .noteLifecycleChanged(let lifecycle):
                appendUInt32(Domain.lifecycle)
                try appendUUID(lifecycle.noteID)
                appendOptionalUInt64(lifecycle.deletedAt.map(SyncConvergenceDateBits.bitPattern(for:)))
                appendUInt64(SyncConvergenceDateBits.bitPattern(for: lifecycle.modifiedAt))
                appendString(lifecycle.title)
                appendString(lifecycle.body)
                appendString(lifecycle.baseTitleHash)
                appendString(lifecycle.baseBodyHash)
            }
        }
    }

    mutating func appendOperationIdentity(_ identity: OperationIdentityPayload) throws {
        guard identity.version == OperationIdentityPayload.supportedVersion else {
            throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload("operationIdentity.version")
        }
        appendString(identity.operationKind)
        try appendUUIDString(identity.batchIDLowercase, field: "batchIDLowercase")
        try appendUUIDString(identity.originDeviceIDLowercase, field: "originDeviceIDLowercase")
        try appendInt(identity.operationIndex, field: "operationIndex")
        try appendReplayKey(identity.canonicalReplayKey)
    }

    mutating func appendReplayKey(_ payload: CanonicalReplayKeyPayload) throws {
        try payload.validate()
        appendUInt32(UInt32(payload.version))
        appendUInt64(payload.modifiedAtBitPattern)
        try appendUUIDString(payload.originDeviceIDLowercase, field: "originDeviceIDLowercase")
        switch payload.batchOrderKind {
        case .legacy:
            appendUInt32(Domain.legacyOrder)
            appendUInt64(payload.legacyCreatedAtBitPattern ?? 0)
        case .sequenced:
            appendUInt32(Domain.sequencedOrder)
            appendUInt64(payload.sequence ?? 0)
        }
        try appendUUIDString(payload.batchIDLowercase, field: "batchIDLowercase")
        try appendInt(payload.operationIndex, field: "operationIndex")
    }

    mutating func appendResultEvidence(_ evidence: SyncConvergenceResultEvidence) throws {
        appendString(evidence.kind.rawValue)
        try appendUUID(evidence.batchID)
        try appendUUID(evidence.noteID)
        appendOptionalString(evidence.preHash)
        appendOptionalString(evidence.postHash)
        if let canonicalReplayKey = evidence.canonicalReplayKey {
            appendUInt8(Domain.present)
            try appendReplayKey(canonicalReplayKey)
        } else {
            appendUInt8(Domain.absent)
        }
    }

    mutating func appendCommittedResultDigest(plan: SyncConvergenceBatchPlan) throws {
        try appendCommittedResults(
            batchID: plan.batchID,
            results: CanonicalCommittedResultDigestPayloadV1.results(from: plan)
        )
    }

    mutating func appendCommittedResults(batchID: UUID, results: [CanonicalCommittedResultV1]) throws {
        appendUInt32(Domain.committedResultSchemaVersion)
        try appendUUID(batchID)
        appendUInt64(UInt64(results.count))
        for result in results.sorted() {
            switch result {
            case .body(let noteID, let preHash, let finalBodyHash, let identities):
                appendUInt32(Domain.committedBodyResult)
                try appendUUID(noteID)
                appendOptionalString(preHash)
                appendString(finalBodyHash)
                appendUInt64(UInt64(identities.count))
                for identity in identities.sorted(by: { $0.operationIndex < $1.operationIndex }) {
                    try appendDigestOperationIdentity(identity)
                }
            case .title(let noteID, let identity, let key, let finalTitle):
                appendUInt32(Domain.committedTitleResult)
                try appendUUID(noteID)
                try appendDigestOperationIdentity(identity)
                try appendDigestReplayKey(key)
                appendString(finalTitle)
            case .creation(let noteID, let folderID, let finalBodyHash, let titleIdentity, let titleKey, let creationIdentity):
                appendUInt32(Domain.committedCreationResult)
                try appendUUID(noteID)
                try appendOptionalUUID(folderID)
                appendString(finalBodyHash)
                try appendDigestOperationIdentity(titleIdentity)
                try appendDigestReplayKey(titleKey)
                try appendDigestOperationIdentity(creationIdentity)
            case .reconciliation(let noteID, let identity, let finalBodyHash, let replacementContentHash):
                appendUInt32(Domain.committedReconciliationResult)
                try appendUUID(noteID)
                try appendDigestOperationIdentity(identity)
                appendString(finalBodyHash)
                appendString(replacementContentHash)
            case .structuralMarks(
                let noteID,
                let preMarkDigest,
                let postMarkDigest,
                let identities
            ):
                appendUInt32(Domain.committedStructuralMarksResult)
                try appendUUID(noteID)
                appendString(preMarkDigest)
                appendString(postMarkDigest)
                appendUInt64(UInt64(identities.count))
                for identity in identities.sorted(by: {
                    $0.operationIndex < $1.operationIndex
                }) {
                    try appendDigestOperationIdentity(identity)
                }
            }
        }
    }

    mutating func appendProjectedIncorporationRoot(
        batch: SyncBatch,
        affectedNoteIDs: Set<UUID>,
        operationIdentityCount: Int,
        noteEffectCount: Int,
        resultEvidenceCount: Int
    ) throws {
        appendString("incorporation-root-v1")
        try appendUUID(batch.id)
        try appendUUID(batch.originDeviceID)
        appendUInt64(SyncConvergenceDateBits.bitPattern(for: batch.createdAt))
        appendOptionalUInt64(batch.batchSequence)
        appendUInt64(UInt64(affectedNoteIDs.count))
        for noteID in affectedNoteIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            try appendUUID(noteID)
        }
        try appendInt(operationIdentityCount, field: "operationIdentityCount")
        try appendInt(noteEffectCount, field: "noteEffectCount")
        try appendInt(resultEvidenceCount, field: "resultEvidenceCount")
    }

    mutating func appendProjectedNoteEffect(batchID: UUID, noteID: UUID, kinds: [String]) throws {
        appendString("incorporation-note-effect-v1")
        try appendUUID(batchID)
        try appendUUID(noteID)
        appendUInt64(UInt64(kinds.count))
        for kind in kinds.sorted() {
            appendString(kind)
        }
    }

    mutating func appendPlannedOperation(_ operation: SyncConvergencePlannedBodyOperation) throws {
        appendString(operation.kind.rawValue)
        try appendUUID(operation.noteID)
        try appendInt(operation.utf16Offset, field: "utf16Offset")
        try appendOptionalInt(operation.utf16Length)
        appendOptionalString(operation.text)
        appendOptionalString(operation.expectedText)
        appendOptionalString(operation.baseContentHash)
        appendOptionalString(operation.resultContentHash)
        try appendOperationIdentity(operation.operationIdentity)
    }

    private mutating func appendOptionalUUID(_ uuid: UUID?) throws {
        if let uuid {
            appendUInt8(Domain.present)
            try appendUUID(uuid)
        } else {
            appendUInt8(Domain.absent)
        }
    }

    private mutating func appendDigestOperationIdentity(_ identity: OperationIdentityPayload) throws {
        try identity.validate()
        switch identity.operationKind {
        case "title":
            appendUInt32(0x00000001)
        case "insert":
            appendUInt32(0x00000002)
        case "delete":
            appendUInt32(0x00000003)
        case "reconciliation":
            appendUInt32(0x00000004)
        case "creation":
            appendUInt32(0x00000005)
        case "anchoredInsert":
            appendUInt32(0x00000006)
        case "anchoredDelete":
            appendUInt32(0x00000007)
        case "structuralMarks":
            appendUInt32(0x00000008)
        default:
            throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload("operationIdentity.operationKind")
        }
        try appendUUIDString(identity.batchIDLowercase, field: "batchIDLowercase")
        try appendUUIDString(identity.originDeviceIDLowercase, field: "originDeviceIDLowercase")
        try appendInt(identity.operationIndex, field: "operationIndex")
        try appendDigestReplayKey(identity.canonicalReplayKey)
    }

    private mutating func appendDigestReplayKey(_ payload: CanonicalReplayKeyPayload) throws {
        try payload.validate()
        appendUInt64(payload.modifiedAtBitPattern)
        try appendUUIDString(payload.originDeviceIDLowercase, field: "originDeviceIDLowercase")
        switch payload.batchOrderKind {
        case .legacy:
            appendUInt32(Domain.legacyOrder)
            guard let legacyCreatedAtBitPattern = payload.legacyCreatedAtBitPattern else {
                throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload("legacyCreatedAtBitPattern")
            }
            appendUInt64(legacyCreatedAtBitPattern)
            try appendUUIDString(payload.batchIDLowercase, field: "batchIDLowercase")
        case .sequenced:
            appendUInt32(Domain.sequencedOrder)
            guard let sequence = payload.sequence else {
                throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload("sequence")
            }
            appendUInt64(sequence)
            try appendUUIDString(payload.batchIDLowercase, field: "batchIDLowercase")
        }
        try appendInt(payload.operationIndex, field: "operationIndex")
    }

    private mutating func appendOptionalString(_ value: String?) {
        if let value {
            appendUInt8(Domain.present)
            appendString(value)
        } else {
            appendUInt8(Domain.absent)
        }
    }

    private mutating func appendOptionalInt(_ value: Int?) throws {
        if let value {
            appendUInt8(Domain.present)
            try appendInt(value, field: "optionalInt")
        } else {
            appendUInt8(Domain.absent)
        }
    }

    private mutating func appendOptionalUInt64(_ value: UInt64?) {
        if let value {
            appendUInt8(Domain.present)
            appendUInt64(value)
        } else {
            appendUInt8(Domain.absent)
        }
    }

    private mutating func appendString(_ value: String) {
        let bytes = Data(value.utf8)
        appendUInt64(UInt64(bytes.count))
        data.append(bytes)
    }

    private mutating func appendUUID(_ uuid: UUID) throws {
        try appendUUIDString(uuid.uuidString.lowercased(), field: "uuid")
    }

    private mutating func appendUUIDString(_ value: String, field: String) throws {
        guard let uuid = UUID(uuidString: value) else {
            throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload(field)
        }
        var uuidValue = uuid.uuid
        withUnsafeBytes(of: &uuidValue) { data.append(contentsOf: $0) }
    }

    private mutating func appendInt(_ value: Int, field: String) throws {
        guard value >= 0 else {
            throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload(field)
        }
        appendUInt64(UInt64(value))
    }

    private mutating func appendUInt8(_ value: UInt8) {
        data.append(value)
    }

    private mutating func appendUInt32(_ value: UInt32) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private mutating func appendUInt64(_ value: UInt64) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }
}

struct SyncConvergenceEvidenceSelector {
    func request(for batch: SyncBatch) -> SyncConvergenceEvidenceRequest {
        let noteIDs = Set(batch.changes.map(\.noteID))
        let requiredHashes = Set(batch.changes.compactMap(\.baseContentHash))
        return SyncConvergenceEvidenceRequest(
            batchID: batch.id,
            affectedNoteIDs: noteIDs,
            requiredBaseHashes: requiredHashes,
            includeQueuedSuccessors: true,
            includeOutgoingProtectionEvidence: true
        )
    }

    func selectEligibleQueuedBatches(
        _ queuedBatches: [SyncConvergenceQueuedBatch],
        blockedNoteIDs: Set<UUID>
    ) -> [SyncConvergenceQueuedBatch] {
        queuedBatches
            .filter { $0.batch.affectedNoteIDs.isDisjoint(with: blockedNoteIDs) }
            .sorted {
                if $0.queuePosition != $1.queuePosition { return $0.queuePosition < $1.queuePosition }
                return $0.batch.id.uuidString < $1.batch.id.uuidString
            }
    }

    func selectQueuedBatches(
        for candidateBatch: SyncBatch,
        queuedBatches: [SyncConvergenceQueuedBatch],
        candidateQueuePosition: Int? = nil
    ) -> SyncConvergenceQueueSelection {
        let candidateNoteIDs = candidateBatch.affectedNoteIDs
        let ordered = queuedBatches.sorted(by: deterministicQueueOrder)
        // A live newest arrival follows every durable queue entry; a queued-drain caller
        // must supply the candidate's durable position rather than relying on inference.
        let candidatePosition = candidateQueuePosition
            ?? ordered.first { $0.batch.id == candidateBatch.id }.map(\.queuePosition)
            ?? Int.max
        let candidateQueuedBatch = SyncConvergenceQueuedBatch(batch: candidateBatch, queuePosition: candidatePosition)
        var blockedNoteIDs = candidateNoteIDs
        var eligibleEvidence: [SyncConvergenceQueuedBatch] = []
        var eligibleDisjoint: [SyncConvergenceQueuedBatch] = []
        var blocked: [SyncConvergenceQueuedBatch] = []

        for queued in ordered {
            if queued.batch.id == candidateBatch.id {
                continue
            }
            let noteIDs = queued.batch.affectedNoteIDs
            if queued.queuePosition < candidatePosition && !noteIDs.isDisjoint(with: candidateNoteIDs) {
                // A queued batch is atomic: it may serve as union evidence only when the
                // candidate can consume it completely — every affected note covered by
                // the candidate and every change a body-text operation. Anything else
                // must incorporate as its own candidate; splicing part of it out would
                // be partial incorporation, so it blocks instead.
                let fullyConsumable = noteIDs.isSubset(of: candidateNoteIDs)
                    && candidateBatch.changes.filter(\.isBodyTextOperation).allSatisfy(\.isAnchorlessBodyTextOperation)
                    && queued.batch.changes.allSatisfy(\.isAnchorlessBodyTextOperation)
                if fullyConsumable {
                    eligibleEvidence.append(queued)
                } else {
                    blocked.append(queued)
                    blockedNoteIDs.formUnion(noteIDs)
                }
                continue
            }
            if noteIDs.isDisjoint(with: blockedNoteIDs) {
                eligibleDisjoint.append(queued)
            } else {
                blocked.append(queued)
                blockedNoteIDs.formUnion(noteIDs)
            }
        }

        return SyncConvergenceQueueSelection(
            candidateBatch: candidateQueuedBatch,
            eligibleEvidenceBatches: eligibleEvidence,
            eligibleDisjointBatches: eligibleDisjoint,
            blockedBatches: blocked,
            blockedNoteIDs: blockedNoteIDs
        )
    }

    private func deterministicQueueOrder(
        _ lhs: SyncConvergenceQueuedBatch,
        _ rhs: SyncConvergenceQueuedBatch
    ) -> Bool {
        if lhs.queuePosition != rhs.queuePosition { return lhs.queuePosition < rhs.queuePosition }
        return lhs.batch.id.uuidString < rhs.batch.id.uuidString
    }
}

private struct SyncOperationReplayEngine {
    func planMatchingBase(
        _ change: SyncBatchChange,
        eligibility: SyncBatchAnchorlessReplayEligibility,
        identity: OperationIdentityPayload,
        current: SyncConvergenceProjectedNote,
        batchID: UUID
    ) -> BodyPlanningResult {
        replaySingle(
            change,
            identity: identity,
            body: current.body,
            noteID: current.noteID,
            mode: .matchingCurrentBase(eligibility)
        ).map { replay in
            let initialHash = SyncBatchContentHash.sha256Hex(for: current.body)
            let finalHash = replay.resultEvidence.postHash ?? SyncBatchContentHash.sha256Hex(for: replay.finalBody)
            let operation = replay.operation
            let evidence = SyncConvergenceResultEvidence(
                batchID: batchID,
                noteID: current.noteID,
                kind: .body,
                preHash: initialHash,
                postHash: finalHash,
                canonicalReplayKey: identity.canonicalReplayKey
            )
            return PlannedBodyResult(
                effect: .matchingBaseIncremental(MatchingBaseBodyPlan(
                    noteID: current.noteID,
                    initialBody: current.body,
                    initialBodyHash: initialHash,
                    operations: [operation],
                    finalBody: replay.finalBody,
                    finalBodyHash: finalHash,
                    resultEvidence: evidence
                )),
                finalBody: replay.finalBody,
                operationIdentities: [identity],
                resultEvidence: evidence,
                retainedAdditions: [operation],
                snapshotAdditions: [],
                routing: .incremental
            )
        }
    }

    func planDeclaredChainStep(
        _ change: SyncBatchChange,
        identity: OperationIdentityPayload,
        current: SyncConvergenceProjectedNote,
        batchID: UUID
    ) -> BodyPlanningResult {
        replaySingle(change, identity: identity, body: current.body, noteID: current.noteID, mode: .reconstructingDeclaredChain).map { replay in
            let initialHash = SyncBatchContentHash.sha256Hex(for: current.body)
            let finalHash = replay.resultEvidence.postHash ?? SyncBatchContentHash.sha256Hex(for: replay.finalBody)
            let operation = replay.operation
            let evidence = SyncConvergenceResultEvidence(
                batchID: batchID,
                noteID: current.noteID,
                kind: .body,
                preHash: initialHash,
                postHash: finalHash,
                canonicalReplayKey: identity.canonicalReplayKey
            )
            return PlannedBodyResult(
                effect: .matchingBaseIncremental(MatchingBaseBodyPlan(
                    noteID: current.noteID,
                    initialBody: current.body,
                    initialBodyHash: initialHash,
                    operations: [operation],
                    finalBody: replay.finalBody,
                    finalBodyHash: finalHash,
                    resultEvidence: evidence
                )),
                finalBody: replay.finalBody,
                operationIdentities: [identity],
                resultEvidence: evidence,
                retainedAdditions: [operation],
                snapshotAdditions: [],
                routing: .incremental
            )
        }
    }

    func planReconstructed(
        operations: [SyncConvergenceBodyOperation],
        base: ReconstructedBase,
        projectedCurrent: SyncConvergenceProjectedNote,
        batchID: UUID,
        alreadyRetainedIdentityKeys: Set<String> = []
    ) -> BodyPlanningResult {
        var body = base.body
        var plannedOperations: [SyncConvergencePlannedBodyOperation] = []
        // Legacy-only compatibility for pre-migration anchorless conflict unions.
        // MYR-178 requires an exact historical base before this path is reachable,
        // and rewrite safety still validates the resulting whole-note merge. Anchored
        // V2 work is routed through SyncConvergenceAnchoredBatchPlanner instead; this
        // positional transform is never structural placement authority.
        //
        // Each legacy operation's offset was captured before concurrent edits from a
        // different device. Transforming against already-applied foreign legacy events
        // preserves the historical conflict-union behavior without extending it to
        // anchored operations.
        var appliedLegacyForeignEvents: [SyncConvergenceLegacyOffsetRebaseEvent] = []
        for operation in operations {
            let legacyRebasedChange = Self.legacyConflictRebasedChange(
                operation.change,
                for: operation.identity.originDeviceIDLowercase,
                against: appliedLegacyForeignEvents
            )
            switch replaySingle(
                legacyRebasedChange,
                identity: operation.identity,
                body: body,
                noteID: projectedCurrent.noteID,
                mode: .replayingConflictUnion
            ) {
            case .success(let replay):
                let utf16LengthDelta = replay.finalBody.utf16.count - body.utf16.count
                if utf16LengthDelta != 0 {
                    appliedLegacyForeignEvents.append(SyncConvergenceLegacyOffsetRebaseEvent(
                        originDeviceIDLowercase: operation.identity.originDeviceIDLowercase,
                        appliedOffset: Self.legacyBodyUTF16Offset(of: legacyRebasedChange),
                        utf16LengthDelta: utf16LengthDelta
                    ))
                }
                body = replay.finalBody
                plannedOperations.append(replay.operation)
            case .deferred(let reason):
                return .deferred(reason)
            case .failed(let failure):
                return .failed(failure)
            }
        }
        let finalHash = SyncBatchContentHash.sha256Hex(for: body)
        let currentHash = SyncBatchContentHash.sha256Hex(for: projectedCurrent.body)
        let evidence = SyncConvergenceResultEvidence(
            batchID: batchID,
            noteID: projectedCurrent.noteID,
            kind: .body,
            preHash: currentHash,
            postHash: finalHash,
            canonicalReplayKey: operations.last?.identity.canonicalReplayKey
        )
        let snapshot = SyncConvergenceSnapshotAddition(
            noteID: projectedCurrent.noteID,
            contentHash: finalHash,
            body: body,
            generation: base.generation + 1
        )
        let deleteEvidence = plannedOperations.compactMap { operation -> SyncConvergenceDeleteEvidence? in
            guard operation.kind == .delete,
                  let utf16Length = operation.utf16Length,
                  let expectedText = operation.expectedText else { return nil }
            return SyncConvergenceDeleteEvidence(
                operationIdentity: operation.operationIdentity,
                utf16Offset: operation.utf16Offset,
                utf16Length: utf16Length,
                expectedText: expectedText,
                baseContentHash: operation.baseContentHash,
                resultContentHash: operation.resultContentHash
            )
        }
        // An operation that's already durably retained (e.g. this device's own
        // local edit, persisted the moment it was captured, long before any
        // conflicting remote batch arrived) still needs to be replayed above to
        // compute the correct body — but it must not be re-proposed as a "new"
        // retained-operation addition. verifyHistory treats a pre-existing
        // .local-sourced row being re-emitted as an invariant violation and fails
        // the whole incorporation closed, even though this is an entirely
        // ordinary case (any local edit concurrent with an incoming conflicting
        // batch hits it). Only genuinely new operations need to be persisted here.
        let newRetainedOperations = plannedOperations.filter {
            !alreadyRetainedIdentityKeys.contains($0.operationIdentity.planIdentityKey)
        }
        let safetyResult = SyncConvergenceRewriteSafetyPolicy().validate(SyncConvergenceRewriteSafetyInput(
            noteID: projectedCurrent.noteID,
            sourceBatchID: batchID,
            priorBody: projectedCurrent.body,
            candidateBody: body,
            deleteEvidence: deleteEvidence,
            context: .plannerMerge
        ))
        guard case .safe(let safetyReceipt) = safetyResult else {
            return .failed(.unprovenTextLoss(noteID: projectedCurrent.noteID))
        }
        return .success(PlannedBodyResult(
            effect: .reconstructedConflict(ReconstructedConflictBodyPlan(
                noteID: projectedCurrent.noteID,
                reconstructedBaseBody: base.body,
                reconstructedBaseHash: base.contentHash,
                projectedPreMergeCurrentBody: projectedCurrent.body,
                projectedPreMergeCurrentHash: currentHash,
                orderedOperationIdentities: operations.map(\.identity),
                finalBody: body,
                finalBodyHash: finalHash,
                retainedOperationAdditions: newRetainedOperations,
                mergedOperations: plannedOperations,
                snapshotAdditions: [snapshot],
                resultEvidence: evidence,
                presentationRouting: .wholeNoteFallback,
                rewriteSafetyReceipt: safetyReceipt
            )),
            finalBody: body,
            operationIdentities: operations.map(\.identity),
            resultEvidence: evidence,
            retainedAdditions: newRetainedOperations,
            snapshotAdditions: [snapshot],
            routing: .wholeNoteFallback
        ))
    }

    private func replaySingle(
        _ change: SyncBatchChange,
        identity: OperationIdentityPayload,
        body: String,
        noteID: UUID,
        mode: SyncOperationReplayMode
    ) -> SingleReplayPlanningResult {
        if case .matchingCurrentBase(let eligibility) = mode {
            do {
                try SyncBatchAnchorlessCompatibilityEvaluator.validate(
                    eligibility: eligibility,
                    for: change,
                    authoritativeBody: body
                )
            } catch {
                return .failed(.invalidMergePlan(noteID: noteID))
            }
        }
        switch change {
        case .noteBodyTextInserted(let insert):
            if mode == .reconstructingDeclaredChain, let baseContentHash = insert.baseContentHash,
               baseContentHash != SyncBatchContentHash.sha256Hex(for: body) {
                return .failed(.corruptHistory(noteID: noteID))
            }
            guard !insert.text.isEmpty else {
                let hash = SyncBatchContentHash.sha256Hex(for: body)
                return .success(SingleReplayResult.noop(
                    noteID: noteID,
                    body: body,
                    hash: hash,
                    identity: identity,
                    kind: .insert,
                    offset: insert.utf16Offset,
                    text: insert.text,
                    baseContentHash: insert.baseContentHash,
                    resultContentHash: mode == .replayingConflictUnion ? nil : hash
                ))
            }
            let safeOffset = body.syncBatchSafeInsertionOffset(fallingForwardFrom: insert.utf16Offset)
            let finalBody = body.syncBatchInserting(insert.text, atUTF16Offset: safeOffset)
            let finalHash = SyncBatchContentHash.sha256Hex(for: finalBody)
            return .success(SingleReplayResult.single(
                noteID: noteID,
                initialBody: body,
                finalBody: finalBody,
                finalHash: finalHash,
                operation: SyncConvergencePlannedBodyOperation(
                    noteID: noteID,
                    kind: .insert,
                    utf16Offset: safeOffset,
                    utf16Length: nil,
                    text: insert.text,
                    expectedText: nil,
                    baseContentHash: insert.baseContentHash,
                    resultContentHash: mode == .replayingConflictUnion ? nil : finalHash,
                    operationIdentity: identity
                )
            ))
        case .noteBodyTextDeleted(let delete):
            if mode == .reconstructingDeclaredChain, let baseContentHash = delete.baseContentHash,
               baseContentHash != SyncBatchContentHash.sha256Hex(for: body) {
                return .failed(.corruptHistory(noteID: noteID))
            }
            guard delete.utf16Length > 0 else {
                let hash = SyncBatchContentHash.sha256Hex(for: body)
                return .success(SingleReplayResult.noop(
                    noteID: noteID,
                    body: body,
                    hash: hash,
                    identity: identity,
                    kind: .delete,
                    offset: delete.utf16Offset,
                    length: delete.utf16Length,
                    expectedText: delete.expectedText,
                    baseContentHash: delete.baseContentHash,
                    resultContentHash: mode == .replayingConflictUnion ? nil : hash
                ))
            }
            guard let range = body.syncBatchSafeUTF16Range(location: delete.utf16Offset, length: delete.utf16Length),
                  let swiftRange = Range(range, in: body) else {
                if mode == .reconstructingDeclaredChain {
                    return .failed(.corruptHistory(noteID: noteID))
                }
                let hash = SyncBatchContentHash.sha256Hex(for: body)
                return .success(SingleReplayResult.noop(
                    noteID: noteID,
                    body: body,
                    hash: hash,
                    identity: identity,
                    kind: .delete,
                    offset: delete.utf16Offset,
                    length: delete.utf16Length,
                    expectedText: delete.expectedText,
                    baseContentHash: delete.baseContentHash,
                    resultContentHash: mode == .replayingConflictUnion ? nil : hash
                ))
            }
            let actual = String(body[swiftRange])
            if let expectedText = delete.expectedText, expectedText != actual {
                if mode == .reconstructingDeclaredChain {
                    return .failed(.corruptHistory(noteID: noteID))
                }
                let hash = SyncBatchContentHash.sha256Hex(for: body)
                return .success(SingleReplayResult.noop(
                    noteID: noteID,
                    body: body,
                    hash: hash,
                    identity: identity,
                    kind: .delete,
                    offset: delete.utf16Offset,
                    length: delete.utf16Length,
                    expectedText: delete.expectedText,
                    baseContentHash: delete.baseContentHash,
                    resultContentHash: mode == .replayingConflictUnion ? nil : hash
                ))
            }
            var finalBody = body
            finalBody.removeSubrange(swiftRange)
            let finalHash = SyncBatchContentHash.sha256Hex(for: finalBody)
            return .success(SingleReplayResult.single(
                noteID: noteID,
                initialBody: body,
                finalBody: finalBody,
                finalHash: finalHash,
                operation: SyncConvergencePlannedBodyOperation(
                    noteID: noteID,
                    kind: .delete,
                    utf16Offset: delete.utf16Offset,
                    utf16Length: delete.utf16Length,
                    text: nil,
                    expectedText: delete.expectedText,
                    baseContentHash: delete.baseContentHash,
                    resultContentHash: mode == .replayingConflictUnion ? nil : finalHash,
                    operationIdentity: identity
                )
            ))
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyReconciled,
             .noteStructuralMarksChanged, .noteLifecycleChanged:
            return .failed(.invalidMergePlan(noteID: noteID))
        }
    }

    /// Legacy-only positional transform for a pre-migration anchorless conflict union
    /// after MYR-178 has proven the exact historical base. Anchored V2 operations never
    /// route through this helper and structural identity remains their sole authority.
    private static func legacyConflictRebasedChange(
        _ change: SyncBatchChange,
        for originDeviceIDLowercase: String,
        against appliedLegacyForeignEvents: [SyncConvergenceLegacyOffsetRebaseEvent]
    ) -> SyncBatchChange {
        switch change {
        case .noteBodyTextInserted(let insert):
            let rebased = legacyConflictRebasedOffset(
                insert.utf16Offset,
                excludingOriginDeviceIDLowercase: originDeviceIDLowercase,
                against: appliedLegacyForeignEvents
            )
            guard rebased != insert.utf16Offset else { return change }
            return .noteBodyTextInserted(SyncBatchNoteBodyTextInsertedChange(
                noteID: insert.noteID,
                utf16Offset: rebased,
                text: insert.text,
                modifiedAt: insert.modifiedAt,
                baseContentHash: insert.baseContentHash
            ))
        case .noteBodyTextDeleted(let delete):
            let rebased = legacyConflictRebasedOffset(
                delete.utf16Offset,
                excludingOriginDeviceIDLowercase: originDeviceIDLowercase,
                against: appliedLegacyForeignEvents
            )
            guard rebased != delete.utf16Offset else { return change }
            return .noteBodyTextDeleted(SyncBatchNoteBodyTextDeletedChange(
                noteID: delete.noteID,
                utf16Offset: rebased,
                utf16Length: delete.utf16Length,
                expectedText: delete.expectedText,
                modifiedAt: delete.modifiedAt,
                baseContentHash: delete.baseContentHash
            ))
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyReconciled,
             .noteStructuralMarksChanged, .noteLifecycleChanged:
            return change
        }
    }

    private static func legacyBodyUTF16Offset(of change: SyncBatchChange) -> Int {
        switch change {
        case .noteBodyTextInserted(let insert):
            insert.utf16Offset
        case .noteBodyTextDeleted(let delete):
            delete.utf16Offset
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyReconciled,
             .noteStructuralMarksChanged, .noteLifecycleChanged:
            0
        }
    }

    private static func legacyConflictRebasedOffset(
        _ offset: Int,
        excludingOriginDeviceIDLowercase originDeviceIDLowercase: String,
        against appliedLegacyForeignEvents: [SyncConvergenceLegacyOffsetRebaseEvent]
    ) -> Int {
        var adjusted = offset
        for event in appliedLegacyForeignEvents where event.originDeviceIDLowercase != originDeviceIDLowercase {
            if event.utf16LengthDelta > 0 {
                if event.appliedOffset <= adjusted {
                    adjusted += event.utf16LengthDelta
                }
            } else {
                let deletedLength = -event.utf16LengthDelta
                let deletionEnd = event.appliedOffset + deletedLength
                if event.appliedOffset >= adjusted {
                    continue
                } else if deletionEnd <= adjusted {
                    adjusted -= deletedLength
                } else {
                    adjusted = event.appliedOffset
                }
            }
        }
        return max(0, adjusted)
    }
}

private struct SyncConvergenceLegacyOffsetRebaseEvent {
    let originDeviceIDLowercase: String
    let appliedOffset: Int
    let utf16LengthDelta: Int
}

private enum SyncOperationReplayMode: Equatable {
    case matchingCurrentBase(SyncBatchAnchorlessReplayEligibility)
    case reconstructingDeclaredChain
    case replayingConflictUnion
}

private struct SyncBaseReconstructor {
    func reconstruct(
        noteID: UUID,
        requiredBaseHash: String,
        snapshots: [SyncConvergenceRetainedSnapshot],
        retainedOperations: [SyncConvergenceRetainedOperation]
    ) -> SyncBaseReconstructionResult {
        let noteSnapshots = snapshots.filter { $0.noteID == noteID }
        if let exact = noteSnapshots.first(where: { $0.contentHash == requiredBaseHash }) {
            return .exactSnapshot(ReconstructedBase(
                body: exact.body,
                contentHash: exact.contentHash,
                generation: exact.generation,
                consumedOperationIdentityKeys: []
            ))
        }

        let chainResult = sortRetainedOperations(retainedOperations
            .filter { $0.noteID == noteID }
        )
        let chain: [SyncConvergenceRetainedOperation]
        switch chainResult {
        case .success(let sorted):
            chain = sorted
        case .failure(let failure):
            return .failed(failure)
        }

        let replayEngine = SyncOperationReplayEngine()
        let candidates = noteSnapshots.sorted { $0.generation > $1.generation }
        for snapshot in candidates {
            switch searchChain(
                snapshotBody: snapshot.body,
                snapshotGeneration: snapshot.generation,
                chain: chain,
                requiredBaseHash: requiredBaseHash,
                noteID: noteID,
                replayEngine: replayEngine
            ) {
            case .found(let base):
                return .reconstructed(base)
            case .corrupt(let failure):
                return .failed(failure)
            case .notFound:
                continue
            }
        }
        return .unavailable
    }

    private enum ChainSearchResult {
        case found(ReconstructedBase)
        case corrupt(SyncConvergenceTransactionFailure)
        case notFound
    }

    // Bounded, target-directed, iterative reconstruction search.
    //
    // States are distinct reconstructed body hashes, each expanded at most once with
    // a deterministic predecessor, so duplicate-result operations and insert/delete
    // cycles can never re-explore a body. Because any successor that repeats an
    // already-visited body hash is pruned, no operation can usefully apply twice on
    // any explored path, which removes per-path consumed-set state entirely. Total
    // work is polynomial: at most `maxExpandedStates` expansions, each against the
    // base-hash-indexed claiming operations for the current body plus the nil-base
    // candidate list. Exceeding the cap returns .notFound, which defers the batch as
    // unreconstructable — the fail-safe outcome; the search never guesses.
    private static let maxExpandedStates = 4_096

    private func searchChain(
        snapshotBody: String,
        snapshotGeneration: Int,
        chain: [SyncConvergenceRetainedOperation],
        requiredBaseHash: String,
        noteID: UUID,
        replayEngine: SyncOperationReplayEngine
    ) -> ChainSearchResult {
        struct SearchState {
            let body: String
            let bodyHash: String
            let generation: Int
            let parentIndex: Int?
            let consumedKey: String?
        }

        var claimingByBaseHash: [String: [SyncConvergenceRetainedOperation]] = [:]
        var nilBaseCandidates: [SyncConvergenceRetainedOperation] = []
        for retained in chain {
            if let base = retained.baseContentHash {
                claimingByBaseHash[base, default: []].append(retained)
            } else if retained.resultContentHash != nil {
                // A nil-base legacy step makes no claim about position; it joins the
                // chain only when strict replay proves its declared result.
                nilBaseCandidates.append(retained)
            }
            // Neither base nor result evidence: never guessed into a chain.
        }

        var states = [SearchState(
            body: snapshotBody,
            bodyHash: SyncBatchContentHash.sha256Hex(for: snapshotBody),
            generation: snapshotGeneration,
            parentIndex: nil,
            consumedKey: nil
        )]
        var visitedBodyHashes: Set<String> = [states[0].bodyHash]
        var index = 0
        while index < states.count, index < Self.maxExpandedStates {
            let state = states[index]
            let claiming = claimingByBaseHash[state.bodyHash] ?? []
            for retained in claiming + nilBaseCandidates {
                let claimsCurrentPosition = retained.baseContentHash != nil
                let identity = OperationIdentityPayload(
                    batchID: retained.batchID,
                    originDeviceID: retained.originDeviceID,
                    operationIndex: retained.operationIndex,
                    operationKind: retained.operationKind.rawValue,
                    canonicalReplayKey: retained.canonicalReplayKey
                )
                switch replayEngine.planDeclaredChainStep(
                    retained.syncBatchChange,
                    identity: identity,
                    current: SyncConvergenceProjectedNote(
                        noteID: noteID,
                        folderID: nil,
                        title: "",
                        body: state.body,
                        createdAt: .distantPast,
                        modifiedAt: retained.canonicalReplayKey.modifiedAt
                    ),
                    batchID: retained.batchID
                ) {
                case .success(let result):
                    let finalHash = SyncBatchContentHash.sha256Hex(for: result.finalBody)
                    if let expected = retained.resultContentHash, expected != finalHash {
                        if claimsCurrentPosition {
                            // The operation claimed this exact body and contradicted
                            // its own declared result: present-but-contradictory.
                            return .corrupt(.corruptHistory(noteID: noteID))
                        }
                        // A nil-base step whose result does not match does not extend
                        // this chain; it may belong to another branch.
                        continue
                    }
                    if finalHash == requiredBaseHash {
                        var consumed: Set<String> = [retained.identityKey]
                        var cursor: Int? = index
                        while let current = cursor {
                            if let key = states[current].consumedKey {
                                consumed.insert(key)
                            }
                            cursor = states[current].parentIndex
                        }
                        return .found(ReconstructedBase(
                            body: result.finalBody,
                            contentHash: requiredBaseHash,
                            generation: state.generation + 1,
                            consumedOperationIdentityKeys: consumed
                        ))
                    }
                    guard visitedBodyHashes.insert(finalHash).inserted else {
                        continue
                    }
                    states.append(SearchState(
                        body: result.finalBody,
                        bodyHash: finalHash,
                        generation: state.generation + 1,
                        parentIndex: index,
                        consumedKey: retained.identityKey
                    ))
                case .deferred:
                    continue
                case .failed(let failure):
                    if claimsCurrentPosition {
                        return .corrupt(failure)
                    }
                    // A nil-base step that cannot replay from this body does not
                    // extend this chain; it may belong to another branch.
                    continue
                }
            }
            index += 1
        }
        return .notFound
    }

    private func sortRetainedOperations(
        _ operations: [SyncConvergenceRetainedOperation]
    ) -> RetainedOperationSortResult {
        do {
            let validated = try operations.map { operation in
                (operation, try ValidatedCanonicalReplayKey(operation.canonicalReplayKey))
            }
            return .success(validated.sorted { $0.1 < $1.1 }.map(\.0))
        } catch {
            return .failure(.corruptHistory(noteID: operations.first?.noteID))
        }
    }
}

private enum RetainedOperationSortResult {
    case success([SyncConvergenceRetainedOperation])
    case failure(SyncConvergenceTransactionFailure)
}

enum SyncBaseReconstructionResult: Equatable {
    case exactSnapshot(ReconstructedBase)
    case reconstructed(ReconstructedBase)
    case unavailable
    case failed(SyncConvergenceTransactionFailure)
}

struct ReconstructedBase: Equatable {
    let body: String
    let contentHash: String
    let generation: Int
    let consumedOperationIdentityKeys: Set<String>
}

private struct SyncOperationUnionBuilder {
    func build(
        retained: [SyncConvergenceRetainedOperation],
        current: [SyncConvergenceBodyOperation],
        noteID: UUID,
        excludingIdentityKeys excludedIdentityKeys: Set<String> = []
    ) -> OperationUnionResult {
        var operations: [String: SyncConvergenceBodyOperation] = [:]
        for retainedOperation in retained where retainedOperation.noteID == noteID {
            guard !excludedIdentityKeys.contains(retainedOperation.identityKey) else { continue }
            let operation = SyncConvergenceBodyOperation(retained: retainedOperation)
            let key = operation.identityKey
            if let existing = operations[key], existing != operation {
                return .failure(.inconsistentIncorporationState(noteID: noteID))
            }
            operations[key] = operation
        }
        for operation in current {
            guard !excludedIdentityKeys.contains(operation.identityKey) else { continue }
            let key = operation.identityKey
            if let existing = operations[key] {
                // A current operation re-presenting a retained identity is idempotent when
                // the transport evidence matches; only contradictory evidence fails closed.
                // Keep the retained entry, which carries the richer result-hash evidence.
                guard existing.isEquivalentEvidence(to: operation) else {
                    return .failure(.inconsistentIncorporationState(noteID: noteID))
                }
                continue
            }
            operations[key] = operation
        }
        do {
            let validated = try operations.values.map { operation in
                (operation, try ValidatedCanonicalReplayKey(operation.identity.canonicalReplayKey))
            }
            return .success(validated.sorted { $0.1 < $1.1 }.map(\.0))
        } catch {
            return .failure(.corruptHistory(noteID: noteID))
        }
    }
}

private enum OperationUnionResult {
    case success([SyncConvergenceBodyOperation])
    case failure(SyncConvergenceTransactionFailure)
}

private struct SyncTitleWinnerPlanner {
    func plan(
        noteID: UUID,
        priorTitle: String,
        persistedWinners: [SyncConvergenceTitleWinnerProjection],
        candidateTitle: String,
        candidateIdentity: OperationIdentityPayload
    ) -> TitlePlanningResult {
        let persistedWinner: SyncConvergenceTitleWinnerProjection?
        switch validateSingleAuthority(persistedWinners, noteID: noteID) {
        case .success(let winner):
            persistedWinner = winner
        case .failure(let failure):
            return .failure(failure)
        }

        if let persistedWinner,
           persistedWinner.operationIdentity == candidateIdentity,
           persistedWinner.title != candidateTitle {
            return .failure(.inconsistentIncorporationState(noteID: noteID))
        }

        let verdict: SyncConvergenceTitleVerdict
        let resultingTitle: String
        let resultingWinningKey: CanonicalReplayKeyPayload
        if let persistedWinner {
            do {
                let priorKey = try ValidatedCanonicalReplayKey(persistedWinner.canonicalReplayKey)
                let candidateKey = try ValidatedCanonicalReplayKey(candidateIdentity.canonicalReplayKey)
                if persistedWinner.operationIdentity == candidateIdentity {
                    verdict = .idempotent
                    resultingTitle = persistedWinner.title
                    resultingWinningKey = persistedWinner.canonicalReplayKey
                } else if candidateKey < priorKey {
                    verdict = .ignoreOlder
                    resultingTitle = persistedWinner.title
                    resultingWinningKey = persistedWinner.canonicalReplayKey
                } else {
                    verdict = .apply
                    resultingTitle = candidateTitle
                    resultingWinningKey = candidateIdentity.canonicalReplayKey
                }
            } catch {
                return .failure(.corruptHistory(noteID: noteID))
            }
        } else {
            verdict = .apply
            resultingTitle = candidateTitle
            resultingWinningKey = candidateIdentity.canonicalReplayKey
        }

        return .success(SyncConvergenceTitleEffect(
            priorTitle: priorTitle,
            priorWinningKey: persistedWinner?.canonicalReplayKey,
            candidateTitle: candidateTitle,
            candidateOperationIdentity: candidateIdentity,
            candidateCanonicalKey: candidateIdentity.canonicalReplayKey,
            verdict: verdict,
            resultingTitle: resultingTitle,
            resultingWinningKey: resultingWinningKey,
            resultEvidence: SyncConvergenceResultEvidence(
                batchID: UUID(uuidString: candidateIdentity.batchIDLowercase) ?? noteID,
                noteID: noteID,
                kind: .title,
                preHash: nil,
                postHash: nil,
                canonicalReplayKey: resultingWinningKey
            )
        ))
    }

    private func validateSingleAuthority(
        _ winners: [SyncConvergenceTitleWinnerProjection],
        noteID: UUID
    ) -> TitleAuthorityResult {
        guard let first = winners.first else {
            return .success(nil)
        }
        for winner in winners.dropFirst() where winner != first {
            return .failure(.inconsistentIncorporationState(noteID: noteID))
        }
        return .success(first)
    }
}

private enum TitlePlanningResult {
    case success(SyncConvergenceTitleEffect)
    case failure(SyncConvergenceTransactionFailure)
}

private enum TitleAuthorityResult {
    case success(SyncConvergenceTitleWinnerProjection?)
    case failure(SyncConvergenceTransactionFailure)
}

private struct SyncConvergenceHistoryPolicy {
    private enum Limits {
        static let softSnapshots = 8
        static let hardSnapshots = 12
        static let softRetainedOperations = 512
        static let hardRetainedOperations = 768
        static let softSnapshotBytes = 1_048_576
        static let hardSnapshotBytes = 1_572_864
        static let softOperationBytes = 1_048_576
        static let hardOperationBytes = 1_572_864
        static let softFullEvidenceBytes = 262_144
        static let hardFullEvidenceBytes = 524_288
        static let softEvidenceBytes = 65_536
        static let hardEvidenceBytes = 131_072
        static let softCompletedEpisodes = 3
        static let hardCompletedEpisodes = 5
        static let activeEpisodes = 1
    }

    func plan(
        affectedNoteIDs: Set<UUID>,
        currentStates: [SyncConvergenceHistoryAccountingProjection],
        retainedOperationAdditions: [SyncConvergencePlannedBodyOperation],
        snapshotAdditions: [SyncConvergenceSnapshotAddition],
        fullIncorporationEvidenceBytes: Int,
        permitsSoftPressureEvidenceGrowth: Bool = false
    ) -> HistoryPlanningResult {
        var pressureNotes: Set<UUID> = []
        for noteID in affectedNoteIDs {
            let current = currentStates.first { $0.noteID == noteID } ?? .empty(noteID: noteID)
            let addedSnapshots = snapshotAdditions.filter { $0.noteID == noteID }
            let addedOperations = retainedOperationAdditions.filter { $0.noteID == noteID }
            let projectedSnapshotCount = current.snapshotCount + addedSnapshots.count
            let projectedOperationCount = current.retainedOperationCount + addedOperations.count
            let projectedSnapshotBytes = current.snapshotBytes + addedSnapshots.reduce(0) { $0 + $1.body.utf8.count }
            let addedOperationBytes: Int
            do {
                addedOperationBytes = try addedOperations.reduce(0) { try $0 + $1.canonicalEncodedByteCount() }
            } catch {
                // Capacity enforcement must fail closed: an unencodable payload can
                // never be charged as zero bytes.
                return .failed(.invalidMergePlan(noteID: noteID))
            }
            let projectedOperationBytes = current.retainedOperationBytes + addedOperationBytes
            let projectedProvenanceBytes = current.explicitDeleteProvenanceBytes
            let projectedFullEvidenceBytes = current.fullIncorporationEvidenceBytes + fullIncorporationEvidenceBytes
            let addsBoundedEvidence = !addedSnapshots.isEmpty ||
                !addedOperations.isEmpty ||
                (fullIncorporationEvidenceBytes > 0 && !permitsSoftPressureEvidenceGrowth)

            if projectedSnapshotCount > Limits.hardSnapshots ||
                projectedOperationCount > Limits.hardRetainedOperations ||
                current.explicitDeleteProvenanceCount > Limits.hardRetainedOperations ||
                projectedSnapshotBytes > Limits.hardSnapshotBytes ||
                projectedOperationBytes > Limits.hardOperationBytes ||
                projectedProvenanceBytes > Limits.hardOperationBytes ||
                projectedFullEvidenceBytes > Limits.hardFullEvidenceBytes ||
                current.diagnosticEvidenceBytes > Limits.hardEvidenceBytes ||
                current.cleanupEvidenceBytes > Limits.hardEvidenceBytes ||
                current.reconciliationEvidenceBytes > Limits.hardEvidenceBytes ||
                current.completedReconciliationEpisodeCount > Limits.hardCompletedEpisodes ||
                current.activeReconciliationEpisodeCount > Limits.activeEpisodes {
                return .deferred(.historyPressure(noteID: noteID, blockingBatchID: nil))
            }

            if projectedSnapshotCount > Limits.softSnapshots ||
                projectedOperationCount > Limits.softRetainedOperations ||
                current.explicitDeleteProvenanceCount > Limits.softRetainedOperations ||
                projectedSnapshotBytes > Limits.softSnapshotBytes ||
                projectedOperationBytes > Limits.softOperationBytes ||
                projectedProvenanceBytes > Limits.softOperationBytes ||
                projectedFullEvidenceBytes > Limits.softFullEvidenceBytes ||
                current.diagnosticEvidenceBytes > Limits.softEvidenceBytes ||
                current.cleanupEvidenceBytes > Limits.softEvidenceBytes ||
                current.reconciliationEvidenceBytes > Limits.softEvidenceBytes ||
                current.completedReconciliationEpisodeCount > Limits.softCompletedEpisodes {
                pressureNotes.insert(noteID)
                if addsBoundedEvidence {
                    return .deferred(.historyPressure(noteID: noteID, blockingBatchID: nil))
                }
            }
        }

        return .success(SyncConvergenceHistoryPlan(
            retainedOperationAdditions: retainedOperationAdditions,
            snapshotAdditions: snapshotAdditions,
            pressureNotes: pressureNotes
        ))
    }
}

struct SyncConvergencePlanValidator {
    func validate(
        _ plan: SyncConvergenceBatchPlan,
        input: SyncConvergencePlanningInput,
        queueSelection: SyncConvergenceQueueSelection,
        projectedFullIncorporationEvidenceBytes: Int
    ) -> SyncConvergencePlanningOutcome? {
        guard !plan.batchID.uuidString.isEmpty,
              !plan.originDeviceID.uuidString.isEmpty,
              plan.batchID == input.incomingBatch.id,
              plan.originDeviceID == input.incomingBatch.originDeviceID,
              plan.canonicalPayloadDigest.count == 64,
              plan.canonicalPayloadDigest.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              plan.canonicalPayloadDigestFormatVersion == SyncConvergenceCanonicalBatchDigest.supportedFormatVersion else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        let recomputedDigest: String
        do {
            recomputedDigest = try SyncConvergenceCanonicalBatchDigest.digest(
                for: input.incomingBatch,
                formatVersion: plan.canonicalPayloadDigestFormatVersion
            )
        } catch {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        guard recomputedDigest == plan.canonicalPayloadDigest else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }

        let sourceAffectedNoteIDs = Set(input.incomingBatch.changes.map(\.noteID))
        let plannedNoteIDs = Set(plan.affectedNotePlans.map(\.noteID))
        guard plannedNoteIDs == sourceAffectedNoteIDs else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        guard queueSelection.blockedBatches.allSatisfy({
            !$0.batch.affectedNoteIDs.isDisjoint(with: queueSelection.blockedNoteIDs)
        }) else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }

        var seenIdentities: Set<String> = []
        var presentIncomingIndexes: Set<Int> = []
        let blockedBatchIDsLowercase = Set(queueSelection.blockedBatches.map { $0.batch.id.uuidString.lowercased() })
        for identity in plan.incorporationEvidence.operationIdentities {
            do {
                try identity.validate()
                _ = try ValidatedCanonicalReplayKey(identity.canonicalReplayKey)
            } catch {
                return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
            }
            let key = "\(identity.batchIDLowercase)|\(identity.operationIndex)"
            guard !seenIdentities.contains(key) else {
                return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
            }
            // A blocked queued successor must never contribute evidence to this plan.
            guard !blockedBatchIDsLowercase.contains(identity.batchIDLowercase) else {
                return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
            }
            if UUID(uuidString: identity.batchIDLowercase) == input.incomingBatch.id {
                guard input.incomingBatch.changes.indices.contains(identity.operationIndex),
                      input.incomingBatch.changes[identity.operationIndex].operationKind == identity.operationKind else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
                }
                presentIncomingIndexes.insert(identity.operationIndex)
            }
            seenIdentities.insert(key)
        }
        // Every source operation must be represented exactly once; a dropped incoming
        // operation is an invalid plan even when its note remains represented.
        guard presentIncomingIndexes == Set(input.incomingBatch.changes.indices) else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }

        var resultEvidenceKeys: Set<String> = []
        for evidence in plan.incorporationEvidence.resultEvidence {
            let key = "\(evidence.batchID.uuidString.lowercased())|\(evidence.noteID.uuidString.lowercased())|\(evidence.kind.rawValue)"
            guard !resultEvidenceKeys.contains(key) else {
                return .failedBeforeCommit(.invalidMergePlan(noteID: evidence.noteID))
            }
            resultEvidenceKeys.insert(key)
            if let canonicalReplayKey = evidence.canonicalReplayKey {
                do {
                    _ = try ValidatedCanonicalReplayKey(canonicalReplayKey)
                } catch {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: evidence.noteID))
                }
            }
        }

        let plannedIdentityKeys = seenIdentities
        var expectedRetainedAdditions: [SyncConvergencePlannedBodyOperation] = []
        var expectedSnapshotAdditions: [SyncConvergenceSnapshotAddition] = []
        var expectedResultEvidence: [SyncConvergenceResultEvidence] = []
        for notePlan in plan.affectedNotePlans {
            guard notePlan.creationEffect != nil
                    || notePlan.bodyEffect != nil
                    || notePlan.structuralMarkEffect != nil
                    || notePlan.titleEffect != nil
                    || notePlan.lifecycleEffect != nil else {
                return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
            }
            let routing = plan.presentationPlan.noteRoutings[notePlan.noteID]
            if let creationEffect = notePlan.creationEffect {
                guard creationEffect.noteID == notePlan.noteID,
                      creationEffect.resultEvidence.kind == .creation,
                      creationEffect.resultEvidence.noteID == notePlan.noteID,
                      creationEffect.resultEvidence.batchID == plan.batchID,
                      creationEffect.resultEvidence.preHash == nil,
                      creationEffect.resultEvidence.postHash == creationEffect.initialBodyHash else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                expectedResultEvidence.append(creationEffect.resultEvidence)
                // A same-batch `.create` has no persisted note before incorporation, so
                // any body effect in this same plan must build on the projected creation
                // body; an idempotent creation's prior batches may have moved the body
                // further via retained history, so this agreement check is `.create`-only.
                if creationEffect.verdict == .create {
                    switch notePlan.bodyEffect {
                    case .matchingBaseIncremental(let bodyPlan):
                        guard bodyPlan.initialBodyHash == creationEffect.initialBodyHash else {
                            return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                        }
                    case .anchoredStructural(let bodyPlan):
                        guard SyncBatchContentHash.sha256Hex(for: bodyPlan.expectedSnapshot.body) == creationEffect.initialBodyHash else {
                            return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                        }
                    case .reconstructedConflict, .compatibilityNoopMissingNote, nil:
                        break
                    }
                }
            }
            // A delete that actually applies always wins presentation routing (see the planner's
            // lifecycle-routing assignment above), even over a body effect that would otherwise
            // require .incremental/.wholeNoteFallback — the note is going away, so the editor must
            // close rather than receive more content for it.
            let lifecycleAppliesDelete = notePlan.lifecycleEffect?.verdict == .apply
                && notePlan.lifecycleEffect?.deletedAt != nil
            switch notePlan.bodyEffect {
            case .matchingBaseIncremental(let bodyPlan):
                guard bodyPlan.noteID == notePlan.noteID,
                      bodyPlan.initialBodyHash == SyncBatchContentHash.sha256Hex(for: bodyPlan.initialBody),
                      bodyPlan.finalBodyHash == SyncBatchContentHash.sha256Hex(for: bodyPlan.finalBody),
                      bodyPlan.resultEvidence.kind == .body,
                      bodyPlan.resultEvidence.noteID == notePlan.noteID,
                      bodyPlan.resultEvidence.batchID == plan.batchID,
                      bodyPlan.resultEvidence.preHash == bodyPlan.initialBodyHash,
                      bodyPlan.resultEvidence.postHash == bodyPlan.finalBodyHash,
                      routing == (bodyPlan.operations.isEmpty ? SyncConvergencePresentationRouting.none : .incremental)
                          || (lifecycleAppliesDelete && routing == .noteRemoved),
                      bodyPlan.operations.allSatisfy({ $0.noteID == notePlan.noteID }),
                      bodyPlan.operations.allSatisfy({ plannedIdentityKeys.contains($0.operationIdentity.planIdentityKey) }) else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                expectedRetainedAdditions.append(contentsOf: bodyPlan.operations)
                expectedResultEvidence.append(bodyPlan.resultEvidence)
            case .reconstructedConflict(let bodyPlan):
                guard bodyPlan.noteID == notePlan.noteID,
                      bodyPlan.reconstructedBaseHash == SyncBatchContentHash.sha256Hex(for: bodyPlan.reconstructedBaseBody),
                      bodyPlan.projectedPreMergeCurrentHash == SyncBatchContentHash.sha256Hex(for: bodyPlan.projectedPreMergeCurrentBody),
                      bodyPlan.finalBodyHash == SyncBatchContentHash.sha256Hex(for: bodyPlan.finalBody),
                      bodyPlan.presentationRouting == .wholeNoteFallback,
                      bodyPlan.resultEvidence.kind == .body,
                      bodyPlan.resultEvidence.noteID == notePlan.noteID,
                      bodyPlan.resultEvidence.batchID == plan.batchID,
                      bodyPlan.resultEvidence.preHash == bodyPlan.projectedPreMergeCurrentHash,
                      bodyPlan.resultEvidence.postHash == bodyPlan.finalBodyHash,
                      routing == .wholeNoteFallback || (lifecycleAppliesDelete && routing == .noteRemoved) else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                guard bodyPlan.retainedOperationAdditions.allSatisfy({ $0.noteID == notePlan.noteID }) else {
                    return .failedBeforeCommit(.unprovenTextLoss(noteID: notePlan.noteID))
                }
                // The deterministic union order is load-bearing: ordered identities
                // must be strictly ascending under the one canonical comparator.
                do {
                    let orderedKeys = try bodyPlan.orderedOperationIdentities.map {
                        try ValidatedCanonicalReplayKey($0.canonicalReplayKey)
                    }
                    guard zip(orderedKeys, orderedKeys.dropFirst()).allSatisfy({ $0 < $1 }) else {
                        return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                    }
                } catch {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                expectedRetainedAdditions.append(contentsOf: bodyPlan.retainedOperationAdditions)
                expectedSnapshotAdditions.append(contentsOf: bodyPlan.snapshotAdditions)
                expectedResultEvidence.append(bodyPlan.resultEvidence)
            case .anchoredStructural(let bodyPlan):
                let expectedPreHash = SyncBatchContentHash.sha256Hex(for: bodyPlan.expectedSnapshot.body)
                let expectedPostHash = SyncBatchContentHash.sha256Hex(for: bodyPlan.finalBody)
                let expectedRouting: SyncConvergencePresentationRouting =
                    bodyPlan.finalBody == bodyPlan.expectedSnapshot.body ? .none : .structuralRefresh
                guard bodyPlan.noteID == notePlan.noteID,
                      bodyPlan.expectedSnapshot.noteID == notePlan.noteID,
                      bodyPlan.expectedSnapshot.state.visibleText == bodyPlan.expectedSnapshot.body,
                      bodyPlan.finalState.visibleText == bodyPlan.finalBody,
                      bodyPlan.resultEvidence.kind == .body,
                      bodyPlan.resultEvidence.noteID == notePlan.noteID,
                      bodyPlan.resultEvidence.batchID == plan.batchID,
                      bodyPlan.resultEvidence.preHash == expectedPreHash,
                      bodyPlan.resultEvidence.postHash == expectedPostHash,
                      routing == expectedRouting || (lifecycleAppliesDelete && routing == .noteRemoved),
                      !bodyPlan.operationIdentities.isEmpty,
                      bodyPlan.operationIdentities.allSatisfy({ plannedIdentityKeys.contains($0.planIdentityKey) }) else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                if bodyPlan.didChangeApplicationState {
                    guard bodyPlan.reviewedNoApplicationChangeReason == nil,
                          bodyPlan.finalState != bodyPlan.expectedSnapshot.state else {
                        return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                    }
                } else {
                    guard bodyPlan.finalState == bodyPlan.expectedSnapshot.state,
                          bodyPlan.reviewedNoApplicationChangeReason != nil else {
                        return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                    }
                }
                expectedResultEvidence.append(bodyPlan.resultEvidence)
            case .compatibilityNoopMissingNote(let bodyPlan):
                guard bodyPlan.noteID == notePlan.noteID,
                      bodyPlan.resultEvidence.kind == .body,
                      bodyPlan.resultEvidence.noteID == notePlan.noteID,
                      bodyPlan.resultEvidence.batchID == plan.batchID,
                      bodyPlan.resultEvidence.preHash == nil,
                      bodyPlan.resultEvidence.postHash == nil,
                      routing == SyncConvergencePresentationRouting.none else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                expectedResultEvidence.append(bodyPlan.resultEvidence)
            case nil:
                guard routing == nil || (
                    (routing == SyncConvergencePresentationRouting.none
                        || routing == .noteRemoved
                        || routing == .structuralRefresh) &&
                    (notePlan.structuralMarkEffect != nil
                        || notePlan.titleEffect != nil
                        || notePlan.creationEffect != nil
                        || notePlan.lifecycleEffect != nil)
                ) else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
            }

            if let markEffect = notePlan.structuralMarkEffect {
                // V3 delivery partitioning makes mark work its own immutable
                // obligation; a valid mark plan therefore cannot smuggle another
                // mutation class under the same delivery/ACK identity.
                guard notePlan.creationEffect == nil,
                      notePlan.bodyEffect == nil,
                      notePlan.titleEffect == nil,
                      notePlan.lifecycleEffect == nil,
                      markEffect.noteID == notePlan.noteID,
                      markEffect.expectedSnapshot.noteID == notePlan.noteID,
                      markEffect.expectedSnapshot.state.visibleText
                        == markEffect.expectedSnapshot.body,
                      !markEffect.operationIdentities.isEmpty,
                      markEffect.operationIdentities.allSatisfy({
                          plannedIdentityKeys.contains($0.planIdentityKey)
                      }),
                      markEffect.resultEvidence.kind == .structuralMarks,
                      markEffect.resultEvidence.noteID == notePlan.noteID,
                      markEffect.resultEvidence.batchID == plan.batchID,
                      markEffect.resultEvidence.preHash == markEffect.preMarkDigest,
                      markEffect.resultEvidence.postHash == markEffect.postMarkDigest,
                      markEffect.resultEvidence.canonicalReplayKey
                        == markEffect.operationIdentities.last?.canonicalReplayKey,
                      routing == (
                          markEffect.didChangeApplicationState
                              ? SyncConvergencePresentationRouting.structuralRefresh
                              : SyncConvergencePresentationRouting.none
                      ) else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }

                let sourceMarkChanges = input.incomingBatch.changes.enumerated()
                    .compactMap { index, change
                        -> (index: Int, change: SyncBatchNoteStructuralMarksChangedChange)? in
                        guard change.noteID == notePlan.noteID,
                              case .noteStructuralMarksChanged(let marks) = change else {
                            return nil
                        }
                        return (index, marks)
                    }
                guard markEffect.operationIdentities.map(\.operationIndex)
                        == sourceMarkChanges.map(\.index),
                      markEffect.latestModifiedAt
                        == sourceMarkChanges.map { $0.change.modifiedAt }.max()
                else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }

                do {
                    let incoming = try SyncTextMarkState(
                        operations: sourceMarkChanges.flatMap { $0.change.operations }
                    )
                    let expectedFinal = try markEffect.expectedSnapshot.markState
                        .merging(with: incoming)
                    guard expectedFinal == markEffect.finalMarkState else {
                        return .failedBeforeCommit(
                            .invalidMergePlan(noteID: notePlan.noteID)
                        )
                    }
                    try markEffect.finalMarkState.validating(
                        against: markEffect.expectedSnapshot.state
                    )
                    let preDigest = try SyncConvergenceStructuralMarkDigest.digest(
                        markEffect.expectedSnapshot.markState,
                        sequence: markEffect.expectedSnapshot.state
                    )
                    let postDigest = try SyncConvergenceStructuralMarkDigest.digest(
                        markEffect.finalMarkState,
                        sequence: markEffect.expectedSnapshot.state
                    )
                    guard preDigest == markEffect.preMarkDigest,
                          postDigest == markEffect.postMarkDigest else {
                        return .failedBeforeCommit(
                            .invalidMergePlan(noteID: notePlan.noteID)
                        )
                    }
                } catch {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                expectedResultEvidence.append(markEffect.resultEvidence)
            }

            if let titleEffect = notePlan.titleEffect {
                do {
                    _ = try ValidatedCanonicalReplayKey(titleEffect.candidateCanonicalKey)
                    if let resultingWinningKey = titleEffect.resultingWinningKey {
                        _ = try ValidatedCanonicalReplayKey(resultingWinningKey)
                    }
                } catch {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                if titleEffect.verdict == .compatibilityNoopMissingNote,
                   titleEffect.resultingWinningKey != nil {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                if titleEffect.verdict == .ignoreOlder,
                   titleEffect.priorWinningKey == nil {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                guard titleEffect.resultEvidence.kind == .title,
                      titleEffect.resultEvidence.noteID == notePlan.noteID,
                      titleEffect.resultEvidence.batchID == plan.batchID,
                      titleEffect.resultEvidence.preHash == nil,
                      titleEffect.resultEvidence.postHash == nil else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                expectedResultEvidence.append(titleEffect.resultEvidence)
            }
            if let lifecycleEffect = notePlan.lifecycleEffect {
                guard lifecycleEffect.noteID == notePlan.noteID,
                      lifecycleEffect.resultEvidence.kind == .lifecycle,
                      lifecycleEffect.resultEvidence.noteID == notePlan.noteID,
                      lifecycleEffect.resultEvidence.batchID == plan.batchID,
                      lifecycleEffect.resultEvidence.preHash == lifecycleEffect.baseBodyHash,
                      lifecycleEffect.resultEvidence.postHash == lifecycleEffect.baseBodyHash,
                      plannedIdentityKeys.contains(lifecycleEffect.operationIdentity.planIdentityKey) else {
                    return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                }
                // When a body/title/creation effect is also present on this note, it already
                // claimed and independently validated the routing above; the lifecycle change
                // only owns routing when it's the sole effect on this note plan.
                let noteHasNoOtherEffect = notePlan.bodyEffect == nil
                    && notePlan.titleEffect == nil
                    && notePlan.creationEffect == nil
                if noteHasNoOtherEffect {
                    guard routing == (lifecycleEffect.verdict == .apply && lifecycleEffect.deletedAt != nil
                        ? SyncConvergencePresentationRouting.noteRemoved
                        : .none) else {
                        return .failedBeforeCommit(.invalidMergePlan(noteID: notePlan.noteID))
                    }
                }
                expectedResultEvidence.append(lifecycleEffect.resultEvidence)
            }
        }
        // Incorporation result-evidence rows must be exactly the rows owned by the
        // planned effects: no orphan, altered, or missing row may survive validation.
        let sortEvidence: (SyncConvergenceResultEvidence, SyncConvergenceResultEvidence) -> Bool = {
            ($0.noteID.uuidString, $0.kind.rawValue) < ($1.noteID.uuidString, $1.kind.rawValue)
        }
        guard plan.incorporationEvidence.resultEvidence.sorted(by: sortEvidence)
            == expectedResultEvidence.sorted(by: sortEvidence) else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        // History additions must be exactly the operations and snapshots the body
        // effects produced; a compatibility no-op contributes no note-state history.
        let sortByIdentity: (SyncConvergencePlannedBodyOperation, SyncConvergencePlannedBodyOperation) -> Bool = {
            $0.operationIdentity.planIdentityKey < $1.operationIdentity.planIdentityKey
        }
        guard plan.historyPlan.retainedOperationAdditions.sorted(by: sortByIdentity)
            == expectedRetainedAdditions.sorted(by: sortByIdentity) else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        let sortSnapshots: (SyncConvergenceSnapshotAddition, SyncConvergenceSnapshotAddition) -> Bool = {
            ($0.noteID.uuidString, $0.contentHash) < ($1.noteID.uuidString, $1.contentHash)
        }
        guard plan.historyPlan.snapshotAdditions.sorted(by: sortSnapshots)
            == expectedSnapshotAdditions.sorted(by: sortSnapshots) else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }

        // Independently recompute the projected incorporation evidence bytes from the
        // completed plan; an encoding failure or total mismatch fails closed.
        let recomputedEvidenceBytes: Int
        do {
            recomputedEvidenceBytes = try SyncConvergenceProjectedIncorporationEvidence(
                batch: input.incomingBatch,
                affectedNoteIDs: plannedNoteIDs,
                operationIdentities: plan.incorporationEvidence.operationIdentities,
                resultEvidence: plan.incorporationEvidence.resultEvidence
            ).canonicalEncodedByteCount()
        } catch {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        guard recomputedEvidenceBytes == projectedFullIncorporationEvidenceBytes else {
            return .failedBeforeCommit(.invalidMergePlan(noteID: nil))
        }
        return nil
    }
}

extension OperationIdentityPayload {
    var planIdentityKey: String {
        "\(batchIDLowercase)|\(operationIndex)"
    }

    /// Identities that belong to the source batch must resolve note ownership from
    /// the source batch itself. A malformed plan must never be allowed to justify
    /// its own (possibly swapped) identity placement via plan-derived lookup.
    func noteID(from input: ValidatedSyncConvergenceIncorporationInput) -> UUID? {
        if batchIDLowercase == input.sourceBatchID.uuidString.lowercased() {
            guard input.sourceBatch.changes.indices.contains(operationIndex) else {
                return nil
            }
            return input.sourceBatch.changes[operationIndex].noteID
        }
        return canonicalReplayKey.noteIDFromKnownPlan(input.plan)
    }
}

private struct PartialNotePlan {
    let noteID: UUID
    var creationEffect: SyncConvergenceCreationEffect?
    var bodyEffect: SyncConvergenceBodyEffect?
    var structuralMarkEffect: SyncConvergenceStructuralMarkEffect?
    var titleEffect: SyncConvergenceTitleEffect?
    var lifecycleEffect: SyncConvergenceLifecycleEffect?

    func finalPlan() -> SyncConvergenceNotePlan {
        SyncConvergenceNotePlan(
            noteID: noteID,
            creationEffect: creationEffect,
            bodyEffect: bodyEffect,
            structuralMarkEffect: structuralMarkEffect,
            titleEffect: titleEffect,
            lifecycleEffect: lifecycleEffect
        )
    }
}

private enum StructuralMarkPlanningResult {
    case success(SyncConvergenceStructuralMarkEffect)
    case deferred(SyncConvergenceDeferredReason)
    case failed(SyncConvergenceTransactionFailure)
}

private enum BodyPlanningResult {
    case success(PlannedBodyResult)
    case deferred(SyncConvergenceDeferredReason)
    case failed(SyncConvergenceTransactionFailure)

    func map(_ transform: (PlannedBodyResult) -> PlannedBodyResult) -> BodyPlanningResult {
        switch self {
        case .success(let result):
            return .success(transform(result))
        case .deferred(let reason):
            return .deferred(reason)
        case .failed(let failure):
            return .failed(failure)
        }
    }
}

private enum SingleReplayPlanningResult {
    case success(SingleReplayResult)
    case deferred(SyncConvergenceDeferredReason)
    case failed(SyncConvergenceTransactionFailure)

    func map(_ transform: (SingleReplayResult) -> PlannedBodyResult) -> BodyPlanningResult {
        switch self {
        case .success(let result):
            return .success(transform(result))
        case .deferred(let reason):
            return .deferred(reason)
        case .failed(let failure):
            return .failed(failure)
        }
    }
}

private struct SingleReplayResult {
    let finalBody: String
    let operation: SyncConvergencePlannedBodyOperation
    let resultEvidence: SyncConvergenceResultEvidence

    static func single(
        noteID: UUID,
        initialBody: String,
        finalBody: String,
        finalHash: String,
        operation: SyncConvergencePlannedBodyOperation
    ) -> SingleReplayResult {
        let evidence = SyncConvergenceResultEvidence(
            batchID: UUID(uuidString: operation.operationIdentity.batchIDLowercase) ?? noteID,
            noteID: noteID,
            kind: .body,
            preHash: SyncBatchContentHash.sha256Hex(for: initialBody),
            postHash: finalHash,
            canonicalReplayKey: operation.operationIdentity.canonicalReplayKey
        )
        return SingleReplayResult(
            finalBody: finalBody,
            operation: operation,
            resultEvidence: evidence
        )
    }

    static func noop(
        noteID: UUID,
        body: String,
        hash: String,
        identity: OperationIdentityPayload,
        kind: SyncConvergencePlannedBodyOperation.Kind,
        offset: Int,
        length: Int? = nil,
        text: String? = nil,
        expectedText: String? = nil,
        baseContentHash: String?,
        resultContentHash: String?
    ) -> SingleReplayResult {
        let operation = SyncConvergencePlannedBodyOperation(
            noteID: noteID,
            kind: kind,
            utf16Offset: offset,
            utf16Length: length,
            text: text,
            expectedText: expectedText,
            baseContentHash: baseContentHash,
            resultContentHash: resultContentHash,
            operationIdentity: identity
        )
        return single(noteID: noteID, initialBody: body, finalBody: body, finalHash: hash, operation: operation)
    }
}

private struct PlannedBodyResult {
    let effect: SyncConvergenceBodyEffect
    let finalBody: String
    let operationIdentities: [OperationIdentityPayload]
    let resultEvidence: SyncConvergenceResultEvidence
    let retainedAdditions: [SyncConvergencePlannedBodyOperation]
    let snapshotAdditions: [SyncConvergenceSnapshotAddition]
    let routing: SyncConvergencePresentationRouting
}

private enum HistoryPlanningResult {
    case success(SyncConvergenceHistoryPlan)
    case deferred(SyncConvergenceDeferredReason)
    case failed(SyncConvergenceTransactionFailure)
}

private struct SyncConvergenceBodyOperation: Equatable {
    let change: SyncBatchChange
    let identity: OperationIdentityPayload
    let resultContentHash: String?

    var identityKey: String {
        "\(identity.batchIDLowercase)|\(identity.operationIndex)"
    }

    func isEquivalentEvidence(to other: SyncConvergenceBodyOperation) -> Bool {
        change == other.change && identity == other.identity
    }

    init(change: SyncBatchChange, identity: OperationIdentityPayload, resultContentHash: String? = nil) {
        self.change = change
        self.identity = identity
        self.resultContentHash = resultContentHash
    }

    init(retained: SyncConvergenceRetainedOperation) {
        self.change = retained.syncBatchChange
        self.identity = OperationIdentityPayload(
            batchID: retained.batchID,
            originDeviceID: retained.originDeviceID,
            operationIndex: retained.operationIndex,
            operationKind: retained.operationKind.rawValue,
            canonicalReplayKey: retained.canonicalReplayKey
        )
        self.resultContentHash = retained.resultContentHash
    }
}

private extension SyncConvergenceRetainedOperation {
    var identityKey: String {
        "\(batchID.uuidString.lowercased())|\(operationIndex)"
    }

    var syncBatchChange: SyncBatchChange {
        switch operationKind {
        case .insert:
            return .noteBodyTextInserted(SyncBatchNoteBodyTextInsertedChange(
                noteID: noteID,
                utf16Offset: utf16Offset,
                text: text ?? "",
                modifiedAt: canonicalReplayKey.modifiedAt,
                baseContentHash: baseContentHash
            ))
        case .delete:
            return .noteBodyTextDeleted(SyncBatchNoteBodyTextDeletedChange(
                noteID: noteID,
                utf16Offset: utf16Offset,
                utf16Length: utf16Length ?? 0,
                expectedText: expectedText,
                modifiedAt: canonicalReplayKey.modifiedAt,
                baseContentHash: baseContentHash
            ))
        }
    }
}

private extension SyncBatch {
    var affectedNoteIDs: Set<UUID> {
        Set(changes.map(\.noteID))
    }
}

private extension SyncBatchChange {
    var operationKind: String {
        switch self {
        case .noteCreated:
            return "creation"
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
            return "reconciliation"
        case .noteStructuralMarksChanged:
            return "structuralMarks"
        case .noteLifecycleChanged:
            return "lifecycle"
        }
    }

    var isBodyTextOperation: Bool {
        switch self {
        case .noteBodyTextInserted, .noteBodyTextDeleted,
             .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored:
            return true
        case .noteCreated, .noteTitleChanged, .noteBodyReconciled,
             .noteStructuralMarksChanged, .noteLifecycleChanged:
            return false
        }
    }

    var isAnchorlessBodyTextOperation: Bool {
        switch self {
        case .noteBodyTextInserted, .noteBodyTextDeleted: return true
        default: return false
        }
    }

    var utf16OffsetForPlanning: Int {
        switch self {
        case .noteBodyTextInserted(let change):
            return change.utf16Offset
        case .noteBodyTextDeleted(let change):
            return change.utf16Offset
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyReconciled,
             .noteStructuralMarksChanged, .noteLifecycleChanged:
            return 0
        }
    }

    var utf16LengthForPlanning: Int? {
        switch self {
        case .noteBodyTextDeleted(let change):
            return change.utf16Length
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyTextInserted,
             .noteBodyReconciled, .noteStructuralMarksChanged, .noteLifecycleChanged:
            return nil
        }
    }

    var textForPlanning: String? {
        switch self {
        case .noteBodyTextInserted(let change):
            return change.text
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyTextDeleted,
             .noteBodyReconciled, .noteStructuralMarksChanged, .noteLifecycleChanged:
            return nil
        }
    }

    var expectedTextForPlanning: String? {
        switch self {
        case .noteBodyTextDeleted(let change):
            return change.expectedText
        case .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored,
             .noteCreated, .noteTitleChanged, .noteBodyTextInserted,
             .noteBodyReconciled, .noteStructuralMarksChanged, .noteLifecycleChanged:
            return nil
        }
    }
}

private extension Array where Element == SyncBatchChange {
    var firstUnsupportedReconciliation: SyncBatchNoteBodyReconciledChange? {
        for change in self {
            if case .noteBodyReconciled(let reconciliation) = change {
                return reconciliation
            }
        }
        return nil
    }
}

extension SyncConvergenceResultEvidence {
    // Throwing by contract: these encoders are the normative persistence encoding.
    // An encoding failure must fail the plan closed, never undercharge as zero bytes.
    func canonicalEncodedByteCount() throws -> Int {
        var encoder = CanonicalPayloadDigestFormatV1()
        try encoder.appendResultEvidence(self)
        return encoder.data.count
    }
}

struct SyncConvergenceProjectedIncorporationEvidence {
    let batch: SyncBatch
    let affectedNoteIDs: Set<UUID>
    let operationIdentities: [OperationIdentityPayload]
    let resultEvidence: [SyncConvergenceResultEvidence]

    func canonicalEncodedByteCount() throws -> Int {
        var total = try rootByteCount()
        for identity in operationIdentities {
            total += try operationIdentityByteCount(identity)
        }
        for count in try noteEffectByteCounts() {
            total += count
        }
        for evidence in resultEvidence {
            total += try evidence.canonicalEncodedByteCount()
        }
        return total
    }

    private func rootByteCount() throws -> Int {
        var encoder = CanonicalPayloadDigestFormatV1()
        try encoder.appendProjectedIncorporationRoot(
            batch: batch,
            affectedNoteIDs: affectedNoteIDs,
            operationIdentityCount: operationIdentities.count,
            noteEffectCount: affectedNoteIDs.count,
            resultEvidenceCount: resultEvidence.count
        )
        return encoder.data.count
    }

    private func operationIdentityByteCount(_ identity: OperationIdentityPayload) throws -> Int {
        var encoder = CanonicalPayloadDigestFormatV1()
        try encoder.appendOperationIdentity(identity)
        return encoder.data.count
    }

    private func noteEffectByteCounts() throws -> [Int] {
        try affectedNoteIDs.map { noteID in
            var encoder = CanonicalPayloadDigestFormatV1()
            let kinds = resultEvidence
                .filter { $0.noteID == noteID }
                .map(\.kind.rawValue)
            try ExpectedNoteEffectProjection.validateKinds(kinds)
            try encoder.appendProjectedNoteEffect(batchID: batch.id, noteID: noteID, kinds: kinds)
            return encoder.data.count
        }
    }
}

/// Only the executor can mint this proof after staging every constituent plan.
struct SyncConvergenceStagedPinnedTextTransferToken {
    let identityDigest: String
    let transactionID: ObjectIdentifier

    fileprivate init(delivery: SyncConvergencePinnedTextTransferDelivery,
                     transaction: SwiftDataSyncConvergencePersistenceTransaction) {
        identityDigest = delivery.identityDigest
        transactionID = ObjectIdentifier(transaction)
    }
}

struct SyncConvergenceIncorporationExecutor {
    func incorporate(
        input: ValidatedSyncConvergenceIncorporationInput,
        transaction: SyncConvergencePersistenceTransaction,
        committedAt: Date
    ) -> SyncConvergenceIncorporationOutcome {
        let prepared: PreparedIncorporation
        let historyInsertions: HistoryInsertions
        do {
            switch try prepareIncorporation(input, transaction: transaction, committedAt: committedAt) {
            case .duplicate(let outcome): return outcome
            case .new(let value, let history):
                prepared = value
                historyInsertions = history
            }
        } catch let failure as ExecutorFailure {
            return .failedBeforeCommit(failure.transactionFailure)
        } catch let failure as SyncConvergenceTransactionFailure {
            return .failedBeforeCommit(failure)
        } catch {
            return .failedBeforeCommit(.unexpected)
        }

        do {
            let result = try stageIncorporation(prepared, history: historyInsertions,
                                                transaction: transaction, committedAt: committedAt)
            try transaction.save()
            return .incorporated(result)
        } catch let failure as ExecutorFailure {
            transaction.rollback()
            return .failedAndRolledBack(failure.transactionFailure)
        } catch let failure as SyncConvergenceTransactionFailure {
            transaction.rollback()
            return .failedAndRolledBack(failure)
        } catch {
            transaction.rollback()
            return .failedAndRolledBack(.swiftDataSave)
        }
    }

    private enum Preparation {
        case duplicate(SyncConvergenceIncorporationOutcome)
        case new(PreparedIncorporation, HistoryInsertions)
    }

    private func prepareIncorporation(_ input: ValidatedSyncConvergenceIncorporationInput,
                                      transaction: SyncConvergencePersistenceTransaction,
                                      committedAt: Date) throws -> Preparation {
        let duplicateProbe = try PreparedIncorporation(input: input, committedAt: committedAt, lifecycleIntents: [])
        if let outcome = try loadAndClassifyDuplicateState(duplicateProbe, transaction: transaction) {
            return .duplicate(outcome)
        }
        try verifyAuthoritativeState(duplicateProbe, transaction: transaction)
        let lifecycleIntents = try makeLifecycleIntents(input: input, transaction: transaction, committedAt: committedAt)
        let prepared = try PreparedIncorporation(input: input, committedAt: committedAt, lifecycleIntents: lifecycleIntents)
        return .new(prepared, try verifyHistory(prepared, transaction: transaction))
    }

    private func stageIncorporation(_ prepared: PreparedIncorporation, history: HistoryInsertions,
                                    transaction: SyncConvergencePersistenceTransaction,
                                    committedAt: Date) throws -> SyncConvergenceIncorporationResult {
        try applyNoteEffects(prepared, transaction: transaction)
        try verifyStagedBodyHashes(prepared, transaction: transaction)
        try persistTitleWinners(prepared, transaction: transaction, committedAt: committedAt)
        try persistHistory(history, transaction: transaction)
        try persistChildren(prepared, transaction: transaction)
        try transaction.insertIncorporatedBatch(prepared.root)
        return prepared.result(cleanupPlan: prepared.input.plan.cleanupPlan, presentationPlan: prepared.input.plan.presentationPlan)
    }

    enum PinnedTextTransferOutcome: Equatable {
        case incorporated([SyncConvergenceIncorporationResult])
        case alreadyIncorporated
    }

    /// One commit boundary, reusing the ordinary convergence planner, history
    /// and incorporation records. The second plan sees the staged body state.
    /// No component is saved, presented, or acknowledged independently.
    @MainActor
    func incorporatePinnedTextTransfer(
        _ delivery: SyncConvergencePinnedTextTransferDelivery,
        transaction: SwiftDataSyncConvergencePersistenceTransaction,
        conflictStore: SyncConflictStore,
        committedAt: Date,
        activationEnabled: Bool,
        planningInput: (SyncBatch) throws -> SyncConvergencePlanningInput,
        isTextApplicationUnsafe: @escaping (SyncConflictEntityType, UUID, SyncConflictField) -> Bool
    ) throws -> PinnedTextTransferOutcome {
        try transaction.requireCleanTransferContext()
        if try transaction.hasTransferReceipt(matching: delivery) { return .alreadyIncorporated }
        let noteID = delivery.transfer.noteID
        guard !conflictStore.hasActiveConflict(entityType: .note, entityID: noteID, field: .noteContent),
              !isTextApplicationUnsafe(.note, noteID, .noteContent) else {
            throw SyncConvergencePinnedTextTransferError.unsafeNote
        }
        var results: [SyncConvergenceIncorporationResult] = []
        do {
            for (index, batch) in delivery.batches.enumerated() {
                let input = try planningInput(batch)
                guard try SyncConvergenceCanonicalBatchDigest.digest(for: input.incomingBatch,
                    formatVersion: SyncConvergenceCanonicalBatchDigest.supportedFormatVersion) ==
                    SyncConvergenceCanonicalBatchDigest.digest(for: batch,
                    formatVersion: SyncConvergenceCanonicalBatchDigest.supportedFormatVersion) else {
                    throw SyncConvergencePinnedTextTransferError.invalidIdentity
                }
                let outcome = SyncConvergencePlanner().planCore(input: input, activationEnabled: activationEnabled)
                guard case .planned(let plan) = outcome else {
                    throw SyncConvergencePinnedTextTransferError.componentNotReady(outcome)
                }
                if index == 0 { try verifyTransferBodyDestination(delivery, plan: plan) }
                guard case .new(let prepared, let history) = try prepareIncorporation(plan,
                    transaction: transaction, committedAt: committedAt) else {
                    throw SyncConvergencePinnedTextTransferError.independentlyIncorporatedComponent
                }
                results.append(try stageIncorporation(prepared, history: history,
                    transaction: transaction, committedAt: committedAt))
            }
            try transaction.stageTransferReceipt(delivery,
                staged: SyncConvergenceStagedPinnedTextTransferToken(delivery: delivery, transaction: transaction),
                conflictStore: conflictStore,
                isTextApplicationUnsafe: isTextApplicationUnsafe)
            try transaction.save()
            return .incorporated(results)
        } catch let failure as ExecutorFailure {
            transaction.rollback()
            throw failure.transactionFailure
        } catch {
            transaction.rollback()
            throw error
        }
    }

    /// The receiver must prove the actual anchored elements moved. Sender text
    /// evidence and ordinary terminal incorporation alone are insufficient.
    private func verifyTransferBodyDestination(_ delivery: SyncConvergencePinnedTextTransferDelivery,
                                               plan: ValidatedSyncConvergenceIncorporationInput) throws {
        let error = SyncConvergencePinnedTextTransferError.destinationNotEstablished
        guard plan.plan.affectedNotePlans.count == 1,
              let effect = plan.plan.affectedNotePlans.first?.bodyEffect,
              case .anchoredStructural(let body) = effect,
              body.didChangeApplicationState else { throw error }
        let final = body.finalState
        switch delivery.transfer.bodyChanges[0].change {
        case .noteBodyTextInsertedAnchored(let change):
            let id = change.payload.operationID
            guard body.expectedSnapshot.state.runs.allSatisfy({ $0.operationID != id }),
                  let run = final.runs.first(where: { $0.operationID == id }),
                  NoteSequenceStateExactText.matches(run.text, change.text),
                  final.fragments.filter({ $0.operationID == id && $0.visibility == .visible })
                    .reduce(0, { $0 + $1.utf16Length }) == change.text.utf16.count else { throw error }
        case .noteBodyTextDeletedAnchored(let change):
            var targetedText = ""
            for span in change.payload.deletedElementIDSpans {
                guard let run = body.expectedSnapshot.state.runs.first(where: { $0.operationID == span.operationID }),
                      span.startOffset >= 0, span.startOffset <= run.text.utf16.count,
                      span.utf16Length <= run.text.utf16.count - span.startOffset else { throw error }
                let end = span.startOffset + span.utf16Length
                targetedText += (run.text as NSString).substring(with: NSRange(location: span.startOffset, length: span.utf16Length))
                let tombstoned = final.fragments.filter { $0.operationID == span.operationID && $0.visibility == .tombstone }
                    .reduce(0) { count, fragment in
                        count + max(0, min(end, fragment.startOffset + fragment.utf16Length) - max(span.startOffset, fragment.startOffset))
                    }
                guard tombstoned == span.utf16Length else { throw error }
            }
            guard let expected = change.expectedText, NoteSequenceStateExactText.matches(targetedText, expected) else { throw error }
        default: throw error
        }
    }

    private func loadAndClassifyDuplicateState(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction
    ) throws -> SyncConvergenceIncorporationOutcome? {
        let root = try transaction.loadIncorporatedBatch(batchID: prepared.input.sourceBatchID)
        let tombstone = try transaction.loadTombstone(batchID: prepared.input.sourceBatchID)
        if let root, let tombstone {
            try verifyMatching(root: root, children: try transaction.loadIncorporatedBatchChildren(batchID: prepared.input.sourceBatchID), prepared)
            try verifyMatching(tombstone: tombstone, prepared)
            guard root.committedAtOrderingPayloadData == tombstone.committedAtOrderingPayloadData else {
                throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
            }
            let state = try SyncConvergencePostCommitState.decodePayloadData(root.postCommitStatePayloadData)
            return .alreadyIncorporated(prepared.result(
                cleanupPlan: prepared.input.plan.cleanupPlan.gated(by: state),
                presentationPlan: prepared.input.plan.presentationPlan.gated(by: state)
            ))
        }
        if let root {
            try verifyMatching(root: root, children: try transaction.loadIncorporatedBatchChildren(batchID: prepared.input.sourceBatchID), prepared)
            let state = try SyncConvergencePostCommitState.decodePayloadData(root.postCommitStatePayloadData)
            return .alreadyIncorporated(prepared.result(
                cleanupPlan: prepared.input.plan.cleanupPlan.gated(by: state),
                presentationPlan: prepared.input.plan.presentationPlan.gated(by: state)
            ))
        }
        if let tombstone {
            try verifyMatching(tombstone: tombstone, prepared)
            return .alreadyIncorporated(prepared.result(
                cleanupPlan: prepared.input.plan.cleanupPlan,
                presentationPlan: prepared.input.plan.presentationPlan
            ))
        }
        return nil
    }

    private func verifyMatching(
        root: SyncConvergenceIncorporatedRootProjection,
        children: SyncConvergenceIncorporatedChildrenProjection,
        _ prepared: PreparedIncorporation
    ) throws {
        guard root.canonicalPayloadDigestFormatVersion == prepared.root.canonicalPayloadDigestFormatVersion else {
            throw ExecutorFailure(.unsupportedDigestFormat(
                noteID: nil,
                batchID: root.batchID,
                formatVersion: root.canonicalPayloadDigestFormatVersion
            ))
        }
        let orderingPayload: CommittedAtOrderingPayload
        do {
            orderingPayload = try CommittedAtOrderingPayload.decodeEvidenceData(root.committedAtOrderingPayloadData)
            guard orderingPayload.batchIDLowercase == root.batchID.uuidString.lowercased(),
                  orderingPayload.committedAtBitPattern == SyncConvergenceDateBits.bitPattern(for: root.committedAt)
            else {
                throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
            }
        } catch let failure as ExecutorFailure {
            throw failure
        } catch {
            throw ExecutorFailure(.corruptHistory(noteID: nil))
        }
        guard root.batchID == prepared.root.batchID,
              root.originDeviceID == prepared.root.originDeviceID,
              root.createdAt == prepared.root.createdAt,
              root.batchSequence == prepared.root.batchSequence,
              root.schemaVersion == prepared.root.schemaVersion,
              root.canonicalPayloadDigest == prepared.root.canonicalPayloadDigest,
              root.canonicalPayloadDigestFormatVersion == prepared.root.canonicalPayloadDigestFormatVersion,
              root.committedResultDigest == prepared.root.committedResultDigest,
              root.committedResultDigestFormatVersion == prepared.root.committedResultDigestFormatVersion,
              root.affectedNotesPayloadData == prepared.root.affectedNotesPayloadData,
              root.authoritativeChildCount == prepared.root.authoritativeChildCount,
              root.authoritativeChildBytes == prepared.root.authoritativeChildBytes,
              root.authoritativeChildrenDigest == prepared.root.authoritativeChildrenDigest
        else {
            throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
        }
        _ = try SyncConvergencePostCommitState.decodePayloadData(root.postCommitStatePayloadData)
        let sortedStoredNoteEffects = children.noteEffects.sorted { $0.noteID.uuidString < $1.noteID.uuidString }
        guard sortedStoredNoteEffects == prepared.noteEffects else {
            throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
        }
        let storedChildren = try PreparedIncorporation.childProjection(
            from: children,
            expectedNoteEffects: prepared.expectedNoteEffects
        )
        guard storedChildren == prepared.childProjection else {
            throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
        }
    }

    private func verifyMatching(
        tombstone: SyncConvergenceIncorporatedTombstoneProjection,
        _ prepared: PreparedIncorporation
    ) throws {
        guard tombstone.tombstoneFormatVersion == IncorporatedBatchTombstone.supportedTombstoneFormatVersion else {
            throw ExecutorFailure(.corruptHistory(noteID: nil))
        }
        guard tombstone.canonicalPayloadDigestFormatVersion == prepared.root.canonicalPayloadDigestFormatVersion else {
            throw ExecutorFailure(.unsupportedDigestFormat(
                noteID: nil,
                batchID: tombstone.batchID,
                formatVersion: tombstone.canonicalPayloadDigestFormatVersion
            ))
        }
        guard tombstone.batchID == prepared.root.batchID,
              tombstone.originDeviceID == prepared.root.originDeviceID,
              tombstone.schemaVersion == prepared.root.schemaVersion,
              tombstone.canonicalPayloadDigest == prepared.root.canonicalPayloadDigest,
              tombstone.canonicalPayloadDigestFormatVersion == prepared.root.canonicalPayloadDigestFormatVersion,
              tombstone.committedResultDigest == prepared.root.committedResultDigest,
              tombstone.committedResultDigestFormatVersion == prepared.root.committedResultDigestFormatVersion
        else {
            throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
        }
        let orderingPayload: CommittedAtOrderingPayload
        do {
            orderingPayload = try CommittedAtOrderingPayload.decodeEvidenceData(tombstone.committedAtOrderingPayloadData)
            guard orderingPayload.batchIDLowercase == tombstone.batchID.uuidString.lowercased() else {
                throw ExecutorFailure(.inconsistentIncorporationState(noteID: nil))
            }
        } catch let failure as ExecutorFailure {
            throw failure
        } catch {
            throw ExecutorFailure(.corruptHistory(noteID: nil))
        }
    }

    private func verifyAuthoritativeState(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction
    ) throws {
        for notePlan in prepared.input.plan.affectedNotePlans {
            let current = try transaction.loadNote(id: notePlan.noteID)
            if let creation = notePlan.creationEffect {
                switch creation.verdict {
                case .create:
                    guard current == nil else { throw ExecutorFailure(.staleAuthoritativeState(noteID: notePlan.noteID)) }
                case .idempotent:
                    guard current?.matchesCreation(creation) == true else {
                        throw ExecutorFailure(.staleAuthoritativeState(noteID: notePlan.noteID))
                    }
                }
            }
            try verifyBodyPrecondition(
                notePlan.bodyEffect,
                current: current,
                creationEffect: notePlan.creationEffect
            )
            try verifyTitlePrecondition(
                notePlan.titleEffect,
                current: current,
                creationEffect: notePlan.creationEffect,
                transaction: transaction
            )
        }
    }

    private func makeLifecycleIntents(
        input: ValidatedSyncConvergenceIncorporationInput,
        transaction: SyncConvergencePersistenceTransaction,
        committedAt: Date
    ) throws -> [SyncLifecycleConflictIntent] {
        let lifecyclePlans = input.plan.affectedNotePlans.filter { $0.lifecycleEffect != nil }
        guard !lifecyclePlans.isEmpty else { return [] }
        let committedResultDigest = try CanonicalCommittedResultDigestPayloadV1.digest(
            plan: input.plan,
            sourceBatch: input.sourceBatch
        )
        let sourceIdentity = SyncLifecycleSourceIncorporationIdentity(
            SyncConvergencePersistedIncorporationIdentity(
                batchID: input.sourceBatchID,
                canonicalPayloadDigest: input.plan.canonicalPayloadDigest,
                canonicalPayloadDigestFormatVersion: input.plan.canonicalPayloadDigestFormatVersion,
                committedResultDigest: committedResultDigest,
                committedResultDigestFormatVersion: CanonicalCommittedResultDigestPayloadV1.formatVersion
            )
        )
        var intents: [SyncLifecycleConflictIntent] = []
        for notePlan in lifecyclePlans {
            guard let effect = notePlan.lifecycleEffect else { continue }
            guard input.sourceBatch.changes.indices.contains(effect.operationIdentity.operationIndex),
                  case .noteLifecycleChanged(let sourceLifecycle) = input.sourceBatch.changes[effect.operationIdentity.operationIndex],
                  sourceLifecycle.noteID == effect.noteID,
                  sourceLifecycle.deletedAt == effect.deletedAt,
                  sourceLifecycle.modifiedAt == effect.modifiedAt,
                  sourceLifecycle.title == effect.title,
                  sourceLifecycle.body == effect.body,
                  sourceLifecycle.baseTitleHash == effect.baseTitleHash,
                  sourceLifecycle.baseBodyHash == effect.baseBodyHash else {
                throw ExecutorFailure(.invalidMergePlan(noteID: notePlan.noteID))
            }
            let current = try transaction.loadNote(id: notePlan.noteID)
            let projected = try lifecycleClassificationProjection(
                input: input,
                notePlan: notePlan,
                current: current,
                transaction: transaction,
                lifecycleOperationIndex: effect.operationIdentity.operationIndex
            )
            let matchesBase = projected.map {
                SyncBatchContentHash.sha256Hex(for: $0.title) == effect.baseTitleHash &&
                    SyncBatchContentHash.sha256Hex(for: $0.body) == effect.baseBodyHash
            } ?? false
            let authoritativeVerdict: SyncConvergenceLifecycleEffect.Verdict = matchesBase
                ? .apply
                : .preserveLiveNote
            guard authoritativeVerdict == effect.verdict else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: notePlan.noteID))
            }
            guard SyncConvergenceLifecycleConflictIntentEligibility.isEligible(authoritativeVerdict) else {
                continue
            }
            guard let frozenLocal = projected else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: notePlan.noteID))
            }
            let frozenLocalRichTextData = current?.body == frozenLocal.body
                ? current?.richTextContentData
                : nil
            let expiresAt = committedAt.addingTimeInterval(SyncConflictStore.retention)
            if frozenLocal.title != effect.title {
                intents.append(try SyncLifecycleConflictIntent(
                    sourceIdentity: sourceIdentity,
                    lifecycleOperationIdentity: effect.operationIdentity,
                    noteID: notePlan.noteID,
                    field: .noteTitle,
                    localText: frozenLocal.title,
                    localData: nil,
                    incomingText: effect.title,
                    incomingData: nil,
                    incomingModifiedAt: effect.modifiedAt,
                    preservedAt: committedAt,
                    expiresAt: expiresAt
                ))
            }
            if frozenLocal.body != effect.body {
                intents.append(try SyncLifecycleConflictIntent(
                    sourceIdentity: sourceIdentity,
                    lifecycleOperationIdentity: effect.operationIdentity,
                    noteID: notePlan.noteID,
                    field: .noteContent,
                    localText: frozenLocal.body,
                    localData: frozenLocalRichTextData,
                    incomingText: effect.body,
                    incomingData: nil,
                    incomingModifiedAt: effect.modifiedAt,
                    preservedAt: committedAt,
                    expiresAt: expiresAt
                ))
            }
        }
        return intents.sorted { $0.conflictID.uuidString < $1.conflictID.uuidString }
    }

    private func lifecycleClassificationProjection(
        input: ValidatedSyncConvergenceIncorporationInput,
        notePlan: SyncConvergenceNotePlan,
        current: SyncConvergenceMutableNoteRecord?,
        transaction: SyncConvergencePersistenceTransaction,
        lifecycleOperationIndex: Int
    ) throws -> SyncConvergenceProjectedNote? {
        var projected = current.map {
            SyncConvergenceProjectedNote(
                noteID: $0.noteID,
                folderID: $0.folderID,
                title: $0.title,
                body: $0.body,
                createdAt: $0.createdAt,
                modifiedAt: $0.modifiedAt
            )
        }
        let storedWinner = try transaction.loadTitleWinner(noteID: notePlan.noteID)
        let persistedWinners = storedWinner.map {
            [SyncConvergenceTitleWinnerProjection(
                noteID: $0.noteID,
                title: $0.title,
                canonicalReplayKey: $0.canonicalReplayKey,
                operationIdentity: $0.operationIdentity
            )]
        } ?? []
        var processedBody = false
        var projectedTitleWinners = persistedWinners
        for (index, change) in input.sourceBatch.changes.enumerated() where index < lifecycleOperationIndex {
            guard change.noteID == notePlan.noteID else { continue }
            switch change {
            case .noteCreated(let created):
                if projected == nil {
                    projected = SyncConvergenceProjectedNote(
                        noteID: created.noteID,
                        folderID: created.folderID,
                        title: created.title,
                        body: created.body,
                        createdAt: created.createdAt,
                        modifiedAt: created.modifiedAt
                    )
                }
            case .noteTitleChanged(let titleChange):
                guard let existing = projected else { continue }
                let identity = OperationIdentityPayload(
                    batchID: input.sourceBatch.id,
                    originDeviceID: input.sourceBatch.originDeviceID,
                    operationIndex: index,
                    operationKind: "title",
                    canonicalReplayKey: CanonicalReplayKeyPayload(
                        replayKey: SyncBatchReplayKey(
                            batch: input.sourceBatch,
                            change: change,
                            operationIndex: index
                        )
                    )
                )
                guard input.plan.incorporationEvidence.operationIdentities.contains(identity) else {
                    throw ExecutorFailure(.invalidMergePlan(noteID: notePlan.noteID))
                }
                switch SyncTitleWinnerPlanner().plan(
                    noteID: notePlan.noteID,
                    priorTitle: existing.title,
                    persistedWinners: projectedTitleWinners,
                    candidateTitle: titleChange.title,
                    candidateIdentity: identity
                ) {
                case .success(let titleEffect):
                    if titleEffect.verdict == .apply || titleEffect.verdict == .idempotent {
                        projectedTitleWinners = [SyncConvergenceTitleWinnerProjection(
                            noteID: notePlan.noteID,
                            title: titleEffect.resultingTitle,
                            canonicalReplayKey: identity.canonicalReplayKey,
                            operationIdentity: identity
                        )]
                        projected = SyncConvergenceProjectedNote(
                            noteID: existing.noteID,
                            folderID: existing.folderID,
                            title: titleEffect.resultingTitle,
                            body: existing.body,
                            createdAt: existing.createdAt,
                            modifiedAt: titleChange.modifiedAt
                        )
                    }
                case .failure(let failure):
                    throw ExecutorFailure(failure)
                }
            case .noteBodyTextInserted, .noteBodyTextDeleted,
                 .noteBodyTextInsertedAnchored, .noteBodyTextDeletedAnchored:
                guard !processedBody else { continue }
                processedBody = true
                guard let existing = projected,
                      let plannedBody = notePlan.plannedFinalBody else {
                    throw ExecutorFailure(.staleAuthoritativeState(noteID: notePlan.noteID))
                }
                projected = SyncConvergenceProjectedNote(
                    noteID: existing.noteID,
                    folderID: existing.folderID,
                    title: existing.title,
                    body: plannedBody,
                    createdAt: existing.createdAt,
                    modifiedAt: change.modifiedAtForReplayOrdering
                )
            case .noteBodyReconciled, .noteStructuralMarksChanged, .noteLifecycleChanged:
                break
            }
        }
        return projected
    }

    private func verifyBodyPrecondition(
        _ effect: SyncConvergenceBodyEffect?,
        current: SyncConvergenceMutableNoteRecord?,
        creationEffect: SyncConvergenceCreationEffect?
    ) throws {
        guard let effect else { return }
        switch effect {
        case .matchingBaseIncremental(let plan):
            let currentBody = try requiredAuthoritativePreBody(
                current: current,
                creationEffect: creationEffect,
                noteID: plan.noteID
            )
            guard SyncBatchContentHash.sha256Hex(for: currentBody) == plan.initialBodyHash else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: plan.noteID))
            }
        case .reconstructedConflict(let plan):
            let currentBody = try requiredAuthoritativePreBody(
                current: current,
                creationEffect: creationEffect,
                noteID: plan.noteID
            )
            guard SyncBatchContentHash.sha256Hex(for: currentBody) == plan.projectedPreMergeCurrentHash else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: plan.noteID))
            }
            guard let plannedReceipt = plan.rewriteSafetyReceipt,
                  plannedReceipt.noteID == plan.noteID,
                  plannedReceipt.priorBodyHash == plan.projectedPreMergeCurrentHash,
                  plannedReceipt.candidateBodyHash == plan.finalBodyHash else {
                throw ExecutorFailure(.unprovenTextLoss(noteID: plan.noteID))
            }
            // Must match planReconstructed's own evidence exactly, so this reads from
            // mergedOperations (every operation replayed, including already-retained
            // ones) rather than retainedOperationAdditions (only the newly-persisted
            // subset) — otherwise an already-retained delete's evidence would be
            // missing here even though it legitimately contributed to finalBody.
            let deleteEvidence = plan.mergedOperations.compactMap { operation -> SyncConvergenceDeleteEvidence? in
                guard operation.kind == .delete,
                      let utf16Length = operation.utf16Length,
                      let expectedText = operation.expectedText else { return nil }
                return SyncConvergenceDeleteEvidence(
                    operationIdentity: operation.operationIdentity,
                    utf16Offset: operation.utf16Offset,
                    utf16Length: utf16Length,
                    expectedText: expectedText,
                    baseContentHash: operation.baseContentHash,
                    resultContentHash: operation.resultContentHash
                )
            }
            guard case .safe(let receipt) = SyncConvergenceRewriteSafetyPolicy().validate(SyncConvergenceRewriteSafetyInput(
                noteID: plan.noteID,
                sourceBatchID: nil,
                priorBody: currentBody,
                candidateBody: plan.finalBody,
                deleteEvidence: deleteEvidence,
                context: .reconciliation
            )), receipt == plannedReceipt else {
                throw ExecutorFailure(.unprovenTextLoss(noteID: plan.noteID))
            }
        case .anchoredStructural(let plan):
            let currentBody = try requiredAuthoritativePreBody(current: current, creationEffect: creationEffect, noteID: plan.noteID)
            guard currentBody == plan.expectedSnapshot.body,
                  SyncBatchContentHash.sha256Hex(for: currentBody) == plan.resultEvidence.preHash else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: plan.noteID))
            }
        case .compatibilityNoopMissingNote(let plan):
            guard current == nil else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: plan.noteID))
            }
        }
    }

    /// A same-batch `.create` plus body-operation plan validates body preconditions
    /// against the projected creation body because no persisted note exists before
    /// the atomic incorporation save. This exception is limited to `.create`; an
    /// idempotent creation still requires the authoritative note to exist and match,
    /// so a genuinely missing note fails closed instead of silently defaulting to "".
    private func requiredAuthoritativePreBody(
        current: SyncConvergenceMutableNoteRecord?,
        creationEffect: SyncConvergenceCreationEffect?,
        noteID: UUID
    ) throws -> String {
        if let current {
            return current.body
        }
        guard let creationEffect, creationEffect.verdict == .create else {
            throw ExecutorFailure(.staleAuthoritativeState(noteID: noteID))
        }
        return creationEffect.body
    }

    private func verifyTitlePrecondition(
        _ effect: SyncConvergenceTitleEffect?,
        current: SyncConvergenceMutableNoteRecord?,
        creationEffect: SyncConvergenceCreationEffect?,
        transaction: SyncConvergencePersistenceTransaction
    ) throws {
        guard let effect else { return }
        let winner = try transaction.loadTitleWinner(noteID: effect.resultEvidence.noteID)
        if effect.verdict == .compatibilityNoopMissingNote {
            guard current == nil else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: effect.resultEvidence.noteID))
            }
            guard winner == nil else {
                throw ExecutorFailure(.inconsistentIncorporationState(noteID: effect.resultEvidence.noteID))
            }
            return
        }
        guard let current else {
            // Before this atomic save, a same-batch creation has no persisted
            // note or title winner. Validate against its exact projected title;
            // an idempotent creation must still have an authoritative note.
            guard let creationEffect, creationEffect.verdict == .create,
                  effect.verdict == .apply,
                  effect.priorTitle == creationEffect.title,
                  effect.priorWinningKey == nil,
                  winner == nil else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: effect.resultEvidence.noteID))
            }
            return
        }
        switch effect.verdict {
        case .apply:
            guard current.title == effect.priorTitle,
                  winner?.canonicalReplayKey == effect.priorWinningKey else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: effect.resultEvidence.noteID))
            }
        case .ignoreOlder:
            guard current.title == effect.resultingTitle,
                  winner?.canonicalReplayKey == effect.resultingWinningKey else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: effect.resultEvidence.noteID))
            }
        case .idempotent:
            guard current.title == effect.resultingTitle,
                  let winner,
                  winner.canonicalReplayKey == effect.resultingWinningKey,
                  winner.canonicalReplayKey == effect.candidateCanonicalKey else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: effect.resultEvidence.noteID))
            }
            guard winner.operationIdentity == effect.candidateOperationIdentity else {
                throw ExecutorFailure(.inconsistentIncorporationState(noteID: effect.resultEvidence.noteID))
            }
        case .compatibilityNoopMissingNote:
            break
        }
    }

    private func verifyHistory(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction
    ) throws -> HistoryInsertions {
        var retainedOperationsToInsert: [SyncConvergenceRetainedOperationRecord] = []
        var snapshotsToInsert: [SyncConvergenceSnapshotRecord] = []
        for operation in prepared.retainedOperations {
            let identity = SyncConvergenceRetainedOperationIdentity(
                batchID: operation.batchID,
                operationIndex: operation.operationIndex
            )
            if let existing = try transaction.loadRetainedOperation(identity: identity) {
                guard existing.source == .remote else {
                    throw ExecutorFailure(.inconsistentIncorporationState(noteID: operation.noteID))
                }
                if existing.operation != operation {
                    throw ExecutorFailure(.inconsistentIncorporationState(noteID: operation.noteID))
                }
            } else {
                retainedOperationsToInsert.append(operation)
            }
        }
        for snapshot in prepared.snapshots {
            let existing = try transaction.loadSnapshot(noteID: snapshot.noteID, generation: snapshot.generation)
            if let highest = try transaction.loadHighestSnapshotGeneration(noteID: snapshot.noteID),
               snapshot.generation < highest {
                guard existing?.snapshot == snapshot else {
                    throw ExecutorFailure(.inconsistentIncorporationState(noteID: snapshot.noteID))
                }
            }
            if let existing {
                if existing.snapshot != snapshot {
                    throw ExecutorFailure(.inconsistentIncorporationState(noteID: snapshot.noteID))
                }
            } else {
                snapshotsToInsert.append(snapshot)
            }
        }
        return HistoryInsertions(retainedOperations: retainedOperationsToInsert, snapshots: snapshotsToInsert)
    }

    private func applyNoteEffects(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction
    ) throws {
        for plan in prepared.input.plan.affectedNotePlans {
            if let creation = plan.creationEffect, creation.verdict == .create {
                try transaction.insertNote(SyncConvergenceNewNoteRecord(
                    noteID: creation.noteID,
                    folderID: creation.folderID,
                    title: creation.title,
                    body: creation.body,
                    createdAt: creation.createdAt,
                    modifiedAt: creation.modifiedAt
                ))
            }
            guard plan.hasMutableNoteEffect else { continue }

            if let marks = plan.structuralMarkEffect {
                try transaction.updateStructuralMarks(
                    SyncConvergenceStructuralMarkUpdatedNoteRecord(
                        noteID: marks.noteID,
                        modifiedAt: marks.latestModifiedAt,
                        expectedSnapshot: marks.expectedSnapshot,
                        finalMarkState: marks.finalMarkState
                    )
                )
                continue
            }

            let current = try transaction.loadNote(id: plan.noteID)
            let currentTitle = current?.title ?? plan.creationEffect?.title ?? ""
            let currentBody = current?.body ?? plan.creationEffect?.body ?? ""
            let lifecycleDeletedAt: Date?? = if let lifecycle = plan.lifecycleEffect, lifecycle.verdict == .apply {
                .some(lifecycle.deletedAt)
            } else {
                nil
            }
            if case .anchoredStructural(let anchored) = plan.bodyEffect {
                try transaction.updateAnchoredNote(SyncConvergenceAnchoredUpdatedNoteRecord(
                    noteID: plan.noteID,
                    title: plan.plannedResultingTitle ?? currentTitle,
                    modifiedAt: plan.plannedModifiedAt ?? current?.modifiedAt ?? Date(timeIntervalSinceReferenceDate: 0),
                    deletedAt: lifecycleDeletedAt,
                    expectedSnapshot: anchored.expectedSnapshot,
                    finalState: anchored.finalState,
                    finalBody: anchored.finalBody,
                    didChangeApplicationState: anchored.didChangeApplicationState
                ))
            } else {
                try transaction.updateNote(SyncConvergenceUpdatedNoteRecord(
                    noteID: plan.noteID,
                    title: plan.plannedResultingTitle ?? currentTitle,
                    body: plan.plannedFinalBody ?? currentBody,
                    modifiedAt: plan.plannedModifiedAt ?? current?.modifiedAt ?? Date(timeIntervalSinceReferenceDate: 0),
                    deletedAt: lifecycleDeletedAt
                ))
            }
        }
    }

    private func verifyStagedBodyHashes(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction
    ) throws {
        for plan in prepared.input.plan.affectedNotePlans {
            guard let finalBodyHash = plan.plannedFinalBodyHash else { continue }
            let staged = try transaction.loadNote(id: plan.noteID)
            guard let staged, SyncBatchContentHash.sha256Hex(for: staged.body) == finalBodyHash else {
                throw ExecutorFailure(.staleAuthoritativeState(noteID: plan.noteID))
            }
        }
    }

    private func persistTitleWinners(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction,
        committedAt: Date
    ) throws {
        for plan in prepared.input.plan.affectedNotePlans {
            guard let title = plan.titleEffect, title.verdict == .apply else { continue }
            try transaction.insertOrUpdateTitleWinner(SyncConvergenceTitleWinnerRecord(
                noteID: plan.noteID,
                title: title.resultingTitle,
                canonicalReplayKey: title.candidateCanonicalKey,
                operationIdentity: title.candidateOperationIdentity,
                updatedAt: committedAt
            ))
        }
    }

    private func persistHistory(
        _ insertions: HistoryInsertions,
        transaction: SyncConvergencePersistenceTransaction
    ) throws {
        for operation in insertions.retainedOperations {
            try transaction.insertRetainedOperation(operation)
        }
        for snapshot in insertions.snapshots {
            try transaction.insertSnapshot(snapshot)
        }
    }

    private func persistChildren(
        _ prepared: PreparedIncorporation,
        transaction: SyncConvergencePersistenceTransaction
    ) throws {
        for identity in prepared.operationIdentities {
            try transaction.insertOperationIdentity(identity)
        }
        for effect in prepared.noteEffects {
            try transaction.insertNoteEffect(effect)
        }
        for evidence in prepared.resultEvidence {
            try transaction.insertResultEvidence(evidence)
        }
    }

    private struct ExecutorFailure: Error {
        let transactionFailure: SyncConvergenceTransactionFailure

        init(_ transactionFailure: SyncConvergenceTransactionFailure) {
            self.transactionFailure = transactionFailure
        }
    }

    private struct HistoryInsertions {
        let retainedOperations: [SyncConvergenceRetainedOperationRecord]
        let snapshots: [SyncConvergenceSnapshotRecord]
    }

    private struct PreparedIncorporation {
        let input: ValidatedSyncConvergenceIncorporationInput
        let root: SyncConvergenceIncorporatedBatchRecord
        let operationIdentities: [SyncConvergenceOperationIdentityRecord]
        let noteEffects: [SyncConvergenceNoteEffectRecord]
        let expectedNoteEffects: [ExpectedNoteEffectProjection]
        let resultEvidence: [SyncConvergenceResultEvidenceRecord]
        let retainedOperations: [SyncConvergenceRetainedOperationRecord]
        let snapshots: [SyncConvergenceSnapshotRecord]
        let childProjection: [ChildProjection]

        init(
            input: ValidatedSyncConvergenceIncorporationInput,
            committedAt: Date,
            lifecycleIntents: [SyncLifecycleConflictIntent]
        ) throws {
            guard input.plan.batchID == input.sourceBatchID,
                  input.plan.originDeviceID == input.sourceOriginDeviceID,
                  input.sourceSchemaVersion > 0
            else {
                throw ExecutorFailure(.invalidMergePlan(noteID: nil))
            }
            let affectedNoteIDs = Set(input.plan.affectedNotePlans.map(\.noteID))
            let expectedProjectedBytes = try SyncConvergenceProjectedIncorporationEvidence(
                batch: input.sourceBatch,
                affectedNoteIDs: affectedNoteIDs,
                operationIdentities: input.plan.incorporationEvidence.operationIdentities,
                resultEvidence: input.plan.incorporationEvidence.resultEvidence
            ).canonicalEncodedByteCount()
            guard expectedProjectedBytes == input.projectedFullIncorporationEvidenceBytes else {
                throw ExecutorFailure(.invalidMergePlan(noteID: nil))
            }
            for notePlan in input.plan.affectedNotePlans {
                if case .reconstructedConflict(let bodyPlan) = notePlan.bodyEffect {
                    guard bodyPlan.rewriteSafetyReceipt != nil,
                          bodyPlan.retainedOperationAdditions.allSatisfy({ $0.noteID == notePlan.noteID }) else {
                        throw ExecutorFailure(.unprovenTextLoss(noteID: notePlan.noteID))
                    }
                }
            }
            self.input = input
            let sourceBatchIDLowercase = input.sourceBatchID.uuidString.lowercased()
            var retainedProjectionIndex = input.sourceBatch.changes.count
            self.operationIdentities = try input.plan.incorporationEvidence.operationIdentities
                .sorted(by: Self.identityOrder)
                .map { identity in
                    guard UUID(uuidString: identity.batchIDLowercase) != nil,
                          let noteID = identity.noteID(from: input)
                    else {
                        throw ExecutorFailure(.invalidMergePlan(noteID: nil))
                    }
                    let projectedOperationIndex: Int
                    if identity.batchIDLowercase == sourceBatchIDLowercase {
                        projectedOperationIndex = identity.operationIndex
                    } else {
                        projectedOperationIndex = retainedProjectionIndex
                        retainedProjectionIndex += 1
                    }
                    return SyncConvergenceOperationIdentityRecord(
                        batchID: input.sourceBatchID,
                        noteID: noteID,
                        operationIndex: projectedOperationIndex,
                        operationIdentity: identity
                    )
                }
            self.noteEffects = input.plan.affectedNotePlans
                .sorted { $0.noteID.uuidString < $1.noteID.uuidString }
                .map { $0.noteEffectRecord(batchID: input.sourceBatchID) }
            self.expectedNoteEffects = self.noteEffects.map { record in
                ExpectedNoteEffectProjection(
                    batchID: record.batchID,
                    noteID: record.noteID,
                    kinds: input.plan.incorporationEvidence.resultEvidence
                        .filter { $0.noteID == record.noteID }
                        .map(\.kind.rawValue)
                )
            }
            self.resultEvidence = input.plan.incorporationEvidence.resultEvidence
                .sorted(by: Self.resultEvidenceOrder)
                .map(SyncConvergenceResultEvidenceRecord.init(evidence:))
            self.retainedOperations = input.plan.historyPlan.retainedOperationAdditions
                .sorted(by: Self.plannedOperationOrder)
                .map(\.retainedOperationRecord)
            self.snapshots = input.plan.historyPlan.snapshotAdditions
                .sorted { lhs, rhs in
                    if lhs.noteID != rhs.noteID { return lhs.noteID.uuidString < rhs.noteID.uuidString }
                    return lhs.generation < rhs.generation
                }
                .map { SyncConvergenceSnapshotRecord(
                    noteID: $0.noteID,
                    contentHash: $0.contentHash,
                    body: $0.body,
                    generation: $0.generation,
                    createdAt: committedAt
                ) }
            self.childProjection = try Self.makeChildProjection(
                operationIdentities: operationIdentities,
                noteEffects: expectedNoteEffects,
                resultEvidence: resultEvidence
            )
            let affectedNotesPayload = try SyncConvergenceAffectedNotesPayloadV1(noteIDs: affectedNoteIDs).encodedData()
            let postCommitWorkPayload: SyncConvergencePostCommitWorkPayloadV1
            do {
                postCommitWorkPayload = try Self.makePostCommitWorkPayload(input: input)
            } catch let error as PostCommitPayloadConstructionError {
                throw ExecutorFailure(error.transactionFailure)
            }
            let anchoredRecoveryTransitions = Self.anchoredRecoveryTransitions(input: input)
            let decodedPostCommitWork = SyncConvergenceVersionedPostCommitWorkPayload.Decoded(
                legacyWorkPayload: postCommitWorkPayload,
                anchoredRecoveryTransitions: anchoredRecoveryTransitions,
                lifecycleIntents: lifecycleIntents
            )
            let postCommitState = decodedPostCommitWork.derivedInitialState()
            let postCommitWorkPayloadData = try SyncConvergenceVersionedPostCommitWorkPayload
                .encodedPayloadData(
                    legacyWorkPayload: postCommitWorkPayload,
                    anchoredRecoveryTransitions: anchoredRecoveryTransitions,
                    lifecycleIntents: lifecycleIntents
                )
            let committedResultDigest = try CanonicalCommittedResultDigestPayloadV1.digest(
                plan: input.plan,
                sourceBatch: input.sourceBatch
            )
            let childBytes = childProjection.reduce(0) { $0 + $1.bytes.count }
            let childrenDigest = CanonicalDigestEncoderV1.digest(
                data: childProjection.reduce(into: Data()) { $0.append($1.bytes) }
            )
            self.root = SyncConvergenceIncorporatedBatchRecord(
                batchID: input.sourceBatchID,
                originDeviceID: input.sourceOriginDeviceID,
                createdAt: input.sourceCreatedAt,
                batchSequence: input.sourceBatchSequence,
                schemaVersion: input.sourceSchemaVersion,
                committedAt: committedAt,
                canonicalPayloadDigest: input.plan.canonicalPayloadDigest,
                canonicalPayloadDigestFormatVersion: input.plan.canonicalPayloadDigestFormatVersion,
                committedResultDigest: committedResultDigest,
                committedResultDigestFormatVersion: CanonicalCommittedResultDigestPayloadV1.formatVersion,
                affectedNotesPayloadData: affectedNotesPayload,
                authoritativeChildCount: childProjection.count,
                authoritativeChildBytes: childBytes,
                authoritativeChildrenDigest: childrenDigest,
                postCommitWorkPayloadData: postCommitWorkPayloadData,
                postCommitStatePayloadData: try postCommitState.encodedPayloadData(),
                hasPendingPostCommitWork: postCommitState.hasPendingWork
            )
        }

        var persistedIdentity: SyncConvergencePersistedIncorporationIdentity {
            SyncConvergencePersistedIncorporationIdentity(
                batchID: root.batchID,
                canonicalPayloadDigest: root.canonicalPayloadDigest,
                canonicalPayloadDigestFormatVersion: root.canonicalPayloadDigestFormatVersion,
                committedResultDigest: root.committedResultDigest,
                committedResultDigestFormatVersion: root.committedResultDigestFormatVersion
            )
        }

        var sourceBatch: SyncBatch { input.sourceBatch }

        func result(
            cleanupPlan: SyncConvergenceCleanupPlan,
            presentationPlan: SyncConvergencePresentationPlan
        ) -> SyncConvergenceIncorporationResult {
            SyncConvergenceIncorporationResult(
                batchID: root.batchID,
                affectedNoteIDs: Set(input.plan.affectedNotePlans.map(\.noteID)),
                cleanupPlan: cleanupPlan,
                presentationPlan: presentationPlan,
                persistedIncorporationIdentity: persistedIdentity
            )
        }

        static func childProjection(
            from children: SyncConvergenceIncorporatedChildrenProjection,
            expectedNoteEffects: [ExpectedNoteEffectProjection]
        ) throws -> [ChildProjection] {
            try makeChildProjection(
                operationIdentities: children.operationIdentities.sorted(by: identityRecordOrder),
                noteEffects: expectedNoteEffects.sorted { $0.noteID.uuidString < $1.noteID.uuidString },
                resultEvidence: children.resultEvidence.sorted(by: { resultEvidenceOrder($0.evidence, $1.evidence) })
            )
        }

        static func anchoredRecoveryTransitions(
            input: ValidatedSyncConvergenceIncorporationInput
        ) -> [SyncBatchAnchoredRecoveryStoreTransition] {
            input.plan.affectedNotePlans.flatMap {
                notePlan -> [SyncBatchAnchoredRecoveryStoreTransition] in
                guard case .anchoredStructural(let anchored) = notePlan.bodyEffect else {
                    return []
                }
                return anchored.recoveryTransitions
            }
        }

        static func makePostCommitWorkPayload(
            input: ValidatedSyncConvergenceIncorporationInput
        ) throws -> SyncConvergencePostCommitWorkPayloadV1 {
            var notePlansByID: [UUID: SyncConvergenceNotePlan] = [:]
            for notePlan in input.plan.affectedNotePlans {
                guard notePlansByID[notePlan.noteID] == nil else {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: notePlan.noteID)
                }
                notePlansByID[notePlan.noteID] = notePlan
            }

            let identityAuthority = try makeOperationIdentityAuthority(input: input)
            let expectedRoutedNoteIDs = Set(input.plan.presentationPlan.noteRoutings.keys)
            let entries = try expectedRoutedNoteIDs
                .sorted { $0.uuidString < $1.uuidString }
                .map { noteID -> SyncConvergencePostCommitWorkPayloadV1.PresentationEntry in
                guard let routing = input.plan.presentationPlan.noteRoutings[noteID],
                      let routingPayload = SyncConvergencePostCommitPresentationRoutingPayload(routing),
                      let notePlan = notePlansByID[noteID] else {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
                }
                let operations = try notePlan.incrementalPostCommitOperations(
                    for: routing,
                    identityAuthority: identityAuthority
                )
                return SyncConvergencePostCommitWorkPayloadV1.PresentationEntry(
                    noteID: noteID,
                    routing: routingPayload,
                    expectedPreBodyHash: try notePlan.expectedPreBodyHash(for: routing),
                    committedPostBodyHash: try notePlan.committedPostBodyHash(for: routing),
                    incrementalOperations: operations,
                    rewriteSafetyReceipt: notePlan.rewriteSafetyReceipt(for: routing)
                )
            }
            guard Set(entries.map(\.noteID)) == expectedRoutedNoteIDs,
                  entries.count == expectedRoutedNoteIDs.count else {
                throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: nil)
            }
            let queueCleanupBatchIDs = input.plan.cleanupPlan.batchIDs.isEmpty && input.plan.cleanupPlan.retryQueueCleanup
                ? [input.sourceBatch.id]
                : input.plan.cleanupPlan.batchIDs
            return SyncConvergencePostCommitWorkPayloadV1(
                queueCleanupBatchIDs: queueCleanupBatchIDs,
                legacyCleanupRequired: input.plan.cleanupPlan.retryLegacyCleanup,
                presentationEntries: entries
            )
        }

        private static func makeOperationIdentityAuthority(
            input: ValidatedSyncConvergenceIncorporationInput
        ) throws -> [String: PostCommitOperationIdentityAuthority] {
            var authorityByKey: [String: PostCommitOperationIdentityAuthority] = [:]
            for identity in input.plan.incorporationEvidence.operationIdentities {
                do {
                    try identity.validate()
                } catch let error as PostCommitPayloadConstructionError {
                    throw error
                } catch {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: nil)
                }
                // Note ownership must be independently resolved here rather than trusted
                // from the surrounding plan; this is what prevents a malformed plan from
                // committing a same-kind operation identity under the wrong note.
                guard let authoritativeNoteID = identity.noteID(from: input) else {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: nil)
                }
                guard identity.batchIDLowercase == identity.canonicalReplayKey.batchIDLowercase,
                      identity.originDeviceIDLowercase == identity.canonicalReplayKey.originDeviceIDLowercase,
                      identity.operationIndex == identity.canonicalReplayKey.operationIndex else {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: authoritativeNoteID)
                }
                try validateSourceBatchIdentityIfNeeded(
                    identity,
                    authoritativeNoteID: authoritativeNoteID,
                    input: input
                )
                let key = identity.planIdentityKey
                guard authorityByKey[key] == nil else {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: authoritativeNoteID)
                }
                authorityByKey[key] = PostCommitOperationIdentityAuthority(
                    identity: identity,
                    noteID: authoritativeNoteID
                )
            }
            return authorityByKey
        }

        private static func validateSourceBatchIdentityIfNeeded(
            _ identity: OperationIdentityPayload,
            authoritativeNoteID: UUID,
            input: ValidatedSyncConvergenceIncorporationInput
        ) throws {
            guard identity.batchIDLowercase == input.sourceBatchID.uuidString.lowercased() else {
                return
            }
            guard identity.originDeviceIDLowercase == input.sourceOriginDeviceID.uuidString.lowercased(),
                  input.sourceBatch.changes.indices.contains(identity.operationIndex) else {
                throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: authoritativeNoteID)
            }

            let sourceChange = input.sourceBatch.changes[identity.operationIndex]
            let expectedReplayKey = CanonicalReplayKeyPayload(
                replayKey: SyncBatchReplayKey(
                    batch: input.sourceBatch,
                    change: sourceChange,
                    operationIndex: identity.operationIndex
                )
            )
            guard sourceChange.operationKind == identity.operationKind,
                  identity.canonicalReplayKey == expectedReplayKey,
                  authoritativeNoteID == sourceChange.noteID else {
                throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: sourceChange.noteID)
            }
        }

        private static func makeChildProjection(
            operationIdentities: [SyncConvergenceOperationIdentityRecord],
            noteEffects: [ExpectedNoteEffectProjection],
            resultEvidence: [SyncConvergenceResultEvidenceRecord]
        ) throws -> [ChildProjection] {
            var projections: [ChildProjection] = []
            for record in operationIdentities {
                var encoder = CanonicalPayloadDigestFormatV1()
                try encoder.appendOperationIdentity(record.operationIdentity)
                projections.append(ChildProjection(
                    kind: "operation",
                    key: "\(record.operationIdentity.batchIDLowercase)|\(record.operationIdentity.operationIndex)",
                    bytes: encoder.data
                ))
            }
            for record in noteEffects {
                var encoder = CanonicalPayloadDigestFormatV1()
                try ExpectedNoteEffectProjection.validateKinds(record.kinds)
                try encoder.appendProjectedNoteEffect(batchID: record.batchID, noteID: record.noteID, kinds: record.kinds)
                projections.append(ChildProjection(kind: "note-effect", key: record.noteID.uuidString.lowercased(), bytes: encoder.data))
            }
            for record in resultEvidence {
                var encoder = CanonicalPayloadDigestFormatV1()
                try encoder.appendResultEvidence(record.evidence)
                projections.append(ChildProjection(
                    kind: "result",
                    key: "\(record.evidence.noteID.uuidString.lowercased())|\(record.evidence.kind.rawValue)",
                    bytes: encoder.data
                ))
            }
            return projections.sorted()
        }

        private static func identityOrder(_ lhs: OperationIdentityPayload, _ rhs: OperationIdentityPayload) -> Bool {
            if lhs.batchIDLowercase != rhs.batchIDLowercase { return lhs.batchIDLowercase < rhs.batchIDLowercase }
            return lhs.operationIndex < rhs.operationIndex
        }

        private static func identityRecordOrder(
            _ lhs: SyncConvergenceOperationIdentityRecord,
            _ rhs: SyncConvergenceOperationIdentityRecord
        ) -> Bool {
            if lhs.operationIdentity.batchIDLowercase != rhs.operationIdentity.batchIDLowercase {
                return lhs.operationIdentity.batchIDLowercase < rhs.operationIdentity.batchIDLowercase
            }
            return lhs.operationIdentity.operationIndex < rhs.operationIdentity.operationIndex
        }

        private static func resultEvidenceOrder(_ lhs: SyncConvergenceResultEvidence, _ rhs: SyncConvergenceResultEvidence) -> Bool {
            if lhs.noteID != rhs.noteID { return lhs.noteID.uuidString < rhs.noteID.uuidString }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }

        private static func plannedOperationOrder(
            _ lhs: SyncConvergencePlannedBodyOperation,
            _ rhs: SyncConvergencePlannedBodyOperation
        ) -> Bool {
            if lhs.noteID != rhs.noteID { return lhs.noteID.uuidString < rhs.noteID.uuidString }
            return lhs.operationIdentity.operationIndex < rhs.operationIdentity.operationIndex
        }
    }
}

private struct ExpectedNoteEffectProjection: Equatable {
    let batchID: UUID
    let noteID: UUID
    let kinds: [String]

    static func validateKinds(_ kinds: [String]) throws {
        guard SyncConvergenceNoteEffectKindMembership.validate(kinds) else {
            throw SyncConvergenceCanonicalBatchDigest.Error.invalidPayload("noteEffect.kinds")
        }
    }
}

private struct ChildProjection: Equatable, Comparable {
    let kind: String
    let key: String
    let bytes: Data

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
        return lhs.key < rhs.key
    }
}

struct SyncConvergenceAffectedNotesPayloadV1: Codable, Equatable {
    static let version = 1

    let version: Int
    let noteIDsLowercase: [String]

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case noteIDsLowercase = "n"
    }

    init(noteIDs: Set<UUID>) {
        self.version = Self.version
        self.noteIDsLowercase = noteIDs.map { $0.uuidString.lowercased() }.sorted()
    }

    func encodedData() throws -> Data {
        for noteID in noteIDsLowercase {
            try SyncConvergenceContractValidation.validateCanonicalLowercaseUUID(noteID, field: "noteID")
        }
        return try SyncConvergenceStableEncoding.encode(self)
    }

    var noteIDs: Set<UUID> {
        Set(noteIDsLowercase.compactMap(UUID.init(uuidString:)))
    }

    static func decodeData(_ data: Data) throws -> Self {
        let payload = try SyncConvergenceStableEncoding.decode(Self.self, from: data)
        guard payload.version == Self.version else {
            throw SyncConvergenceValidationError.unsupportedEvidenceVersion(
                field: "affectedNotesPayload",
                version: payload.version
            )
        }
        for noteID in payload.noteIDsLowercase {
            try SyncConvergenceContractValidation.validateCanonicalLowercaseUUID(noteID, field: "noteID")
        }
        return payload
    }
}

struct CanonicalCommittedResultDigestPayloadV1 {
    static let formatVersion = 1

    static func digest(plan: SyncConvergenceBatchPlan, sourceBatch: SyncBatch) throws -> String {
        _ = sourceBatch
        return try digest(batchID: plan.batchID, results: results(from: plan))
    }

    static func canonicalBytes(batchID: UUID, results: [CanonicalCommittedResultV1]) throws -> Data {
        var encoder = CanonicalPayloadDigestFormatV1()
        try encoder.appendCommittedResults(batchID: batchID, results: results)
        return encoder.data
    }

    static func digest(batchID: UUID, results: [CanonicalCommittedResultV1]) throws -> String {
        try CanonicalDigestEncoderV1.digest(data: canonicalBytes(batchID: batchID, results: results))
    }

    fileprivate static func results(from plan: SyncConvergenceBatchPlan) -> [CanonicalCommittedResultV1] {
        plan.affectedNotePlans.flatMap { notePlan -> [CanonicalCommittedResultV1] in
            var results: [CanonicalCommittedResultV1] = []
            if let body = notePlan.bodyEffect?.committedBodyResult(noteID: notePlan.noteID) {
                results.append(body)
            }
            if let title = notePlan.titleEffect?.committedTitleResult(noteID: notePlan.noteID) {
                results.append(title)
            }
            if let marks = notePlan.structuralMarkEffect {
                results.append(.structuralMarks(
                    noteID: marks.noteID,
                    preMarkDigest: marks.preMarkDigest,
                    postMarkDigest: marks.postMarkDigest,
                    identities: marks.operationIdentities
                ))
            }
            if let creation = notePlan.creationEffect {
                results.append(.creation(
                    noteID: creation.noteID,
                    folderID: creation.folderID,
                    finalBodyHash: creation.initialBodyHash,
                    titleIdentity: creation.operationIdentity,
                    titleKey: creation.operationIdentity.canonicalReplayKey,
                    creationIdentity: creation.operationIdentity
                ))
            }
            return results
        }.sorted()
    }
}

enum CanonicalCommittedResultV1: Equatable, Comparable {
    case body(noteID: UUID, preHash: String?, finalBodyHash: String, identities: [OperationIdentityPayload])
    case title(noteID: UUID, identity: OperationIdentityPayload, key: CanonicalReplayKeyPayload, finalTitle: String)
    case creation(
        noteID: UUID,
        folderID: UUID?,
        finalBodyHash: String,
        titleIdentity: OperationIdentityPayload,
        titleKey: CanonicalReplayKeyPayload,
        creationIdentity: OperationIdentityPayload
    )
    case reconciliation(
        noteID: UUID,
        identity: OperationIdentityPayload,
        finalBodyHash: String,
        replacementContentHash: String
    )
    case structuralMarks(
        noteID: UUID,
        preMarkDigest: String,
        postMarkDigest: String,
        identities: [OperationIdentityPayload]
    )

    private var noteID: UUID {
        switch self {
        case .body(let noteID, _, _, _),
             .title(let noteID, _, _, _),
             .creation(let noteID, _, _, _, _, _),
             .reconciliation(let noteID, _, _, _),
             .structuralMarks(let noteID, _, _, _):
            return noteID
        }
    }

    private var discriminator: Int {
        switch self {
        case .body:
            return 1
        case .title:
            return 2
        case .creation:
            return 3
        case .reconciliation:
            return 4
        case .structuralMarks:
            return 5
        }
    }

    private var operationIndex: Int {
        switch self {
        case .body(_, _, _, let identities):
            return identities.map(\.operationIndex).min() ?? Int.max
        case .title(_, let identity, _, _):
            return identity.operationIndex
        case .creation(_, _, _, _, _, let identity):
            return identity.operationIndex
        case .reconciliation(_, let identity, _, _):
            return identity.operationIndex
        case .structuralMarks(_, _, _, let identities):
            return identities.map(\.operationIndex).min() ?? Int.max
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.noteID != rhs.noteID { return lhs.noteID.uuidString < rhs.noteID.uuidString }
        if lhs.discriminator != rhs.discriminator { return lhs.discriminator < rhs.discriminator }
        return lhs.operationIndex < rhs.operationIndex
    }
}

enum CanonicalDigestEncoderV1 {
    static func digest(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private extension SyncConvergenceMutableNoteRecord {
    func matchesCreation(_ creation: SyncConvergenceCreationEffect) -> Bool {
        noteID == creation.noteID
            && folderID == creation.folderID
            && title == creation.title
            && body == creation.body
            && createdAt == creation.createdAt
            && modifiedAt == creation.modifiedAt
    }
}

private extension SyncConvergenceNotePlan {
    func rewriteSafetyReceipt(for routing: SyncConvergencePresentationRouting) -> SyncConvergenceRewriteSafetyReceipt? {
        guard routing == .wholeNoteFallback,
              case .reconstructedConflict(let plan) = bodyEffect else { return nil }
        return plan.rewriteSafetyReceipt
    }
    var hasMutableNoteEffect: Bool {
        plannedFinalBody != nil
            || structuralMarkEffect?.didChangeApplicationState == true
            || plannedResultingTitle != nil
            || lifecycleEffect?.verdict == .apply
    }

    var plannedFinalBody: String? {
        switch bodyEffect {
        case .matchingBaseIncremental(let plan):
            return plan.finalBody
        case .reconstructedConflict(let plan):
            return plan.finalBody
        case .anchoredStructural(let plan):
            return plan.finalBody
        case .compatibilityNoopMissingNote, .none:
            return nil
        }
    }

    var plannedFinalBodyHash: String? {
        switch bodyEffect {
        case .matchingBaseIncremental(let plan):
            return plan.finalBodyHash
        case .reconstructedConflict(let plan):
            return plan.finalBodyHash
        case .anchoredStructural(let plan):
            return SyncBatchContentHash.sha256Hex(for: plan.finalBody)
        case .compatibilityNoopMissingNote, .none:
            return nil
        }
    }

    var plannedResultingTitle: String? {
        if let titleEffect, titleEffect.verdict == .apply {
            return titleEffect.resultingTitle
        }
        return nil
    }

    var plannedModifiedAt: Date? {
        if let titleEffect, titleEffect.verdict == .apply {
            let titleModifiedAt = titleEffect.candidateCanonicalKey.modifiedAt
            guard lifecycleEffect?.verdict != .apply else {
                return titleModifiedAt
            }
            return latestBodyModifiedAt.map { max(titleModifiedAt, $0) } ?? titleModifiedAt
        }
        if let lifecycleEffect, lifecycleEffect.verdict == .apply {
            return lifecycleEffect.modifiedAt
        }
        return [latestBodyModifiedAt, structuralMarkEffect?.latestModifiedAt]
            .compactMap { $0 }
            .max()
    }

    var latestBodyModifiedAt: Date? {
        switch bodyEffect {
        case .matchingBaseIncremental(let plan):
            return plan.operations.map { $0.operationIdentity.canonicalReplayKey.modifiedAt }.max()
        case .reconstructedConflict(let plan):
            return plan.retainedOperationAdditions.map { $0.operationIdentity.canonicalReplayKey.modifiedAt }.max()
        case .anchoredStructural(let plan):
            return plan.latestModifiedAt
        case .compatibilityNoopMissingNote, .none:
            return nil
        }
    }

    func noteEffectRecord(batchID: UUID) -> SyncConvergenceNoteEffectRecord {
        let bodyHashes = bodyEffect.hashes
        let titleKeys = titleEffect.map { ($0.priorWinningKey, $0.resultingWinningKey) }
        return SyncConvergenceNoteEffectRecord(
            batchID: batchID,
            noteID: noteID,
            preBodyHash: bodyHashes?.pre,
            postBodyHash: bodyHashes?.post,
            preTitleKey: titleKeys?.0,
            postTitleKey: titleKeys?.1
        )
    }
}

private enum PostCommitPayloadConstructionError: Error {
    case invalidMergePlan(noteID: UUID?)

    var transactionFailure: SyncConvergenceTransactionFailure {
        switch self {
        case .invalidMergePlan(let noteID):
            return .invalidMergePlan(noteID: noteID)
        }
    }
}

private extension SyncConvergenceBodyEffect? {
    var hashes: (pre: String?, post: String?)? {
        switch self {
        case .matchingBaseIncremental(let plan):
            return (plan.initialBodyHash, plan.finalBodyHash)
        case .reconstructedConflict(let plan):
            return (plan.projectedPreMergeCurrentHash, plan.finalBodyHash)
        case .anchoredStructural(let plan):
            return (SyncBatchContentHash.sha256Hex(for: plan.expectedSnapshot.body), SyncBatchContentHash.sha256Hex(for: plan.finalBody))
        case .compatibilityNoopMissingNote, .none:
            return nil
        }
    }
}

private extension SyncConvergenceBodyEffect {
    func committedBodyResult(noteID: UUID) -> CanonicalCommittedResultV1? {
        switch self {
        case .matchingBaseIncremental(let plan):
            return .body(
                noteID: noteID,
                preHash: plan.initialBodyHash,
                finalBodyHash: plan.finalBodyHash,
                identities: plan.operations.map(\.operationIdentity)
            )
        case .reconstructedConflict(let plan):
            return .body(
                noteID: noteID,
                preHash: plan.projectedPreMergeCurrentHash,
                finalBodyHash: plan.finalBodyHash,
                identities: plan.retainedOperationAdditions.map(\.operationIdentity)
            )
        case .anchoredStructural(let plan):
            return .body(
                noteID: noteID,
                preHash: SyncBatchContentHash.sha256Hex(for: plan.expectedSnapshot.body),
                finalBodyHash: SyncBatchContentHash.sha256Hex(for: plan.finalBody),
                identities: plan.operationIdentities
            )
        case .compatibilityNoopMissingNote:
            return nil
        }
    }
}

private extension SyncConvergenceTitleEffect {
    func committedTitleResult(noteID: UUID) -> CanonicalCommittedResultV1? {
        switch verdict {
        case .apply, .idempotent:
            return .title(
                noteID: noteID,
                identity: candidateOperationIdentity,
                key: candidateCanonicalKey,
                finalTitle: resultingTitle
            )
        case .ignoreOlder, .compatibilityNoopMissingNote:
            return nil
        }
    }
}

private extension SyncConvergencePlannedBodyOperation {
    func postCommitOperationPayload() throws -> SyncConvergencePostCommitWorkPayloadV1.IncrementalOperationPayload {
        guard let payloadKind = SyncConvergencePostCommitWorkPayloadV1.IncrementalOperationPayload.Kind(
            rawValue: kind.rawValue
        ) else {
            throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
        }
        // Only matching-base incremental operations reach this payload; those
        // always carry a stable resultContentHash.
        // A nil here means an operation from a conflict-union replay was routed
        // through the incremental post-commit path, which is itself a plan bug.
        guard let resultContentHash else {
            throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
        }

        return SyncConvergencePostCommitWorkPayloadV1.IncrementalOperationPayload(
            noteID: noteID,
            operationIndex: operationIdentity.operationIndex,
            kind: payloadKind,
            utf16Offset: utf16Offset,
            utf16Length: utf16Length,
            text: text,
            expectedText: expectedText,
            baseContentHash: baseContentHash,
            resultContentHash: resultContentHash,
            operationIdentity: operationIdentity
        )
    }

    var retainedOperationRecord: SyncConvergenceRetainedOperationRecord {
        SyncConvergenceRetainedOperationRecord(
            noteID: noteID,
            batchID: UUID(uuidString: operationIdentity.batchIDLowercase) ?? operationIdentity.canonicalReplayKey.batchID,
            originDeviceID: UUID(uuidString: operationIdentity.originDeviceIDLowercase) ?? operationIdentity.canonicalReplayKey.originDeviceID,
            operationIndex: operationIdentity.operationIndex,
            operationKind: kind,
            utf16Offset: utf16Offset,
            utf16Length: utf16Length,
            text: text,
            expectedText: expectedText,
            baseContentHash: baseContentHash,
            resultContentHash: resultContentHash,
            canonicalReplayKey: operationIdentity.canonicalReplayKey,
            modifiedAt: operationIdentity.canonicalReplayKey.modifiedAt
        )
    }
}

private extension SyncConvergenceNotePlan {
    func requiredFinalBodyHash() throws -> String {
        switch bodyEffect {
        case .matchingBaseIncremental(let plan):
            return plan.finalBodyHash
        case .reconstructedConflict(let plan):
            return plan.finalBodyHash
        case .anchoredStructural(let plan):
            return SyncBatchContentHash.sha256Hex(for: plan.finalBody)
        case .compatibilityNoopMissingNote:
            throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
        case nil:
            if let structuralMarkEffect {
                return SyncBatchContentHash.sha256Hex(
                    for: structuralMarkEffect.expectedSnapshot.body
                )
            }
            guard let creationEffect else {
                throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
            }
            return creationEffect.initialBodyHash
        }
    }

    func committedPostBodyHash(for routing: SyncConvergencePresentationRouting) throws -> String {
        if routing == .none || routing == .noteRemoved {
            return String(repeating: "0", count: 64)
        }
        return try requiredFinalBodyHash()
    }

    func expectedPreBodyHash(for routing: SyncConvergencePresentationRouting) throws -> String? {
        switch routing {
        case .none, .noteRemoved:
            return nil
        case .structuralRefresh:
            if case .anchoredStructural(let plan) = bodyEffect {
                return SyncBatchContentHash.sha256Hex(
                    for: plan.expectedSnapshot.body
                )
            }
            if let structuralMarkEffect {
                return SyncBatchContentHash.sha256Hex(
                    for: structuralMarkEffect.expectedSnapshot.body
                )
            }
            throw PostCommitPayloadConstructionError.invalidMergePlan(
                noteID: noteID
            )
        case .incremental:
            switch bodyEffect {
            case .matchingBaseIncremental(let plan):
                return plan.initialBodyHash
            default:
                throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
            }
        case .wholeNoteFallback:
            switch bodyEffect {
            case .reconstructedConflict(let plan):
                return plan.projectedPreMergeCurrentHash
            default:
                throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
            }
        }
    }

    func incrementalPostCommitOperations(
        for routing: SyncConvergencePresentationRouting,
        identityAuthority: [String: PostCommitOperationIdentityAuthority]
    ) throws -> [SyncConvergencePostCommitWorkPayloadV1.IncrementalOperationPayload] {
        guard routing == .incremental else { return [] }
        let operations: [SyncConvergencePlannedBodyOperation]
        switch bodyEffect {
        case .matchingBaseIncremental(let plan):
            operations = plan.operations
        default:
            throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
        }
        guard !operations.isEmpty,
              operations.allSatisfy({ $0.noteID == noteID }) else {
            throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
        }
        let sortedOperations = operations.sorted { $0.operationIdentity.operationIndex < $1.operationIdentity.operationIndex }
        return try sortedOperations.map { operation in
                let key = operation.operationIdentity.planIdentityKey
                guard let authority = identityAuthority[key],
                      authority.identity == operation.operationIdentity,
                      authority.noteID == noteID else {
                    throw PostCommitPayloadConstructionError.invalidMergePlan(noteID: noteID)
                }
                return try operation.postCommitOperationPayload()
            }
    }
}

/// Authoritative note ownership for a source batch/index, resolved independently
/// of the surrounding plan so a swapped-identity plan cannot self-justify.
private struct PostCommitOperationIdentityAuthority {
    let identity: OperationIdentityPayload
    let noteID: UUID
}

private extension CanonicalReplayKeyPayload {
    var batchID: UUID { UUID(uuidString: batchIDLowercase)! }
    var originDeviceID: UUID { UUID(uuidString: originDeviceIDLowercase)! }

    func noteIDFromKnownPlan(_ plan: SyncConvergenceBatchPlan) -> UUID? {
        plan.affectedNotePlans.first { notePlan in
            notePlan.creationEffect?.operationIdentity.canonicalReplayKey == self
                || notePlan.titleEffect?.candidateCanonicalKey == self
                || notePlan.bodyEffect?.containsReplayKey(self) == true
        }?.noteID
    }
}

private extension SyncConvergenceBodyEffect {
    func containsReplayKey(_ key: CanonicalReplayKeyPayload) -> Bool {
        switch self {
        case .matchingBaseIncremental(let plan):
            return plan.operations.contains { $0.operationIdentity.canonicalReplayKey == key }
        case .reconstructedConflict(let plan):
            // orderedOperationIdentities covers every operation in the merged union,
            // including ones already durably retained (and thus intentionally absent
            // from retainedOperationAdditions, which only lists genuinely new rows).
            return plan.orderedOperationIdentities.contains { $0.canonicalReplayKey == key }
        case .anchoredStructural(let plan):
            return plan.operationIdentities.contains { $0.canonicalReplayKey == key }
        case .compatibilityNoopMissingNote(let plan):
            return plan.operationIdentities.contains { $0.canonicalReplayKey == key }
        }
    }
}

private extension SyncConvergenceIncorporatedBatchRecord {
    var projection: SyncConvergenceIncorporatedRootProjection {
        let committedAtOrderingPayloadData = try! CommittedAtOrderingPayload(
            batchID: batchID,
            committedAt: committedAt
        ).encodedEvidenceData()
        return SyncConvergenceIncorporatedRootProjection(
            batchID: batchID,
            originDeviceID: originDeviceID,
            createdAt: createdAt,
            batchSequence: batchSequence,
            schemaVersion: schemaVersion,
            committedAt: committedAt,
            canonicalPayloadDigest: canonicalPayloadDigest,
            canonicalPayloadDigestFormatVersion: canonicalPayloadDigestFormatVersion,
            committedResultDigest: committedResultDigest,
            committedResultDigestFormatVersion: committedResultDigestFormatVersion,
            committedAtOrderingPayloadData: committedAtOrderingPayloadData,
            affectedNotesPayloadData: affectedNotesPayloadData,
            authoritativeChildCount: authoritativeChildCount,
            authoritativeChildBytes: authoritativeChildBytes,
            authoritativeChildrenDigest: authoritativeChildrenDigest,
            postCommitWorkPayloadData: postCommitWorkPayloadData,
            postCommitStatePayloadData: postCommitStatePayloadData
        )
    }
}

extension SyncConvergencePostCommitState {
    func encodedPayloadData() throws -> Data {
        try SyncConvergenceStableEncoding.encode(self)
    }

    static func decodePayloadData(_ data: Data) throws -> Self {
        try SyncConvergenceStableEncoding.decode(Self.self, from: data)
    }
}

extension SyncConvergencePlannedBodyOperation {
    func canonicalEncodedByteCount() throws -> Int {
        var encoder = CanonicalPayloadDigestFormatV1()
        try encoder.appendPlannedOperation(self)
        return encoder.data.count
    }
}

private extension Array where Element == OperationIdentityPayload {
    func uniquedByIdentityKey() -> [OperationIdentityPayload] {
        var seen: Set<String> = []
        return filter { identity in
            let key = "\(identity.batchIDLowercase)|\(identity.operationIndex)"
            guard !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }
}

private extension SyncConvergenceCleanupPlan {
    func merging(_ other: SyncConvergenceCleanupPlan) -> SyncConvergenceCleanupPlan {
        SyncConvergenceCleanupPlan(
            batchIDs: batchIDs.union(other.batchIDs),
            retryQueueCleanup: retryQueueCleanup || other.retryQueueCleanup,
            retryLegacyCleanup: retryLegacyCleanup || other.retryLegacyCleanup,
            retryPresentationRefresh: retryPresentationRefresh || other.retryPresentationRefresh
        )
    }
}
