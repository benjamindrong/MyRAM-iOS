import AnchoredSequenceCore
import Foundation
import XCTest
@testable import MyRAMMac

final class SyncBatchAnchoredInsertReplayTests: XCTestCase {
    private let noteID = UUID(uuidString: "17530000-0000-0000-0000-000000000001")!
    private let deviceID = UUID(uuidString: "17530000-0000-0000-0000-000000000002")!
    private let modifiedAt = Date(timeIntervalSince1970: 1_753)

    func testPinnedTextCaptureDeletesSelectedOccurrenceNotEquivalentSuffix() async throws {
        let original = try state(text: "same same")
        let reserver = TransferOperationReserver(deviceID: deviceID)
        let result = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: original.visibleText,
            edit: .pinSelection(range: NSRange(location: 0, length: 5), expectedText: "same "),
            modifiedAt: modifiedAt, snapshot: snapshot(original), operationIDReserver: reserver
        )
        XCTAssertEqual(result.transferredText, "same ")
        XCTAssertEqual(result.body.finalState.visibleText, "same")
        XCTAssertEqual(result.body.capturedChanges.count, 1)
        guard case .noteBodyTextDeletedAnchored(let change) = result.body.capturedChanges.first?.change else {
            return XCTFail("Expected one anchored deletion")
        }
        XCTAssertEqual(change.payload.deletedElementIDSpans, [
            try SyncTextElementIDSpan(operationID: operation(1), startOffset: 0, utf16Length: 5)
        ])
        XCTAssertEqual(result.body.finalState.visibility(of: try element(operation(1), 0)), .tombstone)
        XCTAssertEqual(result.body.finalState.visibility(of: try element(operation(1), 5)), .visible)
        XCTAssertEqual(original.visibleText, "same same")
        let reservations = await reserver.reservationCount
        XCTAssertEqual(reservations, 1)
    }

    func testPinnedTextCapturePreservesExactUnicodeMultilineAndWhitespace() async throws {
        let selected = "  🌱\ne\u{301}  "
        let original = try state(text: "before" + selected + "after")
        let reserver = TransferOperationReserver(deviceID: deviceID)
        let pinned = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: original.visibleText,
            edit: .pinSelection(range: NSRange(location: 6, length: selected.utf16.count), expectedText: selected),
            modifiedAt: modifiedAt, snapshot: snapshot(original), operationIDReserver: reserver
        )
        XCTAssertTrue(pinned.transferredText.utf16.elementsEqual(selected.utf16))
        XCTAssertEqual(pinned.body.finalState.visibleText, "beforeafter")
        let unpinned = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: "beforeafter", edit: .unpinAppend(text: pinned.transferredText, formatting: nil),
            modifiedAt: modifiedAt, snapshot: snapshot(pinned.body.finalState, marks: pinned.finalMarkState), operationIDReserver: reserver
        )
        XCTAssertTrue(unpinned.body.finalState.visibleText.utf16.elementsEqual(("beforeafter\n\n" + selected).utf16))
        guard case .noteBodyTextInsertedAnchored(let change) = unpinned.body.capturedChanges.first?.change else {
            return XCTFail("Expected one anchored append")
        }
        XCTAssertEqual(change.utf16Offset, "beforeafter".utf16.count)
        XCTAssertTrue(change.text.utf16.elementsEqual(("\n\n" + selected).utf16))
        XCTAssertNotEqual(change.payload.operationID, operation(1))
        let empty = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: "", edit: .unpinAppend(text: selected, formatting: nil),
            modifiedAt: modifiedAt, snapshot: snapshot(.empty), operationIDReserver: reserver
        )
        XCTAssertTrue(empty.body.finalState.visibleText.utf16.elementsEqual(selected.utf16))
    }

    func testPinnedTextCaptureRejectsInvalidAndStaleSelectionsBeforeReservingID() async throws {
        let original = try state(text: "A🌱e\u{301} B")
        let reserver = TransferOperationReserver(deviceID: deviceID)
        let cases: [(SyncBatchPinnedTextBodyEdit, SyncBatchAnchoredLocalCaptureError)] = [
            (.pinSelection(range: NSRange(location: Int.max, length: Int.max), expectedText: "x"), .invalidTransferSelection),
            (.pinSelection(range: NSRange(location: 1, length: 1), expectedText: "x"), .invalidTransferSelection),
            (.pinSelection(range: NSRange(location: 2, length: 1), expectedText: "x"), .invalidTransferSelection),
            (.pinSelection(range: NSRange(location: 3, length: 1), expectedText: "e"), .invalidTransferSelection),
            (.pinSelection(range: NSRange(location: 4, length: 1), expectedText: "\u{301}"), .invalidTransferSelection),
            (.pinSelection(range: NSRange(location: 3, length: 2), expectedText: "é"), .staleTransferSelection),
            (.pinSelection(range: NSRange(location: 0, length: 1), expectedText: "B"), .staleTransferSelection),
            (.pinSelection(range: NSRange(location: 5, length: 1), expectedText: " "), .emptyTransferText),
            (.unpinAppend(text: "  \n", formatting: nil), .emptyTransferText)
        ]
        for (edit, expectedError) in cases {
            do {
                _ = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
                    noteID: noteID, expectedBody: original.visibleText, edit: edit,
                    modifiedAt: modifiedAt, snapshot: snapshot(original), operationIDReserver: reserver
                )
                XCTFail("Invalid transfer edit was accepted: \(edit)")
            } catch {
                XCTAssertEqual(error as? SyncBatchAnchoredLocalCaptureError, expectedError, "Transfer edit: \(edit)")
            }
        }
        do {
            _ = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
                noteID: noteID, expectedBody: "A🌱é B", edit: .unpinAppend(text: "retained", formatting: nil),
                modifiedAt: modifiedAt, snapshot: snapshot(original), operationIDReserver: reserver
            )
            XCTFail("Canonically equivalent but byte-distinct body was accepted")
        } catch {
            XCTAssertEqual(error as? SyncBatchAnchoredLocalCaptureError, .initialBodyMismatch)
        }
        let reservations = await reserver.reservationCount
        XCTAssertEqual(reservations, 0)
        XCTAssertTrue(original.visibleText.utf16.elementsEqual("A🌱e\u{301} B".utf16))
    }

    func testPinnedTextFormattingMovesWithTheTextThroughPinAndUnpin() async throws {
        // "Alpha Beta Gamma": bold "Be" inside the moved "Beta ", italic "Gamma" outside.
        let original = try state(text: "Alpha Beta Gamma")
        let marks = try SyncTextMarkState(operations: [
            try SyncTextMarkOperation(
                operationID: operation(2), logicalClock: 1, key: .bold, assignment: .enabled,
                startAnchor: original.operationAnchor(atVisibleUTF16Offset: 6),
                endAnchor: original.operationAnchor(atVisibleUTF16Offset: 8)
            ),
            try SyncTextMarkOperation(
                operationID: operation(3), logicalClock: 1, key: .italic, assignment: .enabled,
                startAnchor: original.operationAnchor(atVisibleUTF16Offset: 11),
                endAnchor: original.operationAnchor(atVisibleUTF16Offset: 16)
            )
        ])
        let reserver = TransferOperationReserver(deviceID: deviceID)
        let pinned = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: original.visibleText,
            edit: .pinSelection(range: NSRange(location: 6, length: 5), expectedText: "Beta "),
            modifiedAt: modifiedAt, snapshot: snapshot(original, marks: marks), operationIDReserver: reserver
        )
        let formatting = try XCTUnwrap(pinned.transferredFormatting)
        XCTAssertEqual(formatting, try PinnedTextFormatting(text: "Beta ", runs: [
            .init(startUTF16Offset: 0, utf16Length: 2, assignments: [.init(key: .bold, value: .enabled)])
        ]))
        XCTAssertEqual(pinned.body.finalState.visibleText, "Alpha Gamma")
        // The stored and synchronized form decodes to the same bound value.
        XCTAssertEqual(try JSONDecoder().decode(PinnedTextFormatting.self, from: JSONEncoder().encode(formatting)),
                       formatting)

        let unpinned = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: "Alpha Gamma", edit: .unpinAppend(text: "Beta ", formatting: formatting),
            modifiedAt: modifiedAt, snapshot: snapshot(pinned.body.finalState, marks: pinned.finalMarkState),
            operationIDReserver: reserver
        )
        XCTAssertEqual(unpinned.body.finalState.visibleText, "Alpha Gamma\n\nBeta ")
        XCTAssertEqual(unpinned.transferredFormatting, formatting)
        let restored = try unpinned.finalMarkState.visibleProjection(in: unpinned.body.finalState)
        for offset in 0..<18 {
            let span = try XCTUnwrap(restored.first {
                $0.startUTF16Offset <= offset && offset < $0.startUTF16Offset + $0.utf16Length
            })
            XCTAssertEqual(span.assignments[.bold] ?? .clear, (13..<15).contains(offset) ? .enabled : .clear,
                           "Bold at \(offset)")
            XCTAssertEqual(span.assignments[.italic] ?? .clear, (6..<11).contains(offset) ? .enabled : .clear,
                           "Italic at \(offset)")
        }
        let markChange = try XCTUnwrap(unpinned.markChange, "Restoring formatting must be synchronized")
        guard case .noteStructuralMarksChanged(let change) = markChange.change else {
            return XCTFail("Expected structural mark change")
        }
        XCTAssertEqual(try pinned.finalMarkState.merging(with: SyncTextMarkState(operations: change.operations)),
                       unpinned.finalMarkState)

        // Formatting authored for other text is never applied to these characters.
        do {
            _ = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
                noteID: noteID, expectedBody: "Alpha Gamma", edit: .unpinAppend(text: "Beta!", formatting: formatting),
                modifiedAt: modifiedAt, snapshot: snapshot(pinned.body.finalState, marks: pinned.finalMarkState),
                operationIDReserver: reserver
            )
            XCTFail("Unbound formatting was accepted")
        } catch {
            XCTAssertEqual(error as? SyncBatchAnchoredLocalCaptureError, .staleTransferSelection)
        }
    }

    func testPinnedTextFormattingRejectsNonCanonicalOrOutOfBoundsRuns() throws {
        let bold = [PinnedTextFormatting.Assignment(key: .bold, value: .enabled)]
        let cases: [[PinnedTextFormatting.Run]] = [
            [.init(startUTF16Offset: 0, utf16Length: 6, assignments: bold)],
            [.init(startUTF16Offset: 0, utf16Length: 0, assignments: bold)],
            [.init(startUTF16Offset: 0, utf16Length: 2, assignments: [])],
            [.init(startUTF16Offset: 0, utf16Length: 2, assignments: bold),
             .init(startUTF16Offset: 2, utf16Length: 2, assignments: bold)],
            [.init(startUTF16Offset: 2, utf16Length: 2, assignments: bold),
             .init(startUTF16Offset: 0, utf16Length: 1, assignments: bold)],
            [.init(startUTF16Offset: 0, utf16Length: 2, assignments: [.init(key: .bold, value: .clear)])],
            [.init(startUTF16Offset: 0, utf16Length: 2, assignments: [.init(key: .fontSize, value: .enabled)])],
            [.init(startUTF16Offset: 0, utf16Length: 2, assignments: [
                .init(key: .italic, value: .enabled), .init(key: .bold, value: .enabled)])],
        ]
        for runs in cases {
            XCTAssertThrowsError(try PinnedTextFormatting(text: "Beta ", runs: runs), "\(runs)")
        }
        let valid = try PinnedTextFormatting(text: "Beta ", runs: [.init(startUTF16Offset: 0, utf16Length: 2, assignments: bold)])
        XCTAssertTrue(valid.isBound(to: "Beta "))
        XCTAssertFalse(valid.isBound(to: "Beta"))
        XCTAssertNil(PinnedTextFormatting.stored(try JSONEncoder().encode(valid), boundTo: "Beta"))
    }

    func testPinnedTextCapturePreservesSurvivingOccurrenceMarksAndAppendsPlainText() async throws {
        let original = try state(text: "same same")
        let marks = try SyncTextMarkState(operations: [
            try SyncTextMarkOperation(
                operationID: operation(2), logicalClock: 1, key: .bold, assignment: .enabled,
                startAnchor: original.operationAnchor(atVisibleUTF16Offset: 0),
                endAnchor: original.operationAnchor(atVisibleUTF16Offset: 4)
            ),
            try SyncTextMarkOperation(
                operationID: operation(3), logicalClock: 1, key: .italic, assignment: .enabled,
                startAnchor: original.operationAnchor(atVisibleUTF16Offset: 5),
                endAnchor: original.operationAnchor(atVisibleUTF16Offset: 9)
            )
        ])
        let before = snapshot(original, marks: marks)
        let reserver = TransferOperationReserver(deviceID: deviceID)
        let pinned = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: original.visibleText,
            edit: .pinSelection(range: NSRange(location: 0, length: 5), expectedText: "same "),
            modifiedAt: modifiedAt, snapshot: before, operationIDReserver: reserver
        )
        XCTAssertEqual(pinned.snapshot, before)
        XCTAssertEqual(pinned.body.finalState.visibleText, "same")
        let remaining = try pinned.finalMarkState.visibleProjection(in: pinned.body.finalState)
        XCTAssertFalse(remaining.isEmpty)
        XCTAssertEqual(remaining.reduce(0) { $0 + $1.utf16Length }, 4)
        for span in remaining {
            XCTAssertEqual(span.assignments[.italic], .enabled)
            XCTAssertNotEqual(span.assignments[.bold], .enabled)
        }

        let unpinned = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
            noteID: noteID, expectedBody: "same", edit: .unpinAppend(text: "🌱", formatting: nil),
            modifiedAt: modifiedAt, snapshot: snapshot(pinned.body.finalState, marks: pinned.finalMarkState),
            operationIDReserver: reserver
        )
        XCTAssertEqual(unpinned.body.finalState.visibleText, "same\n\n🌱")
        let appended = try unpinned.finalMarkState.visibleProjection(in: unpinned.body.finalState)
        for offset in 0..<8 {
            let span = try XCTUnwrap(appended.first {
                $0.startUTF16Offset <= offset && offset < $0.startUTF16Offset + $0.utf16Length
            })
            for key in SyncTextMarkKey.allCases {
                let expected: SyncTextMarkAssignment = key == .italic && offset < 4 ? .enabled : .clear
                XCTAssertEqual(span.assignments[key] ?? .clear, expected, "Offset \(offset), \(key)")
            }
        }
        if let markChange = unpinned.markChange {
            guard case .noteStructuralMarksChanged(let change) = markChange.change else {
                return XCTFail("Expected structural mark change")
            }
            XCTAssertEqual(change.noteID, noteID)
            XCTAssertEqual(try pinned.finalMarkState.merging(with: SyncTextMarkState(operations: change.operations)),
                           unpinned.finalMarkState)
        } else {
            XCTAssertEqual(unpinned.finalMarkState, pinned.finalMarkState)
        }
        XCTAssertEqual(before.markState, marks)
        XCTAssertEqual(before.state, original)
    }

    func testPinnedTextCaptureRejectsForeignAndLegacySnapshotsBeforeIDReservation() async throws {
        let original = try state(text: "text")
        let reserver = TransferOperationReserver(deviceID: deviceID)
        let foreign = NoteSequenceStateMutationSnapshot(
            noteID: UUID(), body: original.visibleText, revision: 3, state: original
        )
        let legacy = NoteSequenceStateMutationSnapshot(
            noteID: noteID, body: original.visibleText, revision: 3, state: original, markFormatVersion: 0
        )
        let invalid: [(NoteSequenceStateMutationSnapshot, SyncBatchAnchoredLocalCaptureError)] = [
            (foreign, .transferSnapshotNoteMismatch), (legacy, .transferMarkFormatMismatch)
        ]
        for (snapshot, expected) in invalid {
            do {
                _ = try await SyncBatchAnchoredLocalCapture.capturePinnedTextBodyEdit(
                    noteID: noteID, expectedBody: original.visibleText, edit: .unpinAppend(text: "retained", formatting: nil),
                    modifiedAt: modifiedAt, snapshot: snapshot, operationIDReserver: reserver
                )
                XCTFail("Accepted an invalid snapshot")
            } catch {
                XCTAssertEqual(error as? SyncBatchAnchoredLocalCaptureError, expected)
            }
        }
        let reservations = await reserver.reservationCount
        XCTAssertEqual(reservations, 0)
    }

    private func snapshot(_ sequence: SyncTextSequenceState, marks: SyncTextMarkState = .empty)
        -> NoteSequenceStateMutationSnapshot {
        .init(noteID: noteID, body: sequence.visibleText, revision: 7, state: sequence,
              markRevision: 2, markState: marks)
    }

    func testEmptyAndMidRunReplayReturnDerivedVisibleTextWithoutMutatingInput() throws {
        let empty = SyncTextSequenceState.empty
        let emptyChange = try change(
            state: empty,
            offset: 0,
            text: "A",
            counter: 10
        )

        let emptyResult = try SyncBatchAnchoredInsertReplay.applying(
            emptyChange,
            to: empty
        )

        XCTAssertEqual(emptyResult.visibleText, "A")
        XCTAssertEqual(emptyResult.sequenceState.visibleText, "A")
        XCTAssertEqual(emptyResult.sequenceState.visibleUTF16Count, 1)
        XCTAssertEqual(empty, .empty)

        let middleState = try state(text: "AB")
        let originalMiddleState = middleState
        let middleChange = try change(
            state: middleState,
            offset: 1,
            text: "x",
            counter: 11
        )

        let middleResult = try SyncBatchAnchoredInsertReplay.applying(
            middleChange,
            to: middleState
        )

        XCTAssertEqual(middleResult.visibleText, "AxB")
        XCTAssertEqual(middleResult.sequenceState.visibleUTF16Count, 3)
        XCTAssertEqual(middleResult.sequenceState.tombstonedUTF16Count, 0)
        XCTAssertEqual(middleState, originalMiddleState)
    }

    func testSameAnchorReplayConvergesAcrossArrivalOrders() throws {
        let base = try state(text: "AB")
        let first = try change(
            state: base,
            offset: 1,
            text: "x",
            counter: 11
        )
        let second = try change(
            state: base,
            offset: 1,
            text: "y",
            counter: 12
        )

        let firstThenSecond = try SyncBatchAnchoredInsertReplay.applying(
            second,
            to: SyncBatchAnchoredInsertReplay.applying(first, to: base).sequenceState
        )
        let secondThenFirst = try SyncBatchAnchoredInsertReplay.applying(
            first,
            to: SyncBatchAnchoredInsertReplay.applying(second, to: base).sequenceState
        )

        XCTAssertEqual(firstThenSecond.sequenceState, secondThenFirst.sequenceState)
        XCTAssertEqual(firstThenSecond.visibleText, "AyxB")
        XCTAssertEqual(secondThenFirst.visibleText, "AyxB")
        XCTAssertEqual(base.visibleText, "AB")
    }

    func testTombstonedAnchorParticipatesWithoutBecomingVisible() throws {
        let parent = operation(1)
        let hidden = operation(2)
        let hiddenElement = try element(hidden, 0)
        let value = try SyncTextSequenceState(
            runs: [
                try run(parent, text: "AB"),
                try run(
                    hidden,
                    left: element(parent, 0),
                    right: element(parent, 1),
                    text: "x"
                )
            ],
            fragments: [
                try fragment(parent, start: 0, length: 1),
                try fragment(
                    hidden,
                    start: 0,
                    length: 1,
                    visibility: .tombstone
                ),
                try fragment(parent, start: 1, length: 1)
            ]
        )
        let original = value
        let inserted = try change(
            state: value,
            offset: 1,
            text: "y",
            counter: 10
        )

        let result = try SyncBatchAnchoredInsertReplay.applying(inserted, to: value)

        XCTAssertEqual(result.visibleText, "AyB")
        XCTAssertEqual(result.sequenceState.tombstonedUTF16Count, 1)
        XCTAssertEqual(result.sequenceState.visibility(of: hiddenElement), .tombstone)
        XCTAssertEqual(value, original)
    }

    func testCompatibilityOffsetAndHashDoNotAffectReplay() throws {
        let value = try state(text: "AB")
        let valid = try change(
            state: value,
            offset: 1,
            text: "x",
            counter: 10
        )
        let expected = try SyncBatchAnchoredInsertReplay.applying(valid, to: value)

        for offset in [-1, Int.max] {
            let altered = try replacingOffset(offset, in: valid)
            XCTAssertEqual(
                try SyncBatchAnchoredInsertReplay.applying(altered, to: value),
                expected
            )
        }

        let matchingHash = SyncBatchContentHash.sha256Hex(for: value.visibleText)
        for hash in [matchingHash, "intentionally-wrong"] {
            let altered = try replacingBaseContentHash(hash, in: valid)
            XCTAssertEqual(
                try SyncBatchAnchoredInsertReplay.applying(altered, to: value),
                expected
            )
        }

        let hashless = try replacingBaseContentHash(nil, in: valid)
        XCTAssertEqual(
            try SyncBatchAnchoredInsertReplay.applying(hashless, to: value),
            expected
        )
    }

    func testCoreErrorsEscapeUnchangedAndPreserveInputState() throws {
        let value = try state(text: "AB")
        let original = value
        let valid = try change(
            state: value,
            offset: 1,
            text: "x",
            counter: 10
        )

        let missingElement = try element(operation(99), 0)
        let missingPayload = SyncTextInsertOperationPayload(
            operationID: valid.payload.operationID,
            anchor: .after(missingElement)
        )
        let missingChange = try replacingPayload(missingPayload, in: valid)
        assertReplayError(
            .missingAnchorDependency(missingElement),
            change: missingChange,
            state: value
        )
        XCTAssertEqual(value, original)

        let outOfBoundsElement = try element(operation(1), 2)
        let outOfBoundsPayload = SyncTextInsertOperationPayload(
            operationID: valid.payload.operationID,
            anchor: .after(outOfBoundsElement)
        )
        let outOfBoundsChange = try replacingPayload(outOfBoundsPayload, in: valid)
        assertReplayError(
            .anchorElementOutOfBounds(outOfBoundsElement),
            change: outOfBoundsChange,
            state: value
        )
        XCTAssertEqual(value, original)
    }

    private func state(text: String) throws -> SyncTextSequenceState {
        guard !text.isEmpty else { return .empty }
        let operationID = operation(1)
        return try SyncTextSequenceState(
            runs: [try run(operationID, text: text)],
            fragments: [
                try fragment(
                    operationID,
                    start: 0,
                    length: text.utf16.count
                )
            ]
        )
    }

    private func change(
        state: SyncTextSequenceState,
        offset: Int,
        text: String,
        counter: UInt64
    ) throws -> SyncBatchNoteBodyTextInsertedAnchoredChange {
        let value = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: offset,
            text: text,
            modifiedAt: modifiedAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: state.visibleText),
            operationID: operation(counter),
            state: state
        )
        guard case .noteBodyTextInsertedAnchored(let anchored) = value else {
            XCTFail("Expected anchored inserted change")
            throw TestError.unexpectedChange
        }
        return anchored
    }

    private func operation(_ counter: UInt64) -> SyncOperationID {
        SyncOperationID(deviceID: deviceID, localCounter: counter)
    }

    private func element(
        _ operationID: SyncOperationID,
        _ offset: Int
    ) throws -> SyncTextElementID {
        try SyncTextElementID(
            operationID: operationID,
            elementOffset: offset
        )
    }

    private func run(
        _ operationID: SyncOperationID,
        left: SyncTextElementID? = nil,
        right: SyncTextElementID? = nil,
        text: String
    ) throws -> SyncTextSequenceRun {
        try SyncTextSequenceRun(
            operationID: operationID,
            origin: SyncTextInsertionOrigin(
                leftElementID: left,
                rightElementID: right
            ),
            text: text
        )
    }

    private func fragment(
        _ operationID: SyncOperationID,
        start: Int,
        length: Int,
        visibility: SyncTextSequenceElementVisibility = .visible
    ) throws -> SyncTextSequenceFragment {
        try SyncTextSequenceFragment(
            operationID: operationID,
            startOffset: start,
            utf16Length: length,
            visibility: visibility
        )
    }

    private func replacingOffset(
        _ offset: Int,
        in change: SyncBatchNoteBodyTextInsertedAnchoredChange
    ) throws -> SyncBatchNoteBodyTextInsertedAnchoredChange {
        var object = try encodedObject(change)
        object["utf16Offset"] = offset
        return try decodeChange(object)
    }

    private func replacingBaseContentHash(
        _ hash: String?,
        in change: SyncBatchNoteBodyTextInsertedAnchoredChange
    ) throws -> SyncBatchNoteBodyTextInsertedAnchoredChange {
        var object = try encodedObject(change)
        if let hash {
            object["baseContentHash"] = hash
        } else {
            object.removeValue(forKey: "baseContentHash")
        }
        return try decodeChange(object)
    }

    private func replacingPayload(
        _ payload: SyncTextInsertOperationPayload,
        in change: SyncBatchNoteBodyTextInsertedAnchoredChange
    ) throws -> SyncBatchNoteBodyTextInsertedAnchoredChange {
        var object = try encodedObject(change)
        object["payload"] = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(payload)
        )
        return try decodeChange(object)
    }

    private func encodedObject(
        _ change: SyncBatchNoteBodyTextInsertedAnchoredChange
    ) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(change)
        )
        return try XCTUnwrap(object as? [String: Any])
    }

    private func decodeChange(
        _ object: [String: Any]
    ) throws -> SyncBatchNoteBodyTextInsertedAnchoredChange {
        try JSONDecoder().decode(
            SyncBatchNoteBodyTextInsertedAnchoredChange.self,
            from: JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys]
            )
        )
    }

    private func assertReplayError(
        _ expected: SyncTextSequenceStateError,
        change: SyncBatchNoteBodyTextInsertedAnchoredChange,
        state: SyncTextSequenceState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            _ = try SyncBatchAnchoredInsertReplay.applying(change, to: state)
            XCTFail("Expected replay failure", file: file, line: line)
        } catch {
            XCTAssertEqual(
                error as? SyncTextSequenceStateError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private enum TestError: Error {
        case unexpectedChange
    }
}

final class SyncBatchAnchoredDeleteReplayTests: XCTestCase {
    private let noteID = UUID(uuidString: "17620000-0000-0000-0000-000000000001")!
    private let deviceID = UUID(uuidString: "17620000-0000-0000-0000-000000000002")!
    private let modifiedAt = Date(timeIntervalSince1970: 1_762)

    func testIdentityOnlyReplayIgnoresCompatibilityMetadataAndPreservesInput() throws {
        let value = try state(text: "ABCDE")
        let original = value
        let valid = try deleteChange(
            state: value,
            offset: 1,
            length: 2,
            expectedText: "BC",
            counter: 10
        )
        let expected = try SyncBatchAnchoredDeleteReplay.applying(valid, to: value)

        XCTAssertEqual(expected.visibleText, "ADE")
        XCTAssertEqual(expected.sequenceState.visibleUTF16Count, 3)
        XCTAssertEqual(expected.sequenceState.tombstonedUTF16Count, 2)
        XCTAssertEqual(value, original)

        let alteredChanges = [
            try replacingCompatibilityMetadata(
                offset: -1,
                length: Int.max,
                expectedText: "not-the-target",
                baseContentHash: "intentionally-wrong",
                in: valid
            ),
            try replacingCompatibilityMetadata(
                offset: Int.max,
                length: 1,
                expectedText: nil,
                baseContentHash: nil,
                in: valid
            )
        ]

        for altered in alteredChanges {
            let result = try SyncBatchAnchoredDeleteReplay.applying(altered, to: value)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(result.sequenceState.runs, expected.sequenceState.runs)
            XCTAssertEqual(result.sequenceState.fragments, expected.sequenceState.fragments)
            XCTAssertEqual(result.visibleText, expected.visibleText)
            XCTAssertEqual(
                result.sequenceState.visibleUTF16Count,
                expected.sequenceState.visibleUTF16Count
            )
            XCTAssertEqual(
                result.sequenceState.tombstonedUTF16Count,
                expected.sequenceState.tombstonedUTF16Count
            )
            XCTAssertEqual(value, original)
        }
    }

    func testRepeatedAndPartiallyRepeatedReplayIsIdempotent() throws {
        let value = try state(text: "ABCDE")
        let original = value
        let partial = try deleteChange(
            state: value,
            offset: 2,
            length: 1,
            expectedText: "C",
            counter: 10
        )
        let complete = try deleteChange(
            state: value,
            offset: 1,
            length: 3,
            expectedText: "BCD",
            counter: 11
        )

        let partialResult = try SyncBatchAnchoredDeleteReplay.applying(partial, to: value)
        XCTAssertEqual(partialResult.visibleText, "ABDE")
        XCTAssertEqual(value, original)

        let partialState = partialResult.sequenceState
        let originalPartialState = partialState
        let completeResult = try SyncBatchAnchoredDeleteReplay.applying(
            complete,
            to: partialState
        )
        XCTAssertEqual(completeResult.visibleText, "AE")
        XCTAssertEqual(completeResult.sequenceState.tombstonedUTF16Count, 3)
        XCTAssertEqual(partialState, originalPartialState)

        let completeState = completeResult.sequenceState
        let originalCompleteState = completeState
        let repeated = try SyncBatchAnchoredDeleteReplay.applying(
            complete,
            to: completeState
        )
        XCTAssertEqual(repeated, completeResult)
        XCTAssertEqual(completeState, originalCompleteState)
        XCTAssertEqual(value, original)
    }

    func testInsertDeleteReplayConvergesAcrossArrivalOrders() throws {
        let base = try state(text: "AB")
        let original = base
        let inserted = try insertChange(
            state: base,
            offset: 1,
            text: "x",
            counter: 10
        )
        let deleted = try deleteChange(
            state: base,
            offset: 0,
            length: 1,
            expectedText: "A",
            counter: 11
        )

        let insertFirst = try SyncBatchAnchoredInsertReplay.applying(inserted, to: base)
        let insertFirstState = insertFirst.sequenceState
        let originalInsertFirstState = insertFirstState
        let insertThenDelete = try SyncBatchAnchoredDeleteReplay.applying(
            deleted,
            to: insertFirstState
        )

        let deleteFirst = try SyncBatchAnchoredDeleteReplay.applying(deleted, to: base)
        let deleteFirstState = deleteFirst.sequenceState
        let originalDeleteFirstState = deleteFirstState
        let deleteThenInsert = try SyncBatchAnchoredInsertReplay.applying(
            inserted,
            to: deleteFirstState
        )

        XCTAssertEqual(insertThenDelete.sequenceState, deleteThenInsert.sequenceState)
        XCTAssertEqual(insertThenDelete.visibleText, "xB")
        XCTAssertEqual(deleteThenInsert.visibleText, "xB")
        XCTAssertEqual(insertThenDelete.sequenceState.visibleUTF16Count, 2)
        XCTAssertEqual(insertThenDelete.sequenceState.tombstonedUTF16Count, 1)
        XCTAssertEqual(base, original)
        XCTAssertEqual(insertFirstState, originalInsertFirstState)
        XCTAssertEqual(deleteFirstState, originalDeleteFirstState)
    }

    func testInsertionCanUseDeletedAnchor() throws {
        let base = try state(text: "AB")
        let original = base
        let inserted = try insertChange(
            state: base,
            offset: 1,
            text: "x",
            counter: 10
        )
        let deleted = try deleteChange(
            state: base,
            offset: 0,
            length: 1,
            expectedText: "A",
            counter: 11
        )
        let anchorElement = try element(operation(1), 0)

        let deletedResult = try SyncBatchAnchoredDeleteReplay.applying(deleted, to: base)
        let deletedState = deletedResult.sequenceState
        let originalDeletedState = deletedState
        let result = try SyncBatchAnchoredInsertReplay.applying(inserted, to: deletedState)

        XCTAssertEqual(result.visibleText, "xB")
        XCTAssertEqual(result.sequenceState.visibility(of: anchorElement), .tombstone)
        XCTAssertEqual(deletedState, originalDeletedState)
        XCTAssertEqual(base, original)
    }

    func testCoreErrorsEscapeUnchangedAndPreserveInputState() throws {
        let value = try state(text: "A😀B")
        let original = value
        let valid = try deleteChange(
            state: value,
            offset: 1,
            length: 2,
            expectedText: "😀",
            counter: 10
        )

        let missingOperation = operation(99)
        try assertReplayError(
            .missingDeleteDependency(missingOperation),
            payload: SyncTextDeleteOperationPayload(
                operationID: valid.payload.operationID,
                deletedElementIDSpans: [
                    try span(missingOperation, start: 0, length: 1)
                ]
            ),
            change: valid,
            state: value
        )

        let outOfBounds = try span(operation(1), start: 0, length: 5)
        try assertReplayError(
            .deleteTargetRangeExceedsRun(outOfBounds),
            payload: SyncTextDeleteOperationPayload(
                operationID: valid.payload.operationID,
                deletedElementIDSpans: [outOfBounds]
            ),
            change: valid,
            state: value
        )

        let lowerSplit = try span(operation(1), start: 2, length: 1)
        try assertReplayError(
            .deleteTargetSplitsSurrogatePair(lowerSplit, offset: 2),
            payload: SyncTextDeleteOperationPayload(
                operationID: valid.payload.operationID,
                deletedElementIDSpans: [lowerSplit]
            ),
            change: valid,
            state: value
        )

        let upperSplit = try span(operation(1), start: 1, length: 1)
        try assertReplayError(
            .deleteTargetSplitsSurrogatePair(upperSplit, offset: 2),
            payload: SyncTextDeleteOperationPayload(
                operationID: valid.payload.operationID,
                deletedElementIDSpans: [upperSplit]
            ),
            change: valid,
            state: value
        )

        XCTAssertEqual(value, original)
    }

    func testMultiSpanFailureIsAtomic() throws {
        let value = try state(text: "AB")
        let original = value
        let valid = try deleteChange(
            state: value,
            offset: 0,
            length: 1,
            expectedText: "A",
            counter: 10
        )
        let missingOperation = operation(99)
        let payload = try SyncTextDeleteOperationPayload(
            operationID: valid.payload.operationID,
            deletedElementIDSpans: [
                try span(operation(1), start: 0, length: 1),
                try span(missingOperation, start: 0, length: 1)
            ]
        )

        try assertReplayError(
            .missingDeleteDependency(missingOperation),
            payload: payload,
            change: valid,
            state: value
        )
        XCTAssertEqual(value, original)
        XCTAssertEqual(value.visibleText, "AB")
        XCTAssertEqual(value.tombstonedUTF16Count, 0)
    }

    private func state(text: String) throws -> SyncTextSequenceState {
        guard !text.isEmpty else { return .empty }
        let operationID = operation(1)
        return try SyncTextSequenceState(
            runs: [try run(operationID, text: text)],
            fragments: [
                try fragment(
                    operationID,
                    start: 0,
                    length: text.utf16.count
                )
            ]
        )
    }

    private func deleteChange(
        state: SyncTextSequenceState,
        offset: Int,
        length: Int,
        expectedText: String?,
        counter: UInt64
    ) throws -> SyncBatchNoteBodyTextDeletedAnchoredChange {
        let value = try SyncBatchAnchoredPayloadAdapter.makeDeletedChange(
            noteID: noteID,
            utf16Offset: offset,
            utf16Length: length,
            expectedText: expectedText,
            modifiedAt: modifiedAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: state.visibleText),
            operationID: operation(counter),
            state: state
        )
        guard case .noteBodyTextDeletedAnchored(let anchored) = value else {
            XCTFail("Expected anchored deleted change")
            throw TestError.unexpectedChange
        }
        return anchored
    }

    private func insertChange(
        state: SyncTextSequenceState,
        offset: Int,
        text: String,
        counter: UInt64
    ) throws -> SyncBatchNoteBodyTextInsertedAnchoredChange {
        let value = try SyncBatchAnchoredPayloadAdapter.makeInsertedChange(
            noteID: noteID,
            utf16Offset: offset,
            text: text,
            modifiedAt: modifiedAt,
            baseContentHash: SyncBatchContentHash.sha256Hex(for: state.visibleText),
            operationID: operation(counter),
            state: state
        )
        guard case .noteBodyTextInsertedAnchored(let anchored) = value else {
            XCTFail("Expected anchored inserted change")
            throw TestError.unexpectedChange
        }
        return anchored
    }

    private func operation(_ counter: UInt64) -> SyncOperationID {
        SyncOperationID(deviceID: deviceID, localCounter: counter)
    }

    private func element(
        _ operationID: SyncOperationID,
        _ offset: Int
    ) throws -> SyncTextElementID {
        try SyncTextElementID(
            operationID: operationID,
            elementOffset: offset
        )
    }

    private func span(
        _ operationID: SyncOperationID,
        start: Int,
        length: Int
    ) throws -> SyncTextElementIDSpan {
        try SyncTextElementIDSpan(
            operationID: operationID,
            startOffset: start,
            utf16Length: length
        )
    }

    private func run(
        _ operationID: SyncOperationID,
        text: String
    ) throws -> SyncTextSequenceRun {
        try SyncTextSequenceRun(
            operationID: operationID,
            origin: SyncTextInsertionOrigin(
                leftElementID: nil,
                rightElementID: nil
            ),
            text: text
        )
    }

    private func fragment(
        _ operationID: SyncOperationID,
        start: Int,
        length: Int,
        visibility: SyncTextSequenceElementVisibility = .visible
    ) throws -> SyncTextSequenceFragment {
        try SyncTextSequenceFragment(
            operationID: operationID,
            startOffset: start,
            utf16Length: length,
            visibility: visibility
        )
    }

    private func replacingCompatibilityMetadata(
        offset: Int,
        length: Int,
        expectedText: String?,
        baseContentHash: String?,
        in change: SyncBatchNoteBodyTextDeletedAnchoredChange
    ) throws -> SyncBatchNoteBodyTextDeletedAnchoredChange {
        var object = try encodedObject(change)
        object["utf16Offset"] = offset
        object["utf16Length"] = length
        if let expectedText {
            object["expectedText"] = expectedText
        } else {
            object.removeValue(forKey: "expectedText")
        }
        if let baseContentHash {
            object["baseContentHash"] = baseContentHash
        } else {
            object.removeValue(forKey: "baseContentHash")
        }
        return try decodeChange(object)
    }

    private func replacingPayload(
        _ payload: SyncTextDeleteOperationPayload,
        in change: SyncBatchNoteBodyTextDeletedAnchoredChange
    ) throws -> SyncBatchNoteBodyTextDeletedAnchoredChange {
        var object = try encodedObject(change)
        object["payload"] = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(payload)
        )
        return try decodeChange(object)
    }

    private func encodedObject(
        _ change: SyncBatchNoteBodyTextDeletedAnchoredChange
    ) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(change)
        )
        return try XCTUnwrap(object as? [String: Any])
    }

    private func decodeChange(
        _ object: [String: Any]
    ) throws -> SyncBatchNoteBodyTextDeletedAnchoredChange {
        try JSONDecoder().decode(
            SyncBatchNoteBodyTextDeletedAnchoredChange.self,
            from: JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys]
            )
        )
    }

    private func assertReplayError(
        _ expected: SyncTextSequenceStateError,
        payload: SyncTextDeleteOperationPayload,
        change: SyncBatchNoteBodyTextDeletedAnchoredChange,
        state: SyncTextSequenceState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let altered = try replacingPayload(payload, in: change)
        do {
            _ = try SyncBatchAnchoredDeleteReplay.applying(altered, to: state)
            XCTFail("Expected replay failure", file: file, line: line)
        } catch {
            XCTAssertEqual(
                error as? SyncTextSequenceStateError,
                expected,
                file: file,
                line: line
            )
        }
    }

    private enum TestError: Error {
        case unexpectedChange
    }
}

private actor TransferOperationReserver: SyncOperationIDReserving {
    let deviceID: UUID
    private(set) var reservationCount = 0

    init(deviceID: UUID) { self.deviceID = deviceID }

    func reserveOperationID() async throws -> SyncOperationID {
        reservationCount += 1
        return SyncOperationID(deviceID: deviceID, localCounter: UInt64(100 + reservationCount))
    }
}
