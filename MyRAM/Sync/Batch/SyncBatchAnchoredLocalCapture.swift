import AnchoredSequenceCore
import Foundation

struct SyncBatchAnchoredLocalCaptureResult: Equatable, Sendable {
    let capturedChanges: [SyncConvergenceCapturedLocalChange]
    let finalState: SyncTextSequenceState
}

enum SyncBatchAnchoredLocalCaptureError: Error, Equatable {
    case initialBodyMismatch
    case unsupportedEditOperation
    case finalBodyMismatch
    case invalidTransferSelection
    case staleTransferSelection
    case emptyTransferText
    case transferSnapshotNoteMismatch
    case transferMarkFormatMismatch
}

/// An explicit transfer body operation. Unlike a general editor diff, a pin must
/// target the actual selected element IDs, even when repeated text makes the
/// resulting strings indistinguishable.
enum SyncBatchPinnedTextBodyEdit: Equatable, Sendable {
    case pinSelection(range: NSRange, expectedText: String)
    /// Restores the pinned text with the formatting that belongs to it.
    case unpinAppend(text: String, formatting: PinnedTextFormatting?)
}

struct SyncBatchPinnedTextBodyCapture: Equatable, Sendable {
    let transferredText: String
    /// The formatting moved with the text: captured from the body for Pin
    /// Selection, or the pin's own formatting restored by Unpin.
    let transferredFormatting: PinnedTextFormatting?
    // Keep the exact original text and mark revisions together with the result.
    // The eventual transfer transaction must stage against this snapshot, not
    // reload a new one after asynchronous ID reservation.
    let snapshot: NoteSequenceStateMutationSnapshot
    let body: SyncBatchAnchoredLocalCaptureResult
    let finalMarkState: SyncTextMarkState
    let markChange: SyncConvergenceCapturedLocalChange?

    fileprivate init(
        transferredText: String,
        transferredFormatting: PinnedTextFormatting?,
        snapshot: NoteSequenceStateMutationSnapshot,
        body: SyncBatchAnchoredLocalCaptureResult,
        finalMarkState: SyncTextMarkState,
        markChange: SyncConvergenceCapturedLocalChange?
    ) {
        self.transferredText = transferredText
        self.transferredFormatting = transferredFormatting
        self.snapshot = snapshot
        self.body = body
        self.finalMarkState = finalMarkState
        self.markChange = markChange
    }
}

/// Converts the existing sequential local edit script into anchored operations while
/// advancing the authoritative structural candidate after every primitive operation.
enum SyncBatchAnchoredLocalCapture {
    static func capture(
        noteID: UUID,
        oldBody: String,
        newBody: String,
        modifiedAt: Date,
        initialState: SyncTextSequenceState,
        operationIDReserver: any SyncOperationIDReserving
    ) async throws -> SyncBatchAnchoredLocalCaptureResult {
        guard initialState.visibleText == oldBody else {
            throw SyncBatchAnchoredLocalCaptureError.initialBodyMismatch
        }
        let script = try SyncBatchNoteChangeCapture.bodyTextChanges(
            noteID: noteID,
            oldBody: oldBody,
            newBody: newBody,
            modifiedAt: modifiedAt,
            bodyHashCapabilityEnabled: true
        )
        let result = try await captureScript(
            script, initialState: initialState, operationIDReserver: operationIDReserver
        )
        guard result.finalState.visibleText == newBody else {
            throw SyncBatchAnchoredLocalCaptureError.finalBodyMismatch
        }
        return result
    }

