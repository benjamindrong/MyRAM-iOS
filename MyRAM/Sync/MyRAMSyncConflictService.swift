import AnchoredSequenceCore
import CryptoKit
import Foundation
import NearbySyncCore
import SwiftData

struct SyncConflictRestoreResult {
    var conflicts: [SyncConflictVersion]
    var resolution: SyncTextConflictResolution
    var note: Note?
    var folder: Folder?
    var pinnedThought: PinnedThought?
    var shouldRefreshActiveNote = false
}

enum MyRAMSyncConflictResolutionError: Error, Equatable {
    case conflictUnavailable
    case duplicateResolution
    case staleStructuralConflict
    case modelSaveFailed
    case baselinePersistenceFailed
    case metadataPublicationFailed
    case terminalPersistenceFailed
}

enum SyncBootstrapStructuralConflictLifecycle: String, Codable, Equatable, Sendable {
    case preparing
    case active
    case resolvedLocalAuthority
    case terminallySuperseded
    case supersededReview
}

enum SyncBootstrapStructuralResolutionChoice: String, Codable, Equatable, Sendable {
    case acceptIncoming
    case keepLocal
    case merged
}

struct SyncBootstrapStructuralResolutionIntent: Codable, Equatable, Sendable {
    let choice: SyncBootstrapStructuralResolutionChoice
    let chosenFingerprint: String
    let rejectedFingerprint: String
    let preparedAt: Date
}

struct SyncBootstrapStructuralResolutionReceipt: Codable, Equatable, Sendable {
    let conflictID: UUID
    let noteID: UUID
    let choice: SyncBootstrapStructuralResolutionChoice
    let chosenFingerprint: String
    let rejectedFingerprint: String
    let resolvedAt: Date
}

struct SyncBootstrapStructuralConflictRecord: Codable, Equatable, Sendable {
    let conflictID: UUID
    let noteID: UUID
    var localText: String
    var localStructuralFingerprint: String
    let remoteText: String
    let remoteStatePayloadData: Data
    let remoteFormatVersion: Int
    let remoteRevision: UInt64
    let remoteVisibleUTF16Count: Int
    let remoteTombstonedUTF16Count: Int
    let remotePayloadByteCount: Int
    let remoteModifiedAt: Date
    let remoteStructuralFingerprint: String
    let bootstrapSnapshotID: UUID
    let preservedAt: Date
    var lifecycle: SyncBootstrapStructuralConflictLifecycle
    var visibleConflict: SyncConflictVersion?
    var pendingResolution: SyncBootstrapStructuralResolutionIntent?
    var localStatePayloadData: Data? = nil
    var reviewedLocalStructuralFingerprint: String? = nil
    var supersededByConflictID: UUID? = nil
}

private struct SyncBootstrapStructuralConflictEnvelope: Codable, Equatable, Sendable {
    static let supportedFormatVersion = 2

    var formatVersion: Int
    var records: [SyncBootstrapStructuralConflictRecord]
    var receipts: [SyncBootstrapStructuralResolutionReceipt]

    static let empty = Self(formatVersion: supportedFormatVersion, records: [], receipts: [])

    func validate() throws {
        guard formatVersion == 1 || formatVersion == Self.supportedFormatVersion else {
            throw SyncBootstrapStructuralConflictStoreError.unsupportedPersistenceVersion
        }
        var recordIDs: Set<UUID> = []
        var actionableNoteIDs: Set<UUID> = []
        var successorIDs: Set<UUID> = []
        for record in records {
            guard recordIDs.insert(record.conflictID).inserted,
                  record.conflictID.isBootstrapStructuralConflictID,
                  record.localStructuralFingerprint.isSHA256Hex,
                  record.remoteStructuralFingerprint.isSHA256Hex,
                  record.remotePayloadByteCount == record.remoteStatePayloadData.count else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            if let visible = record.visibleConflict {
                guard visible.id == record.conflictID,
                      visible.entityType == .note,
                      visible.entityID == record.noteID,
                      visible.noteID == record.noteID,
                      visible.field == .noteContent,
                      visible.localText == record.localText,
                      visible.remoteText == record.remoteText,
                      visible.remoteModifiedAt == record.remoteModifiedAt else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
            }
            switch record.lifecycle {
            case .preparing:
                guard actionableNoteIDs.insert(record.noteID).inserted else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
                break
            case .active, .resolvedLocalAuthority:
                guard record.visibleConflict != nil,
                      actionableNoteIDs.insert(record.noteID).inserted else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
            case .supersededReview:
                guard formatVersion == Self.supportedFormatVersion,
                      record.pendingResolution == nil,
                      record.visibleConflict != nil,
                      let successorID = record.supersededByConflictID,
                      successorIDs.insert(successorID).inserted,
                      let successor = records.first(where: { $0.conflictID == successorID }),
                      successor.noteID == record.noteID,
                      successor.remoteStructuralFingerprint == record.remoteStructuralFingerprint,
                      successor.conflictID != record.conflictID,
                      let reviewedFingerprint = successor.reviewedLocalStructuralFingerprint,
                      try SyncConflictStore.bootstrapStructuralConflictID(
                        noteID: successor.noteID, localFingerprint: reviewedFingerprint,
                        remoteFingerprint: successor.remoteStructuralFingerprint,
                        reviewPredecessorID: record.conflictID
                      ) == successor.conflictID else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
                var visited: Set<UUID> = [record.conflictID]
                var next: SyncBootstrapStructuralConflictRecord? = successor
                while let item = next {
                    guard visited.insert(item.conflictID).inserted else {
                        throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                    }
                    next = item.supersededByConflictID.flatMap { id in records.first { $0.conflictID == id } }
                }
            case .terminallySuperseded:
                guard record.visibleConflict == nil,
                      record.pendingResolution == nil else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
            }
            if record.lifecycle != .supersededReview, record.supersededByConflictID != nil {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            if let payload = record.localStatePayloadData {
                guard let reviewedFingerprint = record.reviewedLocalStructuralFingerprint,
                      SyncConflictStore.bootstrapStructuralFingerprint(noteID: record.noteID, encodedState: payload) == reviewedFingerprint else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
            } else if record.reviewedLocalStructuralFingerprint != nil {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            if let pending = record.pendingResolution {
                guard pending.chosenFingerprint.isSHA256Hex,
                      pending.rejectedFingerprint == record.remoteStructuralFingerprint else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
            }
        }
        var receiptIDs: Set<UUID> = []
        for receipt in receipts {
            guard receiptIDs.insert(receipt.conflictID).inserted,
                  receipt.conflictID.isBootstrapStructuralConflictID,
                  receipt.chosenFingerprint.isSHA256Hex,
                  receipt.rejectedFingerprint.isSHA256Hex else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
            }
        }
    }
}

struct SyncBootstrapStructuralConflictFileIO {
    var fileExists: (String) -> Bool
    var readData: (URL) throws -> Data
    var createDirectory: (URL) throws -> Void
    var writeData: (Data, URL) throws -> Void

    static let live = Self(
        fileExists: { FileManager.default.fileExists(atPath: $0) },
        readData: { try Data(contentsOf: $0) },
        createDirectory: {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
        },
        writeData: { data, url in try data.write(to: url, options: [.atomic]) }
    )
}

enum SyncBootstrapStructuralConflictStoreError: Error, Equatable {
    case unsupportedPersistenceVersion
    case persistenceUnavailable
    case contradictoryEvidence
    case contradictoryReceipt
    case missingStructuralConflict
    case staleStructuralConflict
    case invalidRemoteState
    case visibleConflictPersistenceFailed
}

extension SyncConflictStore {
    static func defaultBootstrapStructuralConflictFileURL() -> URL {
        let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return supportDirectory
            .appendingPathComponent("MyRAM", isDirectory: true)
            .appendingPathComponent("sync-bootstrap-structural-conflicts.json")
    }

    static func bootstrapStructuralFingerprint(
        noteID: UUID,
        state: SyncTextSequenceState
    ) throws -> String {
        let stateBytes = try NoteSequenceStatePersistenceCodec.encode(state: state, noteID: noteID)
        return bootstrapStructuralFingerprint(noteID: noteID, encodedState: stateBytes)
    }

