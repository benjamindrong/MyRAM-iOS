import Foundation
import SwiftData
import AnchoredSequenceCore
import NearbySyncCore

enum MultipeerSyncMessageKind: String, Codable, Equatable, Sendable {
    case legacySyncEnvelope = "myram.legacySyncEnvelope.v1"
    case batchSync = "myram.batchSync.v1"
    case batchAcknowledgement = "myram.batchAcknowledgement.v1"
    case pinnedTextTransfer = "myram.pinnedTextTransfer.v1"
    case pinnedTextTransferAcknowledgement = "myram.pinnedTextTransferAcknowledgement.v1"
    case bootstrapCapability = "myram.bootstrapCapability.v1"
    case bootstrapSnapshot = "myram.bootstrapSnapshot.v1"
    case protectedBootstrapSnapshot = "myram.protectedBootstrapSnapshot.v1"
    case bootstrapAcknowledgement = "myram.bootstrapAcknowledgement.v1"
    case protectedBootstrapAcknowledgement = "myram.protectedBootstrapAcknowledgement.v1"
}

struct SyncPeerBootstrapSnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let folders: [SyncPeerBootstrapFolderSnapshot]
    let notes: [SyncPeerBootstrapNoteSnapshot]
    let historyCoverage: [SyncPeerBootstrapHistoryBatchCoverage]
    // nil denotes the existing body-only protocol. The protected form is not
    // admitted on that wire route: an older peer would ignore unknown fields.
    let pinnedTextSchemaVersion: Int?
    // Notes represented by a pre-transfer baseline cannot cover ordinary history.
    let pendingTransferBaselineNoteIDs: Set<UUID>?
    /// Pins the sender knows were deleted, from its peer-confirmed deletion
    /// baselines. A pin's absence from a projection is never a deletion; only
    /// an exact tombstone can remove an unchanged pin from a receiver.
    let pinnedTextTombstones: [SyncPeerBootstrapPinnedTextTombstone]?

    init(
        id: UUID,
        folders: [SyncPeerBootstrapFolderSnapshot],
        notes: [SyncPeerBootstrapNoteSnapshot],
        historyCoverage: [SyncPeerBootstrapHistoryBatchCoverage] = [],
        pinnedTextSchemaVersion: Int? = nil,
        pendingTransferBaselineNoteIDs: Set<UUID>? = nil,
        pinnedTextTombstones: [SyncPeerBootstrapPinnedTextTombstone]? = nil
    ) {
        self.id = id
        self.folders = folders
        self.notes = notes
        self.pinnedTextSchemaVersion = pinnedTextSchemaVersion
        self.pendingTransferBaselineNoteIDs = pinnedTextSchemaVersion == nil ? nil : (pendingTransferBaselineNoteIDs ?? [])
        self.pinnedTextTombstones = pinnedTextSchemaVersion == nil ? nil
            : (pinnedTextTombstones ?? []).sorted { $0.id.uuidString < $1.id.uuidString }
        self.historyCoverage = historyCoverage.sorted {
            $0.batchID.uuidString < $1.batchID.uuidString
        }
    }

    var protectedNoteIDs: Set<UUID> {
        Set(notes.filter { $0.requiresAtomicPinnedTextBootstrap == true }.map(\.id))
    }

    var wireKind: MultipeerSyncMessageKind {
        pinnedTextSchemaVersion == nil ? .bootstrapSnapshot : .protectedBootstrapSnapshot
    }

    var acknowledgementWireKind: MultipeerSyncMessageKind {
        pinnedTextSchemaVersion == nil ? .bootstrapAcknowledgement : .protectedBootstrapAcknowledgement
    }

    func attachingHistoryCoverage(
        for batches: [SyncBatch],
        includeStructuralMarks: Bool = true
    ) -> Self {
        attachingHistoryCoverage(for: batches, excluding: protectedNoteIDs,
                                 includeStructuralMarks: includeStructuralMarks)
    }

    // Only captured ordinary queue ownership can authorize coverage of a
    // protected current-state snapshot; arbitrary transfer batches cannot.
    func attachingOrdinaryHistoryCoverage(
        for ownership: SyncPeerBootstrapOwnershipCandidate,
        includeStructuralMarks: Bool = true
    ) -> Self {
        attachingHistoryCoverage(for: ownership.canonicalBatches,
            excluding: pendingTransferBaselineNoteIDs ?? protectedNoteIDs,
            includeStructuralMarks: includeStructuralMarks)
    }

    private func attachingHistoryCoverage(for batches: [SyncBatch], excluding excludedNoteIDs: Set<UUID>,
                                          includeStructuralMarks: Bool) -> Self {
        let representedNoteIDs = Set(notes.map(\.id))
        return Self(
            id: id,
            folders: folders,
            notes: notes,
            historyCoverage: batches.compactMap { batch in
                let coverage = SyncPeerBootstrapHistoryBatchCoverage(batch: batch)
                guard coverage.noteIDs.isSubset(of: representedNoteIDs),
                      coverage.noteIDs.isDisjoint(with: excludedNoteIDs),
                      includeStructuralMarks || coverage.structuralMarkOnly != true else {
                    return nil
                }
                return coverage
            },
            pinnedTextSchemaVersion: pinnedTextSchemaVersion,
            pendingTransferBaselineNoteIDs: pendingTransferBaselineNoteIDs,
            pinnedTextTombstones: pinnedTextTombstones
        )
    }

    func attachingPinnedTextTombstones(_ tombstones: [SyncPeerBootstrapPinnedTextTombstone]) -> Self {
        Self(id: id, folders: folders, notes: notes, historyCoverage: historyCoverage,
             pinnedTextSchemaVersion: pinnedTextSchemaVersion,
             pendingTransferBaselineNoteIDs: pendingTransferBaselineNoteIDs,
             pinnedTextTombstones: tombstones)
    }

    func withoutFormattingPayload() -> Self {
        // There is no safe reduced representation of a protected snapshot.
        // The caller must refuse an incompatible peer, not drop a component.
        guard pinnedTextSchemaVersion == nil else { return self }
        return Self(
            id: id,
            folders: folders,
            notes: notes.map { note in
                SyncPeerBootstrapNoteSnapshot(
                    id: note.id,
                    title: note.title,
                    body: note.body,
                    isPinned: note.isPinned,
                    createdAt: note.createdAt,
                    modifiedAt: note.modifiedAt,
                    deletedAt: note.deletedAt,
                    folderID: note.folderID,
                    formatVersion: note.formatVersion,
                    revision: note.revision,
                    visibleUTF16Count: note.visibleUTF16Count,
                    tombstonedUTF16Count: note.tombstonedUTF16Count,
                    payloadByteCount: note.payloadByteCount,
                    statePayloadData: note.statePayloadData
                )
            },
            historyCoverage: historyCoverage.filter {
                $0.structuralMarkOnly != true
            }
        )
    }
}

/// A peer-confirmed pin deletion: the exact text that was deleted and when.
struct SyncPeerBootstrapPinnedTextTombstone: Codable, Equatable, Sendable {
    let id: UUID
    let text: String
    let modifiedAt: Date

    init(id: UUID, text: String, modifiedAt: Date) {
        self.id = id
        self.text = text
        self.modifiedAt = modifiedAt
    }

    init?(_ baseline: SyncRemoteTextBaseline) {
        guard baseline.entityType == .pinnedThought, baseline.field == .pinnedText,
              baseline.isDeleted == true else { return nil }
        self.init(id: baseline.entityID, text: baseline.text, modifiedAt: baseline.modifiedAt)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && NoteSequenceStateExactText.matches(lhs.text, rhs.text) && lhs.modifiedAt == rhs.modifiedAt
    }
}

struct SyncPeerBootstrapHistoryBatchCoverage: Codable, Equatable, Sendable {
    let batchID: SyncBatchID
    let noteIDs: Set<SyncBatchNoteID>
    let anchoredRecoveryChanges: [SyncBatchAnchoredRecoveryChange]?
    let structuralMarkOnly: Bool?
    let structuralMarkOperations: [SyncTextMarkOperation]?
    let structuralMarkModifiedAt: Date?

    init(batchID: SyncBatchID, noteIDs: Set<SyncBatchNoteID>) {
        self.batchID = batchID
        self.noteIDs = noteIDs
        anchoredRecoveryChanges = nil
        structuralMarkOnly = nil
        structuralMarkOperations = nil
        structuralMarkModifiedAt = nil
    }

    init(
        batchID: SyncBatchID,
        noteIDs: Set<SyncBatchNoteID>,
        anchoredRecoveryChanges: [SyncBatchAnchoredRecoveryChange]?
    ) {
        self.batchID = batchID
        self.noteIDs = noteIDs
        self.anchoredRecoveryChanges = anchoredRecoveryChanges
        structuralMarkOnly = nil
        structuralMarkOperations = nil
        structuralMarkModifiedAt = nil
    }

    init(batch: SyncBatch) {
        batchID = batch.id
        noteIDs = Set(batch.changes.map(\.noteID))
        let isStructuralMarkOnly =
            SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes)
                == .structuralMarkV3
        structuralMarkOnly = isStructuralMarkOnly ? true : nil
        if isStructuralMarkOnly,
           batch.changes.count == 1,
           case .noteStructuralMarksChanged(let marks) = batch.changes[0] {
            structuralMarkOperations = marks.operations
            structuralMarkModifiedAt = marks.modifiedAt
        } else {
            structuralMarkOperations = nil
            structuralMarkModifiedAt = nil
        }
        anchoredRecoveryChanges = batch.changes.compactMap { change in
            switch change {
            case .noteBodyTextInsertedAnchored(let insertion): return .insertion(insertion)
            case .noteBodyTextDeletedAnchored(let deletion): return .deletion(deletion)
            default: return nil
            }
        }
    }
}

struct SyncPeerBootstrapCapabilityAnnouncement: Codable, Equatable, Sendable {
    static let currentVersion = 1
    let version: Int
    let structuralMarkSchemaVersion: Int?
    let pinnedTextTransferSchemaVersion: Int?
    /// The sender's canonical batch-schema list ("1,2"). Absent from older
    /// peers, which therefore negotiate v1 only.
    let batchSchemas: String?
    /// The sender process's Verification candidate; never set by production builds.
    /// It travels in the session, not in Multipeer discovery info: a relaunched peer
    /// keeps its archived MCPeerID, so the browser can report an earlier process's
    /// cached discovery record with no later update for the same peer.
    let verificationCandidate: String?

    init(
        version: Int = Self.currentVersion,
        structuralMarkSchemaVersion: Int? =
            SyncStructuralMarkTransportCapability.isEnabled
                ? SyncStructuralMarkTransportSchemaVersion.v1.rawValue
                : nil,
        pinnedTextTransferSchemaVersion: Int? = SyncPinnedTextTransferTransportCapability.isEnabled
            ? SyncPinnedTextTransferTransportCapability.schemaVersion : nil,
        batchSchemas: String? = SyncBatchPeerCapabilityCodec.encode(SyncBatchPeerCapabilityCodec.productionCapability),
        verificationCandidate: String? = nil
    ) {
        self.version = version
        self.batchSchemas = batchSchemas
        self.structuralMarkSchemaVersion = structuralMarkSchemaVersion
        self.pinnedTextTransferSchemaVersion = pinnedTextTransferSchemaVersion
        self.verificationCandidate = verificationCandidate
    }

    /// Missing or malformed schema lists negotiate v1 only.
    var batchCapability: SyncBatchPeerCapability {
        guard let batchSchemas,
              let capability = try? SyncBatchPeerCapabilityCodec.decode(batchSchemas) else { return .v1Only }
        return capability
    }
}

struct SyncPeerBootstrapFolderSnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let modifiedAt: Date
    let parentFolderID: UUID?
}

/// A complete pin projection, not an ordinary marker change or a second outbox.
/// Equality deliberately compares UTF-16 rather than canonically equivalent
/// Swift strings: different source characters cannot establish an exact baseline.
struct SyncPeerBootstrapPinnedText: Codable, Equatable, Sendable {
    let id: UUID
    let text: String
    let order: Int
    let isCollapsed: Bool
    let createdAt: Date
    let modifiedAt: Date
    /// Formatting of exactly `text`; absent when the pin is plain.
    let formatting: PinnedTextFormatting?

    init(id: UUID, text: String, order: Int, isCollapsed: Bool, createdAt: Date, modifiedAt: Date,
         formatting: PinnedTextFormatting?) {
        self.id = id
        self.text = text
        self.order = order
        self.isCollapsed = isCollapsed
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.formatting = formatting
    }

    init(_ pin: PinnedThought) {
        self.init(id: pin.id, text: pin.text, order: pin.order, isCollapsed: pin.isCollapsed,
                  createdAt: pin.createdAt, modifiedAt: pin.modifiedAt, formatting: pin.formatting)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && NoteSequenceStateExactText.matches(lhs.text, rhs.text)
            && lhs.order == rhs.order && lhs.isCollapsed == rhs.isCollapsed
            && lhs.createdAt == rhs.createdAt && lhs.modifiedAt == rhs.modifiedAt
            && lhs.formatting == rhs.formatting
    }
}

struct SyncPeerBootstrapNoteSnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let body: String
    let isPinned: Bool
    let createdAt: Date
    let modifiedAt: Date
    let deletedAt: Date?
    let folderID: UUID?
    let formatVersion: Int
    let revision: UInt64
    let visibleUTF16Count: Int
    let tombstonedUTF16Count: Int
    let payloadByteCount: Int
    let statePayloadData: Data
    let markFormatVersion: Int?
    let markRevision: UInt64?
    let markStatePayloadData: Data?
    // The fence flag is mandatory in the protected schema; pins accompany fenced notes only.
    // An explicitly empty list is distinct from an absent pinned-text state.
    let pinnedText: [SyncPeerBootstrapPinnedText]?
    let requiresAtomicPinnedTextBootstrap: Bool?

    init(
        id: UUID,
        title: String,
        body: String,
        isPinned: Bool,
        createdAt: Date,
        modifiedAt: Date,
        deletedAt: Date?,
        folderID: UUID?,
        formatVersion: Int,
        revision: UInt64,
        visibleUTF16Count: Int,
        tombstonedUTF16Count: Int,
        payloadByteCount: Int,
        statePayloadData: Data,
        markFormatVersion: Int? = nil,
        markRevision: UInt64? = nil,
        markStatePayloadData: Data? = nil,
        pinnedText: [SyncPeerBootstrapPinnedText]? = nil,
        requiresAtomicPinnedTextBootstrap: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.deletedAt = deletedAt
        self.folderID = folderID
        self.formatVersion = formatVersion
        self.revision = revision
        self.visibleUTF16Count = visibleUTF16Count
        self.tombstonedUTF16Count = tombstonedUTF16Count
        self.payloadByteCount = payloadByteCount
        self.statePayloadData = statePayloadData
        self.markFormatVersion = markFormatVersion
        self.markRevision = markRevision
        self.markStatePayloadData = markStatePayloadData
        self.pinnedText = pinnedText
        self.requiresAtomicPinnedTextBootstrap = requiresAtomicPinnedTextBootstrap
    }
}

struct SyncPeerBootstrapAcknowledgement: Codable, Equatable, Sendable {
    let snapshotID: UUID
    let coveredBatchIDs: Set<SyncBatchID>
    /// Exact note sequence-state baselines established while applying the snapshot.
    /// This is deliberately distinct from full snapshot coverage used to prune batches.
    /// Optional decoding preserves v1 wire compatibility; a missing value cannot
    /// authorize anchored synchronization for a nonempty snapshot.
    let coveredNoteIDs: Set<SyncBatchNoteID>?
    let coveredFormattingNoteIDs: Set<SyncBatchNoteID>?
    let coveredFormattingBatchIDs: Set<SyncBatchID>?
    /// Stronger than sequence/formatting coverage: the complete protected note
    /// projection (including metadata) was durably established. Missing means
    /// no legacy full-note retirement authority.
    let coveredLegacyNoteIDs: Set<SyncBatchNoteID>?

    init(
        snapshotID: UUID,
        coveredBatchIDs: Set<SyncBatchID>,
        coveredNoteIDs: Set<SyncBatchNoteID>? = nil,
        coveredFormattingNoteIDs: Set<SyncBatchNoteID>? = nil,
        coveredFormattingBatchIDs: Set<SyncBatchID>? = nil,
        coveredLegacyNoteIDs: Set<SyncBatchNoteID>? = nil
    ) {
        self.snapshotID = snapshotID
        self.coveredBatchIDs = coveredBatchIDs
        self.coveredNoteIDs = coveredNoteIDs
        self.coveredFormattingNoteIDs = coveredFormattingNoteIDs
        self.coveredFormattingBatchIDs = coveredFormattingBatchIDs
        self.coveredLegacyNoteIDs = coveredLegacyNoteIDs
    }

    /// Metadata-only correlation for durable bootstrap coverage and queue release.
    var benchmarkDetail: String {
        let noteIDs = (coveredNoteIDs ?? []).map(\.uuidString).sorted().joined(separator: ",")
        return "snapshotID=\(snapshotID.uuidString);coveredNoteIDs=\(noteIDs)"
    }
}

struct SyncPeerBootstrapApplyDisposition: Equatable, Sendable {
    let coveredBatchIDs: Set<SyncBatchID>
    /// Notes whose exact structural sequence baseline is safe for anchored replay.
    /// This does not imply that title, pin, folder, or other snapshot metadata matched.
    let coveredNoteIDs: Set<SyncBatchNoteID>
    let coveredFormattingNoteIDs: Set<SyncBatchNoteID>
    let coveredFormattingBatchIDs: Set<SyncBatchID>
    let insertedNoteIDs: Set<UUID>
    let presentationRefreshRequired: Bool
    let coveredLegacyNoteIDs: Set<SyncBatchNoteID>

    init(
        coveredBatchIDs: Set<SyncBatchID>,
        coveredNoteIDs: Set<SyncBatchNoteID> = [],
        coveredFormattingNoteIDs: Set<SyncBatchNoteID> = [],
        coveredFormattingBatchIDs: Set<SyncBatchID> = [],
        insertedNoteIDs: Set<UUID>,
        presentationRefreshRequired: Bool,
        coveredLegacyNoteIDs: Set<SyncBatchNoteID> = []
    ) {
        self.coveredBatchIDs = coveredBatchIDs
        self.coveredNoteIDs = coveredNoteIDs
        self.coveredFormattingNoteIDs = coveredFormattingNoteIDs
        self.coveredFormattingBatchIDs = coveredFormattingBatchIDs
        self.insertedNoteIDs = insertedNoteIDs
        self.presentationRefreshRequired = presentationRefreshRequired
        self.coveredLegacyNoteIDs = coveredLegacyNoteIDs
    }
}

enum SyncPeerBootstrapOwnershipError: Error, Equatable {
    case unhealthyUnsentQueue
    case unhealthyLocalObligationQueue
    case conflictingDuplicateBatchID(SyncBatchID)
}

struct SyncPeerBootstrapOwnershipCandidate: Equatable, Sendable {
    let unsentBatches: [SyncBatch]
    let localObligationBatches: [SyncBatch]
    let canonicalBatches: [SyncBatch]

    private let canonicalBatchesByID: [SyncBatchID: SyncBatch]

    init(
        unsentSnapshot: FileBackedSyncBatchQueueSnapshot,
        localObligationSnapshot: FileBackedSyncBatchQueueSnapshot
    ) throws {
        guard Self.permitsCapture(unsentSnapshot.health) else {
            throw SyncPeerBootstrapOwnershipError.unhealthyUnsentQueue
        }
        guard Self.permitsCapture(localObligationSnapshot.health) else {
            throw SyncPeerBootstrapOwnershipError.unhealthyLocalObligationQueue
        }

        try unsentSnapshot.pendingBatches.forEach(
            SyncBatchAnchoredPayloadPolicy.validateDurableAdmission
        )
        try localObligationSnapshot.pendingBatches.forEach(
            SyncBatchAnchoredPayloadPolicy.validateDurableAdmission
        )

        unsentBatches = unsentSnapshot.pendingBatches
        localObligationBatches = localObligationSnapshot.pendingBatches

        var byID: [SyncBatchID: SyncBatch] = [:]
        var ordered: [SyncBatch] = []
        for batch in unsentBatches + localObligationBatches {
            if let existing = byID[batch.id] {
                guard existing == batch else {
                    throw SyncPeerBootstrapOwnershipError.conflictingDuplicateBatchID(batch.id)
                }
                continue
            }
            byID[batch.id] = batch
            ordered.append(batch)
        }
        canonicalBatchesByID = byID
        canonicalBatches = ordered
    }

    var batchIDs: Set<SyncBatchID> {
        Set(canonicalBatchesByID.keys)
    }

    var unsentBatchIDs: Set<SyncBatchID> {
        Set(unsentBatches.map(\.id))
    }

    var localObligationBatchIDs: Set<SyncBatchID> {
        Set(localObligationBatches.map(\.id))
    }

    func canonicalBatch(for batchID: SyncBatchID) -> SyncBatch? {
        canonicalBatchesByID[batchID]
    }

    private static func permitsCapture(_ health: PersistedQueueHealth) -> Bool {
        switch health {
        case .healthy, .fileMissing:
            return true
        case .corrupt, .unsupportedVersion, .unsupportedAnchoredPayload, .readFailed:
            return false
        }
    }
}

struct SyncPeerBootstrapPendingState: Equatable, Sendable {
    let snapshot: SyncPeerBootstrapSnapshot
    private let capturedBatchIDs: Set<SyncBatchID>
    let frozenUnsentBatchIDs: Set<SyncBatchID>
    let frozenLocalObligationBatchIDs: Set<SyncBatchID>
    private let frozenCanonicalBatchesByID: [SyncBatchID: SyncBatch]
    /// IDs the frozen snapshot manifest actually represents. Bootstrap ACKs may
    /// prune only this set, never every batch that happened to be queued at capture.
    let coveredBatchIDs: Set<SyncBatchID>
    /// Structural-mark history represented by this outbound capable snapshot.
    let coveredFormattingBatchIDs: Set<SyncBatchID>
    var acknowledgedBatchIDs: Set<SyncBatchID>
    var acknowledgedFormattingBatchIDs: Set<SyncBatchID>
    var outboundAcknowledgedFormattingNoteIDs: Set<SyncBatchNoteID>
    var withheldHistoricalBatchIDs: Set<SyncBatchID>
    private(set) var sequenceBaselineCoveredNoteIDs: Set<SyncBatchNoteID> = []
    private(set) var hasSequenceBaselineAcknowledgement = false
    var ordinarySyncReady: Bool {
        didSet {
            guard ordinarySyncReady else { return }
            withheldHistoricalBatchIDs = historicalBatchIDsThatRemainWithheld
        }
    }
    var retryAttempt: Int

