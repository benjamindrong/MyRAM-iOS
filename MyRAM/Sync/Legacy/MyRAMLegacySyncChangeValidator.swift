import CryptoKit
import Foundation
import NearbySyncCore

enum MyRAMLegacySyncChangeValidationResult: Equatable {
    case valid
    case invalid(MyRAMLegacySyncChangeValidationError)
}

enum MyRAMLegacySyncChangeValidationError: Error, Equatable {
    case malformedPayload
    case entityIDMismatch
    case deletePayloadNotDeleted
    case upsertPayloadMarkedDeleted
    case missingRequiredRelationship
    case invalidConflictAction
}

enum MyRAMLegacySyncChangeValidator {
    static func validate(_ change: SyncChange) -> MyRAMLegacySyncChangeValidationResult {
        switch change.entityType {
        case .collection:
            return validateFolder(change)
        case .item:
            return validateNote(change)
        case .marker:
            return validatePinnedThought(change)
        case .attachment:
            return validateAttachment(change)
        case .conflict:
            return validateConflict(change)
        }
    }

    private static func validateNote(_ change: SyncChange) -> MyRAMLegacySyncChangeValidationResult {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeNote(from: change.payload) else {
            return .invalid(.malformedPayload)
        }
        guard payload.id.uuidString == change.entityID else {
            return .invalid(.entityIDMismatch)
        }
        return validateDeletionConsistency(operation: change.operation, isDeleted: payload.deletedAt != nil)
    }

    private static func validateFolder(_ change: SyncChange) -> MyRAMLegacySyncChangeValidationResult {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeFolder(from: change.payload) else {
            return .invalid(.malformedPayload)
        }
        guard payload.id.uuidString == change.entityID else {
            return .invalid(.entityIDMismatch)
        }
        return validateDeletionConsistency(operation: change.operation, isDeleted: payload.isDeleted)
    }

    private static func validatePinnedThought(_ change: SyncChange) -> MyRAMLegacySyncChangeValidationResult {
        guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload) else {
            return .invalid(.malformedPayload)
        }
        guard payload.id.uuidString == change.entityID else {
            return .invalid(.entityIDMismatch)
        }
        return validateDeletionConsistency(operation: change.operation, isDeleted: payload.isDeleted)
    }

    private static func validateAttachment(_ change: SyncChange) -> MyRAMLegacySyncChangeValidationResult {
        guard let payload = try? MyRAMSyncPayloadCoding.decodePhotoAttachment(from: change.payload) else {
            return .invalid(.malformedPayload)
        }
        guard payload.id.uuidString == change.entityID else {
            return .invalid(.entityIDMismatch)
        }
        return validateDeletionConsistency(operation: change.operation, isDeleted: payload.isDeleted)
    }

    private static func validateConflict(_ change: SyncChange) -> MyRAMLegacySyncChangeValidationResult {
        guard let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(from: change.payload) else {
            return .invalid(.malformedPayload)
        }
        guard payload.conflictID.uuidString == change.entityID else {
            return .invalid(.entityIDMismatch)
        }
        switch payload.action {
        case .preserved:
            guard payload.conflict != nil else { return .invalid(.invalidConflictAction) }
        case .resolved:
            break
        }
        return .valid
    }

    private static func validateDeletionConsistency(
        operation: SyncOperation,
        isDeleted: Bool
    ) -> MyRAMLegacySyncChangeValidationResult {
        switch operation {
        case .delete:
            return isDeleted ? .valid : .invalid(.deletePayloadNotDeleted)
        case .upsert:
            return isDeleted ? .invalid(.upsertPayloadMarkedDeleted) : .valid
        }
    }
}

/// One validated move, retaining the existing anchored operations and legacy
/// marker payloads. Journal reopening and incoming admission must agree on
/// what constitutes a complete transfer. This value is not itself a wire message.
struct MyRAMPinnedTextTransfer: Equatable {
    enum ValidationError: Error, Equatable { case invalidTransfer }

    let noteID: UUID
    let bodyChanges: [SyncConvergenceCapturedLocalChange]
    let markerChanges: [SyncChange]