    fileprivate static func bootstrapStructuralFingerprint(noteID: UUID, encodedState stateBytes: Data) -> String {
        var bytes = Data("myram.bootstrap-structural-state.v1".utf8)
        bytes.append(0)
        bytes.append(Data(noteID.uuidString.lowercased().utf8))
        bytes.append(0)
        bytes.append(stateBytes)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    func materializeBootstrapStructuralConflictChecked(
        noteID: UUID,
        localText: String,
        localState: SyncTextSequenceState,
        remoteSnapshot: SyncPeerBootstrapNoteSnapshot,
        bootstrapSnapshotID: UUID,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live,
        now: Date = Date()
    ) throws -> SyncConflictVersion {
        guard remoteSnapshot.id == noteID,
              NoteSequenceStateExactText.matches(localState.visibleText, localText) else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        let remoteState = try validatedBootstrapStructuralRemoteState(remoteSnapshot)
        let localFingerprint = try Self.bootstrapStructuralFingerprint(noteID: noteID, state: localState)
        let remoteFingerprint = try Self.bootstrapStructuralFingerprint(noteID: noteID, state: remoteState)

        var envelope = try loadBootstrapStructuralEnvelopeChecked(
            fileURL: sidecarFileURL,
            fileIO: fileIO
        )

        if let resolvedIndex = envelope.records.firstIndex(where: {
            $0.noteID == noteID
                && $0.lifecycle == .resolvedLocalAuthority
                && $0.localStructuralFingerprint == localFingerprint
                && $0.remoteStructuralFingerprint == remoteFingerprint
        }) {
            let record = envelope.records[resolvedIndex]
            let visible = try ensureBootstrapStructuralVisibleConflictChecked(
                record,
                sidecarFileURL: sidecarFileURL,
                fileIO: fileIO
            )
            return visible
        }

        let conflictID = try Self.bootstrapStructuralConflictID(
            noteID: noteID,
            localFingerprint: localFingerprint,
            remoteFingerprint: remoteFingerprint
        )
        let visibleConflict = SyncConflictVersion(
            id: conflictID,
            entityType: .note,
            entityID: noteID,
            noteID: noteID,
            field: .noteContent,
            localText: localText,
            remoteText: remoteSnapshot.body,
            remoteModifiedAt: remoteSnapshot.modifiedAt,
            preservedAt: now,
            expiresAt: .distantFuture
        )

        if let existingIndex = envelope.records.firstIndex(where: { $0.conflictID == conflictID }) {
            let existing = envelope.records[existingIndex]
            guard existing.noteID == noteID,
                  existing.localText == localText,
                  existing.localStructuralFingerprint == localFingerprint,
                  existing.remoteText == remoteSnapshot.body,
                  existing.remoteStatePayloadData == remoteSnapshot.statePayloadData,
                  existing.remoteFormatVersion == remoteSnapshot.formatVersion,
                  existing.remoteRevision == remoteSnapshot.revision,
                  existing.remoteVisibleUTF16Count == remoteSnapshot.visibleUTF16Count,
                  existing.remoteTombstonedUTF16Count == remoteSnapshot.tombstonedUTF16Count,
                  existing.remotePayloadByteCount == remoteSnapshot.payloadByteCount,
                  existing.remoteModifiedAt == remoteSnapshot.modifiedAt,
                  existing.remoteStructuralFingerprint == remoteFingerprint else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            if existing.lifecycle == .terminallySuperseded {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            if existing.lifecycle == .active || existing.lifecycle == .resolvedLocalAuthority {
                return try ensureBootstrapStructuralVisibleConflictChecked(
                    existing,
                    sidecarFileURL: sidecarFileURL,
                    fileIO: fileIO
                )
            }
            if existing.visibleConflict == nil {
                envelope.records[existingIndex].visibleConflict = visibleConflict
                try saveBootstrapStructuralEnvelopeChecked(
                    envelope,
                    fileURL: sidecarFileURL,
                    fileIO: fileIO
                )
                envelope = try loadBootstrapStructuralEnvelopeChecked(
                    fileURL: sidecarFileURL,
                    fileIO: fileIO
                )
            }
        } else {
            envelope.records.append(SyncBootstrapStructuralConflictRecord(
                conflictID: conflictID,
                noteID: noteID,
                localText: localText,
                localStructuralFingerprint: localFingerprint,
                remoteText: remoteSnapshot.body,
                remoteStatePayloadData: remoteSnapshot.statePayloadData,
                remoteFormatVersion: remoteSnapshot.formatVersion,
                remoteRevision: remoteSnapshot.revision,
                remoteVisibleUTF16Count: remoteSnapshot.visibleUTF16Count,
                remoteTombstonedUTF16Count: remoteSnapshot.tombstonedUTF16Count,
                remotePayloadByteCount: remoteSnapshot.payloadByteCount,
                remoteModifiedAt: remoteSnapshot.modifiedAt,
                remoteStructuralFingerprint: remoteFingerprint,
                bootstrapSnapshotID: bootstrapSnapshotID,
                preservedAt: now,
                lifecycle: .preparing,
                visibleConflict: visibleConflict,
                pendingResolution: nil,
                localStatePayloadData: try NoteSequenceStatePersistenceCodec.encode(state: localState, noteID: noteID),
                reviewedLocalStructuralFingerprint: localFingerprint
            ))
            try saveBootstrapStructuralEnvelopeChecked(
                envelope,
                fileURL: sidecarFileURL,
                fileIO: fileIO
            )
            envelope = try loadBootstrapStructuralEnvelopeChecked(
                fileURL: sidecarFileURL,
                fileIO: fileIO
            )
        }

        guard let preparingIndex = envelope.records.firstIndex(where: { $0.conflictID == conflictID }),
              envelope.records[preparingIndex].lifecycle == .preparing,
              envelope.records[preparingIndex].visibleConflict == visibleConflict else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }

        _ = try resumeBootstrapStructuralConflictPreparationChecked(
            envelope.records[preparingIndex],
            currentLocalFingerprint: localFingerprint,
            sidecarFileURL: sidecarFileURL,
            fileIO: fileIO,
            now: now
        )

        return visibleConflict
    }

    func renewBootstrapStructuralReviewChecked(
        _ record: SyncBootstrapStructuralConflictRecord,
        localText: String,
        localState: SyncTextSequenceState,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live,
        now: Date = Date()
    ) throws -> SyncConflictVersion {
        var envelope = try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
        guard let index = envelope.records.firstIndex(where: { $0.conflictID == record.conflictID }),
              envelope.records[index] == record,
              record.lifecycle == .active || record.lifecycle == .preparing,
              record.pendingResolution == nil,
              !envelope.receipts.contains(where: { $0.conflictID == record.conflictID }),
              NoteSequenceStateExactText.matches(localState.visibleText, localText) else {
            throw SyncBootstrapStructuralConflictStoreError.staleStructuralConflict
        }
        let fingerprint = try Self.bootstrapStructuralFingerprint(noteID: record.noteID, state: localState)
        guard fingerprint != record.localStructuralFingerprint,
              fingerprint != record.remoteStructuralFingerprint else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        let id = try Self.bootstrapStructuralConflictID(
            noteID: record.noteID, localFingerprint: fingerprint, remoteFingerprint: record.remoteStructuralFingerprint,
            reviewPredecessorID: record.conflictID
        )
        guard !envelope.records.contains(where: { $0.conflictID == id }) else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        let visible = SyncConflictVersion(
            id: id, entityType: .note, entityID: record.noteID, noteID: record.noteID, field: .noteContent,
            localText: localText, remoteText: record.remoteText, remoteModifiedAt: record.remoteModifiedAt,
            preservedAt: now, expiresAt: .distantFuture
        )
        // Construct a distinct identity; earlier text and structural evidence remain archived.
        let successor = SyncBootstrapStructuralConflictRecord(
            conflictID: id, noteID: record.noteID, localText: localText, localStructuralFingerprint: fingerprint,
            remoteText: record.remoteText, remoteStatePayloadData: record.remoteStatePayloadData,
            remoteFormatVersion: record.remoteFormatVersion, remoteRevision: record.remoteRevision,
            remoteVisibleUTF16Count: record.remoteVisibleUTF16Count,
            remoteTombstonedUTF16Count: record.remoteTombstonedUTF16Count,
            remotePayloadByteCount: record.remotePayloadByteCount, remoteModifiedAt: record.remoteModifiedAt,
            remoteStructuralFingerprint: record.remoteStructuralFingerprint,
            bootstrapSnapshotID: record.bootstrapSnapshotID, preservedAt: now,
            lifecycle: .preparing, visibleConflict: visible, pendingResolution: nil,
            localStatePayloadData: try NoteSequenceStatePersistenceCodec.encode(state: localState, noteID: record.noteID),
            reviewedLocalStructuralFingerprint: fingerprint
        )
        envelope.formatVersion = SyncBootstrapStructuralConflictEnvelope.supportedFormatVersion
        envelope.records[index].lifecycle = .supersededReview
        envelope.records[index].supersededByConflictID = id
        envelope.records.append(successor)
        try saveBootstrapStructuralEnvelopeChecked(envelope, fileURL: sidecarFileURL, fileIO: fileIO)
        _ = try resumeBootstrapStructuralConflictPreparationChecked(
            successor, currentLocalFingerprint: fingerprint, sidecarFileURL: sidecarFileURL, fileIO: fileIO, now: now
        )
        return visible
    }

    func bootstrapStructuralConflictRecordChecked(
        id: UUID,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live
    ) throws -> SyncBootstrapStructuralConflictRecord? {
        guard id.isBootstrapStructuralConflictID else { return nil }
        return try loadBootstrapStructuralEnvelopeChecked(
            fileURL: sidecarFileURL,
            fileIO: fileIO
        ).records.first { $0.conflictID == id }
    }

    func bootstrapStructuralConflictRecordChecked(
        noteID: UUID,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live
    ) throws -> SyncBootstrapStructuralConflictRecord? {
        let candidates = try loadBootstrapStructuralEnvelopeChecked(
            fileURL: sidecarFileURL,
            fileIO: fileIO
        ).records.filter {
            $0.noteID == noteID
                && ($0.lifecycle == .preparing
                    || $0.lifecycle == .active
                    || $0.lifecycle == .resolvedLocalAuthority)
        }
        guard candidates.count <= 1 else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        return candidates.first
    }

    func resumeBootstrapStructuralConflictPreparationChecked(
        _ record: SyncBootstrapStructuralConflictRecord,
        currentLocalFingerprint: String,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live,
        now: Date = Date()
    ) throws -> SyncBootstrapStructuralConflictRecord {
        guard record.lifecycle == .preparing,
              let visibleConflict = record.visibleConflict,
              record.pendingResolution == nil,
              currentLocalFingerprint == record.localStructuralFingerprint else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }

        var envelope = try loadBootstrapStructuralEnvelopeChecked(
            fileURL: sidecarFileURL,
            fileIO: fileIO
        )
        guard let preparingIndex = envelope.records.firstIndex(where: { $0.conflictID == record.conflictID }),
              envelope.records[preparingIndex] == record else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }

        // The sidecar owns review renewal before the visible legacy store is touched.
        // Resume the exact replacement after a crash at either persistence boundary.
        var ancestorIDs: Set<UUID> = []
        var successorID = record.conflictID
        while let predecessor = envelope.records.first(where: {
            $0.lifecycle == .supersededReview && $0.supersededByConflictID == successorID
        }) {
            guard ancestorIDs.insert(predecessor.conflictID).inserted else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            successorID = predecessor.conflictID
        }
        let previousVisible = activeConflicts().filter { ancestorIDs.contains($0.id) }
        guard previousVisible.count <= 1 else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        if !ancestorIDs.isEmpty {
            try replaceBootstrapStructuralVisibleConflictChecked(previous: previousVisible.first, with: visibleConflict)
        }

        let legacyOutcome: SyncLegacyConflictMaterializationOutcome
        do {
            legacyOutcome = try materializeLegacyConflictChecked(visibleConflict)
        } catch {
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }

        switch legacyOutcome {
        case .active:
            guard activeConflict(id: record.conflictID) == visibleConflict else {
                throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
            }
            envelope.records[preparingIndex].lifecycle = .active
            try saveBootstrapStructuralEnvelopeChecked(
                envelope,
                fileURL: sidecarFileURL,
                fileIO: fileIO
            )

        case .alreadyTerminal:
            let hasTerminalStructuralAuthority = try hasBootstrapStructuralTerminalLocalAuthority(
                for: record,
                in: envelope
            )
            if !hasTerminalStructuralAuthority {
                let baseline: SyncRemoteTextBaseline?
                do {
                    baseline = try remoteBaselineChecked(
                        entityType: .note,
                        entityID: record.noteID,
                        field: .noteContent
                    )
                } catch {
                    throw SyncBootstrapStructuralConflictStoreError.persistenceUnavailable
                }
                guard baseline?.text == record.localText else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
                }
            }
            try finalizeBootstrapStructuralLegacyTerminalLocalAuthorityChecked(
                conflictID: record.conflictID,
                chosenText: record.localText,
                chosenFingerprint: record.localStructuralFingerprint,
                sidecarFileURL: sidecarFileURL,
                fileIO: fileIO,
                now: now
            )

        case .blocked:
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }

        let verified = try loadBootstrapStructuralEnvelopeChecked(
            fileURL: sidecarFileURL,
            fileIO: fileIO
        )
        guard let resumed = verified.records.first(where: { $0.conflictID == record.conflictID }) else {
            throw SyncBootstrapStructuralConflictStoreError.missingStructuralConflict
        }
        switch resumed.lifecycle {
        case .active:
            guard resumed.visibleConflict == visibleConflict,
                  activeConflict(id: record.conflictID) == visibleConflict else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
        case .resolvedLocalAuthority:
            guard resumed.localStructuralFingerprint == record.localStructuralFingerprint,
                  let receipt = verified.receipts.first(where: { $0.conflictID == record.conflictID }),
                  receipt.choice == .keepLocal,
                  receipt.chosenFingerprint == record.localStructuralFingerprint,
                  receipt.rejectedFingerprint == record.remoteStructuralFingerprint else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
            }
        case .preparing, .terminallySuperseded, .supersededReview:
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        return resumed
    }

    private func hasBootstrapStructuralTerminalLocalAuthority(
        for preparing: SyncBootstrapStructuralConflictRecord,
        in envelope: SyncBootstrapStructuralConflictEnvelope
    ) throws -> Bool {
        var provesLocalAuthority = false
        var provesRemoteAuthority = false

        for terminal in envelope.records where
            terminal.noteID == preparing.noteID
                && terminal.lifecycle == .terminallySuperseded
        {
            guard let receipt = envelope.receipts.first(where: {
                $0.conflictID == terminal.conflictID
            }) else {
                continue
            }
            guard receipt.noteID == terminal.noteID else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
            }

            let receiptMatchesTerminalPair =
                (receipt.chosenFingerprint == terminal.localStructuralFingerprint
                    && receipt.rejectedFingerprint == terminal.remoteStructuralFingerprint)
                || (receipt.chosenFingerprint == terminal.remoteStructuralFingerprint
                    && receipt.rejectedFingerprint == terminal.localStructuralFingerprint)
            guard receiptMatchesTerminalPair else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
            }

            if receipt.chosenFingerprint == preparing.localStructuralFingerprint,
               receipt.rejectedFingerprint == preparing.remoteStructuralFingerprint {
                provesLocalAuthority = true
            } else if receipt.chosenFingerprint == preparing.remoteStructuralFingerprint,
                      receipt.rejectedFingerprint == preparing.localStructuralFingerprint {
                provesRemoteAuthority = true
            }
        }

        guard !(provesLocalAuthority && provesRemoteAuthority) else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
        }
        if provesRemoteAuthority {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
        }
        return provesLocalAuthority
    }

    func validatedBootstrapStructuralRemoteState(
        _ record: SyncBootstrapStructuralConflictRecord
    ) throws -> SyncTextSequenceState {
        let snapshot = SyncPeerBootstrapNoteSnapshot(
            id: record.noteID,
            title: "",
            body: record.remoteText,
            isPinned: false,
            createdAt: .distantPast,
            modifiedAt: record.remoteModifiedAt,
            deletedAt: nil,
            folderID: nil,
            formatVersion: record.remoteFormatVersion,
            revision: record.remoteRevision,
            visibleUTF16Count: record.remoteVisibleUTF16Count,
            tombstonedUTF16Count: record.remoteTombstonedUTF16Count,
            payloadByteCount: record.remotePayloadByteCount,
            statePayloadData: record.remoteStatePayloadData
        )
        let state = try validatedBootstrapStructuralRemoteState(snapshot)
        guard try Self.bootstrapStructuralFingerprint(noteID: record.noteID, state: state)
            == record.remoteStructuralFingerprint else {
            throw SyncBootstrapStructuralConflictStoreError.invalidRemoteState
        }
        return state
    }

    func prepareBootstrapStructuralResolutionChecked(
        conflictID: UUID,
        choice: SyncBootstrapStructuralResolutionChoice,
        chosenFingerprint: String,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live,
        now: Date = Date()
    ) throws {
        var envelope = try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
        guard let index = envelope.records.firstIndex(where: { $0.conflictID == conflictID }) else {
            throw SyncBootstrapStructuralConflictStoreError.missingStructuralConflict
        }
        let record = envelope.records[index]
        guard record.lifecycle == .active || record.lifecycle == .resolvedLocalAuthority,
              record.visibleConflict != nil,
              chosenFingerprint.isSHA256Hex else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        if let existing = record.pendingResolution {
            guard existing.choice == choice,
                  existing.chosenFingerprint == chosenFingerprint,
                  existing.rejectedFingerprint == record.remoteStructuralFingerprint else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
            }
            return
        }
        envelope.records[index].pendingResolution = SyncBootstrapStructuralResolutionIntent(
            choice: choice,
            chosenFingerprint: chosenFingerprint,
            rejectedFingerprint: record.remoteStructuralFingerprint,
            preparedAt: now
        )
        try saveBootstrapStructuralEnvelopeChecked(envelope, fileURL: sidecarFileURL, fileIO: fileIO)
    }

    func finalizeBootstrapStructuralLocalAuthorityChecked(
        conflictID: UUID,
        chosenText: String,
        chosenFingerprint: String,
        choice: SyncBootstrapStructuralResolutionChoice,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live,
        now: Date = Date()
    ) throws {
        guard choice == .keepLocal || choice == .merged else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
        }
        var envelope = try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
        guard let index = envelope.records.firstIndex(where: { $0.conflictID == conflictID }) else {
            throw SyncBootstrapStructuralConflictStoreError.missingStructuralConflict
        }
        let record = envelope.records[index]
        guard let pending = record.pendingResolution,
              pending.choice == choice,
              pending.chosenFingerprint == chosenFingerprint,
              pending.rejectedFingerprint == record.remoteStructuralFingerprint else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
        }
        let updatedVisible = SyncConflictVersion(
            id: record.conflictID,
            entityType: .note,
            entityID: record.noteID,
            noteID: record.noteID,
            field: .noteContent,
            localText: chosenText,
            remoteText: record.remoteText,
            remoteModifiedAt: record.remoteModifiedAt,
            preservedAt: record.preservedAt,
            expiresAt: .distantFuture
        )
        upsertBootstrapStructuralReceipt(
            SyncBootstrapStructuralResolutionReceipt(
                conflictID: conflictID,
                noteID: record.noteID,
                choice: choice,
                chosenFingerprint: chosenFingerprint,
                rejectedFingerprint: record.remoteStructuralFingerprint,
                resolvedAt: now
            ),
            in: &envelope
        )
        envelope.records[index].localText = chosenText
        envelope.records[index].localStructuralFingerprint = chosenFingerprint
        envelope.records[index].lifecycle = .resolvedLocalAuthority
        envelope.records[index].visibleConflict = updatedVisible
        envelope.records[index].pendingResolution = nil
        let originalEnvelope = try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
        try saveBootstrapStructuralEnvelopeChecked(envelope, fileURL: sidecarFileURL, fileIO: fileIO)
        do {
            try replaceBootstrapStructuralVisibleConflictChecked(
                previous: record.visibleConflict,
                with: updatedVisible
            )
        } catch {
            try? saveBootstrapStructuralEnvelopeChecked(originalEnvelope, fileURL: sidecarFileURL, fileIO: fileIO)
            throw error
        }
    }

    private func finalizeBootstrapStructuralLegacyTerminalLocalAuthorityChecked(
        conflictID: UUID,
        chosenText: String,
        chosenFingerprint: String,
        sidecarFileURL: URL,
        fileIO: SyncBootstrapStructuralConflictFileIO,
        now: Date
    ) throws {
        var envelope = try loadBootstrapStructuralEnvelopeChecked(
            fileURL: sidecarFileURL,
            fileIO: fileIO
        )
        guard let index = envelope.records.firstIndex(where: { $0.conflictID == conflictID }) else {
            throw SyncBootstrapStructuralConflictStoreError.missingStructuralConflict
        }
        let record = envelope.records[index]
        guard record.lifecycle == .preparing,
              record.visibleConflict != nil,
              record.pendingResolution == nil,
              chosenFingerprint == record.localStructuralFingerprint,
              !envelope.receipts.contains(where: { $0.conflictID == conflictID }) else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
        }

        // The legacy conflict is already durably resolved and the current model
        // still carries this exact local structural fingerprint. The legacy
        // resolution path never installs a peer sequence lineage, so the
        // committed local sequence state is the only durable structural
        // authority available to bootstrap. Record that authority explicitly
        // and wait for exact peer adoption before granting coverage.
        upsertBootstrapStructuralReceipt(
            SyncBootstrapStructuralResolutionReceipt(
                conflictID: conflictID,
                noteID: record.noteID,
                choice: .keepLocal,
                chosenFingerprint: chosenFingerprint,
                rejectedFingerprint: record.remoteStructuralFingerprint,
                resolvedAt: now
            ),
            in: &envelope
        )
        envelope.records[index].localText = chosenText
        envelope.records[index].lifecycle = .resolvedLocalAuthority
        envelope.records[index].pendingResolution = nil
        try saveBootstrapStructuralEnvelopeChecked(
            envelope,
            fileURL: sidecarFileURL,
            fileIO: fileIO
        )
    }

    func finalizeBootstrapStructuralAcceptIncomingChecked(
        conflictID: UUID,
        chosenFingerprint: String,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live,
        now: Date = Date()
    ) throws {
        var envelope = try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
        guard let index = envelope.records.firstIndex(where: { $0.conflictID == conflictID }) else {
            throw SyncBootstrapStructuralConflictStoreError.missingStructuralConflict
        }
        let record = envelope.records[index]
        guard let pending = record.pendingResolution,
              pending.choice == .acceptIncoming,
              pending.chosenFingerprint == chosenFingerprint,
              chosenFingerprint == record.remoteStructuralFingerprint else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
        }
        upsertBootstrapStructuralReceipt(
            SyncBootstrapStructuralResolutionReceipt(
                conflictID: conflictID,
                noteID: record.noteID,
                choice: .acceptIncoming,
                chosenFingerprint: chosenFingerprint,
                rejectedFingerprint: record.localStructuralFingerprint,
                resolvedAt: now
            ),
            in: &envelope
        )
        let receiptEnvelope = envelope
        try saveBootstrapStructuralEnvelopeChecked(receiptEnvelope, fileURL: sidecarFileURL, fileIO: fileIO)

        var terminal = receiptEnvelope
        terminal.records[index].lifecycle = .terminallySuperseded
        terminal.records[index].visibleConflict = nil
        terminal.records[index].pendingResolution = nil
        try saveBootstrapStructuralEnvelopeChecked(terminal, fileURL: sidecarFileURL, fileIO: fileIO)

        if let visible = record.visibleConflict {
            do {
                try commitLegacyIncomingEffectsChecked(LegacyIncomingBufferedEffects(
                    removedResolvedConflicts: [visible]
                ))
            } catch {
                try? saveBootstrapStructuralEnvelopeChecked(receiptEnvelope, fileURL: sidecarFileURL, fileIO: fileIO)
                throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
            }
        }
    }

    func terminalizeBootstrapStructuralConflictIfPeerAdoptedChecked(
        noteID: UUID,
        adoptedFingerprint: String,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live
    ) throws {
        var envelope = try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
        let indices = envelope.records.indices.filter {
            envelope.records[$0].noteID == noteID
                && (envelope.records[$0].lifecycle == .active
                    || envelope.records[$0].lifecycle == .resolvedLocalAuthority)
                && envelope.records[$0].localStructuralFingerprint == adoptedFingerprint
        }
        guard !indices.isEmpty else { return }
        let originalEnvelope = envelope
        var visibleConflicts: [SyncConflictVersion] = []
        for index in indices {
            let record = envelope.records[index]
            switch record.lifecycle {
            case .active:
                guard record.pendingResolution == nil,
                      !envelope.receipts.contains(where: { $0.conflictID == record.conflictID }) else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
                }
            case .resolvedLocalAuthority:
                guard let receipt = envelope.receipts.first(where: { $0.conflictID == record.conflictID }),
                      receipt.chosenFingerprint == adoptedFingerprint else {
                    throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
                }
            case .preparing, .terminallySuperseded, .supersededReview:
                throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
            }
            if let visible = record.visibleConflict {
                visibleConflicts.append(visible)
            }
            envelope.records[index].lifecycle = .terminallySuperseded
            envelope.records[index].visibleConflict = nil
            envelope.records[index].pendingResolution = nil
        }
        try saveBootstrapStructuralEnvelopeChecked(envelope, fileURL: sidecarFileURL, fileIO: fileIO)
        do {
            try commitLegacyIncomingEffectsChecked(LegacyIncomingBufferedEffects(
                removedResolvedConflicts: visibleConflicts
            ))
        } catch {
            try? saveBootstrapStructuralEnvelopeChecked(originalEnvelope, fileURL: sidecarFileURL, fileIO: fileIO)
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }
    }

    func bootstrapStructuralResolutionReceiptChecked(
        conflictID: UUID,
        sidecarFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        fileIO: SyncBootstrapStructuralConflictFileIO = .live
    ) throws -> SyncBootstrapStructuralResolutionReceipt? {
        try loadBootstrapStructuralEnvelopeChecked(fileURL: sidecarFileURL, fileIO: fileIO)
            .receipts.first { $0.conflictID == conflictID }
    }

    private func replaceBootstrapStructuralVisibleConflictChecked(
        previous: SyncConflictVersion?,
        with updated: SyncConflictVersion
    ) throws {
        if activeConflict(id: updated.id) == updated { return }
        let snapshot: SyncConflictStoreSnapshot
        do {
            snapshot = try self.snapshot()
        } catch {
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }
        do {
            try commitLegacyIncomingEffectsChecked(LegacyIncomingBufferedEffects(
                preservedConflicts: [updated],
                removedConflictIDs: previous.map { [$0.id] } ?? []
            ))
            guard activeConflict(id: updated.id) == updated else {
                throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
            }
        } catch {
            do {
                try restore(snapshot)
            } catch {
                throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
            }
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }
    }

    private func ensureBootstrapStructuralVisibleConflictChecked(
        _ record: SyncBootstrapStructuralConflictRecord,
        sidecarFileURL: URL,
        fileIO: SyncBootstrapStructuralConflictFileIO
    ) throws -> SyncConflictVersion {
        guard let visible = record.visibleConflict else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        if activeConflict(id: record.conflictID) == visible {
            return visible
        }

        let legacyOutcome: SyncLegacyConflictMaterializationOutcome
        do {
            legacyOutcome = try materializeLegacyConflictChecked(visible)
        } catch {
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }

        switch legacyOutcome {
        case .active:
            guard activeConflict(id: record.conflictID) == visible else {
                throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
            }

        case .alreadyTerminal:
            guard record.lifecycle == .resolvedLocalAuthority,
                  let receipt = try bootstrapStructuralResolutionReceiptChecked(
                    conflictID: record.conflictID,
                    sidecarFileURL: sidecarFileURL,
                    fileIO: fileIO
                  ),
                  receipt.chosenFingerprint == record.localStructuralFingerprint,
                  receipt.rejectedFingerprint == record.remoteStructuralFingerprint else {
                throw SyncBootstrapStructuralConflictStoreError.contradictoryReceipt
            }

        case .blocked:
            throw SyncBootstrapStructuralConflictStoreError.visibleConflictPersistenceFailed
        }
        return visible
    }

    private func validatedBootstrapStructuralRemoteState(
        _ snapshot: SyncPeerBootstrapNoteSnapshot
    ) throws -> SyncTextSequenceState {
        let record = NoteSequenceStateRecord(
            noteID: snapshot.id,
            formatVersion: snapshot.formatVersion,
            revision: snapshot.revision,
            visibleUTF16Count: snapshot.visibleUTF16Count,
            tombstonedUTF16Count: snapshot.tombstonedUTF16Count,
            payloadByteCount: snapshot.payloadByteCount,
            statePayloadData: snapshot.statePayloadData
        )
        do {
            let state = try NoteSequenceStatePersistenceCodec.decodeStructurallyValidatedState(
                record: record,
                noteID: snapshot.id
            )
            guard NoteSequenceStateExactText.matches(state.visibleText, snapshot.body) else {
                throw SyncBootstrapStructuralConflictStoreError.invalidRemoteState
            }
            return state
        } catch let error as SyncBootstrapStructuralConflictStoreError {
            throw error
        } catch {
            throw SyncBootstrapStructuralConflictStoreError.invalidRemoteState
        }
    }

    fileprivate static func bootstrapStructuralConflictID(
        noteID: UUID,
        localFingerprint: String,
        remoteFingerprint: String,
        reviewPredecessorID: UUID? = nil
    ) throws -> UUID {
        guard localFingerprint.isSHA256Hex, remoteFingerprint.isSHA256Hex else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        let domain = reviewPredecessorID == nil
            ? "myram.bootstrap-structural-conflict.id.v1"
            : "myram.bootstrap-structural-review.id.v2"
        var data = Data(domain.utf8)
        data.append(0)
        data.append(Data(noteID.uuidString.lowercased().utf8))
        data.append(0)
        data.append(Data(localFingerprint.utf8))
        data.append(0)
        data.append(Data(remoteFingerprint.utf8))
        if let predecessor = reviewPredecessorID {
            data.append(0)
            data.append(Data(predecessor.uuidString.lowercased().utf8))
        }
        var bytes = Array(SHA256.hash(data: data).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x90
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let value = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
        guard let uuid = UUID(uuidString: value), uuid.isBootstrapStructuralConflictID else {
            throw SyncBootstrapStructuralConflictStoreError.contradictoryEvidence
        }
        return uuid
    }

    private func loadBootstrapStructuralEnvelopeChecked(
        fileURL: URL,
        fileIO: SyncBootstrapStructuralConflictFileIO
    ) throws -> SyncBootstrapStructuralConflictEnvelope {
        guard fileIO.fileExists(fileURL.path) else { return .empty }
        do {
            let envelope = try JSONDecoder().decode(
                SyncBootstrapStructuralConflictEnvelope.self,
                from: fileIO.readData(fileURL)
            )
            try envelope.validate()
            return envelope
        } catch let error as SyncBootstrapStructuralConflictStoreError {
            throw error
        } catch {
            throw SyncBootstrapStructuralConflictStoreError.persistenceUnavailable
        }
    }

    private func saveBootstrapStructuralEnvelopeChecked(
        _ envelope: SyncBootstrapStructuralConflictEnvelope,
        fileURL: URL,
        fileIO: SyncBootstrapStructuralConflictFileIO
    ) throws {
        try envelope.validate()
        do {
            try fileIO.createDirectory(fileURL.deletingLastPathComponent())
            try fileIO.writeData(try JSONEncoder().encode(envelope), fileURL)
            let persisted = try JSONDecoder().decode(
                SyncBootstrapStructuralConflictEnvelope.self,
                from: fileIO.readData(fileURL)
            )
            try persisted.validate()
            guard persisted == envelope else {
                throw SyncBootstrapStructuralConflictStoreError.persistenceUnavailable
            }
        } catch let error as SyncBootstrapStructuralConflictStoreError {
            throw error
        } catch {
            throw SyncBootstrapStructuralConflictStoreError.persistenceUnavailable
        }
    }

    private func upsertBootstrapStructuralReceipt(
        _ receipt: SyncBootstrapStructuralResolutionReceipt,
        in envelope: inout SyncBootstrapStructuralConflictEnvelope
    ) {
        if let index = envelope.receipts.firstIndex(where: { $0.conflictID == receipt.conflictID }) {
            envelope.receipts[index] = receipt
        } else {
            envelope.receipts.append(receipt)
        }
    }
}

