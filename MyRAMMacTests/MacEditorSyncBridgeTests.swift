import AppKit
import SwiftUI
import XCTest
@testable import MyRAMMac

@MainActor
final class MacEditorSyncBridgeTests: XCTestCase {
    func testMYR226CommittedTransferPublishesNativeBufferAndClearsBodyUndo() throws {
        let view = makeTextView("left 🌱 right")
        let bridge = MacEditorSyncBridge()
        bridge.textView = view
        let undo = UndoManager()
        let delegate = UndoProvidingTextViewDelegate(undoManager: undo)
        view.delegate = delegate
        let target = UndoTarget()
        undo.registerUndo(withTarget: target) { $0.didUndo = true }
        var publications = 0
        bridge.publishAttributedText = { text in
            XCTAssertTrue(bridge.isApplyingRemoteSync)
            XCTAssertEqual(text.string, "left  right")
            XCTAssertFalse(undo.canUndo)
            publications += 1
        }
        let storage = try XCTUnwrap(view.textStorage)
        bridge.publishCommittedTransfer(NSAttributedString(string: "left  right"), caret: 5)
        XCTAssertTrue(view.textStorage === storage)
        XCTAssertEqual(view.string, "left  right")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
        XCTAssertEqual(publications, 1)
        XCTAssertFalse(bridge.isApplyingRemoteSync)
        XCTAssertFalse(target.didUndo)
        withExtendedLifetime(delegate) {}
    }

    func testSelectedInsertionMutatesTextStorageIncrementallyAndPublishesOnce() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        textView.setSelectedRange(NSRange(location: 5, length: 0))
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView
        var published: [String] = []
        bridge.publishAttributedText = { published.append($0.string) }

