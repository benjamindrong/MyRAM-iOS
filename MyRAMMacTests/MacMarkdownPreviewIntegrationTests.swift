import AppKit
import AnchoredSequenceCore
import Foundation
import SwiftData
import SwiftUI
import XCTest
@testable import MyRAMMac

// MARK: - AppKit Test Recorder (§6 Sixth Remediation)
// Lives in MyRAMMacTests target so no test double types leak into production.

@MainActor
final class MacMarkdownPreviewTestRecorder {
    private(set) var onTextChangedCount = 0
    private(set) var parsedSources: [String] = []

    func recordTextChanged() {
        onTextChangedCount += 1
    }

    func recordParse(source: String) {
        parsedSources.append(source)
    }
}

@MainActor
final class MacMarkdownPreviewHostState: ObservableObject {
    @Published var attributedText: NSAttributedString
    @Published var resignFocusToggleToken = 0
    @Published var mode: MarkdownEditorMode = .edit
    @Published var zoom = MacNoteViewZoom.actualSize
    let syncBridge = MacEditorSyncBridge()
    let formattingController = MacFormattingController()
    let recorder: MacMarkdownPreviewTestRecorder
    let previewBuilder: MacMarkdownPreviewDocumentBuilder

    init(
        text: String,
        parseOperation: MarkdownPreviewParser.ParseOperation? = nil
    ) {
        attributedText = NSAttributedString(string: text)
        let recorder = MacMarkdownPreviewTestRecorder()
        self.recorder = recorder
        let operation = parseOperation ?? { source in
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .full,
                failurePolicy: .throwError,
                languageCode: nil
            )
            return try AttributedString(markdown: source, options: options)
        }
        previewBuilder = MacMarkdownPreviewDocumentBuilder(
            parser: MarkdownPreviewParser { source in
                recorder.recordParse(source: source)
                return try operation(source)
            }
        )
    }

    func enterPreview() {
        modeBinding.wrappedValue = .preview
    }

    func enterEdit() {
        modeBinding.wrappedValue = .edit
    }

    var modeBinding: Binding<MarkdownEditorMode> {
        MacMarkdownModeBindingFactory.make(
            mode: Binding(
                get: { self.mode },
                set: { self.mode = $0 }
            ),
            resignFocusToggleToken: Binding(
                get: { self.resignFocusToggleToken },
                set: { self.resignFocusToggleToken = $0 }
            ),
            prepareForPreview: {
                guard let textView = self.syncBridge.textView else { return }
                MacMarkdownPreviewFocusResignation.finalizeAndResignIfOwned(
                    window: textView.window,
                    textView: textView
                )
            }
        )
    }
}

@MainActor
private final class PreviewTextStorageEditRecorder: NSObject, @MainActor NSTextStorageDelegate {
    private(set) var editTransactionCount = 0

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) || editedMask.contains(.editedAttributes) else {
            return
        }
        editTransactionCount += 1
    }
}

private struct MacMarkdownPreviewHostedEditor: View {
    @ObservedObject var state: MacMarkdownPreviewHostState

    var body: some View {
        MacNoteEditorView(
            note: nil,
            attributedText: $state.attributedText,
            markdownEditorMode: state.modeBinding,
            syncBridge: state.syncBridge,
            formattingController: state.formattingController,
            loadError: nil,
            saveError: nil,
            onTextChanged: { state.recorder.recordTextChanged() },
            resignFocusToggleToken: state.resignFocusToggleToken,
            noteViewZoom: state.zoom,
            markdownPreviewBuilder: state.previewBuilder
        )
        .frame(width: 700, height: 520)
    }
}

// MARK: - MacMarkdownPreviewIntegrationTests (§6 Sixth Remediation)
// Real AppKit host and production focus seam tests.

@MainActor
final class MacMarkdownPreviewIntegrationTests: XCTestCase {

    func testPinnedTextSelectionCopiesUnicodeMultilineWithoutEditing() throws {
        let controller = MacFormattingController()
        let view = NSTextView()
        let noteID = UUID()
        let text = "Before 🌱\nsecond line after"
        view.string = text
        let range = (text as NSString).range(of: "🌱\nsecond line")
        view.setSelectedRange(range)
        controller.bind(textView: view, noteID: noteID, enabled: true)
        XCTAssertTrue(controller.hasPinnableSelection)
        XCTAssertEqual(controller.selectedTextForPin(noteID: noteID), "🌱\nsecond line")
        XCTAssertEqual(view.string, text)
        XCTAssertEqual(view.selectedRange(), range)
        XCTAssertNil(controller.selectedTextForPin(noteID: UUID()))
        controller.bind(textView: view, noteID: noteID, enabled: false)
        XCTAssertFalse(controller.hasPinnableSelection)
        XCTAssertNil(controller.selectedTextForPin(noteID: noteID))
        XCTAssertEqual(view.selectedRange(), range)
        XCTAssertEqual(view.string, text)
    }

    func testPinnedTextViewBindingDefersPublicationAndRevalidatesOwnership() async throws {
        let controller = MacFormattingController()
        let view = NSTextView()
        let firstID = UUID()
        view.string = "Before 🌱 after"
        view.setSelectedRange((view.string as NSString).range(of: "🌱"))
        controller.bind(textView: view, noteID: firstID, enabled: true,
                        deferSelectionPublication: true)
        // No observed state publication may occur in the representable update.
        XCTAssertFalse(controller.selection.enabled)
        XCTAssertFalse(controller.hasPinnableSelection)
        XCTAssertEqual(controller.selectedTextForPin(noteID: firstID), "🌱")
        func nextMainQueueTurn() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await nextMainQueueTurn()
        XCTAssertTrue(controller.selection.enabled)
        XCTAssertTrue(controller.hasPinnableSelection)

        let second = NSTextView()
        let secondID = UUID()
        second.string = "No selection"
        second.setSelectedRange(NSRange(location: 0, length: 0))
        controller.bind(textView: view, noteID: firstID, enabled: false,
                        deferSelectionPublication: true)
        controller.bind(textView: second, noteID: secondID, enabled: true,
                        deferSelectionPublication: true)
        XCTAssertNil(controller.selectedTextForPin(noteID: firstID))
        XCTAssertNil(controller.selectedTextForPin(noteID: secondID))
        await nextMainQueueTurn()
        XCTAssertTrue(controller.selection.enabled)
        XCTAssertFalse(controller.hasPinnableSelection)
        XCTAssertTrue(controller.textView === second)
        XCTAssertEqual(view.string, "Before 🌱 after")
    }

    func testMyRAMAboutUsesBundleVersionAndVerificationRevision() throws {
        let revision = String(repeating: "a", count: 40)
        let info: [String: Any] = ["CFBundleShortVersionString": "2.3.4", "CFBundleVersion": "567",
                                    "MyRAMVerificationCandidateSHA": revision]
        let options = MyRAMMacAboutInformation.options(info: info)
        XCTAssertEqual(options[.applicationName] as? String, "MyRAM")
        XCTAssertEqual(options[.applicationVersion] as? String, "2.3.4")
        XCTAssertEqual(options[.version] as? String, "567")
        let credits = try XCTUnwrap(options[.credits] as? NSAttributedString).string
        XCTAssertTrue(credits.contains("North Signal Studio"))
        XCTAssertTrue(credits.contains(revision))
        let production = MyRAMMacAboutInformation.options(info: ["CFBundleShortVersionString": "2.3.4"])
        XCTAssertNil(production[.version])
        XCTAssertFalse(try XCTUnwrap(production[.credits] as? NSAttributedString).string.contains("Verification build"))
    }

    func testPinnedTextIndividualDisclosureAndGlobalReset() {
        let first = UUID(), second = UUID()
        var state = MacPinnedTextRowDisclosure()
        XCTAssertFalse(state.isExpanded(first, allExpanded: false))
        XCTAssertFalse(state.isExpanded(second, allExpanded: false))
        state.toggle(first)
        XCTAssertTrue(state.isExpanded(first, allExpanded: false))
        XCTAssertFalse(state.isExpanded(second, allExpanded: false))
        state.reset()
        XCTAssertTrue(state.isExpanded(first, allExpanded: true))
        XCTAssertTrue(state.isExpanded(second, allExpanded: true))
        state.toggle(first)
        XCTAssertFalse(state.isExpanded(first, allExpanded: true))
        XCTAssertTrue(state.isExpanded(second, allExpanded: true))
        state.reset()
        XCTAssertFalse(state.isExpanded(first, allExpanded: false))
        XCTAssertFalse(state.isExpanded(second, allExpanded: false))
        state.toggle(second)
        state.toggle(second)
        XCTAssertFalse(state.isExpanded(second, allExpanded: false))
    }