private extension String {
    var isSHA256Hex: Bool {
        count == 64 && allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}

private extension UUID {
    var isBootstrapStructuralConflictID: Bool {
        let components = uuidString.split(separator: "-")
        guard components.count == 5, let versionCharacter = components[2].first else { return false }
        return versionCharacter == "9"
    }
}

@MainActor
final class MyRAMSyncConflictService {
    private enum BootstrapStructuralAction {
        case keepLocal
        case acceptIncoming
        case merged(String)
    }

    private let context: ModelContext
    private let store: SyncConflictStore
    private let saveOperation: (ModelContext) throws -> Void
    private let bootstrapStructuralConflictFileURL: URL
    private let bootstrapStructuralConflictFileIO: SyncBootstrapStructuralConflictFileIO
    private let operationIDReserver: any SyncOperationIDReserving
    private var resolvingConflictIDs: Set<UUID> = []

    init(
        context: ModelContext,
        store: SyncConflictStore,
        bootstrapStructuralConflictFileURL: URL = SyncConflictStore.defaultBootstrapStructuralConflictFileURL(),
        bootstrapStructuralConflictFileIO: SyncBootstrapStructuralConflictFileIO = .live,
        operationIDReserver: any SyncOperationIDReserving = MyRAMSyncOperationIDAllocator.shared,
        saveOperation: @escaping (ModelContext) throws -> Void = { try $0.save() }
    ) {
        self.context = context
        self.store = store
        self.bootstrapStructuralConflictFileURL = bootstrapStructuralConflictFileURL
        self.bootstrapStructuralConflictFileIO = bootstrapStructuralConflictFileIO
        self.operationIDReserver = operationIDReserver
        self.saveOperation = saveOperation
    }