    init(noteID: UUID, bodyChanges: [SyncConvergenceCapturedLocalChange], markerChanges: [SyncChange]) throws {
        guard (1...2).contains(bodyChanges.count),
              bodyChanges.allSatisfy({ $0.change.noteID == noteID }),
              let marker = markerChanges.first,
              marker.entityType == .marker,
              let evidence = bodyChanges.first?.evidence,
              evidence.noteID == noteID,
              let preBody = evidence.preBodySnapshot, let postBody = evidence.postBodySnapshot,
              evidence.preBodyHash == SyncBatchContentHash.sha256Hex(for: preBody),
              evidence.postBodyHash == SyncBatchContentHash.sha256Hex(for: postBody) else {
            throw ValidationError.invalidTransfer
        }
        if bodyChanges.count == 2 {
            guard case .noteStructuralMarksChanged(let marks) = bodyChanges[1].change,
                  !marks.operations.isEmpty, bodyChanges[1].evidence == nil else {
                throw ValidationError.invalidTransfer
            }
        }
        var markerIDs = Set<UUID>()
        var pinIDs = Set<UUID>()
        for change in markerChanges {
            guard change.entityType == .marker,
                  change.originDeviceID == marker.originDeviceID,
                  markerIDs.insert(change.id).inserted,
                  case .valid = MyRAMLegacySyncChangeValidator.validate(change) else {
                throw ValidationError.invalidTransfer
            }
            let markerPayload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload)
            guard markerPayload.kind == .pinnedThought, markerPayload.noteID == noteID,
                  markerPayload.modifiedAt == change.updatedAt,
                  markerPayload.modifiedAt.timeIntervalSinceReferenceDate.isFinite,
                  markerPayload.createdAt.timeIntervalSinceReferenceDate.isFinite,
                  pinIDs.insert(markerPayload.id).inserted else {
                throw ValidationError.invalidTransfer
            }
        }
        let payload = try MyRAMSyncPayloadCoding.decodePinnedThought(from: marker.payload)
        guard payload.kind == .pinnedThought, payload.noteID == noteID,
              payload.id.uuidString == marker.entityID,
              payload.modifiedAt == marker.updatedAt,
              !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.invalidTransfer
        }
        let matches = NoteSequenceStateExactText.matches
        switch bodyChanges[0].change {
        case .noteBodyTextDeletedAnchored(let deletion):
            guard marker.operation == .upsert, !payload.isDeleted, markerChanges.count == 1,
                  let expected = deletion.expectedText, let deletedText = evidence.deletedText,
                  matches(payload.text, expected), matches(deletedText, expected), evidence.insertedText == nil,
                  deletion.baseContentHash == evidence.preBodyHash,
                  deletion.utf16Offset >= 0, deletion.utf16Length > 0,
                  deletion.utf16Offset <= preBody.utf16.count,
                  deletion.utf16Length <= preBody.utf16.count - deletion.utf16Offset,
                  let range = SyncBatchAnchoredLocalCapture.exactCharacterRange(NSRange(location: deletion.utf16Offset, length: deletion.utf16Length), in: preBody),
                  matches(String(preBody[range]), expected),
                  matches((preBody as NSString).replacingCharacters(in: NSRange(range, in: preBody), with: ""), postBody) else {
                throw ValidationError.invalidTransfer
            }
        case .noteBodyTextInsertedAnchored(let insertion):
            let separator = preBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "\n\n"
            let appended = separator + payload.text
            guard marker.operation == .delete, payload.isDeleted,
                  let insertedText = evidence.insertedText, evidence.deletedText == nil,
                  insertion.baseContentHash == evidence.preBodyHash,
                  insertion.utf16Offset == preBody.utf16.count,
                  matches(insertion.text, appended), matches(insertedText, appended),
                  matches(preBody + appended, postBody) else {
                throw ValidationError.invalidTransfer
            }
            for entry in markerChanges.dropFirst() {
                let reordered = try MyRAMSyncPayloadCoding.decodePinnedThought(from: entry.payload)
                guard entry.operation == .upsert, !reordered.isDeleted,
                      reordered.id != payload.id else { throw ValidationError.invalidTransfer }
            }
        default:
            throw ValidationError.invalidTransfer
        }
        self.noteID = noteID
        self.bodyChanges = bodyChanges
        self.markerChanges = markerChanges
    }
}


