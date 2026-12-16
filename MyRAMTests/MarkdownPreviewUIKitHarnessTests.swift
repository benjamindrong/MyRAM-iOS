import UIKit
import XCTest
@testable import MyRAM

@MainActor
private final class DeferredOperationQueue {
    typealias Operation = @MainActor () -> Void

    private(set) var operations: [Operation] = []

    func schedule(_ operation: @escaping Operation) {
        operations.append(operation)
    }

    func run(at index: Int) {
        let operation = operations.remove(at: index)
        operation()
    }
}

@MainActor
private final class MarkdownPreviewUIKitSyncHarness {
    let generationOwner = MarkdownPreviewUIKitSyncGenerationOwner()
    var appliedState = MarkdownPreviewUIKitAppliedContentState()
    var boundPlainText: String
    var boundRichTextData: Data?
    var isAvailable = true
    var scheduledOperations: [@MainActor () -> Void] = []
    var plainWrites: [String] = []
    var richTextWrites: [Data?] = []
    var publications: [String] = []
    var events: [String] = []
    var completionCounts: [String: Int] = [:]
    var recordedGenerations: [MarkdownPreviewUIKitSyncGeneration] = []
    var clearedGenerations: [MarkdownPreviewUIKitSyncGeneration] = []
    var discardedGenerations: [MarkdownPreviewUIKitSyncGeneration] = []
    var afterPlainWrite: (() -> Void)?
    var afterRichTextWrite: (() -> Void)?
    var afterPublication: (() -> Void)?

    init(boundPlainText: String = "Initial", boundRichTextData: Data? = nil) {
        self.boundPlainText = boundPlainText
        self.boundRichTextData = boundRichTextData
    }

    func synchronize(
        label: String,
        nativePlainText: String,
        richTextDisposition: MarkdownPreviewUIKitRichTextBindingDisposition = .replace(nil),
        requiresPublication: Bool = false,
        isUpdatingUIView: Bool,
        completionAction: (() -> Void)? = nil
    ) {
        MarkdownPreviewUIKitSyncExecutor.synchronize(
            nativePlainText: nativePlainText,
            richTextBindingDisposition: richTextDisposition,
            richTextUpdate: richTextUpdate(for: richTextDisposition),
            requiresPublication: requiresPublication,
            isUpdatingUIView: isUpdatingUIView,
            generationOwner: generationOwner,
            dependencies: dependencies(),
            completion: { [weak self] in
                guard let self else { return }
                completionCounts[label, default: 0] += 1
                events.append("complete:\(label)")
                completionAction?()
            }
        )
    }

    func runScheduled(at index: Int) {
        let operation = scheduledOperations.remove(at: index)
        operation()
    }

    private func dependencies() -> MarkdownPreviewUIKitSyncDependencies {
        MarkdownPreviewUIKitSyncDependencies(
            isAvailable: { [weak self] in self?.isAvailable == true },
            getBoundPlainText: { [weak self] in self?.boundPlainText ?? "" },
            getBoundRichTextData: { [weak self] in self?.boundRichTextData },
            setBoundPlainText: { [weak self] plainText in
                guard let self else { return }
                boundPlainText = plainText
                plainWrites.append(plainText)
                afterPlainWrite?()
            },
            setBoundRichTextData: { [weak self] richTextData in
                guard let self else { return }
                boundRichTextData = richTextData
                richTextWrites.append(richTextData)
                afterRichTextWrite?()
            },
            publish: { [weak self] plainText, _ in
                guard let self else { return }
                publications.append(plainText)
                events.append("publish:\(plainText)")
                afterPublication?()
            },
            recordAppliedContentIfCurrent: { [weak self] generation, owner, plainText, richTextWrite in
                guard let self else { return false }
                let didRecord = appliedState.recordAppliedContentIfCurrent(
                    generation: generation,
                    generationOwner: owner,
                    plainText: plainText,
                    richTextWrite: richTextWrite
                )
                if didRecord {
                    recordedGenerations.append(generation)
                }
                return didRecord
            },
            clearAppliedContentIfOwned: { [weak self] generation, plainText, richTextData in
                guard let self else { return false }
                let didClear = appliedState.clearAppliedContentIfOwned(
                    by: generation,
                    boundPlainText: plainText,
                    boundRichTextData: richTextData
                )
                if didClear {
                    clearedGenerations.append(generation)
                }
                return didClear
            },
            discardAppliedContentSuperseded: { [weak self] generation, owner in
                guard let self else { return false }
                let didDiscard = appliedState.discardAppliedContentSuperseded(
                    by: generation,
                    generationOwner: owner
                )
                if didDiscard {
                    discardedGenerations.append(generation)
                }
                return didDiscard
            },
            scheduleDeferred: { [weak self] operation in
                self?.scheduledOperations.append(operation)
            }
        )
    }

    private func richTextUpdate(
        for disposition: MarkdownPreviewUIKitRichTextBindingDisposition
    ) -> EditorRichTextContentUpdate {
        switch disposition {
        case .preserveExisting:
            return .deferred(DeferredRichTextContentEncoder { nil })
        case .replace(let data):
            return .immediate(data)
        }
    }
}

@MainActor
final class MarkdownPreviewUIKitHarnessTests: XCTestCase {
    func testDeferredBPublishesBeforeAAndRemainsAuthoritative() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        harness.synchronize(label: "B", nativePlainText: "B", isUpdatingUIView: true)

        XCTAssertEqual(harness.scheduledOperations.count, 2)
        harness.runScheduled(at: 1)
        harness.runScheduled(at: 0)