    func conflictForCurrentReviewChecked(_ conflict: SyncConflictVersion) throws -> SyncConflictVersion {
        guard let original = try store.bootstrapStructuralConflictRecordChecked(
            id: conflict.id, sidecarFileURL: bootstrapStructuralConflictFileURL, fileIO: bootstrapStructuralConflictFileIO
        ) else { return conflict }
        let record: SyncBootstrapStructuralConflictRecord
        if original.lifecycle == .supersededReview {
            guard let current = try store.bootstrapStructuralConflictRecordChecked(
                noteID: original.noteID, sidecarFileURL: bootstrapStructuralConflictFileURL,
                fileIO: bootstrapStructuralConflictFileIO
            ) else { throw MyRAMSyncConflictResolutionError.conflictUnavailable }
            record = current
        } else { record = original }
        guard let note = fetchNote(withID: record.noteID),
              record.lifecycle == .active || record.lifecycle == .preparing || record.lifecycle == .resolvedLocalAuthority,
              let visible = record.visibleConflict else {
            throw MyRAMSyncConflictResolutionError.conflictUnavailable
        }
        let current = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
        let fingerprint = try SyncConflictStore.bootstrapStructuralFingerprint(noteID: note.id, state: current.state)
        if fingerprint != record.localStructuralFingerprint && fingerprint != record.remoteStructuralFingerprint {
            return try store.renewBootstrapStructuralReviewChecked(
                record, localText: note.content, localState: current.state,
                sidecarFileURL: bootstrapStructuralConflictFileURL, fileIO: bootstrapStructuralConflictFileIO
            )
        }
        if record.lifecycle == .preparing {
            _ = try store.resumeBootstrapStructuralConflictPreparationChecked(
                record, currentLocalFingerprint: fingerprint,
                sidecarFileURL: bootstrapStructuralConflictFileURL, fileIO: bootstrapStructuralConflictFileIO
            )
        }
        guard store.activeConflict(id: visible.id) == visible else {
            throw MyRAMSyncConflictResolutionError.conflictUnavailable
        }
        return visible
    }

    func activeConflicts() -> [SyncConflictVersion] {
        store.activeConflicts()
    }

    func activeConflicts(for note: Note, in _: [SyncConflictVersion]) -> [SyncConflictVersion] {
        store.activeConflicts().filter { conflict in
            conflict.noteID == note.id || (conflict.entityType == .note && conflict.entityID == note.id)
        }
    }

    func keepLocal(_ conflict: SyncConflictVersion, activeNoteID: UUID?) -> SyncConflictRestoreResult? {
        resolve(
            conflict,
            choice: .keepLocal(
                currentLocalText: currentText(for: conflict),
                currentLocalData: currentData(for: conflict)
            ),
            activeNoteID: activeNoteID
        )
    }

    func acceptIncoming(_ conflict: SyncConflictVersion, activeNoteID: UUID?) -> SyncConflictRestoreResult? {
        resolve(conflict, choice: .acceptIncoming, activeNoteID: activeNoteID)
    }

    func saveMergedText(
        _ conflict: SyncConflictVersion,
        text: String,
        activeNoteID: UUID?
    ) -> SyncConflictRestoreResult? {
        resolve(
            conflict,
            choice: .merged(text: text, data: nil),
            activeNoteID: activeNoteID
        )
    }

    func keepLocalChecked(
        _ conflict: SyncConflictVersion,
        activeNoteID: UUID?,
        publishResolution: ((MyRAMSyncConflictPayload) async throws -> Void)? = nil
    ) async throws -> SyncConflictRestoreResult {
        if try store.bootstrapStructuralConflictRecordChecked(
            id: conflict.id,
            sidecarFileURL: bootstrapStructuralConflictFileURL,
            fileIO: bootstrapStructuralConflictFileIO
        ) != nil {
            return try await resolveBootstrapStructuralChecked(
                conflict,
                action: .keepLocal,
                activeNoteID: activeNoteID
            )
        }
        return try await resolveChecked(
            conflict,
            choice: .keepLocal(
                currentLocalText: currentText(for: conflict),
                currentLocalData: currentData(for: conflict)
            ),
            activeNoteID: activeNoteID,
            publishResolution: publishResolution
        )
    }

    func acceptIncomingChecked(
        _ conflict: SyncConflictVersion,
        activeNoteID: UUID?,
        publishResolution: ((MyRAMSyncConflictPayload) async throws -> Void)? = nil
    ) async throws -> SyncConflictRestoreResult {
        if try store.bootstrapStructuralConflictRecordChecked(
            id: conflict.id,
            sidecarFileURL: bootstrapStructuralConflictFileURL,
            fileIO: bootstrapStructuralConflictFileIO
        ) != nil {
            return try await resolveBootstrapStructuralChecked(
                conflict,
                action: .acceptIncoming,
                activeNoteID: activeNoteID
            )
        }
        return try await resolveChecked(
            conflict,
            choice: .acceptIncoming,
            activeNoteID: activeNoteID,
            publishResolution: publishResolution
        )
    }

    func saveMergedTextChecked(
        _ conflict: SyncConflictVersion,
        text: String,
        activeNoteID: UUID?,
        publishResolution: ((MyRAMSyncConflictPayload) async throws -> Void)? = nil
    ) async throws -> SyncConflictRestoreResult {
        if try store.bootstrapStructuralConflictRecordChecked(
            id: conflict.id,
            sidecarFileURL: bootstrapStructuralConflictFileURL,
            fileIO: bootstrapStructuralConflictFileIO
        ) != nil {
            return try await resolveBootstrapStructuralChecked(
                conflict,
                action: .merged(text),
                activeNoteID: activeNoteID
            )
        }
        return try await resolveChecked(
            conflict,
            choice: .merged(text: text, data: nil),
            activeNoteID: activeNoteID,
            publishResolution: publishResolution
        )
    }