    init(
        snapshot: SyncPeerBootstrapSnapshot,
        ownershipCandidate: SyncPeerBootstrapOwnershipCandidate,
        withheldHistoricalBatchIDs: Set<SyncBatchID>,
        ordinarySyncReady: Bool,
        retryAttempt: Int
    ) {
        self.snapshot = snapshot
        capturedBatchIDs = ownershipCandidate.batchIDs
        frozenUnsentBatchIDs = ownershipCandidate.unsentBatchIDs
        frozenLocalObligationBatchIDs = ownershipCandidate.localObligationBatchIDs
        frozenCanonicalBatchesByID = Dictionary(
            uniqueKeysWithValues: ownershipCandidate.canonicalBatches.map { ($0.id, $0) }
        )
        coveredBatchIDs = Set(snapshot.historyCoverage.compactMap {
            $0.structuralMarkOnly == true ? nil : $0.batchID
        })
        coveredFormattingBatchIDs = Set(snapshot.historyCoverage.compactMap {
            $0.structuralMarkOnly == true ? $0.batchID : nil
        })
        acknowledgedBatchIDs = []
        acknowledgedFormattingBatchIDs = []
        outboundAcknowledgedFormattingNoteIDs = []
        self.withheldHistoricalBatchIDs = withheldHistoricalBatchIDs
        self.ordinarySyncReady = ordinarySyncReady
        self.retryAttempt = retryAttempt
        if ordinarySyncReady {
            self.withheldHistoricalBatchIDs = historicalBatchIDsThatRemainWithheld
        }
    }

    var snapshotID: UUID { snapshot.id }

    mutating func recordAcknowledgement(
        compatibleBatchIDs: Set<SyncBatchID>,
        formattingBatchIDs: Set<SyncBatchID>,
        formattingNoteIDs: Set<SyncBatchNoteID>
    ) {
        acknowledgedBatchIDs.formUnion(compatibleBatchIDs.intersection(coveredBatchIDs))
        acknowledgedFormattingBatchIDs.formUnion(
            formattingBatchIDs.intersection(coveredFormattingBatchIDs)
        )
        outboundAcknowledgedFormattingNoteIDs.formUnion(
            formattingNoteIDs.intersection(formattingBaselineNoteIDs)
                .intersection(sequenceBaselineCoveredNoteIDs)
        )
        withheldHistoricalBatchIDs = historicalBatchIDsThatRemainWithheld
    }

    func frozenBatch(for batchID: SyncBatchID) -> SyncBatch? {
        frozenCanonicalBatchesByID[batchID]
    }

    mutating func recordSequenceBaselineCoverage(_ noteIDs: Set<SyncBatchNoteID>) {
        hasSequenceBaselineAcknowledgement = true
        sequenceBaselineCoveredNoteIDs.formUnion(noteIDs)
        withheldHistoricalBatchIDs = historicalBatchIDsThatRemainWithheld
    }

    func permitsOrdinarySync(for batch: SyncBatch) -> Bool {
        guard hasSequenceBaselineAcknowledgement,
              !withheldHistoricalBatchIDs.contains(batch.id) else {
            return false
        }
        let uncoveredSnapshotNoteIDs = snapshotNoteIDs
            .subtracting(sequenceBaselineCoveredNoteIDs)
        let batchNoteIDs = Set(batch.changes.map(\.noteID))
        guard batchNoteIDs.isDisjoint(with: uncoveredSnapshotNoteIDs) else { return false }
        if SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes) == .structuralMarkV3 {
            return batchNoteIDs.isSubset(of: outboundAcknowledgedFormattingNoteIDs)
        }
        return true
    }

    func intentionallyWithholdsOrdinarySync(for batch: SyncBatch) -> Bool {
        hasSequenceBaselineAcknowledgement && !permitsOrdinarySync(for: batch)
    }

    private var snapshotNoteIDs: Set<SyncBatchNoteID> {
        Set(snapshot.notes.map(\.id))
    }

    private var formattingBaselineNoteIDs: Set<SyncBatchNoteID> {
        Set(snapshot.notes.compactMap { note in
            note.markFormatVersion == NoteStructuralFormattingPersistence.schemaVersion
                && note.markRevision != nil && note.markStatePayloadData != nil
                ? note.id : nil
        })
    }

    private var historicalBatchIDsThatRemainWithheld: Set<SyncBatchID> {
        let manifested = coveredBatchIDs.union(coveredFormattingBatchIDs)
        let absentFromManifest = capturedBatchIDs.subtracting(manifested)
        let unacknowledgedFormatting = coveredFormattingBatchIDs
            .subtracting(acknowledgedFormattingBatchIDs)
        let emptyManifestBatchIDs = Set(
            snapshot.historyCoverage.compactMap { coverage in
                coverage.noteIDs.isEmpty ? coverage.batchID : nil
            }
        )
        let baselineUnsafeManifestBatchIDs = Set(
            snapshot.historyCoverage.compactMap { coverage in
                coverage.noteIDs.isSubset(of: sequenceBaselineCoveredNoteIDs)
                    ? nil
                    : coverage.batchID
            }
        )
        return absentFromManifest
            .union(emptyManifestBatchIDs)
            .union(baselineUnsafeManifestBatchIDs)
            .union(unacknowledgedFormatting)
    }
}

enum SyncPeerBootstrapError: Error, Equatable {
    case duplicateFolderID(UUID)
    case duplicateNoteID(UUID)
    case duplicateHistoryBatchID(SyncBatchID)
    case historyReferencesMissingNote(SyncBatchNoteID)
    case historyContainsBootstrapRecoveryChange(SyncBatchID)
    case historyEvidenceReferencesUndeclaredNote(SyncBatchNoteID)
    case missingFolder(UUID)
    case missingSequenceState(UUID)
    case invalidSequenceState(UUID)
    case invalidFormattingState(UUID)
    case noteBodyStateMismatch(UUID)
    case conflictingNoteIdentity(UUID)
    case conflictingMissingSequenceState(UUID)
    case destinationContextHasPendingChanges
    case commitVerificationFailed
    case anchoredRecoveryConflict(SyncBatchAnchoredRecoveryRecordKey)
    case atomicPinnedTextBootstrapRequired(UUID)
    case invalidPinnedTextSnapshot(UUID)
    case incompatiblePinnedTextBootstrapSchema
    case conflictingPinnedTextSnapshot(UUID)
    case invalidPinnedTextTombstone(UUID)
}

@MainActor
enum SyncPeerBootstrapSnapshotPersistence {
    static func build(from context: ModelContext, includePinnedText: Bool = false) throws -> SyncPeerBootstrapSnapshot {
        // Protected snapshots must come from one committed body/marker state.
        if includePinnedText && context.hasChanges {
            throw SyncPeerBootstrapError.destinationContextHasPendingChanges
        }
        // A receive transaction can commit through another ModelContext. Do
        // not trust an older registered Note accessor for the durable fence.
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        // A body-only peer can never receive a protected note through any lane,
        // so its body-only snapshot omits exactly those notes. Unrelated notes
        // remain bootstrappable; omitted notes have no coverage and their
        // history stays withheld by the controllers' pinned-text fence.
        let fencedNoteIDs = includePinnedText ? [] : Set(try committed.fetch(FetchDescriptor<Note>())
            .filter { $0.requiresAtomicPinnedTextBootstrap == true }.map(\.id))
        let readContext = includePinnedText ? committed : context
        let folders = try readContext.fetch(FetchDescriptor<Folder>())
        let notes = try readContext.fetch(FetchDescriptor<Note>()).filter { !fencedNoteIDs.contains($0.id) }
        let records = try readContext.fetch(FetchDescriptor<NoteSequenceStateRecord>())
        let recordsByNoteID = Dictionary(grouping: records, by: \.noteID)

        let noteSnapshots = try notes.map { note -> SyncPeerBootstrapNoteSnapshot in
            // The read context may hold a protection the committed read did not.
            if !includePinnedText && note.requiresAtomicPinnedTextBootstrap == true {
                throw SyncPeerBootstrapError.atomicPinnedTextBootstrapRequired(note.id)
            }
            guard let matches = recordsByNoteID[note.id], matches.count == 1,
                  let record = matches.first else {
                throw SyncPeerBootstrapError.missingSequenceState(note.id)
            }
            return try makeNoteSnapshot(note, record: record, includePinnedText: includePinnedText)
        }

        let snapshot = SyncPeerBootstrapSnapshot(
            id: UUID(),
            folders: folders.map {
                SyncPeerBootstrapFolderSnapshot(
                    id: $0.id,
                    name: $0.name,
                    createdAt: $0.createdAt,
                    modifiedAt: $0.modifiedAt,
                    parentFolderID: $0.parentFolder?.id
                )
            }.sorted { $0.id.uuidString < $1.id.uuidString },
            notes: noteSnapshots.sorted { $0.id.uuidString < $1.id.uuidString },
            pinnedTextSchemaVersion: includePinnedText ? SyncPinnedTextTransferTransportCapability.schemaVersion : nil
        )
        if includePinnedText { try validatePinnedText(snapshot) }
        return snapshot
    }