        XCTAssertEqual(harness.boundPlainText, "B")
        XCTAssertEqual(harness.publications, ["B"])
        XCTAssertEqual(harness.plainWrites, ["B"])
        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1])
    }

    func testSynchronousBSupersedesDeferredA() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        harness.synchronize(label: "B", nativePlainText: "B", isUpdatingUIView: false)
        harness.runScheduled(at: 0)

        XCTAssertEqual(harness.boundPlainText, "B")
        XCTAssertEqual(harness.publications, ["B"])
        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1])
    }

    func testNoDifferenceBSupersedesDeferredAAndDiscardsItsState() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        _ = try! XCTUnwrap(harness.appliedState.generation)

        harness.synchronize(label: "B", nativePlainText: "Initial", isUpdatingUIView: false)
        XCTAssertNil(harness.appliedState.generation)
        XCTAssertEqual(
            harness.discardedGenerations,
            [MarkdownPreviewUIKitSyncGeneration(rawValue: 2)]
        )

        harness.runScheduled(at: 0)
        XCTAssertEqual(harness.boundPlainText, "Initial")
        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1])
    }

    func testStaleGenerationCannotRecordAfterNewerGenerationBegins() {
        let owner = MarkdownPreviewUIKitSyncGenerationOwner()
        let generationA = owner.begin()
        _ = owner.begin()
        var state = MarkdownPreviewUIKitAppliedContentState()

        XCTAssertFalse(
            state.recordAppliedContentIfCurrent(
                generation: generationA,
                generationOwner: owner,
                plainText: "A",
                richTextWrite: .none
            )
        )
        XCTAssertNil(state.generation)
    }

    func testStaleGenerationCannotClearOrDiscardNewerBookkeeping() {
        let owner = MarkdownPreviewUIKitSyncGenerationOwner()
        let generationA = owner.begin()
        let generationB = owner.begin()
        var state = MarkdownPreviewUIKitAppliedContentState()
        XCTAssertTrue(
            state.recordAppliedContentIfCurrent(
                generation: generationB,
                generationOwner: owner,
                plainText: "B",
                richTextWrite: .replace(nil)
            )
        )

        XCTAssertFalse(
            state.clearAppliedContentIfOwned(
                by: generationA,
                boundPlainText: "B",
                boundRichTextData: nil
            )
        )
        XCTAssertFalse(
            state.discardAppliedContentSuperseded(
                by: generationA,
                generationOwner: owner
            )
        )
        XCTAssertEqual(state.generation, generationB)
    }

    func testClearRequiresOwnerPlainTextAndSatisfiedRichTextWrite() {
        let owner = MarkdownPreviewUIKitSyncGenerationOwner()
        let generation = owner.begin()
        let replacement = Data("rich".utf8)
        var state = MarkdownPreviewUIKitAppliedContentState()
        XCTAssertTrue(
            state.recordAppliedContentIfCurrent(
                generation: generation,
                generationOwner: owner,
                plainText: "Plain",
                richTextWrite: .replace(replacement)
            )
        )

        XCTAssertFalse(
            state.clearAppliedContentIfOwned(
                by: generation,
                boundPlainText: "Other",
                boundRichTextData: replacement
            )
        )
        XCTAssertFalse(
            state.clearAppliedContentIfOwned(
                by: generation,
                boundPlainText: "Plain",
                boundRichTextData: nil
            )
        )
        XCTAssertTrue(
            state.clearAppliedContentIfOwned(
                by: generation,
                boundPlainText: "Plain",
                boundRichTextData: replacement
            )
        )
        XCTAssertEqual(state, MarkdownPreviewUIKitAppliedContentState())
    }

    func testDiscardRequiresCurrentGenerationAndPreservesCurrentState() {
        let owner = MarkdownPreviewUIKitSyncGenerationOwner()
        let generationA = owner.begin()
        var state = MarkdownPreviewUIKitAppliedContentState()
        XCTAssertTrue(
            state.recordAppliedContentIfCurrent(
                generation: generationA,
                generationOwner: owner,
                plainText: "A",
                richTextWrite: .none
            )
        )
        XCTAssertFalse(
            state.discardAppliedContentSuperseded(
                by: generationA,
                generationOwner: owner
            )
        )

        let generationB = owner.begin()
        XCTAssertFalse(
            state.discardAppliedContentSuperseded(
                by: generationA,
                generationOwner: owner
            )
        )
        XCTAssertTrue(
            state.discardAppliedContentSuperseded(
                by: generationB,
                generationOwner: owner
            )
        )
        XCTAssertNil(state.generation)
    }

    func testCoordinatorScopedGenerationOwnersAreIndependent() {
        let ownerA = MarkdownPreviewUIKitSyncGenerationOwner()
        let ownerB = MarkdownPreviewUIKitSyncGenerationOwner()

        XCTAssertEqual(ownerA.begin().rawValue, 1)
        XCTAssertEqual(ownerA.begin().rawValue, 2)
        XCTAssertEqual(ownerB.begin().rawValue, 1)
    }

    func testStructuralFormattingPublishesAfterViewUpdateWithUnchangedTextAndRTF() {
        let cachedRTF = Data("same-cache".utf8)
        let harness = MarkdownPreviewUIKitSyncHarness(boundPlainText: "Same", boundRichTextData: cachedRTF)
        harness.synchronize(label: "format", nativePlainText: "Same",
                            richTextDisposition: .replace(cachedRTF), requiresPublication: true,
                            isUpdatingUIView: true)
        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertEqual(harness.scheduledOperations.count, 1)
        harness.runScheduled(at: 0)
        XCTAssertEqual(harness.publications, ["Same"])
        XCTAssertEqual(harness.boundRichTextData, cachedRTF)
        XCTAssertEqual(harness.completionCounts, ["format": 1])
    }

    func testSupersededStructuralFormattingCannotPublishItsOldProjection() {
        let harness = MarkdownPreviewUIKitSyncHarness(boundPlainText: "Same")
        harness.synchronize(label: "old-format", nativePlainText: "Same",
                            richTextDisposition: .preserveExisting, requiresPublication: true,
                            isUpdatingUIView: true)
        harness.synchronize(label: "new-format", nativePlainText: "Same",
                            richTextDisposition: .preserveExisting, requiresPublication: true,
                            isUpdatingUIView: false)
        harness.runScheduled(at: 0)
        XCTAssertEqual(harness.publications, ["Same"])
        XCTAssertEqual(harness.completionCounts, ["old-format": 1, "new-format": 1])
    }

    func testSupersessionDuringPlainSetterStopsLaterSideEffects() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.afterPlainWrite = {
            harness.afterPlainWrite = nil
            harness.synchronize(
                label: "B",
                nativePlainText: "B",
                richTextDisposition: .preserveExisting,
                isUpdatingUIView: false
            )
        }

        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .replace(Data("A-rich".utf8)),
            isUpdatingUIView: false
        )

        XCTAssertEqual(harness.plainWrites, ["A", "B"])
        XCTAssertTrue(harness.richTextWrites.isEmpty)
        XCTAssertEqual(harness.publications, ["B"])
        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1])
    }

    func testSupersessionDuringRichTextSetterStopsPublicationAndClear() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.afterRichTextWrite = {
            harness.afterRichTextWrite = nil
            harness.synchronize(
                label: "B",
                nativePlainText: "B",
                richTextDisposition: .preserveExisting,
                isUpdatingUIView: false
            )
        }

        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .replace(Data("A-rich".utf8)),
            isUpdatingUIView: false
        )

        XCTAssertEqual(harness.richTextWrites.count, 1)
        XCTAssertEqual(harness.publications, ["B"])
        XCTAssertEqual(harness.clearedGenerations.count, 1)
        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1])
    }

    func testSupersessionDuringPublicationStopsOlderClear() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.afterPublication = {
            harness.afterPublication = nil
            harness.synchronize(
                label: "B",
                nativePlainText: "B",
                richTextDisposition: .preserveExisting,
                isUpdatingUIView: false
            )
        }

        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .preserveExisting,
            isUpdatingUIView: false
        )

        XCTAssertEqual(harness.publications, ["A", "B"])
        XCTAssertEqual(harness.clearedGenerations.count, 1)
        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1])
    }

    func testStaleRichTextReplacementCannotClearNewerRichText() {
        let harness = MarkdownPreviewUIKitSyncHarness(boundRichTextData: Data("initial".utf8))
        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .replace(Data("A-rich".utf8)),
            isUpdatingUIView: true
        )
        harness.synchronize(
            label: "B",
            nativePlainText: "B",
            richTextDisposition: .replace(Data("B-rich".utf8)),
            isUpdatingUIView: true
        )
        harness.runScheduled(at: 1)
        harness.runScheduled(at: 0)

        XCTAssertEqual(harness.boundRichTextData, Data("B-rich".utf8))
        XCTAssertEqual(harness.richTextWrites, [Data("B-rich".utf8)])
    }

    func testStalePreserveExistingOperationCannotOverwriteNewerPlainText() {
        let harness = MarkdownPreviewUIKitSyncHarness(boundRichTextData: Data("existing".utf8))
        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .preserveExisting,
            isUpdatingUIView: true
        )
        harness.synchronize(
            label: "B",
            nativePlainText: "B",
            richTextDisposition: .preserveExisting,
            isUpdatingUIView: true
        )
        harness.runScheduled(at: 1)
        harness.runScheduled(at: 0)

        XCTAssertEqual(harness.boundPlainText, "B")
        XCTAssertEqual(harness.boundRichTextData, Data("existing".utf8))
        XCTAssertEqual(harness.plainWrites, ["B"])
    }

    func testCurrentDeferredOperationPublishesAndCompletesNormally() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        harness.runScheduled(at: 0)

        XCTAssertEqual(harness.boundPlainText, "A")
        XCTAssertEqual(harness.publications, ["A"])
        XCTAssertEqual(harness.completionCounts, ["A": 1])
        XCTAssertEqual(harness.events, ["publish:A", "complete:A"])
        XCTAssertNil(harness.appliedState.generation)
    }

    func testDeferredOperationAlreadySynchronizedCompletesWithoutPublishing() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        harness.boundPlainText = "A"
        harness.boundRichTextData = nil

        harness.runScheduled(at: 0)

        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertEqual(harness.completionCounts, ["A": 1])
        XCTAssertEqual(harness.events, ["complete:A"])
    }

    func testPreserveExistingNeverWritesRichTextBinding() {
        let existing = Data("existing-rich".utf8)
        let harness = MarkdownPreviewUIKitSyncHarness(boundRichTextData: existing)

        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .preserveExisting,
            isUpdatingUIView: false
        )

        XCTAssertEqual(harness.boundPlainText, "A")
        XCTAssertEqual(harness.boundRichTextData, existing)
        XCTAssertTrue(harness.richTextWrites.isEmpty)
        XCTAssertEqual(harness.events, ["publish:A", "complete:A"])
    }

    func testImmediateReplacementWritesDataAndReplaceNilClearsIt() {
        let replacement = Data("replacement-rich".utf8)
        let harness = MarkdownPreviewUIKitSyncHarness(
            boundRichTextData: Data("existing-rich".utf8)
        )
        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .replace(replacement),
            isUpdatingUIView: false
        )
        harness.synchronize(
            label: "B",
            nativePlainText: "B",
            richTextDisposition: .replace(nil),
            isUpdatingUIView: false
        )

        XCTAssertEqual(harness.richTextWrites.count, 2)
        XCTAssertEqual(harness.richTextWrites[0], replacement)
        XCTAssertNil(harness.richTextWrites[1])
        XCTAssertNil(harness.boundRichTextData)
    }

    func testNoDifferencePreserveIgnoresUnrelatedRichTextBinding() {
        let harness = MarkdownPreviewUIKitSyncHarness(
            boundPlainText: "Same",
            boundRichTextData: Data("existing-rich".utf8)
        )
        harness.synchronize(
            label: "A",
            nativePlainText: "Same",
            richTextDisposition: .preserveExisting,
            isUpdatingUIView: false
        )

        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertTrue(harness.plainWrites.isEmpty)
        XCTAssertTrue(harness.richTextWrites.isEmpty)
        XCTAssertEqual(harness.completionCounts, ["A": 1])
    }

    func testPreviewAcknowledgmentRemainsIndependentFromPublicationGeneration() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        var acknowledgmentCount = 0
        let previewRequestIsCurrent = false

        harness.synchronize(
            label: "A",
            nativePlainText: "Finalized IME",
            isUpdatingUIView: false,
            completionAction: {
                if previewRequestIsCurrent {
                    acknowledgmentCount += 1
                }
            }
        )

        XCTAssertEqual(harness.publications, ["Finalized IME"])
        XCTAssertEqual(harness.completionCounts, ["A": 1])
        XCTAssertEqual(acknowledgmentCount, 0)
    }

    func testWeakDependencyTeardownCompletesWithoutDeferredSideEffects() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        let recordedCount = harness.recordedGenerations.count
        let clearedCount = harness.clearedGenerations.count
        let discardedCount = harness.discardedGenerations.count
        harness.isAvailable = false

        harness.runScheduled(at: 0)

        XCTAssertTrue(harness.plainWrites.isEmpty)
        XCTAssertTrue(harness.richTextWrites.isEmpty)
        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertEqual(harness.recordedGenerations.count, recordedCount)
        XCTAssertEqual(harness.clearedGenerations.count, clearedCount)
        XCTAssertEqual(harness.discardedGenerations.count, discardedCount)
        XCTAssertEqual(harness.completionCounts, ["A": 1])
    }

    func testEveryStaleOperationCompletesExactlyOnce() {
        let harness = MarkdownPreviewUIKitSyncHarness()
        harness.synchronize(label: "A", nativePlainText: "A", isUpdatingUIView: true)
        harness.synchronize(label: "B", nativePlainText: "B", isUpdatingUIView: true)
        harness.synchronize(label: "C", nativePlainText: "C", isUpdatingUIView: true)

        harness.runScheduled(at: 2)
        harness.runScheduled(at: 1)
        harness.runScheduled(at: 0)

        XCTAssertEqual(harness.completionCounts, ["A": 1, "B": 1, "C": 1])
        XCTAssertEqual(harness.publications, ["C"])
    }

    func testProductionDeferredSchedulerEnqueuesExactlyOnce() async {
        var invocationCount = 0

        MarkdownPreviewUIKitDeferredScheduler.enqueue {
            invocationCount += 1
        }
        XCTAssertEqual(invocationCount, 0)

        await Task.yield()
        XCTAssertEqual(invocationCount, 1)
        await Task.yield()
        XCTAssertEqual(invocationCount, 1)
    }