    private func resolveBootstrapStructuralChecked(
        _ conflict: SyncConflictVersion,
        action: BootstrapStructuralAction,
        activeNoteID: UUID?
    ) async throws -> SyncConflictRestoreResult {
        guard resolvingConflictIDs.insert(conflict.id).inserted else {
            throw MyRAMSyncConflictResolutionError.duplicateResolution
        }
        defer { resolvingConflictIDs.remove(conflict.id) }
        guard store.activeConflict(id: conflict.id) == conflict,
              let record = try store.bootstrapStructuralConflictRecordChecked(
                id: conflict.id,
                sidecarFileURL: bootstrapStructuralConflictFileURL,
                fileIO: bootstrapStructuralConflictFileIO
              ),
              record.lifecycle == .active || record.lifecycle == .resolvedLocalAuthority,
              record.visibleConflict == conflict,
              let note = fetchNote(withID: conflict.entityID) else {
            throw MyRAMSyncConflictResolutionError.conflictUnavailable
        }

        let current = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
        let currentFingerprint = try SyncConflictStore.bootstrapStructuralFingerprint(
            noteID: note.id,
            state: current.state
        )
        let resolutionChoice: SyncTextConflictResolutionChoice
        let now = Date()

        switch action {
        case .keepLocal:
            guard currentFingerprint == record.localStructuralFingerprint else {
                throw MyRAMSyncConflictResolutionError.staleStructuralConflict
            }
            try store.prepareBootstrapStructuralResolutionChecked(
                conflictID: conflict.id,
                choice: .keepLocal,
                chosenFingerprint: currentFingerprint,
                sidecarFileURL: bootstrapStructuralConflictFileURL,
                fileIO: bootstrapStructuralConflictFileIO,
                now: now
            )
            try store.finalizeBootstrapStructuralLocalAuthorityChecked(
                conflictID: conflict.id,
                chosenText: note.content,
                chosenFingerprint: currentFingerprint,
                choice: .keepLocal,
                sidecarFileURL: bootstrapStructuralConflictFileURL,
                fileIO: bootstrapStructuralConflictFileIO,
                now: now
            )
            resolutionChoice = .keepLocal(
                currentLocalText: note.content,
                currentLocalData: note.richTextContentData
            )

        case .acceptIncoming:
            let remoteState = try store.validatedBootstrapStructuralRemoteState(record)
            if currentFingerprint != record.remoteStructuralFingerprint {
                guard currentFingerprint == record.localStructuralFingerprint else {
                    throw MyRAMSyncConflictResolutionError.staleStructuralConflict
                }
                try store.prepareBootstrapStructuralResolutionChecked(
                    conflictID: conflict.id,
                    choice: .acceptIncoming,
                    chosenFingerprint: record.remoteStructuralFingerprint,
                    sidecarFileURL: bootstrapStructuralConflictFileURL,
                    fileIO: bootstrapStructuralConflictFileIO,
                    now: now
                )
                let previousRichTextContentData = note.richTextContentData
                let previousModifiedAt = note.modifiedAt
                let finalMarkState = try await rebasedMarkState(
                    current: current,
                    authoritativeState: remoteState
                )
                _ = try NoteSequenceStateFullBodyIntegration
                    .stageSuppliedStateAndStructuralFormattingMutation(
                        of: note,
                        expected: current,
                        newBody: record.remoteText,
                        finalState: remoteState,
                        finalMarkState: finalMarkState,
                        in: context
                    )
                note.richTextContentData = nil
                note.modifiedAt = record.remoteModifiedAt
                do {
                    try saveOperation(context)
                } catch {
                    try NoteSequenceStateFullBodyIntegration
                        .restoreSuppliedStateAndStructuralFormattingMutationAfterFailedSave(
                            of: note,
                            expected: current,
                            failedFinalState: remoteState,
                            failedFinalMarkState: finalMarkState,
                            in: context
                        )
                    note.content = current.body
                    note.richTextContentData = previousRichTextContentData
                    note.modifiedAt = previousModifiedAt
                    throw MyRAMSyncConflictResolutionError.modelSaveFailed
                }
            }
            let committed = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let committedFingerprint = try SyncConflictStore.bootstrapStructuralFingerprint(
                noteID: note.id,
                state: committed.state
            )
            guard committedFingerprint == record.remoteStructuralFingerprint,
                  NoteSequenceStateExactText.matches(note.content, record.remoteText) else {
                throw MyRAMSyncConflictResolutionError.modelSaveFailed
            }
            if record.pendingResolution == nil {
                try store.prepareBootstrapStructuralResolutionChecked(
                    conflictID: conflict.id,
                    choice: .acceptIncoming,
                    chosenFingerprint: committedFingerprint,
                    sidecarFileURL: bootstrapStructuralConflictFileURL,
                    fileIO: bootstrapStructuralConflictFileIO,
                    now: now
                )
            }
            try store.finalizeBootstrapStructuralAcceptIncomingChecked(
                conflictID: conflict.id,
                chosenFingerprint: committedFingerprint,
                sidecarFileURL: bootstrapStructuralConflictFileURL,
                fileIO: bootstrapStructuralConflictFileIO,
                now: now
            )
            resolutionChoice = .acceptIncoming

        case .merged(let text):
            guard currentFingerprint == record.localStructuralFingerprint else {
                if let pending = record.pendingResolution,
                   pending.choice == .merged,
                   currentFingerprint == pending.chosenFingerprint,
                   NoteSequenceStateExactText.matches(note.content, text) {
                    try store.finalizeBootstrapStructuralLocalAuthorityChecked(
                        conflictID: conflict.id,
                        chosenText: text,
                        chosenFingerprint: currentFingerprint,
                        choice: .merged,
                        sidecarFileURL: bootstrapStructuralConflictFileURL,
                        fileIO: bootstrapStructuralConflictFileIO,
                        now: now
                    )
                    resolutionChoice = .merged(text: text, data: nil)
                    break
                }
                throw MyRAMSyncConflictResolutionError.staleStructuralConflict
            }
            let mergedState = try SyncTextLegacyBootstrap.makeLineagePreservingState(
                noteID: note.id,
                currentState: current.state,
                body: text
            )
            let previousRichTextContentData = note.richTextContentData
            let previousModifiedAt = note.modifiedAt
            _ = try NoteSequenceStateFullBodyIntegration.installAuthoritativeState(
                of: note,
                expected: current,
                body: text,
                state: mergedState,
                in: context
            )
            note.richTextContentData = nil
            note.modifiedAt = now
            let staged = try NoteSequenceStateFullBodyIntegration.loadMutationSnapshot(for: note, in: context)
            let stagedFingerprint = try SyncConflictStore.bootstrapStructuralFingerprint(
                noteID: note.id,
                state: staged.state
            )
            do {
                try store.prepareBootstrapStructuralResolutionChecked(
                    conflictID: conflict.id,
                    choice: .merged,
                    chosenFingerprint: stagedFingerprint,
                    sidecarFileURL: bootstrapStructuralConflictFileURL,
                    fileIO: bootstrapStructuralConflictFileIO,
                    now: now
                )
            } catch {
                try NoteSequenceStateFullBodyIntegration.restoreSuppliedStateMutationAfterFailedSave(
                    of: note,
                    expected: current,
                    failedFinalState: mergedState,
                    in: context
                )
                note.content = current.body
                note.richTextContentData = previousRichTextContentData
                note.modifiedAt = previousModifiedAt
                throw error
            }
            do {
                try saveOperation(context)
            } catch {
                try NoteSequenceStateFullBodyIntegration.restoreSuppliedStateMutationAfterFailedSave(
                    of: note,
                    expected: current,
                    failedFinalState: mergedState,
                    in: context
                )
                note.content = current.body
                note.richTextContentData = previousRichTextContentData
                note.modifiedAt = previousModifiedAt
                throw MyRAMSyncConflictResolutionError.modelSaveFailed
            }
            try store.finalizeBootstrapStructuralLocalAuthorityChecked(
                conflictID: conflict.id,
                chosenText: text,
                chosenFingerprint: stagedFingerprint,
                choice: .merged,
                sidecarFileURL: bootstrapStructuralConflictFileURL,
                fileIO: bootstrapStructuralConflictFileIO,
                now: now
            )
            resolutionChoice = .merged(text: text, data: nil)
        }

        let resolution = SyncTextConflictResolver.resolve(
            conflict.syncTextConflict,
            choice: resolutionChoice
        )
        return SyncConflictRestoreResult(
            conflicts: store.activeConflicts(),
            resolution: resolution,
            note: note,
            folder: note.folder,
            pinnedThought: nil,
            shouldRefreshActiveNote: activeNoteID == note.id
        )
    }

    private func resolveChecked(
        _ conflict: SyncConflictVersion,
        choice: SyncTextConflictResolutionChoice,
        activeNoteID: UUID?,
        publishResolution: ((MyRAMSyncConflictPayload) async throws -> Void)?
    ) async throws -> SyncConflictRestoreResult {
        guard resolvingConflictIDs.insert(conflict.id).inserted else {
            throw MyRAMSyncConflictResolutionError.duplicateResolution
        }
        defer { resolvingConflictIDs.remove(conflict.id) }
        guard store.activeConflict(id: conflict.id) == conflict else {
            throw MyRAMSyncConflictResolutionError.conflictUnavailable
        }

        let now = Date()
        let resolution = SyncTextConflictResolver.resolve(conflict.syncTextConflict, choice: choice)
        var result = SyncConflictRestoreResult(conflicts: store.activeConflicts(), resolution: resolution)
        do {
            switch conflict.field {
            case .noteTitle:
                guard let note = fetchNote(withID: conflict.entityID) else {
                    throw MyRAMSyncConflictResolutionError.conflictUnavailable
                }
                note.title = resolution.resolvedText
                note.modifiedAt = now
                result.note = note
                result.folder = note.folder
                result.shouldRefreshActiveNote = activeNoteID == note.id
            case .noteContent:
                guard let note = fetchNote(withID: conflict.entityID) else {
                    throw MyRAMSyncConflictResolutionError.conflictUnavailable
                }
                let previousContent = note.content
                let resolvedRichTextData: Data?
                if resolution.usesRemoteData {
                    resolvedRichTextData = sanitizedConflictRichTextData(
                        resolution.resolvedData,
                        plainText: resolution.resolvedText
                    )
                } else if previousContent != resolution.resolvedText {
                    resolvedRichTextData = resolution.resolvedData
                        ?? sanitizedConflictRichTextData(
                            note.richTextContentData,
                            plainText: resolution.resolvedText
                        )
                } else {
                    resolvedRichTextData = note.richTextContentData
                }
                _ = try NoteSequenceStateFullBodyIntegration.replaceBody(
                    of: note,
                    with: resolution.resolvedText,
                    in: context
                )
                note.richTextContentData = resolvedRichTextData
                note.modifiedAt = now
                result.note = note
                result.folder = note.folder
                result.shouldRefreshActiveNote = activeNoteID == note.id
            case .folderTitle:
                guard let folder = fetchFolder(withID: conflict.entityID) else {
                    throw MyRAMSyncConflictResolutionError.conflictUnavailable
                }
                folder.name = resolution.resolvedText
                folder.modifiedAt = now
                result.folder = folder
            case .pinnedText:
                guard let thought = fetchPinnedThought(withID: conflict.entityID) else {
                    throw MyRAMSyncConflictResolutionError.conflictUnavailable
                }
                thought.setText(resolution.resolvedText, formatting: thought.formatting)
                thought.modifiedAt = now
                thought.note?.modifiedAt = now
                result.pinnedThought = thought
                result.note = thought.note
                result.folder = thought.note?.folder
                result.shouldRefreshActiveNote = activeNoteID == thought.note?.id
            }
            try saveOperation(context)
        } catch let error as MyRAMSyncConflictResolutionError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw MyRAMSyncConflictResolutionError.modelSaveFailed
        }