    /// Capture the exact committed note projection before the transfer stages
    /// either half. The same journal transaction will own this replay baseline.
    static func captureTransferBaseline(for note: Note, in context: ModelContext) throws -> SyncPeerBootstrapNoteSnapshot {
        guard !context.hasChanges else {
            throw SyncPeerBootstrapError.destinationContextHasPendingChanges
        }
        let noteID = note.id
        let records = try context.fetch(FetchDescriptor<NoteSequenceStateRecord>(predicate: #Predicate { $0.noteID == noteID }))
        guard records.count == 1, let record = records.first else {
            throw SyncPeerBootstrapError.missingSequenceState(noteID)
        }
        return try makeNoteSnapshot(note, record: record, includePinnedText: true, forceTransferFence: true)
    }

    /// Verify the journal's frozen baseline can replay the exact anchored body
    /// operation, not merely an equivalent visible string. This is not a receipt.
    static func validateTransferBaseline(_ baseline: SyncPeerBootstrapNoteSnapshot,
                                         for transfer: MyRAMPinnedTextTransfer) throws {
        let error = SyncPeerBootstrapError.invalidPinnedTextSnapshot(transfer.noteID)
        guard baseline.id == transfer.noteID, baseline.deletedAt == nil,
              baseline.requiresAtomicPinnedTextBootstrap == true,
              let pins = baseline.pinnedText,
              let evidence = transfer.bodyChanges.first?.evidence,
              let preBody = evidence.preBodySnapshot, let postBody = evidence.postBodySnapshot,
              NoteSequenceStateExactText.matches(baseline.body, preBody) else { throw error }
        try validatePinnedText(.init(id: UUID(), folders: [], notes: [baseline],
            pinnedTextSchemaVersion: SyncPinnedTextTransferTransportCapability.schemaVersion))
        let record = makeRecord(from: baseline)
        let before = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(record: record, noteID: baseline.id)
        guard NoteSequenceStateExactText.matches(before.visibleText, baseline.body) else { throw error }
        let marks = try NoteStructuralFormattingPersistence.decode(record: record, pairedWith: before)
        let marker = try MyRAMSyncPayloadCoding.decodePinnedThought(from: transfer.markerChanges[0].payload)
        let after: SyncTextSequenceState
        switch transfer.bodyChanges[0].change {
        case .noteBodyTextDeletedAnchored(let deletion):
            guard !pins.contains(where: { $0.id == marker.id }) else { throw error }
            after = try SyncBatchAnchoredDeleteReplay.applying(deletion, to: before).sequenceState
        case .noteBodyTextInsertedAnchored(let insertion):
            guard let pin = pins.first(where: { $0.id == marker.id }),
                  NoteSequenceStateExactText.matches(pin.text, marker.text),
                  pin.createdAt == marker.createdAt, pin.modifiedAt <= marker.modifiedAt else { throw error }
            after = try SyncBatchAnchoredInsertReplay.applying(insertion, to: before).sequenceState
        default: throw error
        }
        guard NoteSequenceStateExactText.matches(after.visibleText, postBody), before != after else { throw error }
        if transfer.bodyChanges.count == 2,
           case .noteStructuralMarksChanged(let change) = transfer.bodyChanges[1].change {
            _ = try marks.merging(with: SyncTextMarkState(operations: change.operations)).validating(against: after)
        } else {
            _ = try marks.validating(against: after)
        }
    }

    /// True when the peer's snapshot proves it durably holds every component
    /// of this transfer: its own anchored body operation, its own marker
    /// identity and every one of its structural formatting operations. Each
    /// identity is reserved by the transfer and exists nowhere else, so this is
    /// proof of incorporation, not a matching string. Tombstones and mark
    /// operations are never discarded, so later edits by anyone (a pin edited
    /// or deleted, formatting changed again) do not undo that proof. Missing or
    /// unrecognized evidence for any component never proves the transfer.
    static func snapshot(_ snapshot: SyncPeerBootstrapSnapshot, represents transfer: MyRAMPinnedTextTransfer) -> Bool {
        guard snapshot.pinnedTextSchemaVersion != nil, (1...2).contains(transfer.bodyChanges.count),
              let note = snapshot.notes.first(where: { $0.id == transfer.noteID }), note.deletedAt == nil,
              let pins = note.pinnedText, let markerChange = transfer.markerChanges.first,
              let marker = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: markerChange.payload),
              let state = try? NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                record: makeRecord(from: note), noteID: note.id) else { return false }
        if transfer.bodyChanges.count == 2 {
            guard case .noteStructuralMarksChanged(let formatting) = transfer.bodyChanges[1].change,
                  formatting.noteID == transfer.noteID, !formatting.operations.isEmpty,
                  let marks = try? NoteStructuralFormattingPersistence.decode(record: makeRecord(from: note),
                                                                              pairedWith: state) else { return false }
            let held = Set(marks.operations)
            guard formatting.operations.allSatisfy(held.contains) else { return false }
        }
        switch transfer.bodyChanges.first?.change {
        case .noteBodyTextInsertedAnchored(let change):
            // Unpin: the pin is gone and the transfer's inserted run exists.
            let id = change.payload.operationID
            guard marker.isDeleted, !pins.contains(where: { $0.id == marker.id }),
                  let run = state.runs.first(where: { $0.operationID == id }) else { return false }
            return NoteSequenceStateExactText.matches(run.text, change.text)
        case .noteBodyTextDeletedAnchored(let change):
            // Pin Selection: the transfer's pin identity is known and every
            // targeted element is tombstoned.
            guard !marker.isDeleted,
                  pins.contains(where: { $0.id == marker.id })
                    || (snapshot.pinnedTextTombstones ?? []).contains(where: { $0.id == marker.id }),
                  !change.payload.deletedElementIDSpans.isEmpty else { return false }
            return change.payload.deletedElementIDSpans.allSatisfy { span in
                let end = span.startOffset + span.utf16Length
                let tombstoned = state.fragments
                    .filter { $0.operationID == span.operationID && $0.visibility == .tombstone }
                    .reduce(0) { count, fragment in
                        count + max(0, min(end, fragment.startOffset + fragment.utf16Length)
                            - max(span.startOffset, fragment.startOffset))
                    }
                return span.utf16Length > 0 && tombstoned == span.utf16Length
            }
        default:
            return false
        }
    }

    /// A pending transfer is published only by replay. Bootstrap establishes its
    /// earlier complete note state; it never substitutes the later body/pin state
    /// or claims incorporation of the group. Pending-note history stays withheld.
    static func replacingPendingTransferBaselines(in snapshot: SyncPeerBootstrapSnapshot,
                                                    with baselines: [UUID: SyncPeerBootstrapNoteSnapshot]) throws -> SyncPeerBootstrapSnapshot {
        guard snapshot.pinnedTextSchemaVersion == SyncPinnedTextTransferTransportCapability.schemaVersion,
              snapshot.historyCoverage.isEmpty else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        let currentIDs = Set(snapshot.notes.map(\.id))
        guard Set(baselines.keys).isSubset(of: currentIDs) else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        let notes = try snapshot.notes.map { current -> SyncPeerBootstrapNoteSnapshot in
            guard let baseline = baselines[current.id] else { return current }
            guard current.requiresAtomicPinnedTextBootstrap == true,
                  baseline.requiresAtomicPinnedTextBootstrap == true,
                  baseline.id == current.id, baseline.createdAt == current.createdAt,
                  baseline.deletedAt == nil, current.deletedAt == nil else {
                throw SyncPeerBootstrapError.conflictingPinnedTextSnapshot(current.id)
            }
            return baseline
        }
        let frozen = SyncPeerBootstrapSnapshot(id: snapshot.id, folders: snapshot.folders,
            notes: notes, pinnedTextSchemaVersion: snapshot.pinnedTextSchemaVersion,
            pendingTransferBaselineNoteIDs: Set(baselines.keys),
            pinnedTextTombstones: snapshot.pinnedTextTombstones)
        try validate(frozen)
        return frozen
    }