        let result = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 5, text: "!", modifiedAt: Date()))],
            selectedNoteID: noteID,
            authoritativeBody: "Hello!"
        )

        XCTAssertEqual(textView.string, "Hello!")
        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 1, disposition: .applied))
        XCTAssertEqual(published, ["Hello!"])
    }

    func testSelectedDeletionMutatesTextStorageIncrementally() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView

        let result = bridge.applyBatch(
            [
                .applyBodyDeletion(
                    AppliedEditorBodyDeletion(
                        noteID: noteID,
                        range: NSRange(location: 1, length: 2),
                        deletedText: "el",
                        modifiedAt: Date()
                    )
                )
            ],
            selectedNoteID: noteID,
            authoritativeBody: "Hlo"
        )

        XCTAssertEqual(textView.string, "Hlo")
        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 1, disposition: .applied))
    }

    func testDeletionMismatchRequiresFallbackWithoutMutatingText() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView

        let result = bridge.applyBatch(
            [
                .applyBodyDeletion(
                    AppliedEditorBodyDeletion(
                        noteID: noteID,
                        range: NSRange(location: 1, length: 2),
                        deletedText: "xx",
                        modifiedAt: Date()
                    )
                )
            ],
            selectedNoteID: noteID,
            authoritativeBody: "Hlo"
        )

        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 0, disposition: .requiresReload(.deletedTextMismatch)))
    }

    func testInsertionBeforeCaretShiftsSelectionForward() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        textView.setSelectedRange(NSRange(location: 5, length: 0))
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView

        _ = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 0, text: "Say ", modifiedAt: Date()))],
            selectedNoteID: noteID,
            authoritativeBody: "Say Hello"
        )

        XCTAssertEqual(textView.selectedRange(), NSRange(location: 9, length: 0))
    }

    func testNonSelectedActionIsIgnored() {
        let selectedID = UUID()
        let textView = makeTextView("Hello")
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView

        let result = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: UUID(), utf16Offset: 0, text: "x", modifiedAt: Date()))],
            selectedNoteID: selectedID,
            authoritativeBody: "Hello"
        )

        XCTAssertEqual(textView.string, "Hello")
        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 0, disposition: .noApplicableMutations))
    }

    func testRemoteBridgeMutationsDoNotNotifyOutgoingCaptureButLocalEditsDo() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        let bridge = MacEditorSyncBridge()
        var changeCount = 0
        let coordinator = MacTextViewRepresentable.Coordinator(
            attributedText: .constant(NSAttributedString(string: "Hello")),
            syncBridge: bridge,
            formattingController: MacFormattingController(),
            onTextChanged: { changeCount += 1 }
        )
        coordinator.textView = textView
        textView.textStorage?.delegate = coordinator
        coordinator.register(textView)

        _ = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 5, text: "!", modifiedAt: Date()))],
            selectedNoteID: noteID,
            authoritativeBody: "Hello!"
        )
        _ = bridge.applyBatch(
            [
                .applyBodyDeletion(
                    AppliedEditorBodyDeletion(
                        noteID: noteID,
                        range: NSRange(location: 5, length: 1),
                        deletedText: "!",
                        modifiedAt: Date()
                    )
                )
            ],
            selectedNoteID: noteID,
            authoritativeBody: "Hello"
        )
        XCTAssertEqual(changeCount, 0)

        textView.textStorage?.replaceCharacters(in: NSRange(location: 5, length: 0), with: "?")

        XCTAssertEqual(changeCount, 1)
    }

    func testColorPanelEditPublishesExplicitColorWithoutStaleAutomaticMarker() {
        let initial = MacEditorTextColorPolicy.normalizedForDisplay(
            NSAttributedString(string: "Color")
        )
        let textView = makeTextView("Color")
        textView.textStorage?.setAttributedString(initial)

        var captured: NSAttributedString?
        let binding = Binding<NSAttributedString>(
            get: { captured ?? initial },
            set: { captured = $0 }
        )
        var notificationCount = 0
        let coordinator = MacTextViewRepresentable.Coordinator(
            attributedText: binding,
            syncBridge: MacEditorSyncBridge(),
            formattingController: MacFormattingController(),
            onTextChanged: { notificationCount += 1 }
        )
        coordinator.textView = textView
        textView.textStorage?.delegate = coordinator
        coordinator.register(textView)

        let color = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        textView.textStorage?.addAttribute(
            .foregroundColor,
            value: color,
            range: NSRange(location: 0, length: 5)
        )

        XCTAssertEqual(notificationCount, 1)
        XCTAssertEqual(
            captured?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
            color
        )
        XCTAssertNil(captured?.attribute(.autoTextColorDisplay, at: 0, effectiveRange: nil))
    }

    func testRemoteMutationClearsUndoManager() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        let undoManager = UndoManager()
        let delegate = UndoProvidingTextViewDelegate(undoManager: undoManager)
        textView.delegate = delegate
        let target = UndoTarget()
        undoManager.registerUndo(withTarget: target) { $0.didUndo = true }
        XCTAssertTrue(undoManager.canUndo)

        let bridge = MacEditorSyncBridge()
        bridge.textView = textView
        _ = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 5, text: "!", modifiedAt: Date()))],
            selectedNoteID: noteID,
            authoritativeBody: "Hello!"
        )

        XCTAssertFalse(undoManager.canUndo)
    }

    func testZeroActionApplyDoesNotClearUndoManager() {
        let textView = makeTextView("Hello")
        let undoManager = UndoManager()
        let delegate = UndoProvidingTextViewDelegate(undoManager: undoManager)
        textView.delegate = delegate
        let target = UndoTarget()
        undoManager.registerUndo(withTarget: target) { $0.didUndo = true }
        XCTAssertTrue(undoManager.canUndo)

        let bridge = MacEditorSyncBridge()
        bridge.textView = textView
        _ = bridge.applyBatch([], selectedNoteID: UUID(), authoritativeBody: "Hello")

        XCTAssertTrue(undoManager.canUndo)
    }

    func testLargeInsertionPreservesSelectionAndScrollOrigin() {
        let noteID = UUID()
        let body = String(repeating: "0123456789\n", count: 2_000)
        let textView = makeScrollableTextView(body)
        textView.setSelectedRange(NSRange(location: body.utf16.count - 20, length: 10))
        let originalOrigin = CGPoint(x: 0, y: 600)
        textView.enclosingScrollView?.contentView.setBoundsOrigin(originalOrigin)
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView

        let result = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 5, text: "REMOTE", modifiedAt: Date()))],
            selectedNoteID: noteID,
            authoritativeBody: (body as NSString).replacingCharacters(in: NSRange(location: 5, length: 0), with: "REMOTE")
        )

        XCTAssertEqual(result.disposition, .applied)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: body.utf16.count - 14, length: 10))
        XCTAssertEqual(textView.enclosingScrollView?.contentView.bounds.origin, originalOrigin)
    }

    func testSustainedMutationBatchPublishesOnce() {
        let noteID = UUID()
        let textView = makeTextView("abcdef")
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView
        let metrics = EditorRemoteFullDocumentMetrics()
        bridge.fullDocumentMetrics = metrics
        var publishCount = 0
        bridge.publishAttributedText = { _ in publishCount += 1 }

        let result = bridge.applyBatch(
            [
                .applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 0, text: "1", modifiedAt: Date())),
                .applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 7, text: "2", modifiedAt: Date())),
                .applyBodyDeletion(AppliedEditorBodyDeletion(noteID: noteID, range: NSRange(location: 2, length: 1), deletedText: "b", modifiedAt: Date()))
            ],
            selectedNoteID: noteID,
            authoritativeBody: "1acdef2"
        )

        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 3, disposition: .applied))
        XCTAssertEqual(publishCount, 1)
        XCTAssertEqual(metrics.attributedStringCopyCount, 1)
        XCTAssertEqual(metrics.authoritativeBodyComparisonCount, 1)
        XCTAssertEqual(metrics.wholeNoteReloadCount, 0)
    }

    func testPostApplyAuthoritativeBodyMismatchRequiresFallback() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        let undoManager = UndoManager()
        let delegate = UndoProvidingTextViewDelegate(undoManager: undoManager)
        textView.delegate = delegate
        let target = UndoTarget()
        undoManager.registerUndo(withTarget: target) { $0.didUndo = true }
        XCTAssertTrue(undoManager.canUndo)
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView
        let metrics = EditorRemoteFullDocumentMetrics()
        bridge.fullDocumentMetrics = metrics
        var publishCount = 0
        bridge.publishAttributedText = { _ in publishCount += 1 }

        let result = bridge.applyBatch(
            [.applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 5, text: "!", modifiedAt: Date()))],
            selectedNoteID: noteID,
            authoritativeBody: "different"
        )

        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 1, disposition: .requiresReload(.postApplyBodyMismatch)))
        XCTAssertEqual(textView.string, "Hello!")
        XCTAssertEqual(publishCount, 0)
        XCTAssertFalse(undoManager.canUndo)
        XCTAssertEqual(metrics.attributedStringCopyCount, 0)
        XCTAssertEqual(metrics.authoritativeBodyComparisonCount, 1)
    }

    func testPartialBatchApplicationSuppressesPublishAndClearsUndo() {
        let noteID = UUID()
        let textView = makeTextView("Hello")
        let undoManager = UndoManager()
        let delegate = UndoProvidingTextViewDelegate(undoManager: undoManager)
        textView.delegate = delegate
        let target = UndoTarget()
        undoManager.registerUndo(withTarget: target) { $0.didUndo = true }
        XCTAssertTrue(undoManager.canUndo)
        let bridge = MacEditorSyncBridge()
        bridge.textView = textView
        var publishCount = 0
        bridge.publishAttributedText = { _ in publishCount += 1 }

        let result = bridge.applyBatch(
            [
                .applyBodyInsertion(AppliedEditorBodyInsertion(noteID: noteID, utf16Offset: 5, text: "!", modifiedAt: Date())),
                .applyBodyDeletion(AppliedEditorBodyDeletion(noteID: noteID, range: NSRange(location: 20, length: 1), deletedText: "x", modifiedAt: Date()))
            ],
            selectedNoteID: noteID,
            authoritativeBody: "Hello!"
        )

        XCTAssertEqual(result, EditorRemoteBatchApplyResult(appliedCount: 1, disposition: .requiresReload(.partialBatchApplication)))
        XCTAssertEqual(textView.string, "Hello!")
        XCTAssertEqual(publishCount, 0)
        XCTAssertFalse(undoManager.canUndo)
    }

    func testSelectedEditorReloaderAppliesContentAndRecordsMetricWhenReloadOccurs() {
        let note = Note(title: "Reloaded", content: "Body")
        let metrics = EditorRemoteFullDocumentMetrics()
        var appliedContent: [String] = []

        let outcome = MacSelectedEditorReloader.reload(
            hasUnsavedChanges: false,
            selectedNote: note,
            recordWholeNoteReload: { metrics.recordWholeNoteReload() },
            loadAttributedContent: { note in NSAttributedString(string: note.content) },
            applyAttributedContent: { attributedContent in appliedContent.append(attributedContent.string) }
        )

        XCTAssertEqual(outcome, .reloaded)
        XCTAssertEqual(appliedContent, ["Body"])
        XCTAssertEqual(metrics.wholeNoteReloadCount, 1)
    }

    func testSelectedEditorReloaderDefersWithoutMetricWhenUnsavedChangesExist() {
        let note = Note(title: "Reloaded", content: "Body")
        let metrics = EditorRemoteFullDocumentMetrics()
        var appliedContent: [String] = []

        let outcome = MacSelectedEditorReloader.reload(
            hasUnsavedChanges: true,
            selectedNote: note,
            recordWholeNoteReload: { metrics.recordWholeNoteReload() },
            loadAttributedContent: { note in NSAttributedString(string: note.content) },
            applyAttributedContent: { attributedContent in appliedContent.append(attributedContent.string) }
        )

        XCTAssertEqual(outcome, .deferredForUnsavedChanges)
        XCTAssertTrue(appliedContent.isEmpty)
        XCTAssertEqual(metrics.wholeNoteReloadCount, 0)
    }

    func testSelectedEditorReloaderSkipsWithoutMetricWhenSelectedNoteIsMissing() {
        let metrics = EditorRemoteFullDocumentMetrics()
        var appliedContent: [String] = []

        let outcome = MacSelectedEditorReloader.reload(
            hasUnsavedChanges: false,
            selectedNote: nil,
            recordWholeNoteReload: { metrics.recordWholeNoteReload() },
            loadAttributedContent: { note in NSAttributedString(string: note.content) },
            applyAttributedContent: { attributedContent in appliedContent.append(attributedContent.string) }
        )

        XCTAssertEqual(outcome, .noSelectedNote)
        XCTAssertTrue(appliedContent.isEmpty)
        XCTAssertEqual(metrics.wholeNoteReloadCount, 0)
    }

    func testRemoteInsertionBesideAutoTextRetainsMarker() {
        let attributed = MacEditorTextColorPolicy.normalizedForDisplay(NSAttributedString(string: "A"))

        let attributes = MacRemoteInsertionAttributePolicy.attributesForRemoteInsertion(in: attributed, at: 1)

        XCTAssertEqual(attributes[.foregroundColor] as? NSColor, .textColor)
        XCTAssertEqual(attributes[.autoTextColorDisplay] as? Bool, true)
    }

    func testRemoteInsertionBesideExplicitTextRetainsExplicitColor() {
        let attributed = NSMutableAttributedString(string: "A")
        attributed.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: 1))

        let attributes = MacRemoteInsertionAttributePolicy.attributesForRemoteInsertion(in: attributed, at: 1)

        XCTAssertEqual(attributes[.foregroundColor] as? NSColor, .systemRed)
        XCTAssertNil(attributes[.autoTextColorDisplay])
    }

    private func makeTextView(_ string: String) -> NSTextView {
        let textView = NSTextView()
        textView.textStorage?.setAttributedString(NSAttributedString(string: string))
        return textView
    }

    private func makeScrollableTextView(_ string: String) -> NSTextView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scrollView.documentView = textView
        textView.textStorage?.setAttributedString(NSAttributedString(string: string))
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        return textView
    }

    private final class UndoProvidingTextViewDelegate: NSObject, NSTextViewDelegate {
        let undoManager: UndoManager

        init(undoManager: UndoManager) {
            self.undoManager = undoManager
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            undoManager
        }
    }

    private final class UndoTarget: NSObject {
        var didUndo = false
    }
}