        do {
            if let baseline = checkedBaseline(
                for: conflict,
                resolvedText: resolution.resolvedText,
                result: result
            ) {
                try store.saveRemoteBaselineChecked(baseline)
            }
        } catch {
            throw MyRAMSyncConflictResolutionError.baselinePersistenceFailed
        }

        if let publishResolution {
            do {
                try await publishResolution(MyRAMSyncConflictPayload(
                    action: .resolved,
                    conflict: conflict,
                    resolvedText: resolution.resolvedText,
                    baseText: resolution.baseText
                ))
            } catch {
                throw MyRAMSyncConflictResolutionError.metadataPublicationFailed
            }
        }

        do {
            if conflict.id.isLifecycleConflictID {
                try store.markLifecycleResolvedChecked(id: conflict.id)
                try store.cleanupResolvedLifecycleConflictChecked(id: conflict.id)
                result.conflicts = store.activeConflicts()
            } else {
                result.conflicts = store.removeResolvedConflict(conflict)
            }
        } catch {
            throw MyRAMSyncConflictResolutionError.terminalPersistenceFailed
        }
        return result
    }

    private func rebasedMarkState(
        current: NoteSequenceStateMutationSnapshot,
        authoritativeState: SyncTextSequenceState
    ) async throws -> SyncTextMarkState {
        if (try? current.markState.validating(against: authoritativeState)) != nil {
            return current.markState
        }
        let runs = try current.markState.visibleProjection(in: current.state).map { span in
            var assignments = Dictionary(
                uniqueKeysWithValues: SyncTextMarkKey.allCases.map {
                    ($0, SyncTextMarkAssignment.clear)
                }
            )
            assignments.merge(span.assignments) { _, desired in desired }
            return NoteStructuralFormattingProjectionRun(
                startUTF16Offset: span.startUTF16Offset,
                utf16Length: span.utf16Length,
                assignments: assignments
            )
        }
        let projection = NoteStructuralFormattingProjection(
            plainText: current.body,
            runs: runs
        )
        return try await NoteStructuralFormattingEditPlanner.prepare(
            sequence: authoritativeState,
            currentMarkState: .empty,
            desiredProjection: projection,
            operationIDReserver: operationIDReserver
        ).finalMarkState
    }

    private func checkedBaseline(
        for conflict: SyncConflictVersion,
        resolvedText: String,
        result: SyncConflictRestoreResult
    ) -> SyncRemoteTextBaseline? {
        switch conflict.field {
        case .noteTitle:
            guard let note = result.note else { return nil }
            return SyncRemoteTextBaseline(
                entityType: .note,
                entityID: conflict.entityID,
                field: .noteTitle,
                text: resolvedText,
                richTextContentData: nil,
                modifiedAt: note.modifiedAt,
                originDeviceID: nil
            )
        case .noteContent:
            guard let note = result.note else { return nil }
            return SyncRemoteTextBaseline(
                entityType: .note,
                entityID: conflict.entityID,
                field: .noteContent,
                text: resolvedText,
                richTextContentData: note.richTextContentData,
                modifiedAt: note.modifiedAt,
                originDeviceID: nil
            )
        case .pinnedText:
            guard let thought = result.pinnedThought else { return nil }
            return SyncRemoteTextBaseline(
                entityType: .pinnedThought,
                entityID: conflict.entityID,
                field: .pinnedText,
                text: resolvedText,
                richTextContentData: nil,
                modifiedAt: thought.modifiedAt,
                originDeviceID: nil
            )
        case .folderTitle:
            return nil
        }
    }

    private func resolve(
        _ conflict: SyncConflictVersion,
        choice: SyncTextConflictResolutionChoice,
        activeNoteID: UUID?
    ) -> SyncConflictRestoreResult? {
        let now = Date()
        let resolution = SyncTextConflictResolver.resolve(conflict.syncTextConflict, choice: choice)
        var result = SyncConflictRestoreResult(conflicts: store.activeConflicts(), resolution: resolution)

        do {
            switch conflict.field {
            case .noteTitle:
                guard let note = fetchNote(withID: conflict.entityID) else { return nil }
                note.title = resolution.resolvedText
                note.modifiedAt = now
                result.note = note
                result.folder = note.folder
                result.shouldRefreshActiveNote = activeNoteID == note.id

            case .noteContent:
                guard let note = fetchNote(withID: conflict.entityID) else { return nil }
                let previousContent = note.content
                let resolvedRichTextData: Data?
                if resolution.usesRemoteData {
                    resolvedRichTextData = sanitizedConflictRichTextData(
                        resolution.resolvedData,
                        plainText: resolution.resolvedText
                    )
                } else if previousContent != resolution.resolvedText {
                    resolvedRichTextData = resolution.resolvedData
                        ?? sanitizedConflictRichTextData(
                            note.richTextContentData,
                            plainText: resolution.resolvedText
                        )
                } else {
                    resolvedRichTextData = note.richTextContentData
                }
                _ = try NoteSequenceStateFullBodyIntegration.replaceBody(
                    of: note,
                    with: resolution.resolvedText,
                    in: context
                )
                note.richTextContentData = resolvedRichTextData
                note.modifiedAt = now
                result.note = note
                result.folder = note.folder
                result.shouldRefreshActiveNote = activeNoteID == note.id

            case .folderTitle:
                guard let folder = fetchFolder(withID: conflict.entityID) else { return nil }
                folder.name = resolution.resolvedText
                folder.modifiedAt = now
                result.folder = folder

            case .pinnedText:
                guard let thought = fetchPinnedThought(withID: conflict.entityID) else { return nil }
                thought.setText(resolution.resolvedText, formatting: thought.formatting)
                thought.modifiedAt = now
                thought.note?.modifiedAt = now
                result.pinnedThought = thought
                result.note = thought.note
                result.folder = thought.note?.folder
                result.shouldRefreshActiveNote = activeNoteID == thought.note?.id
            }

            try saveOperation(context)
        } catch {
            context.rollback()
            return nil
        }
        result.conflicts = store.removeResolvedConflict(conflict)
        return result
    }

    func markReviewed(_ conflict: SyncConflictVersion, activeNoteID: UUID?) -> SyncConflictRestoreResult? {
        keepLocal(conflict, activeNoteID: activeNoteID)
    }

    func discard(_ conflict: SyncConflictVersion, activeNoteID: UUID?) -> SyncConflictRestoreResult? {
        keepLocal(conflict, activeNoteID: activeNoteID)
    }

    func restore(_ conflict: SyncConflictVersion, activeNoteID: UUID?) -> SyncConflictRestoreResult? {
        acceptIncoming(conflict, activeNoteID: activeNoteID)
    }

    private func currentText(for conflict: SyncConflictVersion) -> String {
        switch conflict.field {
        case .noteTitle:
            fetchNote(withID: conflict.entityID)?.title ?? conflict.localText
        case .noteContent:
            fetchNote(withID: conflict.entityID)?.content ?? conflict.localText
        case .folderTitle:
            fetchFolder(withID: conflict.entityID)?.name ?? conflict.localText
        case .pinnedText:
            fetchPinnedThought(withID: conflict.entityID)?.text ?? conflict.localText
        }
    }

    private func currentData(for conflict: SyncConflictVersion) -> Data? {
        switch conflict.field {
        case .noteContent:
            fetchNote(withID: conflict.entityID)?.richTextContentData
        case .noteTitle, .folderTitle, .pinnedText:
            nil
        }
    }

    private func sanitizedConflictRichTextData(_ data: Data?, plainText: String) -> Data? {
        #if os(iOS)
        return RichTextContentCodec.sanitizedConflictRichTextData(data, plainText: plainText)
        #else
        guard let data,
              let attributedText = try? NSAttributedString(
                  data: data,
                  options: [.documentType: NSAttributedString.DocumentType.rtf],
                  documentAttributes: nil
              ),
              let compatibleText = attributedText.myramCompatibleConflictText(matching: plainText) else {
            return nil
        }
        return RTFCoding.encode(NSMutableAttributedString(attributedString: compatibleText))
        #endif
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
}