    /// Prepare only: callers must commit this body change together with its pin
    /// mutation and the complete durable transfer obligation. Never publish the
    /// captured body operations as an independent edit for a transfer.
    static func capturePinnedTextBodyEdit(
        noteID: UUID,
        expectedBody: String,
        edit: SyncBatchPinnedTextBodyEdit,
        modifiedAt: Date,
        snapshot: NoteSequenceStateMutationSnapshot,
        operationIDReserver: any SyncOperationIDReserving
    ) async throws -> SyncBatchPinnedTextBodyCapture {
        guard snapshot.noteID == noteID else {
            throw SyncBatchAnchoredLocalCaptureError.transferSnapshotNoteMismatch
        }
        guard snapshot.markFormatVersion == NoteStructuralFormattingPersistence.schemaVersion else {
            throw SyncBatchAnchoredLocalCaptureError.transferMarkFormatMismatch
        }
        let initialState = snapshot.state
        guard NoteSequenceStateExactText.matches(snapshot.body, expectedBody),
              NoteSequenceStateExactText.matches(initialState.visibleText, expectedBody) else {
            throw SyncBatchAnchoredLocalCaptureError.initialBodyMismatch
        }
        let baseHash = SyncBatchContentHash.sha256Hex(for: expectedBody)
        let sourceText: String
        let sourceFormatting: PinnedTextFormatting?
        let finalBody: String
        let operation: SyncBatchChange
        switch edit {
        case .pinSelection(let range, let expectedText):
            guard range.location >= 0, range.length > 0,
                  range.location <= expectedBody.utf16.count,
                  range.length <= expectedBody.utf16.count - range.location,
                  let swiftRange = exactCharacterRange(range, in: expectedBody) else {
                throw SyncBatchAnchoredLocalCaptureError.invalidTransferSelection
            }
            sourceText = String(expectedBody[swiftRange])
            guard NoteSequenceStateExactText.matches(sourceText, expectedText) else {
                throw SyncBatchAnchoredLocalCaptureError.staleTransferSelection
            }
            guard !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SyncBatchAnchoredLocalCaptureError.emptyTransferText
            }
            // The formatting of the moved characters moves with them.
            sourceFormatting = try PinnedTextFormatting.capture(
                from: snapshot.markState.visibleProjection(in: snapshot.state), range: range, text: sourceText
            )
            finalBody = String(expectedBody[..<swiftRange.lowerBound])
                + String(expectedBody[swiftRange.upperBound...])
            operation = .noteBodyTextDeleted(.init(
                noteID: noteID, utf16Offset: range.location, utf16Length: range.length,
                expectedText: sourceText, modifiedAt: modifiedAt, baseContentHash: baseHash
            ))
        case .unpinAppend(let text, let formatting):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SyncBatchAnchoredLocalCaptureError.emptyTransferText
            }
            guard formatting.map({ $0.isBound(to: text) }) ?? true else {
                throw SyncBatchAnchoredLocalCaptureError.staleTransferSelection
            }
            sourceText = text
            sourceFormatting = formatting
            // Retain the established paragraph separator, without trimming any
            // transferred or surrounding characters.
            let needsSeparator = !expectedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let appended = needsSeparator ? "\n\n" + text : text
            finalBody = expectedBody + appended
            operation = .noteBodyTextInserted(.init(
                noteID: noteID, utf16Offset: expectedBody.utf16.count, text: appended,
                modifiedAt: modifiedAt, baseContentHash: baseHash
            ))
        }
        // Derive formatting from the authoritative original anchors, not a
        // rendered editor cache. This preserves the surviving occurrence when
        // repeated text has different formatting, and makes appended plain
        // pinned text independent of a mark extending across the old end.
        let projection = try transferFormattingProjection(
            snapshot: snapshot, edit: edit, finalBody: finalBody
        )
        let body = try await captureScript(
            [operation], initialState: initialState, operationIDReserver: operationIDReserver
        )
        guard NoteSequenceStateExactText.matches(body.finalState.visibleText, finalBody) else {
            throw SyncBatchAnchoredLocalCaptureError.finalBodyMismatch
        }
        let formatting = try await NoteStructuralFormattingEditPlanner.prepare(
            sequence: body.finalState,
            currentMarkState: snapshot.markState,
            desiredProjection: projection,
            operationIDReserver: operationIDReserver
        )
        let markChange: SyncConvergenceCapturedLocalChange? = formatting.emittedOperations.isEmpty
            ? nil
            : SyncConvergenceCapturedLocalChange(
                change: .noteStructuralMarksChanged(.init(
                    noteID: noteID, operations: formatting.emittedOperations, modifiedAt: modifiedAt
                )), evidence: nil
            )
        return SyncBatchPinnedTextBodyCapture(
            transferredText: sourceText, transferredFormatting: sourceFormatting, snapshot: snapshot, body: body,
            finalMarkState: formatting.finalMarkState, markChange: markChange
        )
    }

    // Walk actual Swift Character boundaries, counting UTF-16 units without
    // bridging through Foundation. Reject offsets within a surrogate pair or
    // extended grapheme rather than rounding them to a different selection.
    static func exactCharacterRange(_ range: NSRange, in text: String) -> Range<String.Index>? {
        guard range.location >= 0, range.length > 0,
              range.location <= text.utf16.count,
              range.length <= text.utf16.count - range.location else { return nil }
        let endOffset = range.location + range.length
        var offset = 0
        var index = text.startIndex
        var start: String.Index?
        while offset <= endOffset {
            if offset == range.location { start = index }
            if offset == endOffset {
                guard let start else { return nil }
                return start..<index
            }
            guard index != text.endIndex else { return nil }
            offset += text[index].utf16.count
            index = text.index(after: index)
        }
        return nil
    }

    private static func transferFormattingProjection(
        snapshot: NoteSequenceStateMutationSnapshot,
        edit: SyncBatchPinnedTextBodyEdit,
        finalBody: String
    ) throws -> NoteStructuralFormattingProjection {
        let spans = try snapshot.markState.visibleProjection(in: snapshot.state)
        let clear = Dictionary(uniqueKeysWithValues: SyncTextMarkKey.allCases.map {
            ($0, SyncTextMarkAssignment.clear)
        })
        var runs: [NoteStructuralFormattingProjectionRun] = []
        var offset = 0
        func append(length: Int, assignments: [SyncTextMarkKey: SyncTextMarkAssignment]) {
            guard length > 0 else { return }
            let dense = clear.merging(assignments) { _, authored in authored }
            runs.append(.init(startUTF16Offset: offset, utf16Length: length, assignments: dense))
            offset += length
        }
        switch edit {
        case .pinSelection(let range, _):
            let deletionEnd = range.location + range.length // validated by capture above
            for span in spans {
                let start = span.startUTF16Offset
                let end = start + span.utf16Length
                let before = max(0, min(end, range.location) - start)
                let after = max(0, end - max(start, deletionEnd))
                append(length: before + after, assignments: span.assignments)
            }
        case .unpinAppend(let text, let formatting):
            for span in spans {
                append(length: span.utf16Length, assignments: span.assignments)
            }
            // The separator is plain; the restored text keeps its own formatting.
            append(length: finalBody.utf16.count - snapshot.state.visibleUTF16Count - text.utf16.count,
                   assignments: clear)
            if let formatting {
                for run in formatting.denseRuns() { append(length: run.utf16Length, assignments: run.assignments) }
            } else {
                append(length: text.utf16.count, assignments: clear)
            }
        }
        guard offset == finalBody.utf16.count else {
            throw NoteStructuralFormattingEditPlannerError.projectionCoverageMismatch
        }
        return .init(plainText: finalBody, runs: runs)
    }

    private static func captureScript(
        _ script: [SyncBatchChange],
        initialState: SyncTextSequenceState,
        operationIDReserver: any SyncOperationIDReserving
    ) async throws -> SyncBatchAnchoredLocalCaptureResult {
        var candidate = initialState
        var captured: [SyncConvergenceCapturedLocalChange] = []
        for operation in script {
            let operationID = try await operationIDReserver.reserveOperationID()
            let anchored: SyncBatchChange
            let next: SyncTextSequenceState
            switch operation {
            case .noteBodyTextInserted(let inserted):
                anchored = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
                    noteID: inserted.noteID,
                    utf16Offset: inserted.utf16Offset,
                    text: inserted.text,
                    modifiedAt: inserted.modifiedAt,
                    baseContentHash: inserted.baseContentHash,
                    operationID: operationID,
                    state: candidate
                )
                guard case .noteBodyTextInsertedAnchored(let value) = anchored else {
                    throw SyncBatchAnchoredLocalCaptureError.unsupportedEditOperation
                }
                next = try SyncBatchAnchoredInsertReplay.applying(value, to: candidate).sequenceState
            case .noteBodyTextDeleted(let deleted):
                anchored = try SyncBatchAnchoredPayloadAdapter.makeDeletedChange(
                    noteID: deleted.noteID,
                    utf16Offset: deleted.utf16Offset,
                    utf16Length: deleted.utf16Length,
                    expectedText: deleted.expectedText,
                    modifiedAt: deleted.modifiedAt,
                    baseContentHash: deleted.baseContentHash,
                    operationID: operationID,
                    state: candidate
                )
                guard case .noteBodyTextDeletedAnchored(let value) = anchored else {
                    throw SyncBatchAnchoredLocalCaptureError.unsupportedEditOperation
                }
                next = try SyncBatchAnchoredDeleteReplay.applying(value, to: candidate).sequenceState
            default:
                throw SyncBatchAnchoredLocalCaptureError.unsupportedEditOperation
            }
            captured.append(try SyncConvergenceLocalEvidenceCapture.capturedAnchoredChange(
                for: anchored,
                structuralPreState: candidate,
                structuralPostState: next
            ))
            candidate = next
        }
        return SyncBatchAnchoredLocalCaptureResult(capturedChanges: captured, finalState: candidate)
    }
}