    private static func makeNoteSnapshot(_ note: Note, record: NoteSequenceStateRecord,
                                         includePinnedText: Bool, forceTransferFence: Bool = false) throws -> SyncPeerBootstrapNoteSnapshot {
        let state: SyncTextSequenceState
        do {
            state = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                record: record,
                noteID: note.id
            )
        } catch {
            throw SyncPeerBootstrapError.invalidSequenceState(note.id)
        }
        guard NoteSequenceStateExactText.matches(state.visibleText, note.content) else {
            throw SyncPeerBootstrapError.noteBodyStateMismatch(note.id)
        }
        do {
            _ = try NoteStructuralFormattingPersistence.decode(
                record: record,
                pairedWith: state
            )
        } catch {
            throw SyncPeerBootstrapError.invalidFormattingState(note.id)
        }
        return SyncPeerBootstrapNoteSnapshot(
            id: note.id,
            title: note.title,
            body: note.content,
            isPinned: note.isPinned ?? false,
            createdAt: note.createdAt,
            modifiedAt: note.modifiedAt,
            deletedAt: note.deletedAt,
            folderID: note.folder?.id,
            formatVersion: record.formatVersion,
            revision: record.revision,
            visibleUTF16Count: record.visibleUTF16Count,
            tombstonedUTF16Count: record.tombstonedUTF16Count,
            payloadByteCount: record.payloadByteCount,
            statePayloadData: record.statePayloadData,
            markFormatVersion: record.markFormatVersion,
            markRevision: record.markRevision,
            markStatePayloadData: record.markStatePayloadData,
            pinnedText: includePinnedText && (forceTransferFence || note.requiresAtomicPinnedTextBootstrap == true)
                ? pinProjection(note) : nil,
            requiresAtomicPinnedTextBootstrap: includePinnedText
                ? (forceTransferFence || note.requiresAtomicPinnedTextBootstrap == true) : nil
        )
    }

    private static func pinProjection(_ note: Note) -> [SyncPeerBootstrapPinnedText] {
        note.pinnedThoughts.map(SyncPeerBootstrapPinnedText.init).sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Per-note pinned-text admission. A note that cannot be admitted is isolated:
    /// it is neither mutated nor covered, and every unrelated note proceeds.
    private struct PinnedTextAdmission {
        /// Never mutated or covered by this snapshot.
        var isolatedNoteIDs: Set<UUID> = []
        /// Existing notes whose pins differ from the peer's projection. The body
        /// merge and pin reconciliation of such a note commit in one save, so a
        /// transferred body change never arrives without its pin state.
        var pinDivergentNoteIDs: Set<UUID> = []
        /// Notes with a local unacknowledged transfer. Their live pins are not
        /// yet published, so they are never reconciled; such a note is covered
        /// only when the snapshot adds no body content the local note lacks.
        /// The transfer's own delivery is not gated on coverage.
        var pendingTransferNoteIDs: Set<UUID> = []
        /// Pins a local pending journal group will still publish. Bootstrap
        /// never overwrites that local intent.
        var pendingPinIDs: Set<UUID> = []
    }

    // Preflight before inserting even a folder or staging an anchored merge.
    // Neither a snapshot's absence nor a matching visible string is authority to
    // remove, replace, or reconstruct an existing pin.
    private static func pinnedTextAdmission(
        _ snapshot: SyncPeerBootstrapSnapshot, notesByID: [UUID: Note], context: ModelContext,
        conflictStore: SyncConflictStore?
    ) throws -> PinnedTextAdmission {
        let committed = ModelContext(context.container)
        committed.autosaveEnabled = false
        let receipts = try committed.fetch(FetchDescriptor<IncorporatedPinnedTextTransfer>())
        let transferBatchIDs = Set(receipts.flatMap { [$0.bodyBatchID] + ($0.markBatchID.map { [$0] } ?? []) })
        guard snapshot.historyCoverage.allSatisfy({ !transferBatchIDs.contains($0.batchID) }) else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        var admission = PinnedTextAdmission()
        let committedNotesByID = Dictionary(grouping: try committed.fetch(FetchDescriptor<Note>()), by: \.id)
        if snapshot.pinnedTextSchemaVersion == nil {
            for remote in snapshot.notes {
                if notesByID[remote.id]?.requiresAtomicPinnedTextBootstrap == true ||
                    committedNotesByID[remote.id]?.contains(where: { $0.requiresAtomicPinnedTextBootstrap == true }) == true {
                    admission.isolatedNoteIDs.insert(remote.id)
                }
            }
            return admission
        }
        guard let conflictStore else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        let intent = try MacLegacyOutboundOwner.pendingPinnedTextIntent(in: context.container)
        admission.pendingTransferNoteIDs = intent.transferNoteIDs
        admission.pendingPinIDs = intent.pinIDs
        let existingPins = try context.fetch(FetchDescriptor<PinnedThought>())
        let pinsByID = Dictionary(grouping: existingPins, by: \.id)
        let committedPinsByID = Dictionary(grouping: try committed.fetch(FetchDescriptor<PinnedThought>()), by: \.id)
        for remote in snapshot.notes {
            let committedNotes = committedNotesByID[remote.id] ?? []
            // A registered note that disagrees with its committed row is a local
            // integrity failure, not peer divergence.
            guard committedNotes.count <= 1,
                  (notesByID[remote.id] == nil) == committedNotes.isEmpty else {
                throw SyncPeerBootstrapError.conflictingPinnedTextSnapshot(remote.id)
            }
            if let local = notesByID[remote.id], let durable = committedNotes.first {
                guard pinProjection(local) == pinProjection(durable),
                      local.requiresAtomicPinnedTextBootstrap == durable.requiresAtomicPinnedTextBootstrap,
                      NoteSequenceStateExactText.matches(local.content, durable.content) else {
                    throw SyncPeerBootstrapError.conflictingPinnedTextSnapshot(remote.id)
                }
            }
            if let local = notesByID[remote.id] {
                guard let pins = remote.pinnedText else {
                    if local.requiresAtomicPinnedTextBootstrap == true { admission.isolatedNoteIDs.insert(remote.id) }
                    continue
                }
                // A remote pin identity owned by another local note is not a
                // divergence that ordinary marker history can reconcile.
                guard pins.allSatisfy({ pin in
                    (pinsByID[pin.id] ?? []).allSatisfy { $0.note?.id == local.id }
                        && (committedPinsByID[pin.id] ?? []).allSatisfy { $0.note?.id == local.id }
                }) else {
                    admission.isolatedNoteIDs.insert(remote.id)
                    continue
                }
                if pinProjection(local) != pins.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
                    admission.pinDivergentNoteIDs.insert(remote.id)
                }
            } else if let pins = remote.pinnedText {
                // A fresh note may only introduce fresh marker identities. A
                // known prior deletion or conflict is not a fresh destination.
                for pin in pins {
                    guard pinsByID[pin.id] == nil, committedPinsByID[pin.id] == nil,
                          !conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: pin.id, field: .pinnedText),
                          try conflictStore.remoteBaselineChecked(entityType: .pinnedThought, entityID: pin.id,
                                                                  field: .pinnedText) == nil else {
                        admission.isolatedNoteIDs.insert(remote.id)
                        break
                    }
                }
            }
        }
        return admission
    }

    private static func sharedBaseline(_ pin: SyncPeerBootstrapPinnedText) -> SyncRemoteTextBaseline {
        SyncRemoteTextBaseline(entityType: .pinnedThought, entityID: pin.id, field: .pinnedText, text: pin.text,
                               richTextContentData: nil, modifiedAt: pin.modifiedAt, originDeviceID: nil)
    }

    /// Deterministic order of two pin projections with equal timestamps, so
    /// both peers choose the same winner.
    private static func precedes(_ lhs: SyncPeerBootstrapPinnedText, _ rhs: SyncPeerBootstrapPinnedText) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let left = (try? encoder.encode(lhs)) ?? Data()
        let right = (try? encoder.encode(rhs)) ?? Data()
        return left.lexicographicallyPrecedes(right)
    }

    /// Reconcile one covered note's pins with the peer's complete projection
    /// from state alone, so convergence never depends on where a change came
    /// from or whether any history for it survives. Every decision is a
    /// symmetric function of the two states and shared baselines, so both
    /// peers reach the same pins:
    /// - text merges three-way against the shared baseline; overlapping edits
    ///   are preserved as a conflict with the local text kept,
    /// - other fields follow the newer modification,
    /// - a pin the receiver lacks is created unless the receiver deleted that
    ///   exact text; an edited pin outlives a deletion of its earlier text,
    /// - a local pin is removed only by an exact tombstone; absence never is,
    /// - a pin with local pending intent or an active conflict is left alone.
    /// No text is discarded: every removal is of text the peer confirmed.
    private static func reconcilePinnedText(
        of note: Note, with remotePins: [SyncPeerBootstrapPinnedText],
        tombstones: [UUID: SyncPeerBootstrapPinnedTextTombstone], pendingPinIDs: Set<UUID>,
        conflictStore: SyncConflictStore, context: ModelContext, effects: inout LegacyIncomingBufferedEffects
    ) throws -> Bool {
        let matches = NoteSequenceStateExactText.matches
        func isUserOwned(_ id: UUID) -> Bool {
            pendingPinIDs.contains(id)
                || conflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: id, field: .pinnedText)
        }
        var changed = false
        for remote in remotePins where !isUserOwned(remote.id) {
            let baseline = try conflictStore.remoteBaselineChecked(entityType: .pinnedThought,
                                                                   entityID: remote.id, field: .pinnedText)
            if let local = note.pinnedThoughts.first(where: { $0.id == remote.id }) {
                let localProjection = SyncPeerBootstrapPinnedText(local)
                guard localProjection != remote else {
                    if baseline == nil { effects.remoteBaselines.append(sharedBaseline(remote)) }
                    continue
                }
                let remoteWins = remote.modifiedAt > local.modifiedAt
                    || (remote.modifiedAt == local.modifiedAt && precedes(remote, localProjection))
                let text: String
                if matches(local.text, remote.text) {
                    text = local.text
                } else if local.text == remote.text {
                    // Canonically equal but not the same code units.
                    text = remoteWins ? remote.text : local.text
                } else {
                    switch SyncThreeWayTextMergePolicy.merge(base: baseline?.isDeleted == true ? nil : baseline?.text,
                                                             local: local.text, remote: remote.text) {
                    case .noOp: text = local.text
                    case .apply(let merged, _): text = merged
                    case .conflict:
                        let now = Date()
                        if let preserved = SyncTextConflictPolicy.conflictIfTextDiverged(
                            entityType: .marker,
                            entityID: remote.id.uuidString, fieldID: SyncConflictField.pinnedText.rawValue,
                            localText: local.text, remoteText: remote.text, remoteData: nil,
                            remoteUpdatedAt: remote.modifiedAt, preservedAt: now) {
                            effects.preservedConflicts.append(SyncConflictVersion(
                                entityType: .pinnedThought, entityID: remote.id, noteID: note.id, field: .pinnedText,
                                localText: local.text, remoteText: remote.text, remoteRichTextContentData: nil,
                                remoteModifiedAt: remote.modifiedAt, preservedAt: preserved.preservedAt,
                                expiresAt: preserved.expiresAt))
                        }
                        continue
                    }
                }
                let winner = remoteWins ? remote : localProjection
                let formatting: PinnedTextFormatting?
                if matches(text, winner.text) {
                    formatting = winner.formatting
                } else if matches(text, local.text) {
                    formatting = local.formatting
                } else if matches(text, remote.text) {
                    formatting = remote.formatting
                } else {
                    formatting = nil
                }
                local.setText(text, formatting: formatting)
                local.order = winner.order
                local.isCollapsed = winner.isCollapsed
                local.createdAt = winner.createdAt
                local.modifiedAt = max(local.modifiedAt, remote.modifiedAt)
                effects.remoteBaselines.append(sharedBaseline(remote))
                changed = true
            } else {
                if let baseline, baseline.isDeleted == true, matches(baseline.text, remote.text) {
                    continue
                }
                let pin = PinnedThought(text: remote.text, order: remote.order)
                pin.id = remote.id
                pin.isCollapsed = remote.isCollapsed
                pin.createdAt = remote.createdAt
                pin.modifiedAt = remote.modifiedAt
                pin.adoptFormatting(remote.formatting)
                context.insert(pin)
                pin.note = note
                if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) { note.pinnedThoughts.append(pin) }
                if baseline?.isDeleted != true { effects.remoteBaselines.append(sharedBaseline(remote)) }
                changed = true
            }
        }
        let remoteIDs = Set(remotePins.map(\.id))
        for local in note.pinnedThoughts where !remoteIDs.contains(local.id) && !isUserOwned(local.id) {
            guard let tombstone = tombstones[local.id], matches(local.text, tombstone.text) else { continue }
            note.pinnedThoughts.removeAll { $0.id == local.id }
            context.delete(local)
            effects.remoteBaselines.append(SyncRemoteTextBaseline(entityType: .pinnedThought, entityID: tombstone.id,
                field: .pinnedText, text: tombstone.text, richTextContentData: nil,
                modifiedAt: tombstone.modifiedAt, originDeviceID: nil, isDeleted: true))
            changed = true
        }
        if changed {
            // Transfers require contiguous order; renumbering is a function of
            // the reconciled set, so both peers derive the same orders.
            let ordered = note.pinnedThoughts.sorted {
                if $0.order != $1.order { return $0.order < $1.order }
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
            for (index, pin) in ordered.enumerated() where pin.order != index { pin.order = index }
        }
        return changed
    }

    /// True only when merging the peer's sequence state would add nothing to the
    /// local state: the peer is at, or behind, the local body lineage.
    private static func localSequenceContains(_ remote: SyncTextSequenceState, record: NoteSequenceStateRecord,
                                              noteID: UUID) -> Bool {
        guard let local = try? NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
            record: record, noteID: noteID),
              let merged = try? local.mergingRetainedLineage(with: remote) else { return false }
        return merged == local
    }

    static func apply(
        _ snapshot: SyncPeerBootstrapSnapshot,
        to context: ModelContext,
        pendingIncomingBatches: FileBackedSyncBatchQueue? = nil,
        anchoredRecoveryStore: FileBackedSyncBatchAnchoredRecoveryStore? = nil,
        structuralConflictStore: SyncConflictStore? = nil,
        structuralConflictSidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        structuralConflictFileIO: SyncBootstrapStructuralConflictFileIO = .live,
        saveContext: (() throws -> Void)? = nil
    ) throws -> SyncPeerBootstrapApplyDisposition {
        try validate(snapshot)
        guard !context.hasChanges else {
            throw SyncPeerBootstrapError.destinationContextHasPendingChanges
        }

        let existingFolders = try context.fetch(FetchDescriptor<Folder>())
        let existingNotes = try context.fetch(FetchDescriptor<Note>())
        let existingRecords = try context.fetch(FetchDescriptor<NoteSequenceStateRecord>())
        var foldersByID = Dictionary(uniqueKeysWithValues: existingFolders.map { ($0.id, $0) })
        let notesByID = Dictionary(uniqueKeysWithValues: existingNotes.map { ($0.id, $0) })
        let recordsByNoteID = Dictionary(grouping: existingRecords, by: \.noteID)
        let admission = try pinnedTextAdmission(snapshot, notesByID: notesByID, context: context,
                                                conflictStore: structuralConflictStore)
        var fullyCoveredNoteIDs: Set<SyncBatchNoteID> = []
        var sequenceBaselineCoveredNoteIDs: Set<SyncBatchNoteID> = []
        var formattingBaselineCoveredNoteIDs: Set<SyncBatchNoteID> = []
        var formattingCoveredBatchIDs: Set<SyncBatchID> = []
        var insertedNoteIDs: Set<UUID> = []
        var bootstrapOwnershipStatesByNoteID: [SyncBatchNoteID: SyncTextSequenceState] = [:]
        var coveredBatchIDs: Set<SyncBatchID> = []
        var didMutate = false
        var stagedStructuralConflicts: [(noteID: UUID, localText: String, localState: SyncTextSequenceState, remoteSnapshot: SyncPeerBootstrapNoteSnapshot)] = []
        // Pin baselines and conflicts commit only after the model save.
        var pinnedTextEffects = LegacyIncomingBufferedEffects()
        let tombstonesByID = Dictionary((snapshot.pinnedTextTombstones ?? []).map { ($0.id, $0) },
                                        uniquingKeysWith: { first, _ in first })
        var didMaterializeStructuralConflict = false

        do {
            for folderSnapshot in snapshot.folders {
                if let existing = foldersByID[folderSnapshot.id] {
                    if existing.name != folderSnapshot.name
                        || existing.createdAt != folderSnapshot.createdAt
                        || existing.modifiedAt != folderSnapshot.modifiedAt
                        || existing.parentFolder?.id != folderSnapshot.parentFolderID {
                        // Folder divergence does not invalidate unrelated note coverage.
                    }
                } else {
                    let folder = Folder(name: folderSnapshot.name)
                    folder.id = folderSnapshot.id
                    folder.createdAt = folderSnapshot.createdAt
                    folder.modifiedAt = folderSnapshot.modifiedAt
                    context.insert(folder)
                    foldersByID[folder.id] = folder
                    didMutate = true
                }
            }

            for folderSnapshot in snapshot.folders where existingFolders.allSatisfy({ $0.id != folderSnapshot.id }) {
                foldersByID[folderSnapshot.id]?.parentFolder = folderSnapshot.parentFolderID.flatMap { foldersByID[$0] }
            }

            for noteSnapshot in snapshot.notes where !admission.isolatedNoteIDs.contains(noteSnapshot.id) {
                let snapshotRecord = makeRecord(from: noteSnapshot)
                if admission.pinDivergentNoteIDs.contains(noteSnapshot.id),
                   admission.pendingTransferNoteIDs.contains(noteSnapshot.id) {
                    guard let records = recordsByNoteID[noteSnapshot.id], records.count == 1,
                          let record = records.first,
                          let remoteState = try? NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                            record: snapshotRecord, noteID: noteSnapshot.id),
                          localSequenceContains(remoteState, record: record, noteID: noteSnapshot.id) else { continue }
                }
                if let note = notesByID[noteSnapshot.id] {
                    guard note.createdAt == noteSnapshot.createdAt else {
                        throw SyncPeerBootstrapError.conflictingNoteIdentity(noteSnapshot.id)
                    }
                    let bodyEquivalent = NoteSequenceStateExactText.matches(
                        note.content,
                        noteSnapshot.body
                    )
                    let visibleEquivalent = note.title == noteSnapshot.title
                        && bodyEquivalent
                        && (note.isPinned ?? false) == noteSnapshot.isPinned
                        && note.modifiedAt == noteSnapshot.modifiedAt
                        && note.deletedAt == noteSnapshot.deletedAt
                        && note.folder?.id == noteSnapshot.folderID
                    let records = recordsByNoteID[note.id] ?? []
                    if records.count == 1, let record = records.first {
                        let localState: SyncTextSequenceState
                        let snapshotState: SyncTextSequenceState
                        do {
                            localState = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                                record: record,
                                noteID: note.id
                            )
                            snapshotState = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                                record: snapshotRecord,
                                noteID: note.id
                            )
                        } catch {
                            throw SyncPeerBootstrapError.invalidSequenceState(note.id)
                        }
                        let exactSequenceBaseline = recordStateExactlyMatches(record, noteSnapshot)
                        if let structuralConflictStore,
                           let persistedStructuralConflict = try structuralConflictStore.bootstrapStructuralConflictRecordChecked(
                            noteID: note.id,
                            sidecarFileURL: structuralConflictSidecarFileURL,
                            fileIO: structuralConflictFileIO
                           ) {
                            didMaterializeStructuralConflict = true
                            let remoteFingerprint = try SyncConflictStore.bootstrapStructuralFingerprint(
                                noteID: note.id,
                                state: snapshotState
                            )
                            let currentLocalFingerprint = try SyncConflictStore.bootstrapStructuralFingerprint(
                                noteID: note.id,
                                state: localState
                            )
                            let structuralConflict: SyncBootstrapStructuralConflictRecord
                            if persistedStructuralConflict.lifecycle == .preparing {
                                structuralConflict = try structuralConflictStore
                                    .resumeBootstrapStructuralConflictPreparationChecked(
                                        persistedStructuralConflict,
                                        currentLocalFingerprint: currentLocalFingerprint,
                                        sidecarFileURL: structuralConflictSidecarFileURL,
                                        fileIO: structuralConflictFileIO
                                    )
                            } else {
                                structuralConflict = persistedStructuralConflict
                            }
                            if (structuralConflict.lifecycle == .active
                                    || structuralConflict.lifecycle == .resolvedLocalAuthority),
                               currentLocalFingerprint == structuralConflict.localStructuralFingerprint,
                               remoteFingerprint == structuralConflict.localStructuralFingerprint {
                                sequenceBaselineCoveredNoteIDs.insert(note.id)
                                bootstrapOwnershipStatesByNoteID[note.id] = snapshotState
                                let formatting = try mergeFormattingBaselineIfPresent(
                                    from: noteSnapshot,
                                    into: note,
                                    in: context
                                )
                                if formatting.covered {
                                    formattingBaselineCoveredNoteIDs.insert(note.id)
                                }
                                if formatting.changed {
                                    didMutate = true
                                }
                                if visibleEquivalent && exactSequenceBaseline {
                                    fullyCoveredNoteIDs.insert(note.id)
                                }
                                try structuralConflictStore.terminalizeBootstrapStructuralConflictIfPeerAdoptedChecked(
                                    noteID: note.id,
                                    adoptedFingerprint: remoteFingerprint,
                                    sidecarFileURL: structuralConflictSidecarFileURL,
                                    fileIO: structuralConflictFileIO
                                )
                            }
                            // Any state other than exact peer adoption remains outside coverage while
                            // this user-owned structural episode is waiting.
                            continue
                        }
                        let localBodyMatchesState = NoteSequenceStateExactText.matches(
                            localState.visibleText,
                            note.content
                        )
                        if localBodyMatchesState && exactSequenceBaseline {
                            sequenceBaselineCoveredNoteIDs.insert(note.id)
                            bootstrapOwnershipStatesByNoteID[note.id] = snapshotState
                        } else if localBodyMatchesState {
                            do {
                                _ = try localState.mergingRetainedLineage(with: snapshotState)
                                let visibleBodyBeforeMerge = note.content
                                let mergeResult = try NoteSequenceStateFullBodyIntegration.mergeRetainedLineage(
                                    of: note,
                                    with: snapshotState,
                                    in: context
                                )
                                sequenceBaselineCoveredNoteIDs.insert(note.id)
                                if case .replaced = mergeResult {
                                    if !NoteSequenceStateExactText.matches(note.content, visibleBodyBeforeMerge) {
                                        note.richTextContentData = nil
                                    }
                                    note.modifiedAt = max(note.modifiedAt, noteSnapshot.modifiedAt)
                                    didMutate = true
                                }
                                bootstrapOwnershipStatesByNoteID[note.id] = snapshotState
                                let isFullyCoveredAfterMerge = note.title == noteSnapshot.title
                                    && NoteSequenceStateExactText.matches(note.content, noteSnapshot.body)
                                    && (note.isPinned ?? false) == noteSnapshot.isPinned
                                    && note.modifiedAt == noteSnapshot.modifiedAt
                                    && note.deletedAt == noteSnapshot.deletedAt
                                    && note.folder?.id == noteSnapshot.folderID
                                    && recordStateExactlyMatches(record, noteSnapshot)
                                if isFullyCoveredAfterMerge {
                                    fullyCoveredNoteIDs.insert(note.id)
                                }
                            } catch SyncTextSequenceMergeError.noSharedRetainedLineage {
                                if structuralConflictStore != nil {
                                    stagedStructuralConflicts.append((
                                        noteID: note.id,
                                        localText: note.content,
                                        localState: localState,
                                        remoteSnapshot: noteSnapshot
                                    ))
                                }
                            }
                        }
                        if sequenceBaselineCoveredNoteIDs.contains(note.id) {
                            let formatting = try mergeFormattingBaselineIfPresent(
                                from: noteSnapshot,
                                into: note,
                                in: context
                            )
                            if formatting.covered {
                                formattingBaselineCoveredNoteIDs.insert(note.id)
                            }
                            if formatting.changed {
                                didMutate = true
                            }
                        }
                        if visibleEquivalent && exactSequenceBaseline {
                            fullyCoveredNoteIDs.insert(note.id)
                        }
                    } else if records.isEmpty {
                        guard bodyEquivalent else {
                            throw SyncPeerBootstrapError.conflictingMissingSequenceState(note.id)
                        }
                        let snapshotState: SyncTextSequenceState
                        do {
                            snapshotState = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                                record: snapshotRecord,
                                noteID: note.id
                            )
                        } catch {
                            throw SyncPeerBootstrapError.invalidSequenceState(note.id)
                        }
                        context.insert(snapshotRecord)
                        sequenceBaselineCoveredNoteIDs.insert(note.id)
                        bootstrapOwnershipStatesByNoteID[note.id] = snapshotState
                        if hasFormattingBaseline(noteSnapshot) {
                            formattingBaselineCoveredNoteIDs.insert(note.id)
                        }
                        if visibleEquivalent {
                            fullyCoveredNoteIDs.insert(note.id)
                        }
                        didMutate = true
                    } else {
                        throw SyncPeerBootstrapError.invalidSequenceState(note.id)
                    }
                } else {
                    let snapshotState: SyncTextSequenceState
                    do {
                        snapshotState = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                            record: snapshotRecord,
                            noteID: noteSnapshot.id
                        )
                    } catch {
                        throw SyncPeerBootstrapError.invalidSequenceState(noteSnapshot.id)
                    }
                    let note = Note(
                        title: noteSnapshot.title,
                        content: noteSnapshot.body,
                        folder: noteSnapshot.folderID.flatMap { foldersByID[$0] }
                    )
                    note.id = noteSnapshot.id
                    note.isPinned = noteSnapshot.isPinned
                    note.createdAt = noteSnapshot.createdAt
                    note.modifiedAt = noteSnapshot.modifiedAt
                    note.deletedAt = noteSnapshot.deletedAt
                    note.requiresAtomicPinnedTextBootstrap = noteSnapshot.requiresAtomicPinnedTextBootstrap
                    context.insert(note)
                    context.insert(snapshotRecord)
                    for projection in noteSnapshot.pinnedText ?? [] {
                        let pin = PinnedThought(text: projection.text, order: projection.order)
                        pin.id = projection.id
                        pin.isCollapsed = projection.isCollapsed
                        pin.createdAt = projection.createdAt
                        pin.modifiedAt = projection.modifiedAt
                        pin.adoptFormatting(projection.formatting)
                        context.insert(pin)
                        pin.note = note
                        if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) {
                            note.pinnedThoughts.append(pin)
                        }
                        pinnedTextEffects.remoteBaselines.append(sharedBaseline(projection))
                    }
                    insertedNoteIDs.insert(note.id)
                    fullyCoveredNoteIDs.insert(note.id)
                    sequenceBaselineCoveredNoteIDs.insert(note.id)
                    if hasFormattingBaseline(noteSnapshot) {
                        formattingBaselineCoveredNoteIDs.insert(note.id)
                    }
                    bootstrapOwnershipStatesByNoteID[note.id] = snapshotState
                    didMutate = true
                }
                if let structuralConflictStore, let remotePins = noteSnapshot.pinnedText,
                   sequenceBaselineCoveredNoteIDs.contains(noteSnapshot.id),
                   let existing = notesByID[noteSnapshot.id],
                   !admission.pendingTransferNoteIDs.contains(noteSnapshot.id),
                   try reconcilePinnedText(of: existing, with: remotePins, tombstones: tombstonesByID,
                                           pendingPinIDs: admission.pendingPinIDs,
                                           conflictStore: structuralConflictStore, context: context,
                                           effects: &pinnedTextEffects) {
                    didMutate = true
                }
                if sequenceBaselineCoveredNoteIDs.contains(noteSnapshot.id),
                   noteSnapshot.requiresAtomicPinnedTextBootstrap == true,
                   let existing = notesByID[noteSnapshot.id],
                   existing.requiresAtomicPinnedTextBootstrap != true {
                    existing.requiresAtomicPinnedTextBootstrap = true
                    didMutate = true
                }
            }

            if didMutate {
                if let saveContext {
                    try saveContext()
                } else {
                    try context.save()
                }
                let committedNotes = try context.fetch(FetchDescriptor<Note>())
                let committedRecords = try context.fetch(FetchDescriptor<NoteSequenceStateRecord>())
                let committedNoteIDs = Set(committedNotes.map(\.id))
                let committedRecordIDs = Set(committedRecords.map(\.noteID))
                guard insertedNoteIDs.isSubset(of: committedNoteIDs),
                      insertedNoteIDs.isSubset(of: committedRecordIDs) else {
                    throw SyncPeerBootstrapError.commitVerificationFailed
                }
            }
            if let structuralConflictStore {
                try structuralConflictStore.commitLegacyIncomingEffectsChecked(pinnedTextEffects)
                for conflict in stagedStructuralConflicts {
                    try structuralConflictStore.materializeBootstrapStructuralConflictChecked(
                        noteID: conflict.noteID,
                        localText: conflict.localText,
                        localState: conflict.localState,
                        remoteSnapshot: conflict.remoteSnapshot,
                        bootstrapSnapshotID: snapshot.id,
                        sidecarFileURL: structuralConflictSidecarFileURL,
                        fileIO: structuralConflictFileIO
                    )
                    didMaterializeStructuralConflict = true
                }
            }
            coveredBatchIDs = Set(snapshot.historyCoverage.compactMap { coverage in
                guard coverage.structuralMarkOnly != true else { return nil }
                return coverage.noteIDs.isSubset(of: fullyCoveredNoteIDs)
                    ? coverage.batchID
                    : nil
            })
            formattingCoveredBatchIDs = Set(
                try snapshot.historyCoverage.compactMap { coverage in
                    guard coverage.structuralMarkOnly == true,
                          coverage.noteIDs.count == 1,
                          let noteID = coverage.noteIDs.first,
                          formattingBaselineCoveredNoteIDs.contains(noteID),
                          let noteSnapshot = snapshot.notes.first(
                            where: { $0.id == noteID }
                          ),
                          try formattingHistoryCoverageIsSatisfied(
                            coverage,
                            by: noteSnapshot
                          ) else {
                        return nil
                    }
                    return coverage.batchID
                }
            )
            if let anchoredRecoveryStore {
                for (noteID, peerSnapshotState) in bootstrapOwnershipStatesByNoteID.sorted(by: {
                    $0.key.uuidString < $1.key.uuidString
                }) {
                    if let pendingIncomingBatches {
                        let ownershipEligibleBatches = try pendingIncomingBatches.pendingBatches.filter { batch in
                            try !hasDurableIncorporationEvidence(for: batch.id, in: context)
                        }
                        try persistBootstrapOwnership(
                            changes: ownershipEligibleBatches.flatMap(\.changes).compactMap {
                                recoveryChange(from: $0, for: noteID)
                            },
                            peerSnapshotState: peerSnapshotState,
                            anchoredRecoveryStore: anchoredRecoveryStore
                        )
                    }
                    let allCoveredBatchIDs = coveredBatchIDs.union(
                        formattingCoveredBatchIDs
                    )
                    let ownershipEligibleCoverage = try snapshot.historyCoverage
                        .filter { !allCoveredBatchIDs.contains($0.batchID) }
                        .filter { coverage in
                            try !hasDurableIncorporationEvidence(for: coverage.batchID, in: context)
                        }
                    try persistBootstrapOwnership(
                        changes: ownershipEligibleCoverage
                            .flatMap { $0.anchoredRecoveryChanges ?? [] }
                            .filter { $0.noteID == noteID },
                        peerSnapshotState: peerSnapshotState,
                        anchoredRecoveryStore: anchoredRecoveryStore
                    )
                }
            }
        } catch {
            context.rollback()
            throw error
        }

        // Sequence coverage alone may describe a merge with different title,
        // folder or pin metadata. Only a durably exact, protected projection
        // can retire a legacy full-note upsert. Compare text by code units.
        let legacyCandidates = fullyCoveredNoteIDs.intersection(sequenceBaselineCoveredNoteIDs)
            .intersection(formattingBaselineCoveredNoteIDs).intersection(snapshot.protectedNoteIDs)
        var coveredLegacyNoteIDs = Set<UUID>()
        if !legacyCandidates.isEmpty {
            let committed = ModelContext(context.container)
            committed.autosaveEnabled = false
            let committedByID = Dictionary(grouping: try committed.fetch(FetchDescriptor<Note>()), by: \.id)
            coveredLegacyNoteIDs = Set(snapshot.notes.compactMap { projection -> UUID? in
                guard legacyCandidates.contains(projection.id), let pins = projection.pinnedText,
                      let matches = committedByID[projection.id], matches.count == 1, let note = matches.first,
                      NoteSequenceStateExactText.matches(note.title, projection.title),
                      NoteSequenceStateExactText.matches(note.content, projection.body),
                      note.createdAt == projection.createdAt, note.modifiedAt == projection.modifiedAt,
                      note.deletedAt == projection.deletedAt, note.folder?.id == projection.folderID,
                      (note.isPinned ?? false) == projection.isPinned,
                      note.requiresAtomicPinnedTextBootstrap == true,
                      pinProjection(note) == pins.sorted(by: { $0.id.uuidString < $1.id.uuidString }) else { return nil }
                return projection.id
            })
        }
        return SyncPeerBootstrapApplyDisposition(
            coveredBatchIDs: coveredBatchIDs,
            coveredNoteIDs: sequenceBaselineCoveredNoteIDs,
            coveredFormattingNoteIDs: formattingBaselineCoveredNoteIDs,
            coveredFormattingBatchIDs: formattingCoveredBatchIDs,
            insertedNoteIDs: insertedNoteIDs,
            presentationRefreshRequired: didMutate || didMaterializeStructuralConflict,
            coveredLegacyNoteIDs: coveredLegacyNoteIDs
        )
    }

    private static func formattingHistoryCoverageIsSatisfied(
        _ coverage: SyncPeerBootstrapHistoryBatchCoverage,
        by note: SyncPeerBootstrapNoteSnapshot
    ) throws -> Bool {
        guard coverage.structuralMarkOnly == true,
              coverage.noteIDs == Set([note.id]),
              let operations = coverage.structuralMarkOperations,
              !operations.isEmpty,
              let modifiedAt = coverage.structuralMarkModifiedAt,
              note.modifiedAt >= modifiedAt,
              hasFormattingBaseline(note) else {
            return false
        }

        let record = makeRecord(from: note)
        let sequence = try NoteSequenceStatePersistenceCodec
            .decodeStructurallyValidatedState(
                record: record,
                noteID: note.id
            )
        let marks = try NoteStructuralFormattingPersistence.decode(
            record: record,
            pairedWith: sequence
        )
        return operations.allSatisfy { marks.operations.contains($0) }
    }

    private static func hasDurableIncorporationEvidence(
        for batchID: SyncBatchID,
        in context: ModelContext
    ) throws -> Bool {
        let requestedBatchID = batchID
        var rootDescriptor = FetchDescriptor<IncorporatedSyncBatch>(
            predicate: #Predicate { $0.batchID == requestedBatchID }
        )
        rootDescriptor.fetchLimit = 1
        if let root = try context.fetch(rootDescriptor).first {
            try SyncConvergencePersistenceValidation.validate(root)
            return true
        }

        var tombstoneDescriptor = FetchDescriptor<IncorporatedBatchTombstone>(
            predicate: #Predicate { $0.batchID == requestedBatchID }
        )
        tombstoneDescriptor.fetchLimit = 1
        if let tombstone = try context.fetch(tombstoneDescriptor).first {
            try SyncConvergencePersistenceValidation.validate(tombstone)
            return true
        }
        return false
    }

    private static func persistBootstrapOwnership(
        changes: [SyncBatchAnchoredRecoveryChange],
        peerSnapshotState: SyncTextSequenceState,
        anchoredRecoveryStore: FileBackedSyncBatchAnchoredRecoveryStore
    ) throws {
        let peerProvenChanges = changes.compactMap { change -> SyncBatchAnchoredRecoveryChange? in
            switch change {
            case .insertion(let insertion):
                let matchingRun = peerSnapshotState.runs.first {
                    $0.operationID == insertion.payload.operationID
                }
                guard let matchingRun,
                      matchingRun.origin.leftElementID == insertion.payload.anchor.leftElementID,
                      matchingRun.origin.rightElementID == insertion.payload.anchor.rightElementID,
                      matchingRun.text == insertion.text else { return nil }
                return .insertion(insertion)
            case .deletion(let deletion):
                guard let replayed = try? SyncBatchAnchoredDeleteReplay.applying(
                    deletion,
                    to: peerSnapshotState
                ).sequenceState,
                      replayed == peerSnapshotState else { return nil }
                return .deletion(deletion)
            case .bootstrap:
                preconditionFailure("Bootstrap recovery evidence is rejected during snapshot validation")
            }
        }

        let snapshot = anchoredRecoveryStore.snapshot()
        guard snapshot.health.permitsOrdinaryMutation else {
            throw SyncBatchAnchoredRecoveryStoreError.unhealthyPersistence
        }
        var transitions: [SyncBatchAnchoredRecoveryStoreTransition] = []
        var changesByKey: [SyncBatchAnchoredRecoveryRecordKey: SyncBatchAnchoredRecoveryChange] = [:]
        for change in peerProvenChanges {
            let key = change.recordKey
            if let queued = changesByKey[key] {
                guard queued == change else {
                    throw SyncPeerBootstrapError.anchoredRecoveryConflict(key)
                }
                continue
            }
            changesByKey[key] = change
            if let existing = snapshot.record(for: key) {
                guard existing.change == change else {
                    throw SyncPeerBootstrapError.anchoredRecoveryConflict(key)
                }
                switch existing.lifecycle {
                case .waiting, .bootstrapOwned:
                    continue
                case .terminalStructuralFailure(let failure)
                    where failure.code == .duplicateRun
                        && failure.evidence.operationID == key.operationID:
                    // The exact peer run match above turns this historical duplicate
                    // quarantine into positive, restart-safe cleanup ownership.
                    let replacement = try SyncBatchAnchoredRecoveryRecord(
                        change: change,
                        lifecycle: .bootstrapOwned
                    )
                    transitions.append(.replace(expected: existing, replacement: replacement))
                    continue
                case .terminalStructuralFailure, .bootstrapContentConflict:
                    throw SyncPeerBootstrapError.anchoredRecoveryConflict(key)
                }
            }
            let record = try SyncBatchAnchoredRecoveryRecord(
                change: change,
                lifecycle: .bootstrapOwned
            )
            transitions.append(.insertExpectedAbsent(record))
        }
        _ = try anchoredRecoveryStore.apply(transitions)
    }

    private static func recoveryChange(
        from change: SyncBatchChange,
        for noteID: SyncBatchNoteID
    ) -> SyncBatchAnchoredRecoveryChange? {
        switch change {
        case .noteBodyTextInsertedAnchored(let insertion) where insertion.noteID == noteID:
            return .insertion(insertion)
        case .noteBodyTextDeletedAnchored(let deletion) where deletion.noteID == noteID:
            return .deletion(deletion)
        default:
            return nil
        }
    }

    private static func validatePinnedText(_ snapshot: SyncPeerBootstrapSnapshot) throws {
        guard snapshot.pinnedTextSchemaVersion == nil ||
              snapshot.pinnedTextSchemaVersion == SyncPinnedTextTransferTransportCapability.schemaVersion else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        var pinIDs = Set<UUID>()
        if snapshot.pinnedTextSchemaVersion == nil {
            guard snapshot.pendingTransferBaselineNoteIDs == nil, snapshot.pinnedTextTombstones == nil else {
                throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
            }
        } else {
            guard let pending = snapshot.pendingTransferBaselineNoteIDs,
                  pending.isSubset(of: snapshot.protectedNoteIDs),
                  snapshot.historyCoverage.allSatisfy({ $0.noteIDs.isDisjoint(with: pending) }) else {
                throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
            }
        }
        for note in snapshot.notes {
            if snapshot.pinnedTextSchemaVersion == nil {
                guard note.pinnedText == nil, note.requiresAtomicPinnedTextBootstrap == nil else {
                    throw SyncPeerBootstrapError.invalidPinnedTextSnapshot(note.id)
                }
            } else {
                guard let fenced = note.requiresAtomicPinnedTextBootstrap,
                      hasFormattingBaseline(note),
                      note.markFormatVersion == NoteStructuralFormattingPersistence.schemaVersion else {
                    throw SyncPeerBootstrapError.invalidPinnedTextSnapshot(note.id)
                }
                guard fenced == (note.pinnedText != nil) else {
                    throw SyncPeerBootstrapError.invalidPinnedTextSnapshot(note.id)
                }
                for pin in note.pinnedText ?? [] {
                    guard pinIDs.insert(pin.id).inserted, pin.order >= 0,
                          pin.createdAt.timeIntervalSinceReferenceDate.isFinite,
                          pin.modifiedAt.timeIntervalSinceReferenceDate.isFinite,
                          pin.modifiedAt >= pin.createdAt else {
                        throw SyncPeerBootstrapError.invalidPinnedTextSnapshot(note.id)
                    }
                }
            }
        }
        // A pin cannot be both live and deleted in one projection.
        var tombstoneIDs = Set<UUID>()
        for tombstone in snapshot.pinnedTextTombstones ?? [] {
            guard tombstoneIDs.insert(tombstone.id).inserted, !pinIDs.contains(tombstone.id),
                  tombstone.modifiedAt.timeIntervalSinceReferenceDate.isFinite else {
                throw SyncPeerBootstrapError.invalidPinnedTextTombstone(tombstone.id)
            }
        }
    }

    private static func validate(_ snapshot: SyncPeerBootstrapSnapshot) throws {
        try validatePinnedText(snapshot)
        let folderIDs = Set(snapshot.folders.map(\.id))
        guard folderIDs.count == snapshot.folders.count else {
            let duplicate = Dictionary(grouping: snapshot.folders, by: \.id).first { $0.value.count > 1 }!.key
            throw SyncPeerBootstrapError.duplicateFolderID(duplicate)
        }
        let noteIDs = Set(snapshot.notes.map(\.id))
        guard noteIDs.count == snapshot.notes.count else {
            let duplicate = Dictionary(grouping: snapshot.notes, by: \.id).first { $0.value.count > 1 }!.key
            throw SyncPeerBootstrapError.duplicateNoteID(duplicate)
        }
        let historyBatchIDs = Set(snapshot.historyCoverage.map(\.batchID))
        guard historyBatchIDs.count == snapshot.historyCoverage.count else {
            let duplicate = Dictionary(grouping: snapshot.historyCoverage, by: \.batchID)
                .first { $0.value.count > 1 }!.key
            throw SyncPeerBootstrapError.duplicateHistoryBatchID(duplicate)
        }
        for coverage in snapshot.historyCoverage {
            if let missingNoteID = coverage.noteIDs.first(where: { !noteIDs.contains($0) }) {
                throw SyncPeerBootstrapError.historyReferencesMissingNote(missingNoteID)
            }
            for change in coverage.anchoredRecoveryChanges ?? [] {
                if case .bootstrap = change {
                    throw SyncPeerBootstrapError.historyContainsBootstrapRecoveryChange(coverage.batchID)
                }
                guard coverage.noteIDs.contains(change.noteID) else {
                    throw SyncPeerBootstrapError.historyEvidenceReferencesUndeclaredNote(change.noteID)
                }
            }
        }
        for folder in snapshot.folders {
            if let parentID = folder.parentFolderID, !folderIDs.contains(parentID) {
                throw SyncPeerBootstrapError.missingFolder(parentID)
            }
        }
        for note in snapshot.notes {
            if let folderID = note.folderID, !folderIDs.contains(folderID) {
                throw SyncPeerBootstrapError.missingFolder(folderID)
            }
            let markFieldCount = [
                note.markFormatVersion != nil,
                note.markRevision != nil,
                note.markStatePayloadData != nil
            ].filter { $0 }.count
            guard markFieldCount == 0 || markFieldCount == 3 else {
                throw SyncPeerBootstrapError.invalidFormattingState(note.id)
            }
            let record = makeRecord(from: note)
            let state: SyncTextSequenceState
            do {
                state = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                    record: record,
                    noteID: note.id
                )
            } catch {
                throw SyncPeerBootstrapError.invalidSequenceState(note.id)
            }
            guard NoteSequenceStateExactText.matches(state.visibleText, note.body) else {
                throw SyncPeerBootstrapError.noteBodyStateMismatch(note.id)
            }
            if hasFormattingBaseline(note) {
                do {
                    _ = try NoteStructuralFormattingPersistence.decode(
                        record: record,
                        pairedWith: state
                    )
                } catch {
                    throw SyncPeerBootstrapError.invalidFormattingState(note.id)
                }
            }
        }
    }

    private static func makeRecord(from note: SyncPeerBootstrapNoteSnapshot) -> NoteSequenceStateRecord {
        NoteSequenceStateRecord(
            noteID: note.id,
            formatVersion: note.formatVersion,
            revision: note.revision,
            visibleUTF16Count: note.visibleUTF16Count,
            tombstonedUTF16Count: note.tombstonedUTF16Count,
            payloadByteCount: note.payloadByteCount,
            statePayloadData: note.statePayloadData,
            markFormatVersion:
                note.markFormatVersion
                    ?? NoteStructuralFormattingPersistence.schemaVersion,
            markRevision: note.markRevision ?? 0,
            markStatePayloadData:
                note.markStatePayloadData
                    ?? NoteStructuralFormattingPersistence.canonicalEmptyPayload
        )
    }

    private static func hasFormattingBaseline(
        _ note: SyncPeerBootstrapNoteSnapshot
    ) -> Bool {
        let presence = [
            note.markFormatVersion != nil,
            note.markRevision != nil,
            note.markStatePayloadData != nil
        ]
        return presence.allSatisfy { $0 }
    }

    private static func mergeFormattingBaselineIfPresent(
        from noteSnapshot: SyncPeerBootstrapNoteSnapshot,
        into note: Note,
        in context: ModelContext
    ) throws -> (covered: Bool, changed: Bool) {
        guard hasFormattingBaseline(noteSnapshot) else {
            return (false, false)
        }

        let localSnapshot = try NoteSequenceStateFullBodyIntegration
            .loadMutationSnapshot(for: note, in: context)
        let remoteRecord = makeRecord(from: noteSnapshot)
        let remoteSequence: SyncTextSequenceState
        let remoteMarks: SyncTextMarkState
        do {
            remoteSequence = try NoteSequenceStatePersistenceCodec
                .decodeStructurallyValidatedState(
                    record: remoteRecord,
                    noteID: note.id
                )
            remoteMarks = try NoteStructuralFormattingPersistence.decode(
                record: remoteRecord,
                pairedWith: remoteSequence
            )
        } catch {
            throw SyncPeerBootstrapError.invalidFormattingState(note.id)
        }

        let mergedMarks: SyncTextMarkState
        do {
            mergedMarks = try localSnapshot.markState.merging(with: remoteMarks)
            try mergedMarks.validating(against: localSnapshot.state)
        } catch {
            throw SyncPeerBootstrapError.invalidFormattingState(note.id)
        }

        let result = try NoteSequenceStateFullBodyIntegration
            .stageStructuralFormattingMutation(
                of: note,
                expected: localSnapshot,
                finalMarkState: mergedMarks,
                in: context
            )
        switch result {
        case .unchanged:
            return (true, false)
        case .replaced:
            note.richTextContentData = nil
            return (true, true)
        }
    }

    private static func recordStateExactlyMatches(
        _ record: NoteSequenceStateRecord,
        _ note: SyncPeerBootstrapNoteSnapshot
    ) -> Bool {
        // revision is a peer-local optimistic-concurrency counter, not part of
        // CRDT structural identity. Equal encoded state plus its derived counts is
        // sufficient to prove the same sequence baseline across peers.
        record.formatVersion == note.formatVersion
            && record.visibleUTF16Count == note.visibleUTF16Count
            && record.tombstonedUTF16Count == note.tombstonedUTF16Count
            && record.payloadByteCount == note.payloadByteCount
            && record.statePayloadData == note.statePayloadData
    }
}