/// Internal delivery identity. Each constituent is an existing convergence batch;
/// none may be independently admitted for an atomic transfer.
struct SyncConvergencePinnedTextTransferDelivery: Codable, Equatable {
    let transfer: MyRAMPinnedTextTransfer
    let batches: [SyncBatch]
    let identityDigest: String

    var id: UUID { transfer.markerChanges[0].id }
    var originDeviceID: UUID { batches[0].originDeviceID }
    var bodyBatchID: UUID { batches[0].id }
    var markBatchID: UUID? { batches.count == 2 ? batches[1].id : nil }

    private struct IdentityV1: Encodable {
        let version = 1
        let noteID: UUID
        let bodyChanges: [SyncConvergenceCapturedLocalChange]
        let markerChanges: [SyncChange]
        let batches: [SyncBatch]
    }

    // Decode only complete, validated groups; decoding cannot bypass admission.
    private struct WireV1: Codable {
        let version: Int
        let noteID: UUID
        let bodyChanges: [SyncConvergenceCapturedLocalChange]
        let markerChanges: [SyncChange]
        let batches: [SyncBatch]
        let identityDigest: String
    }

    init(from decoder: Decoder) throws {
        let wire = try WireV1(from: decoder)
        guard wire.version == 1 else { throw SyncConvergencePinnedTextTransferError.invalidIdentity }
        try self.init(transfer: MyRAMPinnedTextTransfer(noteID: wire.noteID,
            bodyChanges: wire.bodyChanges, markerChanges: wire.markerChanges), batches: wire.batches)
        guard wire.identityDigest == identityDigest else {
            throw SyncConvergencePinnedTextTransferError.invalidIdentity
        }
    }

    func encode(to encoder: Encoder) throws {
        try WireV1(version: 1, noteID: transfer.noteID, bodyChanges: transfer.bodyChanges,
            markerChanges: transfer.markerChanges, batches: batches,
            identityDigest: identityDigest).encode(to: encoder)
    }

    init(transfer: MyRAMPinnedTextTransfer, batches: [SyncBatch]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let origin = UUID(uuidString: transfer.markerChanges[0].originDeviceID),
              batches.count == transfer.bodyChanges.count,
              Set(batches.map(\.id)).count == batches.count,
              batches.allSatisfy({ $0.originDeviceID == origin }) else {
            throw SyncConvergencePinnedTextTransferError.invalidIdentity
        }
        for (batch, captured) in zip(batches, transfer.bodyChanges) {
            guard try encoder.encode(batch.changes) == encoder.encode([captured.change]) else {
                throw SyncConvergencePinnedTextTransferError.invalidIdentity
            }
            _ = try SyncConvergenceCanonicalBatchDigest.digest(
                for: batch, formatVersion: SyncConvergenceCanonicalBatchDigest.supportedFormatVersion
            )
        }
        self.transfer = transfer
        self.batches = batches
        let identity = IdentityV1(noteID: transfer.noteID, bodyChanges: transfer.bodyChanges,
                                  markerChanges: transfer.markerChanges, batches: batches)
        identityDigest = SHA256.hash(data: try encoder.encode(identity))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// Acknowledges the exact complete delivery, never individual component IDs.
/// Only authenticated current-session peer handling may consume this value.
struct SyncConvergencePinnedTextTransferAcknowledgement: Codable, Equatable {
    let version: Int
    let transferID: UUID
    let identityDigest: String

    init(delivery: SyncConvergencePinnedTextTransferDelivery) {
        version = 1
        transferID = delivery.id
        identityDigest = delivery.identityDigest
    }

    func matches(_ delivery: SyncConvergencePinnedTextTransferDelivery) -> Bool {
        version == 1 && transferID == delivery.id && identityDigest == delivery.identityDigest
    }
}

enum SyncConvergencePinnedTextTransferError: Error, Equatable {
    case invalidIdentity
    case dirtyOrSharedContext
    case unsafeNote
    case componentNotReady(SyncConvergencePlanningOutcome)
    case independentlyIncorporatedComponent
    case destinationNotEstablished
    case unsupportedMarkerEffects
    case contradictoryReceipt
}