    func testPinnedTextNeutralPaletteAndOriginalMenuSymbol() throws {
        let dark = MacPinnedTextPalette(darkAppearance: true)
        let light = MacPinnedTextPalette(darkAppearance: false)
        func brightness(_ color: NSColor) throws -> CGFloat {
            let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        }
        XCTAssertGreaterThan(try brightness(dark.highlight), 0.8)
        XCTAssertLessThan(try brightness(dark.ink), 0.2)
        XCTAssertLessThan(try brightness(light.highlight), 0.3)
        XCTAssertGreaterThan(try brightness(light.ink), 0.9)
        XCTAssertFalse(try XCTUnwrap(dark.menuIcon()).isTemplate)
        XCTAssertFalse(try XCTUnwrap(light.menuIcon()).isTemplate)
    }

    func testMyRAMAboutActionOpensNativePanel() throws {
        let existing = Set(NSApplication.shared.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        MyRAMMacAboutInformation.show()
        drainMainRunLoop()
        let opened = NSApplication.shared.windows.filter { $0.isVisible && !existing.contains(ObjectIdentifier($0)) }
        defer { opened.forEach { $0.orderOut(nil) } }
        XCTAssertEqual(opened.count, 1, "About action must open exactly one native window")
        let panel = try XCTUnwrap(opened.first)
        MyRAMMacAboutInformation.show()
        drainMainRunLoop()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(NSApplication.shared.windows.filter { $0.isVisible && !existing.contains(ObjectIdentifier($0)) }.count, 1)
    }

    func testPinnedTextUsesAvailableWidthAndStillTruncatesWhenCollapsed() throws {
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration("MYR226-responsive-row", schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = container.mainContext
        context.autosaveEnabled = false
        let note = Note(title: "Responsive fixture", content: "Unchanged body")
        context.insert(note)
        let pin = PinnedThought(text: "A long pinned sentence uses all the space available when the window is wide.", order: 0)
        context.insert(pin)
        pin.note = note
        if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) { note.pinnedThoughts.append(pin) }
        try context.save()
        defer { withExtendedLifetime(container) {} }

        func fittingHeight(width: CGFloat, expanded: Bool) -> CGFloat {
            autoreleasepool {
                let section = MacPinnedTextSection(
                    note: note, enabled: true, hasSelection: false,
                    mutate: { _, _ in XCTFail("Resizing must not mutate pins") },
                    pinSelection: {}, hasConflict: { _ in false },
                    isBusy: .constant(false), errorMessage: .constant(nil),
                    draft: .constant(nil), expanded: .constant(expanded))
                let host = NSHostingView(rootView: AnyView(section
                    .frame(width: width).fixedSize(horizontal: false, vertical: true)))
                defer { host.rootView = AnyView(EmptyView()); drainMainRunLoop() }
                let size = host.fittingSize
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
        }

        let narrowCollapsed = fittingHeight(width: 320, expanded: false)
        let narrowExpanded = fittingHeight(width: 320, expanded: true)
        let wideCollapsed = fittingHeight(width: 720, expanded: false)
        let wideExpanded = fittingHeight(width: 720, expanded: true)
        XCTAssertGreaterThan(narrowExpanded, narrowCollapsed)
        XCTAssertEqual(wideExpanded, wideCollapsed, accuracy: 1)
        XCTAssertEqual(note.content, "Unchanged body")
        XCTAssertFalse(context.hasChanges)
    }

    func testPinnedTextDisclosureKeepsEveryRowAndExpandsAllLines() throws {
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration("MYR226-disclosure", schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = container.mainContext
        context.autosaveEnabled = false
        let note = Note(title: "Disclosure fixture", content: "Unchanged body")
        context.insert(note)
        defer { withExtendedLifetime(container) {} }

        func addPin(_ text: String, order: Int, collapsed: Bool) throws {
            let pin = PinnedThought(text: text, order: order)
            context.insert(pin)
            pin.note = note
            if !note.pinnedThoughts.contains(where: { $0.id == pin.id }) {
                note.pinnedThoughts.append(pin)
            }
            pin.isCollapsed = collapsed
            try context.save()
        }

        func height(expanded: Bool) -> CGFloat {
            autoreleasepool {
                let section = MacPinnedTextSection(
                    note: note, enabled: true, hasSelection: false,
                    mutate: { _, _ in XCTFail("Disclosure must not mutate persisted pins") },
                    pinSelection: {}, hasConflict: { _ in false },
                    isBusy: .constant(false), errorMessage: .constant(nil),
                    draft: .constant(nil), expanded: .constant(expanded))
                let host = NSHostingView(rootView: AnyView(section
                    .frame(width: 600).fixedSize(horizontal: false, vertical: true)))
                defer { host.rootView = AnyView(EmptyView()); drainMainRunLoop() }
                let fitting = host.fittingSize
                host.frame = NSRect(origin: .zero, size: fitting)
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
        }

        let empty = height(expanded: false)
        try addPin("First\nSecond", order: 0, collapsed: false)
        let one = height(expanded: false)
        let fullOne = height(expanded: true)
        try addPin("Fourth\nFifth", order: 1, collapsed: true)
        let two = height(expanded: false)
        let full = height(expanded: true)
        XCTAssertGreaterThan(one, empty, "A collapsed section must still show the first pin")
        XCTAssertGreaterThan(fullOne, one, "The first pin must expose all its lines")
        XCTAssertGreaterThan(two, one, "A collapsed section must show every pin")
        XCTAssertGreaterThan(full, two, "One expansion must expose additional lines across all pins")
        XCTAssertGreaterThan(full - two, fullOne - one, "The second pin must also expand")
        XCTAssertEqual(height(expanded: false), two)
        XCTAssertEqual(note.content, "Unchanged body")
        XCTAssertEqual(note.pinnedThoughts.sorted { $0.order < $1.order }.map(\.isCollapsed), [false, true])
        XCTAssertFalse(context.hasChanges)
    }

    func testPinnedTextNativeContextMenuUsesLiveSelection() throws {
        let noteID = UUID()
        let source = "Before 🌱\nsecond line after"
        let editor = NSTextView()
        editor.string = source
        let formatting = MacFormattingController()
        let coordinator = MacTextViewRepresentable.Coordinator(
            attributedText: .constant(NSAttributedString(string: source)),
            syncBridge: MacEditorSyncBridge(), formattingController: formatting, onTextChanged: {})
        coordinator.textView = editor
        coordinator.pinNoteID = noteID
        var copied: [String] = []
        coordinator.onPinSelection = {
            if let selected = formatting.selectedTextForPin(noteID: noteID) { copied.append(selected) }
        }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        func menu() throws -> NSMenu {
            let original = NSMenu()
            original.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
            return try XCTUnwrap(coordinator.textView(editor, menu: original, for: event, at: 0))
        }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        formatting.bind(textView: editor, noteID: noteID, enabled: true)
        XCTAssertNil(try menu().item(withTitle: "Pin Selection"))
        let range = (source as NSString).range(of: "🌱\nsecond line")
        editor.setSelectedRange(range)
        formatting.refreshSelection()
        let selectedMenu = try menu()
        XCTAssertNotNil(selectedMenu.item(withTitle: "Copy"))
        let item = try XCTUnwrap(selectedMenu.item(withTitle: "Pin Selection"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(copied, ["🌱\nsecond line"])
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(editor.selectedRange(), range)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        _ = NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        XCTAssertEqual(copied.count, 1)
        editor.setSelectedRange(range)
        formatting.bind(textView: editor, noteID: noteID, enabled: false)
        XCTAssertNil(try menu().item(withTitle: "Pin Selection"))
        formatting.bind(textView: editor, noteID: noteID, enabled: true)
        coordinator.onPinSelection = nil
        XCTAssertNil(try menu().item(withTitle: "Pin Selection"))
    }

    private struct PinnedTextHostedEditor: View {
        @ObservedObject var state: MacMarkdownPreviewHostState
        @ObservedObject var controller: MacSyncBatchController
        // The hosted view owns the container as long as any SwiftData model is rendered.
        let modelContainer: ModelContainer
        let note: Note?
        var onPinCommitted: (() -> Void)? = nil

        var body: some View {
            if let note {
                MacNoteEditorView(note: note, title: .constant(note.title),
                    attributedText: $state.attributedText, markdownEditorMode: state.modeBinding,
                    syncBridge: state.syncBridge, formattingController: state.formattingController,
                    loadError: nil, saveError: nil, onTextChanged: { state.recorder.recordTextChanged() },
                    resignFocusToggleToken: state.resignFocusToggleToken, noteViewZoom: state.zoom,
                    markdownPreviewBuilder: state.previewBuilder,
                    pinnedTextEnabled: controller.applicationSyncEnabled,
                    mutatePinnedText: { id, mutation in _ = try controller.mutatePinnedText(noteID: id, mutation) },
                    pinSelection: { id in
                        guard let view = state.syncBridge.textView,
                              let selected = state.formattingController.selectedTextForPin(noteID: id) else {
                            throw CancellationError()
                        }
                        let range = view.selectedRange()
                        let body = view.string
                        return {
                            _ = try await controller.commitPinnedTextTransfer(noteID: id, expectedBody: body,
                                request: .pinSelection(range: range, expectedText: selected),
                                operationIDReserver: HostedTransferReserver(),
                                validateEditor: { state.syncBridge.textView === view && view.string == body && view.selectedRange() == range },
                                didCommit: { committed in
                                    let rendered = MacNotePersistenceAdapter(context: modelContainer.mainContext)
                                        .attributedContent(for: committed)
                                    let display = MacStructuralFormattingAdapter.applyingDefaultBodyFontIfMissing(
                                        MacEditorTextColorPolicy.normalizedForDisplay(rendered))
                                    state.syncBridge.publishCommittedTransfer(display, caret: range.location)
                                })
                            onPinCommitted?()
                        }
                    }, pinHasConflict: { _ in false })
                    .modelContainer(modelContainer)
                    .frame(width: 700, height: 600)
            }
        }
    }

    private actor HostedTransferReserver: SyncOperationIDReserving {
        let id = UUID()
        var counter: UInt64 = 0
        func reserveOperationID() async throws -> SyncOperationID {
            counter += 1
            return .init(deviceID: id, localCounter: counter)
        }
    }

    func testPinnedTextHostedEditorMovesSelectionAndPreservesNativeIdentityAcrossMarkerChanges() throws {
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration("MYR226-hosted", schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = container.mainContext
        context.autosaveEnabled = false
        let text = "Before 🌱\nsecond line after"
        let note = Note(title: "Original title", content: text)
        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: note.id, body: text)
        try NoteSequenceStateFullBodyIntegration.insertNewNote(note, preparedState: prepared, in: context)
        try context.save()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SyncConflictStore(fileURL: directory.appendingPathComponent("conflicts.json"), fileIO: .live)
        let controller = MacSyncBatchController(context: context, conflictStore: store,
            unsentBatchQueueFileURL: nil, startsNetworking: false, exclusivePeerCaptureMode: false,
            connectedPeersProvider: { [] })
        defer { controller.stopNetworking() }
        let state = MacMarkdownPreviewHostState(text: text)
        let menuPinCommitted = expectation(description: "Native context menu committed pin")
        let hosting = NSHostingView(rootView: PinnedTextHostedEditor(
            state: state, controller: controller, modelContainer: container, note: note,
            onPinCommitted: { menuPinCommitted.fulfill() }))
        // Match the existing native editor test harness: retain an ordinary NSView
        // container and give the hosting view an explicit, nonzero layout frame.
        let nativeContainer = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        hosting.frame = nativeContainer.bounds
        hosting.autoresizingMask = [.width, .height]
        nativeContainer.addSubview(hosting)
        let window = NSWindow(contentRect: nativeContainer.bounds,
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = nativeContainer
        window.makeKeyAndOrderFront(nil)
        defer {
            // Remove the model-bearing SwiftUI root before releasing its store.
            // orderOut alone leaves the native hosting hierarchy alive.
            withExtendedLifetime(container) {
                hosting.rootView = PinnedTextHostedEditor(
                    state: state, controller: controller, modelContainer: container, note: nil)
                hosting.layoutSubtreeIfNeeded()
                drainMainRunLoop()
                window.orderOut(nil)
                hosting.removeFromSuperview()
                window.contentView = nil
                window.close()
                drainMainRunLoop()
            }
        }
        hosting.layoutSubtreeIfNeeded()
        drainMainRunLoop()
        let editor = try XCTUnwrap(state.syncBridge.textView)
        let storage = try XCTUnwrap(editor.textStorage)
        let undo = editor.undoManager
        let selection = (text as NSString).range(of: "🌱\nsecond line")
        editor.setSelectedRange(selection)
        XCTAssertTrue(window.makeFirstResponder(editor))
        // The in-process NSAccessibility traversal does not expose the SwiftUI
        // controls on this host. Record actual window-content pixels instead;
        // visual/control acceptance is a separate gate, not inferred from these
        // model and AppKit identity assertions. Never capture the whole screen.
        func recordPins(_ expected: [UUID], stage: String,
                        file: StaticString = #filePath, line: UInt = #line) throws {
            hosting.layoutSubtreeIfNeeded()
            drainMainRunLoop()
            let actual = note.pinnedThoughts.sorted { $0.order < $1.order }.map(\.id)
            XCTAssertEqual(actual, expected, file: file, line: line)
            XCTAssertTrue(editor.window === window, file: file, line: line)
            let bounds = nativeContainer.bounds
            let bitmap = try XCTUnwrap(nativeContainer.bitmapImageRepForCachingDisplay(in: bounds),
                                       file: file, line: line)
            nativeContainer.cacheDisplay(in: bounds, to: bitmap)
            XCTAssertGreaterThan(bitmap.pixelsWide, 0, file: file, line: line)
            XCTAssertGreaterThan(bitmap.pixelsHigh, 0, file: file, line: line)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]),
                                     file: file, line: line)
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "myr226-hosted-window-" + stage
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try recordPins([], stage: "01-empty")
        func verifyEditor() {
            hosting.layoutSubtreeIfNeeded()
            drainMainRunLoop()
            XCTAssertTrue(state.syncBridge.textView === editor)
            XCTAssertTrue(editor.textStorage === storage)
            XCTAssertTrue(editor.undoManager === undo)
            XCTAssertEqual(editor.string, "Before  after")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: selection.location, length: 0))
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(note.title, "Original title")
            XCTAssertEqual(note.content, "Before  after")
            XCTAssertEqual(state.recorder.onTextChangedCount, 0)
        }
        let nativeCoordinator = try XCTUnwrap(editor.delegate as? MacTextViewRepresentable.Coordinator)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        let nativeMenu = try XCTUnwrap(nativeCoordinator.textView(editor, menu: NSMenu(), for: event, at: selection.location))
        let pinItem = try XCTUnwrap(nativeMenu.item(withTitle: "Pin Selection"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pinItem.action), to: pinItem.target, from: pinItem))
        wait(for: [menuPinCommitted], timeout: 2)
        verifyEditor()
        let first = try XCTUnwrap(note.pinnedThoughts.first)
        XCTAssertEqual(first.text, "🌱\nsecond line")
        let firstID = first.id
        try recordPins([firstID], stage: "02-one")
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .add("Second")))
        verifyEditor()
        let second = try XCTUnwrap(note.pinnedThoughts.first { $0.id != firstID })
        let secondID = second.id
        try recordPins([firstID, secondID], stage: "03-two")
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .move(.init(second), up: true)))
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .collapse(.init(first), true)))
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .edit(.init(first), "Edited")))
        verifyEditor()
        XCTAssertEqual(note.pinnedThoughts.sorted { $0.order < $1.order }.map(\.id), [secondID, firstID])
        XCTAssertTrue(first.isCollapsed)
        XCTAssertEqual(first.text, "Edited")
        try recordPins([secondID, firstID], stage: "04-reordered-edited-collapsed")
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .remove(.init(second))))
        verifyEditor()
        try recordPins([firstID], stage: "05-removed-one")
        XCTAssertTrue(try controller.mutatePinnedText(noteID: note.id, .remove(.init(first))))
        verifyEditor()
        try recordPins([], stage: "06-removed-all")
        XCTAssertTrue(note.pinnedThoughts.isEmpty)
    }

    func testMYR225ProductionHostedEditorHasNoZoomScaledTextInset() throws {
        let host = makeHostedEditor(text: "A long note body")
        let editor = try XCTUnwrap(host.state.syncBridge.textView)
        let scrollView = try XCTUnwrap(editor.enclosingScrollView)
        let editorContainer = try XCTUnwrap(editor.textContainer)
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let previewContainer = try XCTUnwrap(preview.textContainer)
        XCTAssertEqual(editor.textContainerInset, .zero)
        XCTAssertEqual(editorContainer.lineFragmentPadding, 0)
        XCTAssertEqual(preview.textContainerInset, .zero)
        XCTAssertEqual(previewContainer.lineFragmentPadding, 0)
        XCTAssertEqual(
            editor.font?.pointSize,
            MacStructuralFormattingAdapter.defaultBodyFont.pointSize
        )
        // Exercise the production SwiftUI zoom binding; directly magnifying
        // a hosted NSScrollView bypasses the scene owner and can disrupt the host.
        for zoom in [CGFloat(1.1), 1.2, 1.0] {
            host.state.zoom = zoom
            drainMainRunLoop()
            XCTAssertEqual(scrollView.magnification, zoom, accuracy: 0.0001)
            XCTAssertEqual(editor.textContainerInset, .zero)
            XCTAssertEqual(editorContainer.lineFragmentPadding, 0)
            XCTAssertFalse(scrollView.hasHorizontalScroller)
        }

        host.state.enterPreview()
        drainMainRunLoop()
        let previewScrollView = try XCTUnwrap(preview.enclosingScrollView)
        for zoom in [CGFloat(0.8), 1.2, 1.0] {
            host.state.zoom = zoom
            drainMainRunLoop()
            XCTAssertEqual(previewScrollView.magnification, zoom, accuracy: 0.0001)
            XCTAssertEqual(preview.textContainerInset, .zero)
            XCTAssertEqual(previewContainer.lineFragmentPadding, 0)
            XCTAssertFalse(previewScrollView.hasHorizontalScroller)
        }
        XCTAssertEqual(host.state.recorder.onTextChangedCount, 0)

        // Capture the production editor hosted by this exact synthetic window,
        // not the display, a window chosen by title, or another app.
        try attachEditorWindow(host.window, named: "MyRAM-Mac-preview-window")
    }

    private func editorWindowPNG(_ window: NSWindow, content: NSView) throws -> Data {
        guard window.contentView === content, content.window === window,
              window.isVisible, !window.isMiniaturized else {
            throw NSError(domain: "MyRAMTestCapture", code: 1)
        }
        content.layoutSubtreeIfNeeded()
        let bounds = content.bounds
        guard !bounds.isEmpty else {
            throw NSError(domain: "MyRAMTestCapture", code: 1)
        }
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: bounds))
        content.cacheDisplay(in: bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        guard bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0, !png.isEmpty else {
            throw NSError(domain: "MyRAMTestCapture", code: 1)
        }
        return png
    }

    private func attachEditorWindow(_ window: NSWindow, named name: String) throws {
        let content = try XCTUnwrap(window.contentView)
        let png = try editorWindowPNG(window, content: content)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testEditorWindowCaptureExcludesOverlappingWindowAndRejectsWrongTarget() throws {
        // Inverse spatial patterns are independent of display color transforms
        // and avoid editor caret/selection changes between captures.
        let frame = NSRect(x: 100, y: 100, width: 160, height: 120)
        func makeWindow(inverted: Bool) -> (NSWindow, NSView) {
            let window = NSWindow(contentRect: frame, styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = true
            let background = inverted ? NSColor.white : NSColor.black
            let foreground = inverted ? NSColor.black : NSColor.white
            window.backgroundColor = background
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            content.wantsLayer = true
            content.layer?.backgroundColor = background.cgColor
            let left = NSView(frame: NSRect(x: 0, y: 0, width: frame.width / 2, height: frame.height))
            left.wantsLayer = true
            left.layer?.backgroundColor = foreground.cgColor
            content.addSubview(left)
            window.contentView = content
            return (window, content)
        }
        func pixel(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            [abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
             abs(a.blueComponent - b.blueComponent), abs(a.alphaComponent - b.alphaComponent)].max() ?? 1
        }
        func validatePattern(_ image: NSBitmapImageRep, inverted: Bool, label: String) throws {
            guard image.pixelsWide >= 8, image.pixelsHigh >= 8 else {
                throw NSError(domain: "MyRAMTestCapture", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Invalid synthetic image dimensions: \(label)"])
            }
            func brightness(_ color: NSColor) -> CGFloat {
                (color.redComponent + color.greenComponent + color.blueComponent) / 3
            }
            for row in [image.pixelsHigh / 4, image.pixelsHigh / 2, image.pixelsHigh * 3 / 4] {
                let left = try pixel(image, image.pixelsWide / 4, row)
                let right = try pixel(image, image.pixelsWide * 3 / 4, row)
                let contrast = inverted ? brightness(right) - brightness(left) : brightness(left) - brightness(right)
                print("Synthetic \(label) row=\(row) left=\(left) right=\(right) contrast=\(contrast)")
                guard left.alphaComponent > 0.9, right.alphaComponent > 0.9, contrast.isFinite, contrast > 0.5 else {
                    throw NSError(domain: "MyRAMTestCapture", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Synthetic \(label) has invalid or reversed spatial pattern"])
                }
            }
        }
        let (target, content) = makeWindow(inverted: false)
        let (covering, marker) = makeWindow(inverted: true)
        defer {
            covering.close()
            target.close()
        }
        target.orderFrontRegardless()
        target.displayIfNeeded()
        drainMainRunLoop()
        let before = try XCTUnwrap(NSBitmapImageRep(data: editorWindowPNG(target, content: content)))
        try validatePattern(before, inverted: false, label: "target-before-overlap")

        covering.level = .floating
        covering.setFrame(target.frame, display: true)
        covering.orderFrontRegardless()
        covering.displayIfNeeded()
        drainMainRunLoop()
        XCTAssertTrue(covering.isVisible)
        XCTAssertGreaterThan(covering.level.rawValue, target.level.rawValue)
        XCTAssertEqual(covering.frame, target.frame)
        let foreign = try XCTUnwrap(NSBitmapImageRep(data: editorWindowPNG(covering, content: marker)))
        try validatePattern(foreign, inverted: true, label: "covering-window")

        let after = try XCTUnwrap(NSBitmapImageRep(data: editorWindowPNG(target, content: content)))
        try validatePattern(after, inverted: false, label: "target-after-overlap")
        XCTAssertEqual(after.pixelsWide, before.pixelsWide)
        XCTAssertEqual(after.pixelsHigh, before.pixelsHigh)
        guard after.pixelsWide == before.pixelsWide, after.pixelsHigh == before.pixelsHigh else { return }
        // Every decoded pixel must remain stable, not just the center or a hash.
        for y in 0..<after.pixelsHigh {
            for x in 0..<after.pixelsWide {
                let expected = try pixel(before, x, y)
                let actual = try pixel(after, x, y)
                guard distance(actual, expected) <= 0.05 else {
                    XCTFail("Target pixel changed or covering marker leaked at (\(x), \(y)): \(expected) -> \(actual)")
                    return
                }
            }
        }
        XCTAssertThrowsError(try editorWindowPNG(target, content: marker))
        target.orderOut(nil)
        XCTAssertThrowsError(try editorWindowPNG(target, content: content))
    }

    // MARK: - MYR-196 Production mode binding

    func testModeBindingFactoryOrdersPreviewResignationAndIgnoresNoOp() {
        var mode = MarkdownEditorMode.edit
        var token = 4
        var events: [String] = []
        var observations: [(MarkdownEditorMode, Int)] = []
        let modeBinding = Binding(
            get: { mode },
            set: {
                mode = $0
                events.append("mode:\($0.rawValue):\(token)")
                observations.append((mode, token))
            }
        )
        let tokenBinding = Binding(
            get: { token },
            set: { token = $0 }
        )
        let binding = MacMarkdownModeBindingFactory.make(
            mode: modeBinding,
            resignFocusToggleToken: tokenBinding,
            prepareForPreview: {
                events.append("prepare:\(mode.rawValue):\(token)")
            }
        )

        binding.wrappedValue = .edit
        XCTAssertEqual(token, 4)
        XCTAssertTrue(observations.isEmpty)

        binding.wrappedValue = .preview
        XCTAssertEqual(token, 5)
        XCTAssertEqual(observations.count, 1)
        XCTAssertEqual(observations.first?.0, .preview)
        XCTAssertEqual(observations.first?.1, 5, "The token must advance before Preview is published")
        XCTAssertEqual(events, ["prepare:edit:4", "mode:preview:5"])

        binding.wrappedValue = .edit
        XCTAssertEqual(token, 5)
        XCTAssertEqual(observations.last?.0, .edit)
    }

    // MARK: - MYR-196 retained native Preview

    func testRetainedPreviewDefersHiddenWorkAndBuildsOnlyLatestSourceOnActivation() throws {
        let latestHiddenSource = (1...120)
            .map { "Latest hidden paragraph \($0)" }
            .joined(separator: "\n\n")
        let host = makeHostedEditor(text: "# Initial")
        let editor = try XCTUnwrap(host.state.syncBridge.textView)
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let previewScrollView = try XCTUnwrap(preview.enclosingScrollView)
        let previewStorage = try XCTUnwrap(preview.textStorage)
        let scrollViewIdentity = ObjectIdentifier(previewScrollView)
        let previewIdentity = ObjectIdentifier(preview)
        let storageIdentity = ObjectIdentifier(previewStorage)

        XCTAssertEqual(host.state.recorder.parsedSources, [])
        XCTAssertTrue(preview.string.isEmpty)
        XCTAssertFalse(preview.isEditable)
        XCTAssertTrue(preview.isSelectable)
        XCTAssertFalse(preview.allowsUndo)
        XCTAssertFalse(host.state.syncBridge.textView === preview)

        host.state.attributedText = NSAttributedString(string: "# Hidden first")
        drainMainRunLoop()
        host.state.attributedText = NSAttributedString(string: latestHiddenSource)
        drainMainRunLoop()
        XCTAssertEqual(host.state.recorder.parsedSources, [])
        XCTAssertTrue(preview.string.isEmpty)

        host.state.enterPreview()
        drainMainRunLoop()

        XCTAssertEqual(host.state.recorder.parsedSources, [latestHiddenSource])
        XCTAssertTrue(preview.string.hasPrefix("Latest hidden paragraph 1"))
        XCTAssertTrue(preview.string.hasSuffix("Latest hidden paragraph 120"))
        let accessibilityIdentifiers = accessibilityIdentifiers(in: host.window)
        XCTAssertTrue(accessibilityIdentifiers.contains("markdown-preview-reminder"))
        XCTAssertTrue(accessibilityIdentifiers.contains("markdown-preview-body"))
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(previewTextView(in: host.container))), previewIdentity)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(preview.textStorage)), storageIdentity)
        XCTAssertTrue(host.state.syncBridge.textView === editor)

        previewScrollView.layoutSubtreeIfNeeded()
        previewScrollView.documentView?.layoutSubtreeIfNeeded()
        if let textContainer = preview.textContainer {
            preview.layoutManager?.ensureLayout(for: textContainer)
        }
        let maximumY = max(
            0,
            (previewScrollView.documentView?.bounds.height ?? 0)
                - previewScrollView.contentView.bounds.height
        )
        XCTAssertGreaterThan(maximumY, 1.0)
        previewScrollView.contentView.scroll(
            to: NSPoint(x: 0, y: min(300, maximumY))
        )
        previewScrollView.reflectScrolledClipView(previewScrollView.contentView)

        preview.setSelectedRange(NSRange(location: 1, length: 5))
        let selectedRange = preview.selectedRange()
        let visibleOrigin = previewScrollView.contentView.bounds.origin
        XCTAssertGreaterThan(visibleOrigin.y, 1.0)
        let renderedDocument = NSAttributedString(attributedString: preview.attributedString())
        let parseCount = host.state.recorder.parsedSources.count
        let storageRecorder = PreviewTextStorageEditRecorder()
        previewStorage.delegate = storageRecorder

        host.state.enterEdit()
        drainMainRunLoop()
        host.state.enterPreview()
        drainMainRunLoop()

        let reacquiredPreview = try XCTUnwrap(previewTextView(in: host.container))
        let reacquiredScrollView = try XCTUnwrap(reacquiredPreview.enclosingScrollView)
        let reacquiredStorage = try XCTUnwrap(reacquiredPreview.textStorage)
        let reacquiredOrigin = reacquiredScrollView.contentView.bounds.origin

        XCTAssertEqual(ObjectIdentifier(reacquiredScrollView), scrollViewIdentity)
        XCTAssertEqual(ObjectIdentifier(reacquiredPreview), previewIdentity)
        XCTAssertEqual(ObjectIdentifier(reacquiredStorage), storageIdentity)
        XCTAssertTrue(reacquiredPreview.attributedString().isEqual(to: renderedDocument))
        XCTAssertEqual(reacquiredPreview.selectedRange(), selectedRange)
        XCTAssertEqual(host.state.recorder.parsedSources.count, parseCount)
        XCTAssertEqual(storageRecorder.editTransactionCount, 0)
        XCTAssertEqual(reacquiredOrigin.x, visibleOrigin.x, accuracy: 1.0)
        XCTAssertEqual(reacquiredOrigin.y, visibleOrigin.y, accuracy: 1.0)
    }

    func testSharedZoomUpdatesBothRetainedSurfacesWithoutTextMutationOrBuild() throws {
        let host = makeHostedEditor(text: "Zoom source")
        let editor = try XCTUnwrap(host.state.syncBridge.textView)
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let editorScrollView = try XCTUnwrap(editor.enclosingScrollView)
        let previewScrollView = try XCTUnwrap(preview.enclosingScrollView)
        let originalBinding = host.state.attributedText
        let editorIdentity = ObjectIdentifier(editor)
        let editorScrollViewIdentity = ObjectIdentifier(editorScrollView)
        let editorStorageIdentity = ObjectIdentifier(try XCTUnwrap(editor.textStorage))
        let editorUndoIdentity = ObjectIdentifier(try XCTUnwrap(editor.undoManager))
        let previewIdentity = ObjectIdentifier(preview)
        let previewScrollViewIdentity = ObjectIdentifier(previewScrollView)
        let previewStorage = try XCTUnwrap(preview.textStorage)
        let previewStorageIdentity = ObjectIdentifier(previewStorage)
        let storageRecorder = PreviewTextStorageEditRecorder()
        previewStorage.delegate = storageRecorder
        editor.setSelectedRange(NSRange(location: 2, length: 3))

        XCTAssertEqual(editorScrollView.magnification, 1.0, accuracy: 0.0001)
        XCTAssertEqual(previewScrollView.magnification, 1.0, accuracy: 0.0001)

        host.state.zoom = MacNoteViewZoom.zoomedIn(from: host.state.zoom)
        drainMainRunLoop()

        XCTAssertEqual(editorScrollView.magnification, 1.1, accuracy: 0.0001)
        XCTAssertEqual(previewScrollView.magnification, 1.1, accuracy: 0.0001)
        XCTAssertEqual(host.state.recorder.parsedSources.count, 0)
        XCTAssertEqual(storageRecorder.editTransactionCount, 0)

        host.state.zoom = MacNoteViewZoom.zoomedIn(from: host.state.zoom)
        drainMainRunLoop()

        XCTAssertEqual(editorScrollView.magnification, 1.2, accuracy: 0.0001)
        XCTAssertEqual(previewScrollView.magnification, 1.2, accuracy: 0.0001)
        XCTAssertEqual(host.state.recorder.parsedSources.count, 0)
        XCTAssertEqual(storageRecorder.editTransactionCount, 0)

        host.state.enterPreview()
        drainMainRunLoop()

        XCTAssertEqual(editorScrollView.magnification, 1.2, accuracy: 0.0001)
        XCTAssertEqual(previewScrollView.magnification, 1.2, accuracy: 0.0001)
        XCTAssertEqual(host.state.recorder.parsedSources.count, 1)
        XCTAssertEqual(storageRecorder.editTransactionCount, 1)
        XCTAssertEqual(preview.string, "Zoom source")

        host.state.zoom = MacNoteViewZoom.zoomedOut(from: host.state.zoom)
        drainMainRunLoop()

        XCTAssertEqual(editorScrollView.magnification, 1.1, accuracy: 0.0001)
        XCTAssertEqual(previewScrollView.magnification, 1.1, accuracy: 0.0001)
        XCTAssertEqual(host.state.recorder.parsedSources.count, 1)
        XCTAssertEqual(storageRecorder.editTransactionCount, 1)

        host.state.zoom = MacNoteViewZoom.actualSize
        drainMainRunLoop()

        XCTAssertEqual(editorScrollView.magnification, 1.0, accuracy: 0.0001)
        XCTAssertEqual(previewScrollView.magnification, 1.0, accuracy: 0.0001)
        XCTAssertEqual(host.state.recorder.parsedSources.count, 1)
        XCTAssertEqual(storageRecorder.editTransactionCount, 1)
        XCTAssertTrue(host.state.attributedText.isEqual(to: originalBinding))
        XCTAssertEqual(host.state.recorder.onTextChangedCount, 0)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(host.state.syncBridge.textView)), editorIdentity)
        XCTAssertEqual(
            ObjectIdentifier(try XCTUnwrap(editor.enclosingScrollView)),
            editorScrollViewIdentity
        )
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(editor.textStorage)), editorStorageIdentity)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(editor.undoManager)), editorUndoIdentity)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))

        let reacquiredPreview = try XCTUnwrap(previewTextView(in: host.container))
        XCTAssertEqual(ObjectIdentifier(reacquiredPreview), previewIdentity)
        XCTAssertEqual(
            ObjectIdentifier(try XCTUnwrap(reacquiredPreview.enclosingScrollView)),
            previewScrollViewIdentity
        )
        XCTAssertEqual(
            ObjectIdentifier(try XCTUnwrap(reacquiredPreview.textStorage)),
            previewStorageIdentity
        )
    }

    func testHiddenEditsCollapseIntoOneReplacementAndPreserveRetainedIdentities() throws {
        let host = makeHostedEditor(text: "Initial")
        host.state.enterPreview()
        drainMainRunLoop()
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let storage = try XCTUnwrap(preview.textStorage)
        let previewIdentity = ObjectIdentifier(preview)
        let storageIdentity = ObjectIdentifier(storage)
        let storageRecorder = PreviewTextStorageEditRecorder()
        storage.delegate = storageRecorder

        host.state.enterEdit()
        drainMainRunLoop()
        host.state.attributedText = NSAttributedString(string: "Hidden one")
        drainMainRunLoop()
        host.state.attributedText = NSAttributedString(string: "Hidden two")
        drainMainRunLoop()

        XCTAssertEqual(host.state.recorder.parsedSources.count, 1)
        XCTAssertEqual(storageRecorder.editTransactionCount, 0)
        XCTAssertEqual(preview.string, "Initial")

        host.state.enterPreview()
        drainMainRunLoop()

        XCTAssertEqual(host.state.recorder.parsedSources, ["Initial", "Hidden two"])
        XCTAssertEqual(storageRecorder.editTransactionCount, 1)
        XCTAssertEqual(preview.string, "Hidden two")
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(previewTextView(in: host.container))), previewIdentity)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(preview.textStorage)), storageIdentity)
    }

    func testChangedSourceWithEquivalentRenderedDocumentDoesNotEditStorage() throws {
        let host = makeHostedEditor(
            text: "First source",
            parseOperation: { _ in AttributedString("Equivalent document") }
        )
        host.state.enterPreview()
        drainMainRunLoop()
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let storageRecorder = PreviewTextStorageEditRecorder()
        preview.textStorage?.delegate = storageRecorder

        host.state.attributedText = NSAttributedString(string: "Different source")
        drainMainRunLoop()

        XCTAssertEqual(host.state.recorder.parsedSources, ["First source", "Different source"])
        XCTAssertEqual(preview.string, "Equivalent document")
        XCTAssertEqual(storageRecorder.editTransactionCount, 0)
    }

    func testPreviewSelectionSelectAllCopyAndLinksSpanOneNativeDocument() throws {
        let source = """
        # Heading

        Paragraph with a [link](https://example.com).

        1. Ordered
           - Nested

        > Quote

        ```
        code
        ```
        """
        let host = makeHostedEditor(text: source)
        host.state.enterPreview()
        drainMainRunLoop()
        let preview = try XCTUnwrap(previewTextView(in: host.container))

        let headingStart = (preview.string as NSString).range(of: "Heading").location
        let codeRange = (preview.string as NSString).range(of: "code")
        preview.setSelectedRange(
            NSRange(location: headingStart, length: NSMaxRange(codeRange) - headingStart)
        )
        XCTAssertTrue(preview.selectedRange().length > codeRange.length)

        XCTAssertTrue(host.window.makeFirstResponder(preview))
        preview.selectAll(nil)
        XCTAssertEqual(preview.selectedRange(), NSRange(location: 0, length: preview.string.utf16.count))
        NSPasteboard.general.clearContents()
        preview.copy(nil)
        let copied = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        XCTAssertEqual(copied, preview.string)
        XCTAssertTrue(copied.contains("    •\tNested"))

        let linkRange = (preview.string as NSString).range(of: "link")
        let link = try XCTUnwrap(
            preview.attributedString().attribute(.link, at: linkRange.location, effectiveRange: nil)
                as? URL
        )
        XCTAssertEqual(link.absoluteString, "https://example.com")
    }

    func testActiveChangedSourceUsesOneStorageTransactionAndClampsSelection() throws {
        let longSource = String(repeating: "A long Preview line that wraps in the document.\n", count: 100)
        let host = makeHostedEditor(text: longSource)
        host.state.enterPreview()
        drainMainRunLoop()
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let scrollView = try XCTUnwrap(preview.enclosingScrollView)
        preview.setSelectedRange(NSRange(location: 10, length: 15))
        scrollView.documentView?.layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 300))
        let storageRecorder = PreviewTextStorageEditRecorder()
        preview.textStorage?.delegate = storageRecorder

        host.state.attributedText = NSAttributedString(string: "Short")
        drainMainRunLoop()

        XCTAssertEqual(storageRecorder.editTransactionCount, 1)
        XCTAssertEqual(preview.string, "Short")
        XCTAssertEqual(preview.selectedRange(), NSRange(location: 5, length: 0))
        let maximumY = max(
            0,
            (scrollView.documentView?.bounds.height ?? 0) - scrollView.contentView.bounds.height
        )
        XCTAssertGreaterThanOrEqual(scrollView.contentView.bounds.origin.y, 0)
        XCTAssertLessThanOrEqual(scrollView.contentView.bounds.origin.y, maximumY)
    }

    func testEmptyEditorUsesCurrentDefaultAndExistingExplicitFontsRemainUnchanged() throws {
        let emptyHost = makeHostedEditor(text: "")
        let emptyEditor = try XCTUnwrap(emptyHost.state.syncBridge.textView)
        XCTAssertEqual(
            try XCTUnwrap(emptyEditor.font).pointSize,
            MacStructuralFormattingAdapter.defaultBodyFont.pointSize,
            accuracy: 0.0001
        )
        XCTAssertEqual(emptyHost.state.recorder.onTextChangedCount, 0)

        XCTAssertTrue(emptyHost.window.makeFirstResponder(emptyEditor))
        emptyEditor.insertText("Typed", replacementRange: NSRange(location: 0, length: 0))
        drainMainRunLoop()
        let typedFont = try XCTUnwrap(
            emptyEditor.attributedString().attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        XCTAssertEqual(
            typedFont.pointSize,
            MacStructuralFormattingAdapter.defaultBodyFont.pointSize,
            accuracy: 0.0001
        )

        let explicit = NSMutableAttributedString(string: "Stored")
        explicit.addAttribute(
            .font,
            value: NSFont.systemFont(ofSize: 17),
            range: NSRange(location: 0, length: explicit.length)
        )
        let existingHost = makeHostedEditor(text: "", attributedText: explicit)
        let existingEditor = try XCTUnwrap(existingHost.state.syncBridge.textView)
        let existingFont = try XCTUnwrap(
            existingEditor.attributedString().attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        XCTAssertEqual(existingFont.pointSize, 17, accuracy: 0.0001)
        XCTAssertTrue(existingHost.state.attributedText.isEqual(to: explicit))
        XCTAssertEqual(existingHost.state.recorder.onTextChangedCount, 0)
    }

    func testFocusFinalizationBuildsFirstPreviewFromFinalNativeSourceExactlyOnce() throws {
        let host = makeHostedEditor(text: "Draft")
        let editor = try XCTUnwrap(host.state.syncBridge.textView)
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let storageRecorder = PreviewTextStorageEditRecorder()
        preview.textStorage?.delegate = storageRecorder
        XCTAssertTrue(host.window.makeFirstResponder(editor))

        editor.setMarkedText(
            " finalized",
            selectedRange: NSRange(location: 10, length: 0),
            replacementRange: NSRange(location: editor.string.utf16.count, length: 0)
        )
        XCTAssertTrue(editor.hasMarkedText())
        let publicationCountBeforePreview = host.state.recorder.onTextChangedCount

        host.state.enterPreview()
        drainMainRunLoop()

        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertFalse(host.window.firstResponder === editor)
        XCTAssertEqual(preview.string, editor.string)
        XCTAssertEqual(host.state.recorder.parsedSources, [editor.string])
        XCTAssertEqual(storageRecorder.editTransactionCount, 1)
        XCTAssertGreaterThan(publicationCountBeforePreview, 0)
        XCTAssertGreaterThan(
            host.state.recorder.onTextChangedCount,
            publicationCountBeforePreview,
            "Finalizing marked text must publish the legitimate finalized editor state"
        )
    }

    func testLargeDocumentRetainedCacheAvoidsHiddenAndNoOpWork() throws {
        let block = """
        ## Section

        Paragraph with **strong**, *emphasis*, and `code`.

        1. First
        2. Second
           - Nested

        > Quote

        ```
        let value = 1
        ```

        """
        let largeSource = String(repeating: block, count: 180)
        XCTAssertGreaterThan(largeSource.count, 10_000)
        let host = makeHostedEditor(text: largeSource)
        let preview = try XCTUnwrap(previewTextView(in: host.container))
        let storageIdentity = ObjectIdentifier(try XCTUnwrap(preview.textStorage))
        XCTAssertEqual(host.state.recorder.parsedSources.count, 0)

        host.state.attributedText = NSAttributedString(string: largeSource + "\nHidden latest")
        drainMainRunLoop()
        XCTAssertEqual(host.state.recorder.parsedSources.count, 0)

        host.state.enterPreview()
        drainMainRunLoop()
        XCTAssertEqual(host.state.recorder.parsedSources.count, 1)
        let selection = NSRange(location: 100, length: 500)
        preview.setSelectedRange(selection)

        host.state.zoom = 1.2
        drainMainRunLoop()
        host.state.enterEdit()
        drainMainRunLoop()
        host.state.enterPreview()
        drainMainRunLoop()

        XCTAssertEqual(host.state.recorder.parsedSources.count, 1)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(preview.textStorage)), storageIdentity)
        XCTAssertEqual(preview.selectedRange(), selection)
    }

    // MARK: - Real AppKit Host & Resignation Tests (§6)

    func testHostedRepresentableTokenResignsOwnedEditorWithoutPublishing() throws {
        let host = makeHostedEditor(text: "Existing Note Content")
        let textView = try XCTUnwrap(host.state.syncBridge.textView)
        let originalIdentity = ObjectIdentifier(textView)

        XCTAssertTrue(host.window.makeFirstResponder(textView))
        XCTAssertTrue(host.window.firstResponder === textView)

        host.state.enterPreview()
        drainMainRunLoop()

        let installedTextView = try XCTUnwrap(host.state.syncBridge.textView)
        XCTAssertEqual(ObjectIdentifier(installedTextView), originalIdentity)
        XCTAssertFalse(host.window.firstResponder === textView)
        XCTAssertEqual(
            host.state.recorder.onTextChangedCount,
            0,
            "Focus-only updateNSView token handling MUST not invoke onTextChanged; production save scheduling is owned exclusively by that callback"
        )
    }

    func testHostedRepresentableTokenPreservesAnotherFirstResponder() throws {
        let host = makeHostedEditor(text: "Existing Note Content")
        let textView = try XCTUnwrap(host.state.syncBridge.textView)
        let otherResponder = NSTextField(frame: NSRect(x: 10, y: 10, width: 180, height: 24))
        host.container.addSubview(otherResponder)

        XCTAssertTrue(host.window.makeFirstResponder(otherResponder))
        let otherFirstResponder = try XCTUnwrap(host.window.firstResponder)
        XCTAssertFalse(otherFirstResponder === textView)

        host.state.enterPreview()
        drainMainRunLoop()

        XCTAssertTrue(host.window.firstResponder === otherFirstResponder)
        XCTAssertTrue(host.state.syncBridge.textView === textView)
        XCTAssertEqual(host.state.recorder.onTextChangedCount, 0)
    }

    func testHostedRepresentableReturningToEditDoesNotForceFocus() throws {
        let host = makeHostedEditor(text: "Existing Note Content")
        let textView = try XCTUnwrap(host.state.syncBridge.textView)
        XCTAssertTrue(host.window.makeFirstResponder(textView))

        host.state.enterPreview()
        drainMainRunLoop()
        XCTAssertFalse(host.window.firstResponder === textView)

        host.state.enterEdit()
        drainMainRunLoop()

        XCTAssertFalse(host.window.firstResponder === textView, "Returning to Edit MUST NOT force focus")
        XCTAssertTrue(host.state.syncBridge.textView === textView)
    }

    func testHostedRepresentableNativeUndoWorksAfterModeRoundTrip() throws {
        let host = makeHostedEditor(text: "")
        let textView = try XCTUnwrap(host.state.syncBridge.textView)
        XCTAssertTrue(host.window.makeFirstResponder(textView))

        textView.insertText("First edit", replacementRange: NSRange(location: 0, length: 0))
        drainMainRunLoop()
        XCTAssertEqual(textView.string, "First edit")
        XCTAssertTrue(textView.undoManager?.canUndo == true)

        host.state.enterPreview()
        drainMainRunLoop()
        host.state.enterEdit()
        drainMainRunLoop()

        XCTAssertTrue(host.state.syncBridge.textView === textView)
        XCTAssertFalse(host.window.firstResponder === textView)
        textView.undoManager?.undo()
        drainMainRunLoop()

        XCTAssertEqual(textView.string, "", "Native Undo MUST restore text after the hosted production mode round trip")
    }

    func testTwoHostedRepresentablesMaintainIndependentModeAndTokenState() throws {
        let first = makeHostedEditor(text: "First")
        let second = makeHostedEditor(text: "Second")
        let firstTextView = try XCTUnwrap(first.state.syncBridge.textView)
        let secondTextView = try XCTUnwrap(second.state.syncBridge.textView)
        let firstEditorScrollView = try XCTUnwrap(firstTextView.enclosingScrollView)
        let secondEditorScrollView = try XCTUnwrap(secondTextView.enclosingScrollView)

        XCTAssertTrue(first.window.makeFirstResponder(firstTextView))
        XCTAssertTrue(second.window.makeFirstResponder(secondTextView))

        first.state.zoom = 1.3
        first.state.enterPreview()
        drainMainRunLoop()

        XCTAssertEqual(first.state.mode, .preview)
        XCTAssertEqual(first.state.resignFocusToggleToken, 1)
        XCTAssertFalse(first.window.firstResponder === firstTextView)
        XCTAssertEqual(second.state.mode, .edit)
        XCTAssertEqual(second.state.resignFocusToggleToken, 0)
        XCTAssertTrue(second.window.firstResponder === secondTextView)
        XCTAssertEqual(firstEditorScrollView.magnification, 1.3, accuracy: 0.0001)
        XCTAssertEqual(secondEditorScrollView.magnification, 1.0, accuracy: 0.0001)
        XCTAssertEqual(first.state.zoom, 1.3, accuracy: 0.0001)
        XCTAssertEqual(second.state.zoom, 1.0, accuracy: 0.0001)
    }

    func testSameNoteReloadPreservesPreviewModeUsingProductionPolicy() {
        let sameID = UUID()
        let mode = MarkdownPreviewSelectionPolicy.modeAfterSelectionChange(
            currentMode: .preview,
            oldID: sameID,
            newID: sameID
        )
        XCTAssertEqual(mode, .preview, "Production selection policy MUST preserve Preview mode on same-note reloads")
    }

    func testDifferentNoteSelectionResetsToEditModeUsingProductionPolicy() {
        let oldID = UUID()
        let newID = UUID()
        let mode = MarkdownPreviewSelectionPolicy.modeAfterSelectionChange(
            currentMode: .preview,
            oldID: oldID,
            newID: newID
        )
        XCTAssertEqual(mode, .edit, "Production selection policy MUST reset to Edit mode when selected note changes")
    }

    func testSyncDrivenRemovalResetsToEditModeUsingProductionPolicy() {
        let oldID = UUID()
        let mode = MarkdownPreviewSelectionPolicy.modeAfterSelectionChange(
            currentMode: .preview,
            oldID: oldID,
            newID: nil
        )
        XCTAssertEqual(mode, .edit, "Production selection policy MUST reset to Edit mode when selected note is removed")
    }

    func testIndependentSceneStatesDoNotInterfere() {
        let modeSceneA = MarkdownPreviewSelectionPolicy.modeAfterSelectionChange(
            currentMode: .preview,
            oldID: UUID(),
            newID: UUID()
        )
        let sameID = UUID()
        let modeSceneB = MarkdownPreviewSelectionPolicy.modeAfterSelectionChange(
            currentMode: .preview,
            oldID: sameID,
            newID: sameID
        )

        XCTAssertEqual(modeSceneA, .edit)
        XCTAssertEqual(modeSceneB, .preview, "Independent scenes MUST calculate their selection policy states independently")
    }

    // MARK: - Interaction State Policy

    func testInteractionStateIsEditInteractiveInEditMode() {
        let state = MarkdownPreviewInteractionPolicy.state(
            requestedMode: .edit,
            committedMode: .edit,
            hasPendingFocusRequest: false
        )
        XCTAssertEqual(state, .editInteractive)
        XCTAssertFalse(state.isPreviewOrPending)
    }

    func testInteractionStateIsPendingWhenFocusRequestIsOutstanding() {
        let state = MarkdownPreviewInteractionPolicy.state(
            requestedMode: .preview,
            committedMode: .edit,
            hasPendingFocusRequest: true
        )
        XCTAssertEqual(state, .previewTransitionPending)
        XCTAssertTrue(state.isPreviewOrPending)
    }

    func testInteractionStateIsVisiblePreviewWhenCommitted() {
        let state = MarkdownPreviewInteractionPolicy.state(
            requestedMode: .preview,
            committedMode: .preview,
            hasPendingFocusRequest: false
        )
        XCTAssertEqual(state, .previewVisible)
        XCTAssertTrue(state.isPreviewOrPending)
    }

    // MARK: - Resignation Policy (AppKit focus behavior)

    func testResignationWithNoTextChangeMeansAcknowledgeWithoutPublication() {
        let disposition = MarkdownPreviewResignationPolicy.disposition(
            isPreviewResignation: true,
            boundPlainText: "Note text",
            nativePlainText: "Note text"
        )
        XCTAssertEqual(disposition, .acknowledgeWithoutPublication,
            "AppKit Preview resignation with no text change MUST NOT schedule save or trigger onTextChanged")
    }

    func testResignationWithIMEMutationPublishesFinalizedEditThenAcknowledges() {
        let disposition = MarkdownPreviewResignationPolicy.disposition(
            isPreviewResignation: true,
            boundPlainText: "Draft",
            nativePlainText: "Draft + finalized"
        )
        XCTAssertEqual(disposition, .publishFinalizedUserEditThenAcknowledge,
            "AppKit Preview resignation with IME-finalized text MUST publish exactly once before acknowledging")
    }

    func testOrdinaryFocusLossProducesOrdinaryEndEditing() {
        let disposition = MarkdownPreviewResignationPolicy.disposition(
            isPreviewResignation: false,
            boundPlainText: "any",
            nativePlainText: "any"
        )
        XCTAssertEqual(disposition, .ordinaryEndEditing,
            "Non-Preview focus loss MUST follow ordinary end-editing path")
    }

    // MARK: - Search Isolation During Preview (AppKit)

    func testSearchSuppressedInPendingPreviewState() {
        XCTAssertFalse(
            MarkdownPreviewSearchInteractionPolicy.isSearchPresented(
                state: .previewTransitionPending,
                isSearchActiveInState: true
            ),
            "Search MUST be suppressed while AppKit Preview transition is pending"
        )
    }

    func testSearchSuppressedInVisiblePreviewState() {
        XCTAssertFalse(
            MarkdownPreviewSearchInteractionPolicy.isSearchPresented(
                state: .previewVisible,
                isSearchActiveInState: true
            ),
            "Search MUST be suppressed while AppKit Preview is visible"
        )
    }

    func testSearchBodyHighlightNilInAnyPreviewState() {
        let highlight = MarkdownPreviewSearchInteractionPolicy.bodyHighlightRange(
            state: .previewVisible,
            highlightRange: NSRange(location: 0, length: 5)
        )
        XCTAssertNil(highlight,
            "Body search highlight MUST be nil when AppKit Preview is visible — must not scroll hidden editor")
    }

    func testTablePreviewRoundTripPreservesExactEditorSource() throws {
        let source = """
        | Name | Status |
        | --- | --- |
        | Alpha | Ready |
        | Beta | Pending |
        """
        let host = makeHostedEditor(text: source)
        let originalBinding = host.state.attributedText
        let editor = try XCTUnwrap(host.state.syncBridge.textView)

        host.state.enterPreview()
        drainMainRunLoop()

        let preview = try XCTUnwrap(previewTextView(in: host.container))
        XCTAssertTrue(preview.string.contains("Name"))
        XCTAssertTrue(preview.string.contains("Beta"))
        XCTAssertFalse(preview.string.contains("| --- |"))

        let nameRange = (preview.string as NSString).range(of: "Name")
        let nameStyle = try XCTUnwrap(
            preview.attributedString().attribute(
                .paragraphStyle,
                at: nameRange.location,
                effectiveRange: nil
            ) as? NSParagraphStyle
        )
        XCTAssertTrue(nameStyle.textBlocks.contains { $0 is NSTextTableBlock })

        host.state.enterEdit()
        drainMainRunLoop()

        XCTAssertEqual(editor.string, source)
        XCTAssertTrue(host.state.attributedText.isEqual(to: originalBinding))
        XCTAssertEqual(host.state.recorder.onTextChangedCount, 0)
    }

    private func makeHostedEditor(
        text: String,
        parseOperation: MarkdownPreviewParser.ParseOperation? = nil,
        attributedText: NSAttributedString? = nil
    ) -> (state: MacMarkdownPreviewHostState, window: NSWindow, container: NSView) {
        let state = MacMarkdownPreviewHostState(text: text, parseOperation: parseOperation)
        if let attributedText {
            state.attributedText = attributedText
        }
        let hostingView = NSHostingView(rootView: MacMarkdownPreviewHostedEditor(state: state))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 520))
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)

        let window = NSWindow(
            contentRect: container.bounds,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        hostingView.layoutSubtreeIfNeeded()
        drainMainRunLoop()

        XCTAssertNotNil(state.syncBridge.textView, "The production representable MUST install an NSTextView")
        XCTAssertNotNil(previewTextView(in: container), "The retained native Preview must be installed while inactive")
        return (state, window, container)
    }

    private func previewTextView(in root: NSView) -> NSTextView? {
        descendantTextViews(in: root).first {
            !$0.isEditable && $0.isSelectable && $0.isRichText
        }
    }

    private func descendantTextViews(in view: NSView) -> [NSTextView] {
        let current = (view as? NSTextView).map { [$0] } ?? []
        return current + view.subviews.flatMap(descendantTextViews(in:))
    }

    private func accessibilityIdentifiers(in root: Any) -> [String] {
        var visited: Set<ObjectIdentifier> = []
        var identifiers: [String] = []

        func visit(_ candidate: Any) {
            guard let object = candidate as? NSObject else { return }
            let identity = ObjectIdentifier(object)
            guard visited.insert(identity).inserted else { return }

            let identifierSelector = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: identifierSelector),
               let identifier = object.perform(identifierSelector)?.takeUnretainedValue() as? String,
               !identifier.isEmpty {
                identifiers.append(identifier)
            }

            let childrenSelector = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: childrenSelector),
               let children = object.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
                for child in children {
                    visit(child)
                }
            }

            // NSHostingView does not expose every hosted accessibility element from
            // an unattached test container's AX root, so traverse its native view
            // hierarchy as well as the synthesized accessibility hierarchy.
            if let view = object as? NSView {
                for subview in view.subviews {
                    visit(subview)
                }
            }
        }

        visit(root)
        return identifiers
    }

    private func drainMainRunLoop() {
        let expectation = expectation(description: "RunLoop drain")
        DispatchQueue.main.async {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)
    }
}