#if DEBUG && targetEnvironment(simulator) && MYRAM_INSTALLED_VERIFICATION
    func testInstalledNotesListCreatesAndOpensNativeEditor() async throws {
        let window = try await awaitOwnedView(UIWindow.self) { $0.isKeyWindow }
        let create = try await awaitOwnedView(UIButton.self) {
            $0.window === window && $0.accessibilityIdentifier == "notes-topbar-new-note" && $0.isEnabled
        }
        let surface = try XCTUnwrap(window.rootViewController?.view)
        let before = try renderedOwnedSurface(surface, window: window)
        create.sendActions(for: .primaryActionTriggered)
        let editor = try await awaitOwnedView(UITextView.self) {
            $0.window === window && $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable
        }
        XCTAssertTrue(editor.text.isEmpty)
        XCTAssertTrue(editor.becomeFirstResponder())
        let source = "| Name | Status |\n| --- | --- |\n| Alpha | Ready |\n| Beta | Pending |"
        editor.insertText(source)
        XCTAssertEqual(editor.text, source)
        try await waitUntil { editor.window === window && editor.isFirstResponder && editor.text == source }
        let after = try renderedOwnedSurface(try controllerSurface(containing: editor, window: window), window: window)
        XCTAssertNotEqual(before, after)
        for (name, png) in [("notes-list", before), ("native-note-editor", after)] {
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let picker = try await awaitOwnedView(UISegmentedControl.self) { control in
            control.window === window && control.numberOfSegments == 2 &&
                control.titleForSegment(at: 0) == "Edit" && control.titleForSegment(at: 1) == "Preview"
        }
        XCTAssertEqual(picker.selectedSegmentIndex, 0)
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)
        try await waitUntil { !editor.isFirstResponder && picker.selectedSegmentIndex == 1 }
        XCTAssertEqual(picker.selectedSegmentIndex, 1)
        XCTAssertFalse(editor.isFirstResponder)
        picker.selectedSegmentIndex = 0
        picker.sendActions(for: .valueChanged)
        try await waitUntil { picker.selectedSegmentIndex == 0 && self.ownedElement("markdown-preview-body", in: window) == nil }
        let reopened = try await awaitOwnedView(UITextView.self) {
            $0.window === window && $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable
        }
        XCTAssertEqual(reopened.text, source)
    }

    func testInstalledFormattingOverflow() async throws {
        let window = try await awaitOwnedView(UIWindow.self) { $0.isKeyWindow }
        let create = try await awaitOwnedView(UIButton.self) {
            $0.window === window && $0.accessibilityIdentifier == "notes-topbar-new-note" && $0.isEnabled
        }
        create.sendActions(for: .primaryActionTriggered)
        let editor = try await awaitOwnedView(UITextView.self) {
            $0.window === window && $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable
        }
        let surface = try controllerSurface(containing: editor, window: window)
        XCTAssertTrue(editor.text.isEmpty)
        XCTAssertTrue(editor.becomeFirstResponder())
        _ = try await requireElement("keyboard-control-bar", in: surface)
        _ = try await requireElement("edit-note-title", in: surface)
        XCTAssertNil(ownedElement("keyboard-control-overflow-panel", in: surface))
        let overflowID = "keyboard-control-overflow-toggle"
        let overflow = try await requireElement(overflowID, in: surface)
        XCTAssertNil(ownedElement("format-bold-toggle", in: surface))
        try XCTUnwrap(overflow as? UIButton).sendActions(for: .primaryActionTriggered)
        _ = try await requireElement("keyboard-control-overflow-panel", in: surface)
        _ = try await requireElement("format-bold-toggle", in: surface)
        let collapse = try await requireElement(overflowID, in: surface)
        try XCTUnwrap(collapse as? UIButton).sendActions(for: .primaryActionTriggered)
        let deadline = ContinuousClock.now + .seconds(3)
        while ownedElement("keyboard-control-overflow-panel", in: surface) != nil && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertNil(ownedElement("keyboard-control-overflow-panel", in: surface))
    }

    func testInstalledAccessibleFormatting() async throws {
        let editor = try await newEditor()
        XCTAssertTrue(editor.becomeFirstResponder())
        let toggle = try await awaitOwnedView(UIButton.self) {
            $0.accessibilityIdentifier == "keyboard-control-overflow-toggle" && $0.isEnabled
        }
        XCTAssertTrue(toggle.isAccessibilityElement)
        XCTAssertTrue(toggle.accessibilityTraits.contains(.button))
        XCTAssertEqual(toggle.accessibilityLabel, "Show Formatting")
        XCTAssertTrue(toggle.accessibilityActivate())
        let bold = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "format-bold-toggle" }
        XCTAssertEqual(bold.accessibilityLabel, "Bold")
        XCTAssertFalse(bold.isSelected)
        XCTAssertTrue(bold.accessibilityActivate())
        try await waitUntil { bold.isSelected && bold.accessibilityTraits.contains(.selected) }
        let font = try XCTUnwrap(editor.typingAttributes[.font] as? UIFont)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitBold))
        bold.sendActions(for: .primaryActionTriggered)
        try await waitUntil { !bold.isSelected && !bold.accessibilityTraits.contains(.selected) }
        XCTAssertEqual(toggle.accessibilityLabel, "Hide Formatting")
        XCTAssertTrue(toggle.accessibilityActivate())
        try await waitUntil { bold.window == nil }
    }

    private func assertSelectable(_ element: NSObject, expected: String) throws {
        let text = try XCTUnwrap(element as? UITextView)
        XCTAssertTrue(text.isSelectable && text.isUserInteractionEnabled)
        XCTAssertFalse(text.isEditable)
        XCTAssertFalse(text.isScrollEnabled)
        XCTAssertEqual(text.text, expected)
        text.selectedRange = NSRange(location: 0, length: expected.utf16.count)
        let selection = try XCTUnwrap(text.selectedTextRange)
        XCTAssertEqual(text.text(in: selection), expected)
        text.selectedRange = NSRange(location: 0, length: 0)
    }

    private func inlinePreview(_ source: String) async throws -> UIView {
        let editor = try await newEditor()
        let surface = try controllerSurface(containing: editor, window: XCTUnwrap(editor.window))
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText(source)
        XCTAssertEqual(editor.text, source)
        let picker = try await previewPicker(for: editor)
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)
        _ = try await requireElement("markdown-preview-body", in: surface)
        XCTAssertNil(ownedElement("markdown-preview-fallback", in: surface))
        return surface
    }

    private func assertInlineFonts(_ element: NSObject, expected: String,
                                   tokens: [String: UIFontDescriptor.SymbolicTraits]) throws {
        try assertSelectable(element, expected: expected)
        let text = try XCTUnwrap(element as? UITextView)
        let rendered = try XCTUnwrap(text.attributedText)
        let mask: UIFontDescriptor.SymbolicTraits = [.traitBold, .traitItalic, .traitMonoSpace]
        for (token, traits) in tokens {
            let range = (expected as NSString).range(of: token)
            guard range.location != NSNotFound else { return XCTFail("Missing fixture token " + token) }
            for offset in range.location..<NSMaxRange(range) {
                let font = try XCTUnwrap(rendered.attribute(.font, at: offset, effectiveRange: nil) as? UIFont)
                XCTAssertEqual(font.fontDescriptor.symbolicTraits.intersection(mask), traits, token)
            }
        }
    }

    func testInstalledInlineHeadingAndList() async throws {
        let surface = try await inlinePreview("""
        # Title *accent*
        1. 📝 plain *italic* **strong** ***both*** `code` tail
        """)
        let heading = try await requireElement("markdown-preview-heading", in: surface)
        try assertInlineFonts(heading, expected: "Title accent", tokens: [
            "Title": .traitBold, "accent": [.traitBold, .traitItalic]
        ])
        let row = try await requireElement("markdown-preview-ordered-list-item", in: surface)
        try assertInlineFonts(row, expected: "📝 plain italic strong both code tail", tokens: [
            "plain": [], "italic": .traitItalic, "strong": .traitBold,
            "both": [.traitItalic, .traitBold], "code": .traitMonoSpace, "tail": []
        ])
    }

    func testInstalledInlineTable() async throws {
        let surface = try await inlinePreview("""
        | Name | Status |
        | --- | --- |
        | **Alpha** *Beta* | `code` [Ready](https://example.com/ready) |
        """)
        let first = try await requireElement("markdown-preview-table-cell-1-0", in: surface)
        try assertInlineFonts(first, expected: "Alpha Beta", tokens: ["Alpha": .traitBold, "Beta": .traitItalic])
        let second = try await requireElement("markdown-preview-table-cell-1-1", in: surface)
        try assertInlineFonts(second, expected: "code Ready", tokens: ["code": .traitMonoSpace, "Ready": []])
        let text = try XCTUnwrap(second as? UITextView)
        let link = text.attributedText.attribute(.link, at: 5, effectiveRange: nil) as? URL
        XCTAssertEqual(link?.absoluteString, "https://example.com/ready")
    }

    func testInstalledRenderedPreview() async throws {
        let window = try await awaitOwnedView(UIWindow.self) { $0.isKeyWindow }
        let create = try await awaitOwnedView(UIButton.self) {
            $0.window === window && $0.accessibilityIdentifier == "notes-topbar-new-note" && $0.isEnabled
        }
        create.sendActions(for: .primaryActionTriggered)
        let editor = try await awaitOwnedView(UITextView.self) {
            $0.window === window && $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable
        }
        let surface = try controllerSurface(containing: editor, window: window)
        XCTAssertTrue(editor.text.isEmpty)
        XCTAssertTrue(editor.becomeFirstResponder())
        let source = "| Name | Status |\n| --- | --- |\n| Alpha | Ready |\n| Beta | Pending |"
        editor.insertText(source)
        XCTAssertEqual(editor.text, source)
        let picker = try await awaitOwnedView(UISegmentedControl.self) { control in
            control.window === window && control.numberOfSegments == 2 &&
                control.titleForSegment(at: 0) == "Edit" && control.titleForSegment(at: 1) == "Preview"
        }
        XCTAssertEqual(picker.selectedSegmentIndex, 0)
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)
        try await waitUntil { !editor.isFirstResponder && picker.selectedSegmentIndex == 1 }
        XCTAssertEqual(picker.selectedSegmentIndex, 1)
        XCTAssertFalse(editor.isFirstResponder)
        _ = try await requireElement("markdown-preview-body", in: surface)
        for (id, label) in [("0-0", "Name"), ("0-1", "Status"), ("1-0", "Alpha"), ("1-1", "Ready"), ("2-0", "Beta"), ("2-1", "Pending")] {
            let cell = try await requireElement("markdown-preview-table-cell-" + id, in: surface)
            XCTAssertEqual(cell.accessibilityLabel, label)
            try assertSelectable(cell, expected: label)
        }
        XCTAssertNil(ownedElement("markdown-preview-fallback", in: surface))
        picker.selectedSegmentIndex = 0
        picker.sendActions(for: .valueChanged)
        try await waitUntil { picker.selectedSegmentIndex == 0 && self.ownedElement("markdown-preview-body", in: window) == nil }
        let reopened = try await awaitOwnedView(UITextView.self) {
            $0.window === window && $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable
        }
        XCTAssertEqual(reopened.text, source)
    }

    private func press(_ identifier: String, label: String? = nil, line: UInt = #line) async throws {
        let button = try await awaitOwnedView(UIButton.self, line: line) {
            guard $0.accessibilityIdentifier == identifier, $0.isEnabled, $0.isUserInteractionEnabled,
                  label == nil || $0.accessibilityLabel == label,
                  let window = $0.window, window.isKeyWindow, !$0.bounds.isEmpty,
                  var owner = window.rootViewController else { return false }
            while let presented = owner.presentedViewController { owner = presented }
            return !owner.isBeingPresented && !owner.isBeingDismissed && owner.transitionCoordinator == nil
                && $0.isDescendant(of: owner.view)
        }
        button.sendActions(for: .primaryActionTriggered)
    }

    private func newEditor() async throws -> UITextView {
        try await press("notes-topbar-new-note")
        return try await awaitOwnedView(UITextView.self) {
            $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable
        }
    }

    private func submitName(_ name: String, placeholder: String, previous: String = "") async throws {
        let field = try await awaitOwnedView(UITextField.self) {
            $0.placeholder == placeholder && $0.isEnabled && $0.window?.isKeyWindow == true
        }
        var presenter = field.window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        let alert = try XCTUnwrap(presenter as? UIAlertController)
        let creating = placeholder == "Folder Name" && previous.isEmpty
        XCTAssertEqual(alert.title, placeholder == "Title" ? "Edit Title" : (creating ? "New Folder" : "Rename Folder"))
        XCTAssertTrue(alert.textFields?.first === field)
        try await waitUntil { !alert.isBeingPresented && alert.transitionCoordinator == nil }
        if !field.isFirstResponder { XCTAssertTrue(field.becomeFirstResponder()) }
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertEqual(field.text, previous)
        field.selectAll(nil)
        field.insertText(name)
        XCTAssertEqual(field.text, name)
        let action = try XCTUnwrap(alert.actions.first { $0.title == (creating ? "Create" : "Save") })
        try await waitUntil { action.isEnabled && !alert.isBeingPresented }
        field.insertText("\n")
        try await waitUntil {
            alert.presentingViewController == nil && alert.transitionCoordinator == nil
                && field.window == nil && !field.isFirstResponder
        }
    }

    func testInstalledNewNoteAndTitles() async throws {
        XCTAssertEqual(UIApplication.shared.applicationState, .active)
        let editor = try await newEditor()
        let surface = try controllerSurface(containing: editor, window: XCTUnwrap(editor.window))
        _ = try await requireElement("edit-note-title", in: surface)
        XCTAssertNil(ownedElement("note-attachments", in: surface))
        var previous = "Untitled"
        for title in ["Native title verification", "Native title renamed"] {
            // Title editing requires a real input session, not an on-screen keyboard.
            try await press("edit-note-title", label: previous)
            try await submitName(title, placeholder: "Title", previous: previous == "Untitled" ? "" : previous)
            _ = try await awaitOwnedView(UIButton.self) {
                $0.accessibilityIdentifier == "edit-note-title" && $0.accessibilityLabel == title
            }
            previous = title
        }
        try await waitUntil { editor.window?.isKeyWindow == true && editor.isUserInteractionEnabled }
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText("Native title save body")
        XCTAssertEqual(editor.text, "Native title save body")
    }

    func testInstalledFolderRename() async throws {
        // Compact phones need landscape for the direct action. On iPad, wait for
        // the toolbar button in the current window without requesting rotation.
        let window = try await awaitOwnedView(UIWindow.self) { $0.isKeyWindow }
        let scene = try XCTUnwrap(window.windowScene)
        let original = scene.interfaceOrientation
        let rotate = window.traitCollection.userInterfaceIdiom == .phone && original.isPortrait
        if rotate {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
                XCTFail("Cannot present wide notes toolbar: \(error)")
            }
        }
        defer {
            if rotate {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: original == .portrait ? .portrait : .portraitUpsideDown))
            }
        }
        if rotate {
            try await waitUntil { window.bounds.width > window.bounds.height }
        }
        let name = "Synthetic folder"
        try await press("notes-topbar-new-folder")
        try await submitName(name, placeholder: "Folder Name")
        let row = try await awaitOwnedView(UIButton.self) {
            $0.accessibilityIdentifier?.hasPrefix("folder-row-") == true && $0.accessibilityLabel == name
        }
        XCTAssertTrue(row.isAccessibilityElement && row.accessibilityTraits.contains(.button))
        XCTAssertEqual(row.accessibilityValue, "0 notes")
        XCTAssertTrue(row.accessibilityActivate())
        try await press("edit-folder-title", label: name)
        try await submitName("Renamed folder", placeholder: "Folder Name", previous: name)
        _ = try await awaitOwnedView(UIButton.self) {
            $0.accessibilityIdentifier == "edit-folder-title" && $0.accessibilityLabel == "Renamed folder"
        }
    }

    private func verifyDiagnostics(status: String) async throws {
        try await press(status)
        try await press("ios-sync-readonly-diagnostics")
        let snapshot = try await awaitOwnedView(UITextView.self) {
            $0.accessibilityIdentifier == "ios-sync-diagnostics-snapshot" && !$0.isEditable
        }
        for key in ["schema=myram.iphone.sync-diagnostics.v1", "networking_started=", "unsent_count="] {
            XCTAssertTrue(snapshot.text.contains(key), "Missing diagnostic field " + key)
        }
        _ = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "ios-sync-copy-diagnostics" && $0.isEnabled }
        try await press("ios-sync-diagnostics-close")
        try await waitUntil { snapshot.window == nil }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NSError(domain: "UI transition timed out", code: 4) }
            await Task.yield()
        }
    }

    func testInstalledListDiagnostics() async throws {
        try await verifyDiagnostics(status: "sync-status-indicator")
    }

    func testInstalledEditorDiagnostics() async throws {
        let editor = try await newEditor()
        let window = try XCTUnwrap(editor.window)
        var pending: [UIView] = [window]
        var ids = [String]()
        while let view = pending.popLast() {
            guard !view.isHidden && view.alpha > 0 else { continue }
            if let button = view as? UIButton, let id = button.accessibilityIdentifier { ids.append(id) }
            pending.append(contentsOf: view.subviews)
        }
        XCTAssertEqual(ids.filter { $0 == "editor-sync-status-indicator" }.count, 1)
        XCTAssertLessThanOrEqual(ids.filter { $0 == "sync-status-indicator" }.count, 1)
        try await verifyDiagnostics(status: "editor-sync-status-indicator")
        let done = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "editor-sync-done" }
        done.sendActions(for: .primaryActionTriggered)
        try await waitUntil { done.window == nil }
        _ = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "editor-sync-status-indicator" && $0.isEnabled }
    }

    // Inspect actual keyboard occlusion rather than depending on a particular
    // notification being posted. When hidden, UIKit's guide occupies at most
    // the bottom safe-area inset; undocked iPad keyboards must also be tracked.
    private func softwareKeyboardVisible(in window: UIWindow) -> Bool {
        window.layoutIfNeeded()
        let frame = window.keyboardLayoutGuide.layoutFrame
        let usableBounds = window.bounds.inset(by: UIEdgeInsets(
            top: 0, left: 0, bottom: window.safeAreaInsets.bottom, right: 0
        ))
        let overlap = frame.intersection(usableBounds)
        return !overlap.isNull && overlap.width > 1 && overlap.height > 1
    }

    private func requireSoftwareKeyboard(_ visible: Bool, in window: UIWindow, phase: String) async throws {
        do {
            try await waitUntil { self.softwareKeyboardVisible(in: window) == visible }
        } catch {
            let message = "\(phase): expected software keyboard visible=\(visible); guide=\(window.keyboardLayoutGuide.layoutFrame), window=\(window.bounds), safeArea=\(window.safeAreaInsets)"
            print(message)
            throw NSError(domain: "InstalledEditorSoftwareKeyboard", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func verifySoftwareKeyboardPreflight(in window: UIWindow) async throws {
        // A real, independent input control establishes the software keyboard
        // capability before testing the product's Preview transition.
        window.endEditing(true)
        try await requireSoftwareKeyboard(false, in: window, phase: "Keyboard preflight initial state")
        let probe = UITextField(frame: CGRect(x: window.bounds.midX - 80,
                                              y: window.bounds.midY - 22, width: 160, height: 44))
        window.addSubview(probe)
        defer {
            probe.resignFirstResponder()
            probe.removeFromSuperview()
        }
        XCTAssertTrue(probe.becomeFirstResponder())
        try await waitUntil { probe.isFirstResponder }
        try await requireSoftwareKeyboard(true, in: window, phase: "Keyboard preflight input capability")
        XCTAssertTrue(probe.resignFirstResponder())
        try await requireSoftwareKeyboard(false, in: window, phase: "Keyboard preflight dismissal")
        print("Software keyboard preflight passed")
    }

    func testInstalledKeyboardDismissal() async throws {
        let window = try await awaitOwnedView(UIWindow.self) { $0.isKeyWindow }
        let guide = window.keyboardLayoutGuide
        let originalFollowsUndockedKeyboard = guide.followsUndockedKeyboard
        guide.followsUndockedKeyboard = true
        defer { guide.followsUndockedKeyboard = originalFollowsUndockedKeyboard }

        try await verifySoftwareKeyboardPreflight(in: window)
        let editor = try await newEditor()
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText("Keyboard focus")
        try await requireSoftwareKeyboard(true, in: window, phase: "Editor keyboard appearance")
        XCTAssertTrue(editor.isFirstResponder)
        let picker = try await awaitOwnedView(UISegmentedControl.self) {
            $0.window === editor.window && $0.numberOfSegments == 2 && $0.titleForSegment(at: 1) == "Preview"
        }
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)
        try await requireSoftwareKeyboard(false, in: window, phase: "Preview keyboard dismissal")
        try await waitUntil { !editor.isFirstResponder && picker.selectedSegmentIndex == 1 }
        XCTAssertFalse(editor.isFirstResponder)
        XCTAssertEqual(picker.selectedSegmentIndex, 1)
        let surface = try controllerSurface(containing: picker, window: XCTUnwrap(picker.window))
        _ = try await requireElement("markdown-preview-reminder", in: surface)
        _ = try await requireElement("markdown-preview-body", in: surface)
        XCTAssertNil(ownedElement("markdown-preview-fallback", in: surface))
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            XCTAssertFalse(editor.isFirstResponder)
            XCTAssertFalse(softwareKeyboardVisible(in: window), "Software keyboard reappeared in Preview")
            await Task.yield()
        }
    }

    func testInstalledOfflineWrite() async throws {
        _ = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "startup-retry-sync" }
        try await writeDurableNote()
    }

    private func verifyDivergenceWarning() async throws {
        XCTAssertTrue(MyRAMSyncRuntimeConfiguration.current().isOfflineRestoreVerification)
        _ = try await awaitOwnedView(UILabel.self) {
            $0.accessibilityIdentifier == "startup-recovery-message" && $0.text?.contains("sync history") == true
        }
    }

    func testInstalledCapturedWrite() async throws {
        try await verifyDivergenceWarning()
        try await writeDurableNote()
    }

    func testInstalledCapturedRead() async throws {
        try await verifyDivergenceWarning()
        // Pinned rows and folders can put the new note outside List's realized cells.
        let search = try await awaitOwnedView(UITextField.self) { $0.placeholder == "Search Notes" }
        XCTAssertTrue(search.becomeFirstResponder())
        search.insertText("Synthetic offline note")
        XCTAssertEqual(search.text, "Synthetic offline note")
        XCTAssertTrue(search.resignFirstResponder())
        try await verifySavedOfflineText(recovered: true)
    }

    private func writeDurableNote() async throws {
        let editor = try await newEditor()
        try await press("edit-note-title", label: "Untitled")
        try await submitName("Synthetic offline note", placeholder: "Title")
        _ = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "edit-note-title" && $0.accessibilityLabel == "Synthetic offline note" }
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText("Durable offline text")
        XCTAssertEqual(editor.text, "Durable offline text")
        // Leave the live editor focused so backgrounding must flush pending edits.
        let application = UIApplication.shared
        let marker = URL.libraryDirectory.appending(path: "Application Support/editor-backgrounded")
        let background = expectation(forNotification: UIApplication.didEnterBackgroundNotification, object: application) { _ in
            do {
                try Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(to: marker, options: .withoutOverwriting)
                return true
            } catch {
                XCTFail("Unable to signal background transition: \(error)")
                return false
            }
        }
        let active = expectation(forNotification: UIApplication.didBecomeActiveNotification, object: application)
        let settings = try XCTUnwrap(URL(string: UIApplication.openSettingsURLString))
        let opened = await application.open(settings)
        XCTAssertTrue(opened)
        await fulfillment(of: [background, active], timeout: 30, enforceOrder: true)
        XCTAssertEqual(application.applicationState, .active)
        XCTAssertTrue(editor.window?.isKeyWindow == true)
        XCTAssertEqual(editor.text, "Durable offline text")
        try FileManager.default.removeItem(at: marker)
        print("Offline write process", ProcessInfo.processInfo.processIdentifier)
    }

    func testInstalledOfflineRead() async throws {
        try await press("startup-retry-sync")
        try await verifySavedOfflineText(recovered: false)
    }

    func testInstalledOfflineRecovered() async throws {
        try await verifySavedOfflineText(recovered: true)
    }

    private func verifySavedOfflineText(recovered: Bool) async throws {
        let row = try await awaitOwnedView(UIButton.self) {
            $0.accessibilityIdentifier?.hasPrefix("note-row-") == true && $0.accessibilityLabel == "Synthetic offline note"
        }
        let surface = try XCTUnwrap(row.window?.rootViewController?.view)
        XCTAssertEqual(ownedElement("startup-retry-sync", in: surface) == nil, recovered)
        XCTAssertTrue(row.isAccessibilityElement && row.accessibilityTraits.contains(.button))
        XCTAssertEqual(row.accessibilityValue, "Durable offline text")
        if recovered {
            XCTAssertTrue(row.accessibilityActivate())
        } else {
            row.sendActions(for: .primaryActionTriggered)
        }
        let editor = try await awaitOwnedView(UITextView.self) { $0.accessibilityIdentifier == "note-editor-native-input" }
        XCTAssertEqual(editor.text, "Durable offline text")
        print("Offline read process", ProcessInfo.processInfo.processIdentifier)
    }

    private func previewPicker(for editor: UITextView) async throws -> UISegmentedControl {
        let picker = try await awaitOwnedView(UISegmentedControl.self) {
            $0.window === editor.window && $0.numberOfSegments == 2 && $0.titleForSegment(at: 1) == "Preview"
        }
        XCTAssertEqual(picker.selectedSegmentIndex, 0)
        return picker
    }

    private func previewRows(_ source: String, ordered: [String], unordered: [String]) async throws {
        let editor = try await newEditor()
        let surface = try controllerSurface(containing: editor, window: XCTUnwrap(editor.window))
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText(source)
        XCTAssertEqual(editor.text, source)
        let picker = try await previewPicker(for: editor)
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)
        _ = try await requireElement("markdown-preview-body", in: surface)
        for (kind, expected) in [("ordered", ordered), ("unordered", unordered)] {
            let id = "markdown-preview-" + kind + "-list-item"
            if !expected.isEmpty { _ = try await requireElement(id, in: surface) }
            var pending = [surface]
            var labels = [String]()
            while let view = pending.popLast() {
                guard !view.isHidden, view.alpha > 0 else { continue }
                if view.accessibilityIdentifier == id, let label = view as? UITextView {
                    let spoken = try XCTUnwrap(label.accessibilityLabel)
                    labels.append(spoken)
                    try assertSelectable(label, expected: String(spoken.drop(while: { $0 != " " }).dropFirst()))
                }
                pending.append(contentsOf: view.subviews)
            }
            XCTAssertEqual(labels.sorted(), expected.sorted())
        }
        if source.hasPrefix("#") {
            let heading = try await requireElement("markdown-preview-heading", in: surface)
            XCTAssertEqual(heading.accessibilityLabel, "Header Title")
            try assertSelectable(heading, expected: "Header Title")
        }
        XCTAssertNil(ownedElement("markdown-preview-fallback", in: surface))
    }

    func testInstalledHeadingAndList() async throws {
        try await previewRows("# Header Title\n1. First item\n2. Second item",
                              ordered: ["1. First item", "2. Second item"], unordered: [])
    }

    func testInstalledNestedList() async throws {
        try await previewRows("1. Ordered parent\n   - Nested bullet",
                              ordered: ["1. Ordered parent"], unordered: ["• Nested bullet"])
    }

    func testInstalledPreviewSearchAndSelection() async throws {
        let editor = try await newEditor()
        let surface = try controllerSurface(containing: editor, window: XCTUnwrap(editor.window))
        let picker = try await previewPicker(for: editor)
        _ = try await awaitOwnedView(UIButton.self) { $0.accessibilityIdentifier == "topbar-search-note" && $0.isEnabled }
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText("First note")
        XCTAssertEqual(editor.text, "First note")
        picker.selectedSegmentIndex = 1
        picker.sendActions(for: .valueChanged)
        _ = try await requireElement("markdown-preview-body", in: surface)
        let disabled = try await awaitOwnedView(UIButton.self) {
            $0.window === surface.window && $0.accessibilityIdentifier == "topbar-search-note" && !$0.isEnabled
        }
        XCTAssertTrue(disabled.accessibilityTraits.contains(.notEnabled))
        XCTAssertFalse(disabled.accessibilityActivate())
        XCTAssertFalse(editor.isFirstResponder)
        XCTAssertNil(ownedElement("markdown-preview-fallback", in: surface))
        XCTAssertNil(ownedElement("current-note-search-field", in: surface))
        try await press("topbar-new-note")
        let next = try await awaitOwnedView(UITextView.self) { $0.accessibilityIdentifier == "note-editor-native-input" && $0.isEditable && $0.text.isEmpty }
        _ = try await previewPicker(for: next)
    }

    func testInstalledRapidToggle() async throws {
        let editor = try await newEditor()
        let picker = try await previewPicker(for: editor)
        for index in [1, 0] {
            picker.selectedSegmentIndex = index
            picker.sendActions(for: .valueChanged)
        }
        try await waitUntil { picker.selectedSegmentIndex == 0 && editor.window != nil && editor.isEditable }
        let surface = try controllerSurface(containing: editor, window: XCTUnwrap(editor.window))
        // Observe the entire cancellation interval, including a delayed Preview acknowledgement.
        let deadline = ContinuousClock.now + .seconds(1)
        repeat {
            guard picker.selectedSegmentIndex == 0, editor.window != nil, editor.isEditable,
                  ownedElement("markdown-preview-body", in: surface) == nil else {
                return XCTFail("Cancelled Preview replaced the active editor")
            }
            await Task.yield()
        } while ContinuousClock.now < deadline
    }

    private func controllerSurface(containing view: UIView, window: UIWindow) throws -> UIView {
        var presentation = try XCTUnwrap(window.rootViewController)
        while let presented = presentation.presentedViewController, !presented.isBeingDismissed {
            presentation = presented
        }
        let root = try XCTUnwrap(presentation.viewIfLoaded)
        guard root.window === window, view.isDescendant(of: root) else {
            throw NSError(domain: "Editor outside active app presentation", code: 3)
        }
        return root
    }

    private func ownedElement(_ id: String, in surface: UIView) -> NSObject? {
        guard let window = surface.window, !window.isHidden else { return nil }
        var pending: [NSObject] = [surface]
        var visited = Set<ObjectIdentifier>()
        while let node = pending.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if let view = node as? UIView {
                guard !view.isHidden, view.alpha > 0, view.window === window else { continue }
                if view.accessibilityIdentifier == id { return view }
                pending.append(contentsOf: view.subviews)
            }
            if (node as? UIAccessibilityIdentification)?.accessibilityIdentifier == id { return node }
            pending.append(contentsOf: (node.accessibilityElements ?? []).compactMap { $0 as? NSObject })
            pending.append(contentsOf: (node.automationElements ?? []).compactMap { $0 as? NSObject })
            let count = node.accessibilityElementCount()
            if count > 0 && count != NSNotFound {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject { pending.append(child) }
                }
            }
        }
        return nil
    }

    private func requireElement(_ id: String, in surface: UIView) async throws -> NSObject {
        for _ in 0..<30 {
            if let element = ownedElement(id, in: surface) { return element }
            try await Task.sleep(for: .milliseconds(100))
        }
        var pending = [surface]
        var controls = [String]()
        while let view = pending.popLast() {
            if view is UIControl || view.accessibilityIdentifier != nil {
                controls.append("\(type(of: view)) \(view.accessibilityIdentifier ?? "-") hidden=\(view.isHidden) alpha=\(view.alpha) attached=\(view.window != nil)")
            }
            pending.append(contentsOf: view.subviews)
        }
        return try XCTUnwrap(ownedElement(id, in: surface), "Missing visible app element " + id + " in " + controls.joined(separator: ", "))
    }

    private func awaitOwnedView<T: UIView>(_ type: T.Type, line: UInt = #line, where matches: (T) -> Bool) async throws -> T {
        for _ in 0..<150 {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            var pending: [UIView] = scenes.flatMap(\.windows).filter { !$0.isHidden }
            while let view = pending.popLast() {
                if view.isHidden || view.alpha <= 0 { continue }
                if let candidate = view as? T, matches(candidate) { return candidate }
                pending.append(contentsOf: view.subviews)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "Expected visible native view " + String(describing: type) + " requested at line " + String(line), code: 1)
    }

    private func renderedOwnedSurface(_ surface: UIView, window: UIWindow) throws -> Data {
        guard surface.window === window, !window.isHidden else {
            throw NSError(domain: "Detached MyRAM surface", code: 2)
        }
        let renderer = UIGraphicsImageRenderer(bounds: surface.bounds)
        let image = renderer.image { _ in
            surface.drawHierarchy(in: surface.bounds, afterScreenUpdates: true)
        }
        return try XCTUnwrap(image.pngData())
    }

#endif

    func testOwnedEditorLayerChangesAfterTextInsertion() throws {
        let editor = EditorTextViewFactory.makeEditorTextView(
            backgroundColor: .white, textColor: .black, tintColor: nil
        )
        editor.frame = CGRect(x: 0, y: 0, width: 280, height: 160)
        let controller = UIViewController()
        controller.view.addSubview(editor)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        enum OwnedCaptureError: Error { case detached }
        func imageOfEditor() throws -> Data {
            guard editor.window === window else { throw OwnedCaptureError.detached }
            let ownedEditor = editor
            ownedEditor.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(bounds: ownedEditor.bounds, format: format)
            return renderer.pngData { context in
                ownedEditor.layer.render(in: context.cgContext)
            }
        }

        let before = try imageOfEditor()
        editor.insertText("Synthetic editor capture")
        XCTAssertEqual(editor.text, "Synthetic editor capture")
        let after = try imageOfEditor()
        XCTAssertNotEqual(after, before)

        let cover = UIView(frame: editor.frame)
        cover.backgroundColor = .magenta
        controller.view.addSubview(cover)
        XCTAssertEqual(try imageOfEditor(), after)
        editor.removeFromSuperview()
        XCTAssertThrowsError(try imageOfEditor())
        for (name, png) in [("editor-before-input", before), ("editor-after-input", after)] {
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testNativeUndoSurvivesProductionResignationAndBothReconciliationPasses() throws {
        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 160))
        let viewController = UIViewController()
        viewController.view.addSubview(textView)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        window.rootViewController = viewController
        window.makeKeyAndVisible()
        XCTAssertTrue(textView.becomeFirstResponder())

        let textViewIdentity = ObjectIdentifier(textView)
        let undoManager = try XCTUnwrap(textView.undoManager)
        textView.insertText("Native Undo Preview Proof")
        XCTAssertTrue(undoManager.canUndo)

        let owner = MarkdownPreviewUIKitSyncGenerationOwner()
        let generation = owner.begin()
        var appliedState = MarkdownPreviewUIKitAppliedContentState()
        XCTAssertTrue(
            appliedState.recordAppliedContentIfCurrent(
                generation: generation,
                generationOwner: owner,
                plainText: textView.text,
                richTextWrite: .none
            )
        )

        MarkdownPreviewUIKitEditorResignation.resignIfOwned(textView)
        XCTAssertFalse(textView.isFirstResponder)

        let differingBoundAttributedText = NSAttributedString(
            string: textView.text,
            attributes: [.foregroundColor: UIColor.systemRed]
        )
        var replacementCount = 0
        let dependencies = reconciliationDependencies(
            willApplyReplacement: { replacementCount += 1 },
            clearAppliedContent: { generation, plainText, richTextData in
                _ = appliedState.clearAppliedContentIfOwned(
                    by: generation,
                    boundPlainText: plainText,
                    boundRichTextData: richTextData
                )
            }
        )
        let previewInput = reconciliationInput(
            textView: textView,
            generation: generation,
            isCurrent: true,
            appliedState: appliedState,
            boundPlainText: textView.text,
            boundAttributedText: differingBoundAttributedText,
            nativeMatchesLatestPublication: true,
            isResigningForPreview: true,
            isPreviewPending: true
        )
        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: previewInput,
            dependencies: dependencies
        )
        let editInput = reconciliationInput(
            textView: textView,
            generation: generation,
            isCurrent: true,
            appliedState: appliedState,
            boundPlainText: textView.text,
            boundAttributedText: differingBoundAttributedText,
            nativeMatchesLatestPublication: false
        )
        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: editInput,
            dependencies: dependencies
        )

        XCTAssertEqual(ObjectIdentifier(textView), textViewIdentity)
        XCTAssertTrue(textView.undoManager === undoManager)
        XCTAssertEqual(replacementCount, 0)
        XCTAssertTrue(textView.becomeFirstResponder())
        undoManager.undo()
        XCTAssertEqual(textView.text, "")
        XCTAssertTrue(textView.undoManager === undoManager)
        _ = window
    }

    func testReconciliationAppliesAndMarksExplicitRestoreOwnership() {
        let textView = UITextView()
        textView.attributedText = NSAttributedString(string: "Native")
        let restoreOwner = MarkdownPreviewUIKitRestoreGenerationOwner()
        let restoreGeneration = restoreOwner.begin()
        let requested = NSAttributedString(
            string: "Native",
            attributes: [.foregroundColor: UIColor.systemBlue]
        )
        let synchronizationOwner = MarkdownPreviewUIKitSyncGenerationOwner()
        var appliedState = MarkdownPreviewUIKitAppliedContentState()
        var supersessionCount = 0
        var handled: (MarkdownPreviewUIKitRestoreToken, MarkdownPreviewUIKitRestoreGeneration)?

        let input = reconciliationInput(
            textView: textView,
            boundPlainText: "Bound",
            boundAttributedText: NSAttributedString(string: "Bound"),
            restoreRequest: .init(
                token: .init(rawValue: 2),
                lastHandledToken: .init(rawValue: 1),
                generation: restoreGeneration,
                lastAppliedGeneration: nil,
                requestedAttributedText: requested
            )
        )
        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: input,
            dependencies: reconciliationDependencies(
                supersedeAcceptedRestore: {
                    supersessionCount += 1
                    return MarkdownPreviewUIKitAcceptedRestoreSupersession.perform(
                        generationOwner: synchronizationOwner,
                        appliedContentState: &appliedState
                    )
                },
                markRestoreHandled: { token, generation in
                    handled = (token, generation)
                }
            )
        )

        XCTAssertTrue(textView.attributedText.isEqual(to: requested))
        XCTAssertEqual(supersessionCount, 1)
        XCTAssertEqual(
            synchronizationOwner.current,
            MarkdownPreviewUIKitSyncGeneration(rawValue: 1)
        )
        XCTAssertEqual(handled?.0, MarkdownPreviewUIKitRestoreToken(rawValue: 2))
        XCTAssertEqual(handled?.1, restoreGeneration)
    }

    func testAcceptedNewerRestoreSupersedesQueuedEditorSynchronization() {
        let richTextA = Data("rich-A".utf8)
        let richTextB = Data("rich-B".utf8)
        let harness = MarkdownPreviewUIKitSyncHarness(
            boundPlainText: "Before A",
            boundRichTextData: nil
        )
        let textView = UITextView()
        textView.attributedText = NSAttributedString(string: "A")

        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .replace(richTextA),
            isUpdatingUIView: true
        )
        let queuedGeneration = harness.generationOwner.current
        XCTAssertEqual(harness.scheduledOperations.count, 1)
        XCTAssertEqual(harness.appliedState.generation, queuedGeneration)

        harness.boundPlainText = "B"
        harness.boundRichTextData = richTextB
        let requestedB = NSAttributedString(
            string: "B",
            attributes: [.foregroundColor: UIColor.systemPurple]
        )
        let restoreOwner = MarkdownPreviewUIKitRestoreGenerationOwner()
        let lastRestoreGeneration = restoreOwner.begin()
        let restoreGeneration = restoreOwner.begin()
        var supersessionCount = 0
        var replacementCount = 0
        var completionCount = 0
        var handledCount = 0

        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: reconciliationInput(
                textView: textView,
                generation: queuedGeneration,
                isCurrent: false,
                appliedState: harness.appliedState,
                boundPlainText: "B",
                boundRichTextData: richTextB,
                boundAttributedText: requestedB,
                restoreRequest: .init(
                    token: .init(rawValue: 2),
                    lastHandledToken: .init(rawValue: 1),
                    generation: restoreGeneration,
                    lastAppliedGeneration: lastRestoreGeneration,
                    requestedAttributedText: requestedB
                )
            ),
            dependencies: reconciliationDependencies(
                willApplyReplacement: { replacementCount += 1 },
                didApplyReplacement: { _ in completionCount += 1 },
                supersedeAcceptedRestore: {
                    supersessionCount += 1
                    return MarkdownPreviewUIKitAcceptedRestoreSupersession.perform(
                        generationOwner: harness.generationOwner,
                        appliedContentState: &harness.appliedState
                    )
                },
                markRestoreHandled: { _, _ in handledCount += 1 }
            )
        )

        let restoreSyncGeneration = harness.generationOwner.current
        XCTAssertEqual(supersessionCount, 1)
        XCTAssertEqual(
            restoreSyncGeneration?.rawValue,
            (queuedGeneration?.rawValue ?? 0) + 1
        )
        XCTAssertFalse(
            queuedGeneration.map {
                harness.generationOwner.isCurrent($0)
            } ?? true
        )
        XCTAssertNil(harness.appliedState.generation)
        XCTAssertEqual(replacementCount, 1)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(handledCount, 1)
        XCTAssertTrue(textView.attributedText.isEqual(to: requestedB))
        XCTAssertEqual(harness.boundPlainText, "B")
        XCTAssertEqual(harness.boundRichTextData, richTextB)

        harness.runScheduled(at: 0)

        XCTAssertTrue(harness.plainWrites.isEmpty)
        XCTAssertTrue(harness.richTextWrites.isEmpty)
        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertEqual(harness.completionCounts, ["A": 1])
        XCTAssertTrue(textView.attributedText.isEqual(to: requestedB))
        XCTAssertEqual(harness.boundPlainText, "B")
        XCTAssertEqual(harness.boundRichTextData, richTextB)
        XCTAssertNil(harness.appliedState.generation)
    }

    func testAcceptedFirstRestoreAlreadyMatchingStillSupersedesQueuedSynchronization() {
        let richTextA = Data("rich-A".utf8)
        let richTextB = Data("rich-B".utf8)
        let harness = MarkdownPreviewUIKitSyncHarness(
            boundPlainText: "Before A",
            boundRichTextData: nil
        )
        let textView = UITextView()
        textView.attributedText = NSAttributedString(string: "A")
        harness.synchronize(
            label: "A",
            nativePlainText: "A",
            richTextDisposition: .replace(richTextA),
            isUpdatingUIView: true
        )
        let queuedGeneration = harness.generationOwner.current
        XCTAssertEqual(harness.scheduledOperations.count, 1)

        let requestedB = NSAttributedString(
            string: "B",
            attributes: [.foregroundColor: UIColor.systemOrange]
        )
        textView.attributedText = requestedB
        harness.boundPlainText = "B"
        harness.boundRichTextData = richTextB
        let restoreGeneration = MarkdownPreviewUIKitRestoreGenerationOwner().begin()
        var supersessionCount = 0
        var replacementStartCount = 0
        var replacementFinishCount = 0
        var handledCount = 0

        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: reconciliationInput(
                textView: textView,
                generation: queuedGeneration,
                appliedState: harness.appliedState,
                boundPlainText: "B",
                boundRichTextData: richTextB,
                boundAttributedText: requestedB,
                restoreRequest: .init(
                    token: .init(rawValue: 1),
                    lastHandledToken: .init(rawValue: 0),
                    generation: restoreGeneration,
                    lastAppliedGeneration: nil,
                    requestedAttributedText: requestedB
                )
            ),
            dependencies: reconciliationDependencies(
                willApplyReplacement: { replacementStartCount += 1 },
                didApplyReplacement: { _ in replacementFinishCount += 1 },
                supersedeAcceptedRestore: {
                    supersessionCount += 1
                    return MarkdownPreviewUIKitAcceptedRestoreSupersession.perform(
                        generationOwner: harness.generationOwner,
                        appliedContentState: &harness.appliedState
                    )
                },
                markRestoreHandled: { _, _ in handledCount += 1 }
            )
        )

        XCTAssertEqual(supersessionCount, 1)
        XCTAssertEqual(
            harness.generationOwner.current?.rawValue,
            (queuedGeneration?.rawValue ?? 0) + 1
        )
        XCTAssertNil(harness.appliedState.generation)
        XCTAssertEqual(replacementStartCount, 0)
        XCTAssertEqual(replacementFinishCount, 0)
        XCTAssertEqual(handledCount, 1)
        XCTAssertTrue(textView.attributedText.isEqual(to: requestedB))

        harness.runScheduled(at: 0)

        XCTAssertTrue(harness.plainWrites.isEmpty)
        XCTAssertTrue(harness.richTextWrites.isEmpty)
        XCTAssertTrue(harness.publications.isEmpty)
        XCTAssertEqual(harness.completionCounts, ["A": 1])
        XCTAssertTrue(textView.attributedText.isEqual(to: requestedB))
        XCTAssertEqual(harness.boundPlainText, "B")
        XCTAssertEqual(harness.boundRichTextData, richTextB)
    }

    func testRejectedNonNilRestoresAreTerminalWithoutOrdinaryReplacement() {
        let requested = NSAttributedString(string: "Restore")
        let scenarios: [(
            name: String,
            token: MarkdownPreviewUIKitRestoreToken,
            lastHandledToken: MarkdownPreviewUIKitRestoreToken,
            generation: MarkdownPreviewUIKitRestoreGeneration,
            lastAppliedGeneration: MarkdownPreviewUIKitRestoreGeneration?
        )] = [
            (
                "already handled token",
                .init(rawValue: 2),
                .init(rawValue: 2),
                .init(rawValue: 3),
                .init(rawValue: 2)
            ),
            (
                "invalid generation",
                .init(rawValue: 3),
                .init(rawValue: 2),
                .init(rawValue: 0),
                .init(rawValue: 2)
            ),
            (
                "duplicate generation",
                .init(rawValue: 3),
                .init(rawValue: 2),
                .init(rawValue: 2),
                .init(rawValue: 2)
            ),
            (
                "stale generation",
                .init(rawValue: 3),
                .init(rawValue: 2),
                .init(rawValue: 1),
                .init(rawValue: 2)
            )
        ]

        for scenario in scenarios {
            let textView = UITextView()
            textView.attributedText = NSAttributedString(string: "Native")
            let synchronizationOwner = MarkdownPreviewUIKitSyncGenerationOwner()
            let synchronizationGeneration = synchronizationOwner.begin()
            var appliedState = MarkdownPreviewUIKitAppliedContentState()
            XCTAssertTrue(
                appliedState.recordAppliedContentIfCurrent(
                    generation: synchronizationGeneration,
                    generationOwner: synchronizationOwner,
                    plainText: "Native",
                    richTextWrite: .none
                ),
                scenario.name
            )
            let originalAppliedState = appliedState
            var supersessionCount = 0
            var replacementStartCount = 0
            var replacementFinishCount = 0
            var handledCount = 0
            var clearCount = 0

            MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
                textView: textView,
                input: reconciliationInput(
                    textView: textView,
                    generation: synchronizationGeneration,
                    appliedState: appliedState,
                    boundPlainText: "External",
                    boundAttributedText: NSAttributedString(string: "External"),
                    restoreRequest: .init(
                        token: scenario.token,
                        lastHandledToken: scenario.lastHandledToken,
                        generation: scenario.generation,
                        lastAppliedGeneration: scenario.lastAppliedGeneration,
                        requestedAttributedText: requested
                    )
                ),
                dependencies: reconciliationDependencies(
                    willApplyReplacement: { replacementStartCount += 1 },
                    didApplyReplacement: { _ in replacementFinishCount += 1 },
                    supersedeAcceptedRestore: {
                        supersessionCount += 1
                        return MarkdownPreviewUIKitAcceptedRestoreSupersession.perform(
                            generationOwner: synchronizationOwner,
                            appliedContentState: &appliedState
                        )
                    },
                    markRestoreHandled: { _, _ in handledCount += 1 },
                    clearAppliedContent: { _, _, _ in clearCount += 1 }
                )
            )

            XCTAssertEqual(textView.text, "Native", scenario.name)
            XCTAssertEqual(synchronizationOwner.current, synchronizationGeneration, scenario.name)
            XCTAssertEqual(appliedState, originalAppliedState, scenario.name)
            XCTAssertEqual(supersessionCount, 0, scenario.name)
            XCTAssertEqual(replacementStartCount, 0, scenario.name)
            XCTAssertEqual(replacementFinishCount, 0, scenario.name)
            XCTAssertEqual(handledCount, 0, scenario.name)
            XCTAssertEqual(clearCount, 0, scenario.name)
        }
    }

    func testReconciliationDerivesAuthoritativeBoundReplacementFromRawInputs() {
        let textView = UITextView()
        textView.attributedText = NSAttributedString(string: "Native")

        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: reconciliationInput(
                textView: textView,
                boundPlainText: "External",
                boundAttributedText: NSAttributedString(string: "External")
            ),
            dependencies: reconciliationDependencies()
        )

        XCTAssertEqual(textView.text, "External")
    }

    func testReconciliationPreservesMarkedTextAndPendingFormatting() {
        for (hasMarkedText, hasPendingFormatting) in [(true, false), (false, true)] {
            let textView = UITextView()
            textView.attributedText = NSAttributedString(string: "Native")
            let input = reconciliationInput(
                textView: textView,
                boundPlainText: "External",
                boundAttributedText: NSAttributedString(string: "External"),
                hasMarkedText: hasMarkedText,
                hasPendingFormatting: hasPendingFormatting
            )

            MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
                textView: textView,
                input: input,
                dependencies: reconciliationDependencies()
            )
            XCTAssertEqual(textView.text, "Native")
        }
    }

    func testStaleNonRestoreReconciliationPerformsNoReplacementMarkOrClear() {
        let textView = UITextView()
        textView.attributedText = NSAttributedString(string: "Native")
        var markCount = 0
        var clearCount = 0
        let input = reconciliationInput(
            textView: textView,
            generation: MarkdownPreviewUIKitSyncGeneration(rawValue: 1),
            isCurrent: false,
            boundPlainText: "External",
            boundAttributedText: NSAttributedString(string: "External")
        )

        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: input,
            dependencies: reconciliationDependencies(
                markRestoreHandled: { _, _ in markCount += 1 },
                clearAppliedContent: { _, _, _ in clearCount += 1 }
            )
        )

        XCTAssertEqual(textView.text, "Native")
        XCTAssertEqual(markCount, 0)
        XCTAssertEqual(clearCount, 0)
    }

    func testGateRepeatedCompletionAttemptsInvokeCallbackOnce() {
        var callCount = 0
        let gate = EditorContentSyncCompletionGate { callCount += 1 }
        gate.complete()
        gate.complete()
        gate.complete()
        XCTAssertEqual(callCount, 1)
    }

    func testCommandConsumptionEditInteractiveExecutes() {
        XCTAssertEqual(
            MarkdownPreviewCommandConsumptionPolicy.disposition(forState: .editInteractive),
            .execute
        )
    }

    func testCommandConsumptionPendingAndVisiblePreviewSuppress() {
        XCTAssertEqual(
            MarkdownPreviewCommandConsumptionPolicy.disposition(forState: .previewTransitionPending),
            .consumeWithoutExecution
        )
        XCTAssertEqual(
            MarkdownPreviewCommandConsumptionPolicy.disposition(forState: .previewVisible),
            .consumeWithoutExecution
        )
    }

    func testResignationPolicyDistinguishesNoDifferenceAndFinalizedIME() {
        XCTAssertEqual(
            MarkdownPreviewResignationPolicy.disposition(
                isPreviewResignation: true,
                boundPlainText: "same",
                nativePlainText: "same"
            ),
            .acknowledgeWithoutPublication
        )
        XCTAssertEqual(
            MarkdownPreviewResignationPolicy.disposition(
                isPreviewResignation: true,
                boundPlainText: "old",
                nativePlainText: "old + IME"
            ),
            .publishFinalizedUserEditThenAcknowledge
        )
    }

    func testSearchPolicyIsolatesPendingAndVisiblePreview() {
        XCTAssertFalse(
            MarkdownPreviewSearchInteractionPolicy.isSearchPresented(
                state: .previewTransitionPending,
                isSearchActiveInState: true
            )
        )
        XCTAssertFalse(
            MarkdownPreviewSearchInteractionPolicy.isSearchPresented(
                state: .previewVisible,
                isSearchActiveInState: true
            )
        )
        XCTAssertTrue(
            MarkdownPreviewSearchInteractionPolicy.isSearchPresented(
                state: .editInteractive,
                isSearchActiveInState: true
            )
        )
        XCTAssertNil(
            MarkdownPreviewSearchInteractionPolicy.bodyHighlightRange(
                state: .previewVisible,
                highlightRange: NSRange(location: 1, length: 2)
            )
        )
    }

    private func reconciliationInput(
        textView: UITextView,
        generation: MarkdownPreviewUIKitSyncGeneration? = nil,
        isCurrent: Bool = true,
        appliedState: MarkdownPreviewUIKitAppliedContentState? = nil,
        boundPlainText: String,
        boundRichTextData: Data? = nil,
        boundAttributedText: NSAttributedString,
        nativeMatchesLatestPublication: Bool = false,
        restoreRequest: MarkdownPreviewUIKitPostResignationReconciliation.RestoreRequest? = nil,
        hasMarkedText: Bool = false,
        hasPendingFormatting: Bool = false,
        isResigningForPreview: Bool = false,
        isPreviewPending: Bool = false
    ) -> MarkdownPreviewUIKitPostResignationReconciliation.Input {
        .init(
            synchronizationGeneration: generation,
            isSynchronizationGenerationCurrent: isCurrent,
            nativePlainText: textView.text,
            nativeAttributedText: NSAttributedString(attributedString: textView.attributedText),
            boundPlainText: boundPlainText,
            boundRichTextData: boundRichTextData,
            boundAttributedText: boundAttributedText,
            appliedContentState: appliedState ?? MarkdownPreviewUIKitAppliedContentState(),
            nativeMatchesLatestEditorPublication: nativeMatchesLatestPublication,
            restoreRequest: restoreRequest,
            formattingState: .init(
                hasPendingNativeFormattingMutation: hasPendingFormatting,
                pendingFormattingToken: hasPendingFormatting ? 1 : nil
            ),
            focusState: .init(
                isFirstResponder: false,
                isHandlingUserFocusChange: false,
                isResigningForPreview: isResigningForPreview,
                hasMarkedText: hasMarkedText
            ),
            isPreviewTransitionPending: isPreviewPending,
            isPreviewVisible: false
        )
    }

    private func reconciliationDependencies(
        willApplyReplacement: @escaping () -> Void = {},
        didApplyReplacement: @escaping (NSRange) -> Void = { _ in },
        supersedeAcceptedRestore: @escaping () -> MarkdownPreviewUIKitSyncGeneration = {
            XCTFail("Accepted restore must supply the production supersession operation")
            return MarkdownPreviewUIKitSyncGeneration(rawValue: 0)
        },
        markRestoreHandled: @escaping (
            MarkdownPreviewUIKitRestoreToken,
            MarkdownPreviewUIKitRestoreGeneration
        ) -> Void = { _, _ in },
        clearAppliedContent: @escaping (
            MarkdownPreviewUIKitSyncGeneration,
            String,
            Data?
        ) -> Void = { _, _, _ in }
    ) -> MarkdownPreviewUIKitPostResignationReconciliation.Dependencies {
        .init(
            willApplyReplacement: willApplyReplacement,
            didApplyReplacement: didApplyReplacement,
            markRestoreHandled: markRestoreHandled,
            supersedeEditorSynchronizationForAcceptedRestore: supersedeAcceptedRestore,
            clearAppliedContentIfOwned: clearAppliedContent
        )
    }
}