struct MultipeerSyncMessageEnvelope: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let kind: MultipeerSyncMessageKind
    let schemaVersion: Int
    let payload: Data

    init(
        kind: MultipeerSyncMessageKind,
        schemaVersion: Int = Self.currentSchemaVersion,
        payload: Data
    ) {
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.payload = payload
    }

    var canDecodeWithCurrentSchema: Bool {
        schemaVersion <= Self.currentSchemaVersion
    }
}

enum MultipeerSyncMessageCoding {
    static func encodeBatch(_ batch: SyncBatch) throws -> Data {
        try SyncBatchAnchoredPayloadPolicy.validateTransportEncode(batch)
        return try encode(
            kind: .batchSync,
            payload: SyncBatchEnvelopeCodec.encode(batch: batch)
        )
    }

    static func encodePinnedTextTransfer(_ delivery: SyncConvergencePinnedTextTransferDelivery) throws -> Data {
        try delivery.batches.forEach(SyncBatchAnchoredPayloadPolicy.validateTransportEncode)
        return try encode(kind: .pinnedTextTransfer, payload: JSONEncoder().encode(delivery))
    }

    static func decodePinnedTextTransferPayload(_ payload: Data) throws -> SyncConvergencePinnedTextTransferDelivery {
        let delivery = try JSONDecoder().decode(SyncConvergencePinnedTextTransferDelivery.self, from: payload)
        try delivery.batches.forEach(SyncBatchAnchoredPayloadPolicy.validateInbound)
        return delivery
    }

