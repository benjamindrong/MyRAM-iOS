// MyRAMSchema.swift
import Foundation
import SwiftData

enum MyRAMMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] = []
    static var stages: [MigrationStage] = []
}

enum MyRAMModelRegistry {
    static let models: [any PersistentModel.Type] = [
        Folder.self,
        Note.self,
        NotePhotoAttachment.self,
        PinnedThought.self,
        NoteContentSnapshot.self,
        RetainedBodyOperation.self,
        ExplicitDeleteProvenance.self,
        IncorporatedSyncBatch.self,
        IncorporatedBatchTombstone.self,
        IncorporatedBatchNoteEffect.self,
        IncorporatedBatchOperationIdentity.self,
        IncorporatedBatchResultEvidence.self,
        IncorporationBlockingReference.self,
        IncorporationContradictionDiagnostic.self,
        NoteTitleWinner.self,
        NoteHistoryCompactionState.self,
        ConvergenceNoteDiagnosticState.self,
        ConvergenceBlockingBatchReference.self,
        ReconciliationEpisode.self,
        ReconciliationCandidateRecord.self,
        ReconciliationCompletionEvidenceRecord.self,
        NoteSequenceStateRecord.self,
        MacLegacyOutboundJournalRecord.self,
        IncorporatedPinnedTextTransfer.self
    ]
}

/// Durable metadata only: no relationship to a note or pin can cascade-delete
/// an outstanding legacy marker, including a complete deletion obligation.
@Model
final class MacLegacyOutboundJournalRecord {
    static let singletonKey = "mac-legacy-marker-outbound-v1"
    @Attribute(.unique) var key: String
    var encodedGroups: Data

    init(encodedGroups: Data) {
        self.key = Self.singletonKey
        self.encodedGroups = encodedGroups
    }
}


/// Permanent duplicate identity and pending marker-baseline obligation for one
/// atomic transfer. The component incorporation records remain the authority for
/// convergence history and post-commit work; this receipt binds them together.
@Model
final class IncorporatedPinnedTextTransfer {
    @Attribute(.unique) var transferID: UUID
    var noteID: UUID
    var originDeviceID: UUID
    var identityDigest: String
    var bodyBatchID: UUID
    var markBatchID: UUID?
    var pendingMarkerBaselines: Data?

    init(transferID: UUID, noteID: UUID, originDeviceID: UUID, identityDigest: String,
         bodyBatchID: UUID, markBatchID: UUID?, pendingMarkerBaselines: Data) {
        self.transferID = transferID
        self.noteID = noteID
        self.originDeviceID = originDeviceID
        self.identityDigest = identityDigest
        self.bodyBatchID = bodyBatchID
        self.markBatchID = markBatchID
        self.pendingMarkerBaselines = pendingMarkerBaselines
    }
}