    static func encodePinnedTextTransferAcknowledgement(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement) throws -> Data {
        try encode(kind: .pinnedTextTransferAcknowledgement, payload: JSONEncoder().encode(acknowledgement))
    }

    static func decodeBatchPayload(_ payload: Data) throws -> SyncBatchEnvelope {
        try SyncBatchEnvelopeCodec.decode(payload)
    }

    static func decodeLegacyBootstrapSnapshot(_ payload: Data) throws -> SyncPeerBootstrapSnapshot {
        let snapshot = try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: payload)
        guard snapshot.pinnedTextSchemaVersion == nil,
              snapshot.pendingTransferBaselineNoteIDs == nil,
              snapshot.notes.allSatisfy({ $0.pinnedText == nil && $0.requiresAtomicPinnedTextBootstrap == nil }) else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        return snapshot
    }

    static func decodeProtectedBootstrapSnapshot(_ payload: Data) throws -> SyncPeerBootstrapSnapshot {
        let snapshot = try JSONDecoder().decode(SyncPeerBootstrapSnapshot.self, from: payload)
        guard snapshot.pinnedTextSchemaVersion == SyncPinnedTextTransferTransportCapability.schemaVersion,
              let pending = snapshot.pendingTransferBaselineNoteIDs,
              pending.isSubset(of: snapshot.protectedNoteIDs),
              snapshot.notes.allSatisfy({ note in
                  guard let fenced = note.requiresAtomicPinnedTextBootstrap else { return false }
                  return fenced == (note.pinnedText != nil)
              }),
              snapshot.historyCoverage.allSatisfy({ $0.noteIDs.isDisjoint(with: pending) }) else {
            throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema
        }
        return snapshot
    }

    static func encode(kind: MultipeerSyncMessageKind, payload: Data) throws -> Data {
        if kind == .bootstrapSnapshot { _ = try decodeLegacyBootstrapSnapshot(payload) }
        if kind == .protectedBootstrapSnapshot { _ = try decodeProtectedBootstrapSnapshot(payload) }
        let envelope = MultipeerSyncMessageEnvelope(kind: kind, payload: payload)
        return try JSONEncoder().encode(envelope)
    }

    static func decodeMessage(from data: Data) throws -> MultipeerSyncMessageEnvelope {
        try JSONDecoder().decode(MultipeerSyncMessageEnvelope.self, from: data)
    }
}
