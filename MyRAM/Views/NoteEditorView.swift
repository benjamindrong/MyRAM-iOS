// NoteEditorView.swift
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import VisionKit
import os

@MainActor
enum NativeUndoCompletionResume {
    static func perform(
        clearUnsafeState: () -> Void,
        resumePendingPresentation: () -> Void
    ) {
        clearUnsafeState()
        resumePendingPresentation()
    }
}

private enum NoteEditorAsyncCommitError: Error {
    case persistenceFailed
}

struct NoteEditorView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var vm: NotesViewModel
    let note: Note
    let onNewNote: (Note) -> Void
    var showsTopBar = true
    var toolbarBridge: NoteEditorToolbarBridge?
    var fileOperationBridge: NoteEditorFileOperationBridge?
    var syncController: MyRAMSyncController? = nil
    var syncConflicts: [SyncConflictVersion] = []
    var currentNoteSearchText: Binding<String>? = nil
    var currentNoteSearchFocusToken = 0
    var onOpenSyncConflicts: (() -> Void)?
    @StateObject private var formattingController = TextFormattingController()
    @StateObject private var editorSyncBridge = UIKitEditorSyncBridge()
    
    @State private var title: String = ""
    @State private var content: String = ""
    @State private var richTextContentData: Data?
    @State private var selectAllToggleToken = 0
    @State private var pinSelectionToggleToken = 0
    @State private var lookupSelectionToggleToken = 0
    @State private var activePinnedTextTransferID: UUID?
    @State private var restoreContentToggleToken = 0
    @State private var captureSelectionToggleToken = 0
    @State private var boldToggleToken = 0
    @State private var italicToggleToken = 0
    @State private var underlineToggleToken = 0
    @State private var strikethroughToggleToken = 0
    @State private var checklistToggleToken = 0
    @State private var pasteAndMatchFormattingToggleToken = 0
    @State private var increaseFontSizeToggleToken = 0
    @State private var decreaseFontSizeToggleToken = 0
    @State private var textColorToggleToken = 0
    @State private var pendingTextUIColor: UIColor?
    @State private var pendingTextColorUsesDefault = false
    @State private var selectedTextUIColor: UIColor?
    @State private var formattingState = EditorFormattingState()
    @State private var showingFormattingControls = false
    @State private var showingUndoRedoActions = false
    @State private var isKeyboardVisible = false
    @State private var keyboardFocusToggleToken = 0
    @State private var activeUndoManager: UndoManager?
    @State private var canUndo = false
    @State private var canRedo = false
    @State private var undoHistory: [NoteSnapshot] = []
    @State private var redoHistory: [NoteSnapshot] = []
    @State private var lastSnapshot = NoteSnapshot()
    @State private var isApplyingUndo = false
    @State private var selectedPickerItems: [PhotosPickerItem] = []
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var expandedAttachment: NotePhotoAttachment?
    @State private var areAttachmentsExpanded = false
    @State private var lookupRequest: LookupRequest?
    @State private var sharePayload: NoteSharePayload?
    @State private var exportErrorMessage: String?
    @State private var markdownExportErrorMessage: String?
    @State private var markdownExportDocument: MarkdownExportDocument?
    @State private var markdownExportFilename = "Untitled.md"
    @State private var showingMarkdownExporter = false
    @State private var showingNearbySync = false
    @State private var selectedSyncConflict: SyncConflictVersion?
    @State private var isLocalCurrentNoteSearchPresented = false
    @State private var localCurrentNoteSearchText = ""
    @State private var searchSession = EditorSearchSession()
    @State private var currentNoteSearchDebounceTask: Task<Void, Never>?
    @State private var currentNoteSearchFocusRequest = 0
    @State private var showingCreateFolderPrompt = false
    @State private var newFolderName = ""
    @State private var showingTitleEditor = false
    @State private var titleDraft = ""
    @State private var arePinnedThoughtsExpanded = false
    @State private var editingPinnedThoughtID: UUID?
    @State private var editingPinnedTextDraftText = ""
    @State private var activeReorderPayload: String?
    @State private var activeReorderOffset: CGSize = .zero
    @State private var pendingReorderInsertionIndex: Int?
    @State private var reorderItemFrames: [String: CGRect] = [:]
    @State private var keyboardToast: KeyboardToast?
    @State private var keyboardToastTask: Task<Void, Never>?
    @State private var pendingNoteCommitTask: Task<Void, Never>?
    @State private var hasPendingNoteCommit = false
    @State private var editorBufferOwner: EditorBufferOwner = .idle
    @State private var pendingRemoteTitlePublication: PendingRemoteTitlePublication?
    @State private var pendingRichTextContentEncoder: DeferredRichTextContentEncoder?
    @State private var structuralFormattingProjection: NoteStructuralFormattingProjection?
    @FocusState private var isCurrentNoteSearchFocused: Bool
    @FocusState private var focusedPinnedThoughtID: UUID?
    @AppStorage("editorChromeStyle") private var editorChromeStyleRaw = EditorChromeStyle.standard.rawValue
    @AppStorage("pinnedHighlightColor") private var pinnedHighlightColorRaw = PinnedHighlightColor.yellow.rawValue

    // MYR-195 Slice 2: Markdown Preview mode state.
    // Not persisted, not Codable, not added to Note.
    @State private var markdownEditorMode: MarkdownEditorMode = .edit
    @State private var requestedMarkdownEditorMode: MarkdownEditorMode = .edit
    @State private var pendingPreviewFocusRequest: MarkdownPreviewFocusRequest?

    private var interactionState: MarkdownPreviewInteractionState {
        MarkdownPreviewInteractionPolicy.state(
            requestedMode: requestedMarkdownEditorMode,
            committedMode: markdownEditorMode,
            hasPendingFocusRequest: pendingPreviewFocusRequest != nil
        )
    }
    @State private var resignEditorFocusToggleToken = 0
    
    var body: some View {
        NavigationStack {
            configuredEditorContent
        }
    }

    private var configuredEditorContent: some View {
        editorPresentationContent
            .confirmationDialog("Edit History", isPresented: $showingUndoRedoActions, titleVisibility: .visible) {
                Button("Undo") {
                    performUndo()
                }
                .disabled(!canPerformUndo)

                Button("Redo") {
                    performRedo()
                }
                .disabled(!canPerformRedo)
            }
            .alert("Unable to Export Note", isPresented: Binding(
                get: { exportErrorMessage != nil },
                set: { if !$0 { exportErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(exportErrorMessage ?? "An unknown export error occurred.")
            }
            .alert("New Folder", isPresented: $showingCreateFolderPrompt) {
                TextField("Folder Name", text: $newFolderName)
                Button("Cancel", role: .cancel) {
                    newFolderName = ""
                }
                Button("Create") {
                    vm.createFolder(named: newFolderName)
                    newFolderName = ""
                }
            } message: {
                Text("Enter a name for the new folder.")
            }
            .alert("Edit Title", isPresented: $showingTitleEditor) {
                TextField("Title", text: $titleDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    title = trimmed
                }
                .keyboardShortcut(.defaultAction)
            } message: {
                Text("Update the note title.")
            }
    }

    private var editorPresentationContent: some View {
        editorLifecycleContent
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $selectedPickerItems,
                matching: .images,
                preferredItemEncoding: .automatic
            )
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.image],
                allowsMultipleSelection: true
            ) { result in
                guard case let .success(urls) = result else { return }
                importImageFiles(from: urls)
            }
            .fileExporter(
                isPresented: $showingMarkdownExporter,
                document: markdownExportDocument,
                contentType: MarkdownFileClassifier.markdownContentType,
                defaultFilename: markdownExportFilename
            ) { result in
                if case .failure(let error) = result,
                   (error as? CocoaError)?.code != .userCancelled {
                    markdownExportErrorMessage = "The Markdown file could not be written."
                }
                markdownExportDocument = nil
            }
            .sheet(item: $lookupRequest) { request in
                ReferenceLookupView(term: request.term)
            }
            .sheet(item: $sharePayload) { payload in
                ActivityShareSheet(activityItems: payload.urls)
            }
            .sheet(isPresented: $showingNearbySync) {
                nearbySyncSheet
            }
            .sheet(item: $selectedSyncConflict) { conflict in
                syncConflictSheet(for: conflict)
            }
            .alert("Unable to Export Markdown", isPresented: Binding(
                get: { markdownExportErrorMessage != nil },
                set: { if !$0 { markdownExportErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(markdownExportErrorMessage ?? "An unknown Markdown export error occurred.")
            }
    }

    private var editorLifecycleContent: some View {
        editorChromeContent
            .onAppear {
                vm.registerActiveEditor(noteID: note.id)
                initializeEditor()
                fileOperationBridge?.register(noteID: note.id) {
                    await flushPendingNoteEditForFileOperation()
                }
            }
            .onChange(of: title) { _, newTitle in
                handleObservedTitleChange(newTitle)
            }
            .onChange(of: currentNoteSearchQuery) {
                scheduleCurrentNoteSearchUpdate()
            }
            .onChange(of: content) {
                scheduleCurrentNoteSearchUpdate()
            }
            .onChange(of: sortedPinnedTextSearchSignature) {
                scheduleCurrentNoteSearchUpdate()
            }
            .onChange(of: currentNoteSearchFocusToken) {
                presentCurrentNoteSearch(focusesField: false)
            }
            .onChange(of: searchSession) { oldSession, newSession in
                guard oldSession.selectedMatchID != newSession.selectedMatchID else { return }
                handleSelectedCurrentNoteMatchChanged()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active {
                    commitActivePinnedThoughtEdit()
                    _ = transferPendingNoteEditToLifecycleOwner()
                    dismissCurrentNoteSearchKeyboard()
                } else {
                    vm.retryAllEditorLifecyclePersistence()
                }
            }
            .onDisappear {
                activePinnedTextTransferID = nil
                pendingPreviewFocusRequest = nil
                requestedMarkdownEditorMode = .edit
                markdownEditorMode = .edit
                clearCurrentNoteSearch()
                commitActivePinnedThoughtEdit()
                let lifecycleOwnershipAccepted = transferPendingNoteEditToLifecycleOwner()
                if lifecycleOwnershipAccepted {
                    fileOperationBridge?.unregister(noteID: note.id)
                    vm.unregisterActiveEditor(noteID: note.id)
                }
            }
            .onChange(of: note.id) { _, newID in
                activePinnedTextTransferID = nil
                pendingPreviewFocusRequest = nil
                requestedMarkdownEditorMode = .edit
                markdownEditorMode = .edit
            }
            .onChange(of: focusedPinnedThoughtID) { oldValue, newValue in
                guard oldValue != newValue else { return }
                if let oldValue {
                    commitPinnedThoughtEdit(withID: oldValue)
                }
            }
            .onChange(of: vm.activeEditorSyncUpdate) { _, update in
                handleActiveEditorSyncUpdate(update)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                isKeyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                isKeyboardVisible = false
            }
            .onChange(of: selectedPickerItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                Task {
                    await importSelectedPickerItems(newItems)
                    selectedPickerItems = []
                }
            }
    }

    private var editorChromeContent: some View {
        editorContent
            .padding()
            .background(editorChromeStyle.editorBackgroundColor.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .overlay(alignment: .top) {
                syncStatusOverlay
            }
            .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var syncStatusOverlay: some View {
        if let syncController {
            SyncStatusIndicator(syncController: syncController, accessibilityID: "editor-sync-status-indicator") {
                openNearbySync(onFallback: onOpenSyncConflicts)
            }
            .padding(.top, showsTopBar ? 58 : 14)
            .frame(maxWidth: 180)
        }
    }

    private func initializeEditor() {
        pendingPreviewFocusRequest = nil
        requestedMarkdownEditorMode = .edit
        markdownEditorMode = .edit

        title = note.title
        content = note.content
        structuralFormattingProjection =
            vm.editorStructuralFormattingProjection(for: note)
        richTextContentData = vm.editorRichTextContentData(for: note)
        lastSnapshot = currentNoteSnapshot()
        vm.recordNoteOpened(note)
        arePinnedThoughtsExpanded = vm.isPinnedThoughtsSectionExpanded(for: note)
        configureToolbarBridge()
    }

    @ViewBuilder
    private var nearbySyncSheet: some View {
        NavigationStack {
            if let syncController {
                NearbySyncView(
                    syncController: syncController,
                    notesViewModel: vm,
                    style: editorChromeStyle,
                    resetAvailability: .available,
                    prepareEditorState: {
                        commitActivePinnedThoughtEdit()
                        guard await commitPendingNoteEdit() else {
                            throw NoteEditorAsyncCommitError.persistenceFailed
                        }
                    }
                )
                .navigationTitle("Nearby Sync")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        NativeEditorButton(identifier: "editor-sync-done", title: "Done") {
                            showingNearbySync = false
                        } label: { Text("Done") }
                        .accessibilityIdentifier("editor-sync-done")
                    }
                }
            }
        }
    }

    private func syncConflictSheet(for conflict: SyncConflictVersion) -> some View {
        SyncConflictDetailView(
            conflict: conflict,
            localText: vm.localText(forSyncConflict: conflict),
            isResolving: vm.isResolvingSyncConflict,
            onClose: {
                selectedSyncConflict = nil
            },
            onCopy: {
                copySyncConflict(conflict)
            },
            onRestore: {
                vm.restoreSyncConflict(conflict) { succeeded in
                    if succeeded { selectedSyncConflict = nil }
                }
            },
            onReview: {
                vm.markSyncConflictReviewed(conflict) { succeeded in
                    if succeeded { selectedSyncConflict = nil }
                }
            },
            onSaveMerged: { mergedText in
                vm.saveMergedSyncConflict(conflict, mergedText: mergedText) { succeeded in
                    if succeeded { selectedSyncConflict = nil }
                }
            }
        )
        .syncConflictPresentationSizing()
        .alert("Unable to Resolve Version", isPresented: Binding(
            get: { vm.syncConflictResolutionFailureCode != nil },
            set: { if !$0 { vm.clearSyncConflictResolutionFailure() } }
        )) {
            Button("OK", role: .cancel) { vm.clearSyncConflictResolutionFailure() }
        } message: {
            Text("The conflict remains preserved. Recovery could not complete: \(vm.syncConflictResolutionFailureCode ?? "resolutionFailed").")
        }
    }

    private var editorContent: some View {
        ZStack {
            editorMainColumn

            if let expandedAttachment {
                ExpandedPhotoView(attachment: expandedAttachment) {
                    self.expandedAttachment = nil
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .zIndex(10)
            }
        }
    }

    private var editorMainColumn: some View {
        VStack(spacing: 12) {
            if showsTopBar {
                editorTopBar
            }

            if isCurrentNoteSearchPresented {
                currentNoteSearchControls
            }

            VStack(spacing: 8) {
                editorSurface
                editorControlStrip
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            attachmentStrip
        }
    }

    private var editorSurface: some View {
        VStack(spacing: 12) {
            if !showsTitleInTopBar {
                editorTitleHeader
            }

            syncConflictNotice
            pinnedThoughtsSection

            // MYR-195 Slice 2: mode picker above the body surface.
            Picker("Editor Mode", selection: modeSelection) {
                Text("Edit").tag(MarkdownEditorMode.edit)
                    .accessibilityIdentifier("markdown-edit-mode")
                Text("Preview").tag(MarkdownEditorMode.preview)
                    .accessibilityIdentifier("markdown-preview-mode")
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("markdown-mode-picker")

            editorBodySurface
        }
        .padding(.top, editorChromeStyle.isChromeAccent ? 6 : 0)
        .padding(.horizontal, editorChromeStyle.isChromeAccent ? 6 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(ChromeEditorTrim(style: editorChromeStyle))
    }

    /// ZStack body: keeps the native UITextView alive across mode switches so its undo manager
    /// and selection are preserved. The hidden editor is invisible and non-interactive but stays
    /// in the hierarchy, allowing updateUIView to keep its state current (§9.5).
    private var editorBodySurface: some View {
        ZStack {
            editorTextView
                .accessibilityIdentifier("note-editor-body")
                .opacity(markdownEditorMode == .edit ? 1 : 0)
                .allowsHitTesting(markdownEditorMode == .edit)
                .accessibilityHidden(markdownEditorMode != .edit)

            if markdownEditorMode == .preview {
                MarkdownPreviewView(source: content)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Mode transition helpers

    private func enterMarkdownPreview() {
        isCurrentNoteSearchFocused = false
        let request = MarkdownPreviewFocusRequest(id: UUID())
        pendingPreviewFocusRequest = request
        requestedMarkdownEditorMode = .preview
        resignEditorFocusToggleToken &+= 1
    }

    private func enterMarkdownEdit() {
        pendingPreviewFocusRequest = nil
        requestedMarkdownEditorMode = .edit
        markdownEditorMode = .edit
    }

    private func handlePreviewFocusResignationAcknowledged(requestID: UUID) {
        guard pendingPreviewFocusRequest?.id == requestID, requestedMarkdownEditorMode == .preview else { return }
        markdownEditorMode = .preview
        pendingPreviewFocusRequest = nil
    }

    private var modeSelection: Binding<MarkdownEditorMode> {
        Binding(
            get: { requestedMarkdownEditorMode },
            set: { requested in
                if requested == .preview {
                    enterMarkdownPreview()
                } else {
                    enterMarkdownEdit()
                }
            }
        )
    }

    private var editorTextView: some View {
        SelectableTextView(
            text: $content,
            richTextContentData: $richTextContentData,
            structuralFormattingProjection: $structuralFormattingProjection,
            syncBridge: editorSyncBridge,
            markdownEditorMode: markdownEditorMode,
            pendingPreviewFocusRequest: pendingPreviewFocusRequest,
            onFocusResignationAcknowledged: handlePreviewFocusResignationAcknowledged,
            keyboardFocusToggleToken: keyboardFocusToggleToken,
            captureSelectionToggleToken: captureSelectionToggleToken,
            selectAllToggleToken: selectAllToggleToken,
            pinSelectionToggleToken: pinSelectionToggleToken,
            lookupSelectionToggleToken: lookupSelectionToggleToken,
            restoreContentToggleToken: restoreContentToggleToken,
            boldToggleToken: boldToggleToken,
            italicToggleToken: italicToggleToken,
            underlineToggleToken: underlineToggleToken,
            strikethroughToggleToken: strikethroughToggleToken,
            checklistToggleToken: checklistToggleToken,
            pasteAndMatchFormattingToggleToken: pasteAndMatchFormattingToggleToken,
            increaseFontSizeToggleToken: increaseFontSizeToggleToken,
            decreaseFontSizeToggleToken: decreaseFontSizeToggleToken,
            textColorToggleToken: textColorToggleToken,
            pendingTextUIColor: pendingTextUIColor,
            pendingTextColorUsesDefault: pendingTextColorUsesDefault,
            searchHighlightRange: selectedBodySearchRange,
            formattingController: formattingController,
            backgroundColor: editorChromeStyle.editorSurfaceUIColor,
            textColor: editorChromeStyle.editorTextUIColor,
            tintColor: editorChromeStyle.editorTintUIColor,
            onContentChanged: handleContentChanged,
            onRemoteAttributedTextPublished: publishRemoteAttributedText,
            onMarkedTextEnded: vm.resumePendingConvergencePresentationIfNeeded,
            onUndoManagerChanged: updateActiveUndoManager,
            onFormattingStateChanged: handleFormattingStateChanged,
            onEditingFocusChanged: handleEditorFocusChanged,
            onEditorScrolled: dismissCurrentNoteSearchKeyboard,
            onPinSelection: pinSelectedText,
            onLookupSelection: presentLookup
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentNoteSearchControls: some View {
        HStack(spacing: 8) {
            if !usesExternalCurrentNoteSearch {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                TextField("Search Note", text: currentNoteSearchBinding)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .submitLabel(.search)
                    .focused($isCurrentNoteSearchFocused)
                    .onSubmit {
                        dismissCurrentNoteSearchKeyboard()
                        selectFirstCurrentNoteMatchIfNeeded()
                    }
                    .accessibilityIdentifier("current-note-search-field")
            }

            Text(currentNoteSearchSummary)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(minWidth: 56, alignment: .trailing)
                .accessibilityIdentifier("current-note-search-count")

            Button {
                selectPreviousCurrentNoteMatch()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(searchSession.matches.isEmpty)
            .accessibilityLabel("Previous match")
            .accessibilityIdentifier("current-note-search-previous")

            Button {
                selectNextCurrentNoteMatch()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(searchSession.matches.isEmpty)
            .accessibilityLabel("Next match")
            .accessibilityIdentifier("current-note-search-next")

            Button {
                clearCurrentNoteSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close search")
            .accessibilityIdentifier("current-note-search-close")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(editorChromeStyle.toolbarFillColor)
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(editorChromeStyle.toolbarStrokeColor, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onChange(of: currentNoteSearchFocusRequest) {
            guard interactionState == .editInteractive else { return }
            guard !usesExternalCurrentNoteSearch else { return }
            isCurrentNoteSearchFocused = true
        }
        .padding(.horizontal, showsTopBar ? 0 : 12)
    }

    private var currentNoteSearchBinding: Binding<String> {
        Binding(
            get: { currentNoteSearchQuery },
            set: { setCurrentNoteSearchQuery($0) }
        )
    }

    private var usesExternalCurrentNoteSearch: Bool {
        currentNoteSearchText != nil
    }

    private var isCurrentNoteSearchPresented: Bool {
        let isPresentedInState = usesExternalCurrentNoteSearch
            ? !currentNoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            : isLocalCurrentNoteSearchPresented
        return MarkdownPreviewSearchInteractionPolicy.isSearchPresented(
            state: interactionState,
            isSearchActiveInState: isPresentedInState
        )
    }

    private var currentNoteSearchQuery: String {
        currentNoteSearchText?.wrappedValue ?? localCurrentNoteSearchText
    }

    private var selectedCurrentNoteMatch: NoteSearchMatch? {
        guard interactionState == .editInteractive else { return nil }
        return searchSession.selectedMatch
    }

    private var selectedBodySearchRange: NSRange? {
        MarkdownPreviewSearchInteractionPolicy.bodyHighlightRange(
            state: interactionState,
            highlightRange: searchSession.selectedBodyHighlightRange(textLength: content.utf16.count)
        )
    }

    private var selectedPinnedTextSearchID: UUID? {
        searchSession.selectedPinnedTextID
    }

    private var sortedPinnedTextSearchSignature: [String] {
        sortedPinnedThoughts.map { "\($0.id.uuidString):\($0.text)" }
    }

    private var currentNoteSearchSummary: String {
        searchSession.summaryText
    }

    @ViewBuilder
    private var syncConflictNotice: some View {
        if !syncConflicts.isEmpty, let onOpenSyncConflicts {
            SyncConflictNotice(
                conflictCount: syncConflicts.count,
                onOpen: {
                    if let firstConflict = syncConflicts.first {
                        selectedSyncConflict = vm.syncConflictForCurrentReview(firstConflict)
                    } else {
                        onOpenSyncConflicts()
                    }
                }
            )
        }
    }

    private var editorControlStrip: some View {
        // MYR-195 Slice 2: hide body-editing controls while Preview is active.
        // showingFormattingControls is not mutated; state is preserved for Edit return.
        if markdownEditorMode == .preview {
            return AnyView(EmptyView())
        }
        return AnyView(
            VStack(spacing: 8) {
                if showingFormattingControls {
                    NativeEditorPanel(identifier: "keyboard-control-overflow-panel") { overflowFormattingControls }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if let keyboardToast {
                    Text(keyboardToast.message)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                NativeEditorPanel(identifier: "keyboard-control-bar") { collapsedEditorControls }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        )
    }

    private var sortedAttachments: [NotePhotoAttachment] {
        note.photoAttachments.sorted { $0.createdAt < $1.createdAt }
    }

    @ViewBuilder
    private var attachmentStrip: some View {
        if !sortedAttachments.isEmpty {
            NativeEditorPanel(identifier: "note-attachments") {
                AttachmentStrip(
                    attachments: sortedAttachments,
                    isExpanded: $areAttachmentsExpanded,
                    backgroundColor: editorChromeStyle.editorSurfaceColor,
                    onOpen: { attachment in
                        expandedAttachment = attachment
                    },
                    onDelete: { attachment in
                        vm.removePhotoAttachment(attachment, from: note)
                    }
                )
            }
        }
    }

    private var sortedPinnedThoughts: [PinnedThought] {
        vm.sortedPinnedThoughts(for: note)
    }

    private var canPerformUndo: Bool {
        canUndo || vm.hasUndoableAction
    }

    private var canPerformRedo: Bool {
        canRedo
    }

    @ViewBuilder
    private var pinnedThoughtsSection: some View {
        if sortedPinnedThoughts.isEmpty {
            HStack {
                Spacer()
                Button {
                    addPinnedThoughtFromSection()
                } label: {
                    Text("Pinned (0)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(pinnedHighlightText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .modifier(ChromePinnedBadge(style: editorChromeStyle, pinnedColor: pinnedHighlightColor))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pinned-thoughts-add")
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            arePinnedThoughtsExpanded.toggle()
                            vm.setPinnedThoughtsSectionExpanded(arePinnedThoughtsExpanded, for: note)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: arePinnedThoughtsExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold))
                            Text("Pinned")
                                .font(.subheadline.weight(.semibold))
                            Text("\(sortedPinnedThoughts.count)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .modifier(ChromeCountBadge(style: editorChromeStyle))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                    .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 8))
                    .accessibilityValue(arePinnedThoughtsExpanded ? "expanded" : "collapsed")
                    .accessibilityIdentifier("pinned-thoughts-toggle")

                    Spacer()

                    Button("Add") {
                        addPinnedThoughtFromSection()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 8))
                    .accessibilityIdentifier("pinned-thoughts-add")
                }

                if arePinnedThoughtsExpanded {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(sortedPinnedThoughts.enumerated()), id: \.element.id) { index, thought in
                                    if shouldShowReorderIndicator(at: index) {
                                        ReorderInsertionIndicator()
                                    }
                                    pinnedThoughtRow(thought, index: index, count: sortedPinnedThoughts.count)
                                        .id(thought.id)
                                }
                                if shouldShowReorderIndicator(at: sortedPinnedThoughts.count) {
                                    ReorderInsertionIndicator()
                                }
                            }
                        }
                        .scrollIndicators(.visible)
                        .frame(maxHeight: 180)
                        .onChange(of: selectedPinnedTextSearchID) { _, pinnedTextID in
                            guard let pinnedTextID else { return }
                            withAnimation(.easeInOut(duration: 0.18)) {
                                proxy.scrollTo(pinnedTextID, anchor: .center)
                            }
                        }
                        .onAppear {
                            guard let selectedPinnedTextSearchID else { return }
                            proxy.scrollTo(selectedPinnedTextSearchID, anchor: .center)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(sortedPinnedThoughts.prefix(1), id: \.id) { thought in
                            Text(thought.text.isEmpty ? "Pinned" : thought.text)
                                .font(.body)
                                .foregroundStyle(pinnedHighlightText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(ChromePinnedSurface(style: editorChromeStyle, pinnedColor: pinnedHighlightColor))
                }
            }
            .padding(10)
            .modifier(ChromePinnedPanel(style: editorChromeStyle))
            // Contain, rather than relabel, the controls and rows inside the
            // section so each keeps its own identifier.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("pinned-thoughts-section")
            .onPreferenceChange(ReorderItemFramePreferenceKey.self) { frames in
                reorderItemFrames = frames
            }
        }
    }

    private func pinnedThoughtRow(_ thought: PinnedThought, index: Int, count: Int) -> some View {
        let isSelectedSearchMatch = selectedPinnedTextSearchID == thought.id
        return HStack(alignment: .top, spacing: 8) {
            ReorderDragHandle(
                payload: thought.id.uuidString,
                activePayload: $activeReorderPayload,
                accessibilityIdentifier: "pinned-thought-drag-handle",
                onChanged: { location, translation in
                    activeReorderOffset = translation
                    if let insertionIndex = reorderInsertionIndex(for: location) {
                        pendingReorderInsertionIndex = insertionIndex
                    }
                },
                onEnded: {
                    commitPendingPinnedThoughtMove()
                    activeReorderPayload = nil
                    activeReorderOffset = .zero
                    pendingReorderInsertionIndex = nil
                }
            )

            if editingPinnedThoughtID == thought.id {
                TextField("Pinned", text: $editingPinnedTextDraftText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(pinnedHighlightText)
                .tint(pinnedHighlightText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focused($focusedPinnedThoughtID, equals: thought.id)
                .onSubmit {
                    commitPinnedThoughtEdit(thought)
                }
                .onAppear {
                    focusedPinnedThoughtID = thought.id
                }
                .accessibilityIdentifier("pinned-thought-text")
            } else {
                Text(thought.text.isEmpty ? "Pinned" : thought.text)
                    .font(.subheadline)
                    .foregroundStyle(thought.text.isEmpty ? pinnedHighlightPlaceholderText : pinnedHighlightText)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("pinned-thought-row")

                Image(systemName: "pencil")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                    .accessibilityIdentifier("pinned-thought-edit-hint")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .modifier(ChromePinnedSurface(style: editorChromeStyle, pinnedColor: pinnedHighlightColor))
        .overlay {
            if isSelectedSearchMatch {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            beginPinnedThoughtEditing(thought)
        }
        .contextMenu {
            Button("Unpin") {
                unpinThoughtToBody(thought)
            }
            .disabled(!SyncPinnedTextTransferTransportCapability.isEnabled || activePinnedTextTransferID != nil || hasActivePinnedThoughtEdit)

            Button("Delete", role: .destructive) {
                deletePinnedParagraph(thought)
            }
        }
        .reorderItemFrame(payload: thought.id.uuidString)
        .offset(activeReorderPayload == thought.id.uuidString ? activeReorderOffset : .zero)
        .zIndex(activeReorderPayload == thought.id.uuidString ? 1 : 0)
        .accessibilityElement(children: .contain)
    }

    private func reorderInsertionIndex(for location: CGPoint) -> Int? {
        let orderedThoughts = sortedPinnedThoughts
        guard !orderedThoughts.isEmpty,
              let activeReorderPayload,
              orderedThoughts.contains(where: { $0.id.uuidString == activeReorderPayload }) else { return nil }

        for (index, thought) in orderedThoughts.enumerated() {
            let payload = thought.id.uuidString
            guard payload != activeReorderPayload,
                  let frame = reorderItemFrames[payload] else { continue }
            if location.y <= frame.midY {
                return index
            }
        }

        return orderedThoughts.count
    }

    private func shouldShowReorderIndicator(at insertionIndex: Int) -> Bool {
        guard let activeReorderPayload,
              let pendingReorderInsertionIndex,
              let currentIndex = sortedPinnedThoughts.firstIndex(where: { $0.id.uuidString == activeReorderPayload }) else {
            return false
        }

        return pendingReorderInsertionIndex == insertionIndex
            && insertionIndex != currentIndex
            && insertionIndex != currentIndex + 1
    }

    private func commitPendingPinnedThoughtMove() {
        guard let activeReorderPayload,
              let pendingReorderInsertionIndex,
              shouldShowReorderIndicator(at: pendingReorderInsertionIndex),
              let draggedID = UUID(uuidString: activeReorderPayload),
              let draggedThought = note.pinnedThoughts.first(where: { $0.id == draggedID }) else {
            return
        }

        vm.movePinnedThought(draggedThought, toIndex: pendingReorderInsertionIndex)
    }

    private func beginPinnedThoughtEditing(_ thought: PinnedThought) {
        if let editingPinnedThoughtID, editingPinnedThoughtID != thought.id {
            commitPinnedThoughtEdit(withID: editingPinnedThoughtID)
        }
        editingPinnedTextDraftText = thought.text
        editingPinnedThoughtID = thought.id
        focusedPinnedThoughtID = thought.id
    }

    private func commitActivePinnedThoughtEdit() {
        guard let editingPinnedThoughtID else { return }
        commitPinnedThoughtEdit(withID: editingPinnedThoughtID)
    }

    private var hasActivePinnedThoughtEdit: Bool {
        editingPinnedThoughtID != nil
    }

    private func commitPinnedThoughtEdit(_ thought: PinnedThought) {
        commitPinnedThoughtEdit(withID: thought.id)
    }

    private func commitPinnedThoughtEdit(withID thoughtID: UUID) {
        guard editingPinnedThoughtID == thoughtID else { return }
        let draft = editingPinnedTextDraftText
        guard let thought = note.pinnedThoughts.first(where: { $0.id == thoughtID }) else {
            editingPinnedThoughtID = nil
            editingPinnedTextDraftText = ""
            if focusedPinnedThoughtID == thoughtID {
                focusedPinnedThoughtID = nil
            }
            vm.resumePendingConvergencePresentationIfNeeded()
            return
        }

        vm.updatePinnedThought(thought, text: draft)
        editingPinnedThoughtID = nil
        editingPinnedTextDraftText = ""
        if focusedPinnedThoughtID == thoughtID {
            focusedPinnedThoughtID = nil
        }
        vm.resumePendingConvergencePresentationIfNeeded()
    }

    private func pinSelectedText(_ view: UITextView, _ selection: NSRange, _ body: NSAttributedString) {
        // This callback can originate inside updateUIView. The immutable
        // selection is captured before scheduling; no view state or text is
        // changed until the checked transaction commits.
        Task { @MainActor in
            guard let candidate = ChecklistItemEditor.pinCandidate(in: body.string as NSString, selection: selection) else {
                showKeyboardToast(KeyboardToast(message: "Select text to pin"))
                return
            }
            await performPinnedTextTransfer(view: view, body: body,
                request: .pinSelection(range: candidate.sourceRange, expectedText: candidate.text),
                selection: selection, caret: candidate.sourceRange.location)
        }
    }

    private func performPinnedTextTransfer(view: UITextView, body: NSAttributedString,
                                           request: MacLegacyOutboundOwner.TransferRequest,
                                           selection: NSRange?, caret: Int?) async {
        guard SyncPinnedTextTransferTransportCapability.isEnabled,
              activePinnedTextTransferID == nil, !hasActivePinnedThoughtEdit,
              !interactionState.isPreviewOrPending else { return }
        let requestID = UUID()
        activePinnedTextTransferID = requestID
        defer { if activePinnedTextTransferID == requestID { activePinnedTextTransferID = nil } }
        let capturedTitle = title
        let capturedProjection = structuralFormattingProjection
        func stillOwnsEditor() -> Bool {
            activePinnedTextTransferID == requestID && scenePhase == .active &&
                vm.currentNote?.id == note.id && !interactionState.isPreviewOrPending &&
                !hasActivePinnedThoughtEdit && !isApplyingUndo && !editorSyncBridge.hasMarkedText &&
                editorSyncBridge.textView === view && title == capturedTitle &&
                structuralFormattingProjection == capturedProjection &&
                NoteSequenceStateExactText.matches(content, body.string) &&
                view.attributedText.isEqual(to: body) &&
                (selection == nil || view.selectedRange == selection)
        }
        do {
            guard stillOwnsEditor(), await commitPendingNoteEdit(), stillOwnsEditor(),
                  !hasPendingNoteCommit, editorBufferOwner == .idle else {
                throw NoteEditorAsyncCommitError.persistenceFailed
            }
            _ = try await vm.commitPinnedTextTransfer(noteID: note.id, expectedBody: body.string,
                request: request, validateEditor: {
                    stillOwnsEditor() && !hasPendingNoteCommit && editorBufferOwner == .idle
                }, didCommit: { committed in
                    editorBufferOwner = .applyingRemoteSync
                    cancelPendingNoteCommit()
                    content = committed.content
                    pendingRichTextContentEncoder = nil
                    structuralFormattingProjection = vm.editorStructuralFormattingProjection(for: committed)
                    richTextContentData = committed.richTextContentData
                    let baseFont = view.font ?? EditorTypography.defaultTextFont
                    let rendered = structuralFormattingProjection.map {
                        EditorStructuralFormattingAdapter.render(projection: $0, baseBodyFont: baseFont,
                            traitCollection: view.traitCollection)
                    } ?? RichTextContentCodec.decode(richTextData: richTextContentData,
                        plainText: content, baseFont: baseFont)
                    let display = RichTextContentCodec.normalizedForDisplay(rendered,
                        traitCollection: view.traitCollection, defaultTextColor: editorChromeStyle.editorTextUIColor)
                    editorSyncBridge.publishCommittedTransfer(display, caret: caret ?? display.length)
                    restoreContentToggleToken += 1
                    clearTransferUndoHistory()
                    lastSnapshot = currentNoteSnapshot()
                    if case .pinSelection = request {
                        arePinnedThoughtsExpanded = true
                        vm.setPinnedThoughtsSectionExpanded(true, for: committed)
                    }
                    editorBufferOwner = .idle
                })
        } catch {
            showKeyboardToast(KeyboardToast(message: "Pinned text could not be moved. Your text was kept."))
        }
    }

    private func addPinnedThoughtFromSection() {
        commitActivePinnedThoughtEdit()
        arePinnedThoughtsExpanded = true
        vm.setPinnedThoughtsSectionExpanded(true, for: note)
        guard let pinnedThought = vm.addPinnedThought(to: note) else { return }
        beginPinnedThoughtEditing(pinnedThought)
    }

    private func configureToolbarBridge() {
        toolbarBridge?.title = title.isEmpty ? "Untitled" : title
        toolbarBridge?.canUndo = canPerformUndo
        toolbarBridge?.canRedo = canPerformRedo
        toolbarBridge?.editTitle = {
            titleDraft = title
            showingTitleEditor = true
        }
        toolbarBridge?.undo = { performUndo() }
        toolbarBridge?.redo = { performRedo() }
        toolbarBridge?.newNote = {
            commitActivePinnedThoughtEdit()
            Task { @MainActor in
                guard await commitPendingNoteEdit() else { return }
                if let newNote = vm.createNewNote() {
                    onNewNote(newNote)
                }
            }
        }
        toolbarBridge?.newFolder = {
            newFolderName = ""
            showingCreateFolderPrompt = true
        }
        toolbarBridge?.exportNote = {
            commitActivePinnedThoughtEdit()
            Task { @MainActor in
                guard await commitPendingNoteEdit() else { return }
                exportCurrentNote()
            }
        }
        toolbarBridge?.exportMarkdown = {
            prepareMarkdownExport()
        }
        toolbarBridge?.importFromPhotoLibrary = { showingPhotoPicker = true }
        toolbarBridge?.importImageFile = { showingFileImporter = true }
        toolbarBridge?.deleteNote = {
            vm.deleteNote(note)
            dismiss()
        }
    }

    private func presentCurrentNoteSearch(focusesField: Bool = true) {
        guard interactionState == .editInteractive else { return }
        isLocalCurrentNoteSearchPresented = true
        scheduleCurrentNoteSearchUpdate()
        selectFirstCurrentNoteMatchIfNeeded()
        if focusesField {
            isCurrentNoteSearchFocused = true
            if !usesExternalCurrentNoteSearch {
                currentNoteSearchFocusRequest += 1
            }
        }
    }

    private func clearCurrentNoteSearch() {
        currentNoteSearchDebounceTask?.cancel()
        isLocalCurrentNoteSearchPresented = false
        dismissCurrentNoteSearchKeyboard()
        if let currentNoteSearchText {
            currentNoteSearchText.wrappedValue = ""
        } else {
            localCurrentNoteSearchText = ""
        }
        searchSession = searchSession.cleared()
    }

    private func dismissCurrentNoteSearchKeyboard() {
        isCurrentNoteSearchFocused = false
    }

    private func setCurrentNoteSearchQuery(_ query: String) {
        if let currentNoteSearchText {
            currentNoteSearchText.wrappedValue = query
        } else {
            localCurrentNoteSearchText = query
            isLocalCurrentNoteSearchPresented = true
        }
    }

    private func scheduleCurrentNoteSearchUpdate() {
        currentNoteSearchDebounceTask?.cancel()
        let query = currentNoteSearchQuery
        let bodyText = content
        let pinnedTexts = sortedPinnedThoughts.map { NoteSearchPinnedText(id: $0.id, text: $0.text) }
        currentNoteSearchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                searchSession = searchSession.rebuilt(
                    bodyText: bodyText,
                    pinnedTexts: pinnedTexts,
                    query: query
                )
            }
        }
    }

    private func selectFirstCurrentNoteMatchIfNeeded() {
        searchSession = searchSession.selectingFirstIfNeeded()
    }

    private func dismissCurrentNoteSearch() {
        if usesExternalCurrentNoteSearch {
            currentNoteSearchText?.wrappedValue = ""
        } else {
            localCurrentNoteSearchText = ""
            isLocalCurrentNoteSearchPresented = false
        }
        isCurrentNoteSearchFocused = false
    }

    private func selectPreviousCurrentNoteMatch() {
        guard interactionState == .editInteractive else { return }
        searchSession = searchSession.selectingPrevious()
    }

    private func selectNextCurrentNoteMatch() {
        guard interactionState == .editInteractive else { return }
        searchSession = searchSession.selectingNext()
    }

    private func handleSelectedCurrentNoteMatchChanged() {
        guard interactionState == .editInteractive else { return }
        guard let selectedCurrentNoteMatch else { return }
        if case .pinnedText = selectedCurrentNoteMatch.region, !arePinnedThoughtsExpanded {
            arePinnedThoughtsExpanded = true
            vm.setPinnedThoughtsSectionExpanded(true, for: note)
        }
    }

    private func handleEditorFocusChanged(_ isFocused: Bool) {
        toolbarBridge?.isEditorFocused = isFocused
        if isFocused {
            dismissCurrentNoteSearchKeyboard()
        }
    }

    private func unpinThoughtToBody(_ thought: PinnedThought) {
        guard !hasActivePinnedThoughtEdit, let view = editorSyncBridge.textView else { return }
        let pin = MacLegacyOutboundOwner.PinPreimage(thought)
        let body = NSAttributedString(attributedString: view.attributedText)
        Task { @MainActor in
            await performPinnedTextTransfer(view: view, body: body, request: .unpin(pin), selection: nil, caret: nil)
        }
    }

    private func deletePinnedParagraph(_ thought: PinnedThought) {
        if editingPinnedThoughtID == thought.id {
            editingPinnedThoughtID = nil
            editingPinnedTextDraftText = ""
        }
        if focusedPinnedThoughtID == thought.id {
            focusedPinnedThoughtID = nil
        }
        vm.deletePinnedParagraph(thought)
    }

    private var editorTopBar: some View {
        GeometryReader { proxy in
            let layout = topBarActionLayout(totalWidth: proxy.size.width)
            ChromeActionBar(style: editorChromeStyle) {
                if showsTitleInTopBar {
                    titleEditorButton
                        .frame(maxWidth: max(130, estimatedTitleWidth), alignment: .leading)
                }

                Spacer(minLength: 0)

                ForEach(layout.visibleActions, id: \.self) { action in
                    topBarVisibleAction(for: action)
                }

                Menu {
                    ForEach(layout.overflowActions, id: \.self) { action in
                        overflowMenuItem(for: action)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .modifier(ChromeControlPlate(style: editorChromeStyle))
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.primary)
                }
                .tint(.primary)
                .accessibilityIdentifier("note-editor-more")
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
        .frame(height: 42)
    }

    private var showsTitleInTopBar: Bool {
        // Legacy Catalyst desktop chrome keeps the note title out of the embedded top bar.
        !MyRAMPlatform.isMacCatalyst && showsTopBar
    }

    private var editorTitleHeader: some View {
        HStack {
            titleEditorButton
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleEditorButton: some View {
        NativeEditorButton(identifier: "edit-note-title", title: title.isEmpty ? "Untitled" : title) {
            titleDraft = title
            showingTitleEditor = true
        } label: {
            HStack(spacing: 6) {
                Text(title.isEmpty ? "Untitled" : title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(title.isEmpty ? .secondary : .primary)
                    .italic(title.isEmpty)
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
                    .allowsTightening(true)
                Image(systemName: "pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("edit-note-title")
        .layoutPriority(1)
    }

    private var editorChromeStyle: EditorChromeStyle {
        EditorChromeStyle(rawValue: editorChromeStyleRaw) ?? .standard
    }

    private var pinnedHighlightColor: PinnedHighlightColor {
        PinnedHighlightColor(rawValue: pinnedHighlightColorRaw) ?? .yellow
    }

    private var pinnedHighlightText: Color {
        PinnedHighlightPalette.text(for: pinnedHighlightColor)
    }

    private var pinnedHighlightPlaceholderText: Color {
        PinnedHighlightPalette.placeholderText(for: pinnedHighlightColor)
    }

    private func topBarActionLayout(totalWidth: CGFloat) -> TopBarActionLayout {
        let promotableActions = NoteEditorOverflowAction.priorityOrder.filter { $0 != .deleteNote }
        let minimumTitleWidth: CGFloat = 130
        let titleWidth = max(minimumTitleWidth, estimatedTitleWidth)
        let overflowButtonWidth: CGFloat = 28
        let actionButtonWidth: CGFloat = 28
        let interItemSpacing: CGFloat = 8
        let horizontalPadding: CGFloat = 20

        let usableWidth = max(0, totalWidth - horizontalPadding)
        let titleAvailableWidth = max(0, usableWidth - overflowButtonWidth - interItemSpacing)
        var remainingWidth = titleWidth > titleAvailableWidth
            ? 0
            : max(0, titleAvailableWidth - titleWidth)
        var visibleActions: [NoteEditorOverflowAction] = []
        var overflowActions: [NoteEditorOverflowAction] = []

        for action in promotableActions {
            let neededWidth = actionButtonWidth + (visibleActions.isEmpty ? 0 : interItemSpacing)
            if remainingWidth >= neededWidth {
                visibleActions.append(action)
                remainingWidth -= neededWidth
            } else {
                overflowActions.append(action)
            }
        }

        overflowActions.append(.deleteNote)
        return TopBarActionLayout(visibleActions: visibleActions, overflowActions: overflowActions)
    }

    private var estimatedTitleWidth: CGFloat {
        let displayTitle = title.isEmpty ? "Untitled" : title
        let titleFont = UIFont.preferredFont(forTextStyle: .headline)
        let textWidth = (displayTitle as NSString).size(withAttributes: [.font: titleFont]).width
        return ceil(textWidth) + 26
    }

    @ViewBuilder
    private func topBarVisibleAction(for action: NoteEditorOverflowAction) -> some View {
        switch action {
        case .newNote:
            topBarActionButton(systemImage: "square.and.pencil", identifier: "topbar-new-note") {
                commitActivePinnedThoughtEdit()
                Task { @MainActor in
                    guard await commitPendingNoteEdit() else { return }
                    if let newNote = vm.createNewNote() {
                        onNewNote(newNote)
                    }
                }
            }
        case .newFolder:
            topBarActionButton(systemImage: "folder.badge.plus", identifier: "topbar-new-folder") {
                newFolderName = ""
                showingCreateFolderPrompt = true
            }
        case .exportNote:
            topBarActionButton(systemImage: "square.and.arrow.up", identifier: "topbar-export-note") {
                commitActivePinnedThoughtEdit()
                Task { @MainActor in
                    guard await commitPendingNoteEdit() else { return }
                    exportCurrentNote()
                }
            }
        case .exportMarkdown:
            topBarActionButton(systemImage: "doc.badge.arrow.up", identifier: "topbar-export-markdown") {
                prepareMarkdownExport()
            }
        case .attachments:
            Menu {
                attachmentImportMenuItems
            } label: {
                Image(systemName: "paperclip")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .modifier(ChromeControlPlate(style: editorChromeStyle))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.primary)
            }
            .tint(.primary)
            .accessibilityIdentifier("topbar-attachments")
        case .search:
            topBarActionButton(
                systemImage: "magnifyingglass",
                identifier: "topbar-search-note",
                isDisabled: interactionState.isPreviewOrPending
            ) {
                presentCurrentNoteSearch()
            }
        case .deleteNote:
            EmptyView()
        }
    }

    private var topBarLabels: [String: String] {
        ["topbar-new-note": "New Note", "topbar-new-folder": "New Folder",
         "topbar-export-note": "Share Note", "topbar-export-markdown": "Export Markdown",
         "topbar-search-note": "Search Note"]
    }

    private func topBarActionButton(
        systemImage: String,
        identifier: String,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        NativeEditorButton(identifier: identifier, title: topBarLabels[identifier] ?? systemImage, action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 28, height: 28)
                .modifier(ChromeControlPlate(style: editorChromeStyle))
        }
        .frame(width: 28, height: 28)
        .foregroundStyle(.primary)
        .opacity(isDisabled ? 0.4 : 1)
        .disabled(isDisabled)
        .accessibilityIdentifier(identifier)
    }

    private func updateActiveUndoManager(_ undoManager: UndoManager?) {
        activeUndoManager = undoManager
        refreshUndoState()
    }

    private func refreshUndoState() {
        DispatchQueue.main.async {
            canUndo = (activeUndoManager?.canUndo ?? false) || !undoHistory.isEmpty
            canRedo = (activeUndoManager?.canRedo ?? false) || !redoHistory.isEmpty
            toolbarBridge?.canUndo = canPerformUndo
            toolbarBridge?.canRedo = canPerformRedo
        }
    }

    private func currentNoteSnapshot() -> NoteSnapshot {
        NoteSnapshot(
            title: title,
            content: content,
            richTextContentData: richTextContentData,
            structuralFormattingProjection: structuralFormattingProjection,
            pinnedThoughts: sortedPinnedThoughts.map {
                PinnedThoughtSnapshot(id: $0.id, modifiedAt: $0.modifiedAt,
                    text: $0.text, order: $0.order, isCollapsed: $0.isCollapsed)
            }
        )
    }

    private func scheduleNoteCommit() {
        hasPendingNoteCommit = true
        pendingNoteCommitTask?.cancel()
        pendingNoteCommitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: EditorTimingPolicy.commitDelayNanoseconds)
            guard !Task.isCancelled else { return }
            _ = await commitPendingNoteEdit()
        }
    }

    private func cancelPendingNoteCommit() {
        pendingNoteCommitTask?.cancel()
        pendingNoteCommitTask = nil
        hasPendingNoteCommit = false
    }

    @discardableResult
    private func transferPendingNoteEditToLifecycleOwner() -> Bool {
        guard hasPendingNoteCommit else { return true }
        pendingNoteCommitTask?.cancel()
        pendingNoteCommitTask = nil
        let committedRichTextContentData = canonicalDerivedRichTextContentData()
        pendingRichTextContentEncoder = nil
        richTextContentData = committedRichTextContentData
        let accepted = vm.acceptEditorLifecycleSnapshot(
            note,
            title: title,
            content: content,
            richTextContentData: committedRichTextContentData,
            structuralFormattingProjection: structuralFormattingProjection,
            generation: UUID()
        )
        guard accepted else { return false }
        hasPendingNoteCommit = false
        if editorBufferOwner == .localEditing {
            editorBufferOwner = .idle
        }
        lastSnapshot = currentNoteSnapshot()
        if !SyncBatchAnchoredPayloadCapability.isEnabled {
            fileOperationBridge?.notifyPersistenceSucceeded(noteID: note.id)
        }
        return true
    }

    @discardableResult
    private func commitPendingNoteEdit() async -> Bool {
        guard await vm.awaitEditorLifecyclePersistence(noteID: note.id) else {
            return false
        }
        guard hasPendingNoteCommit else { return true }
        pendingNoteCommitTask?.cancel()
        pendingNoteCommitTask = nil
        let committedRichTextContentData = canonicalDerivedRichTextContentData()
        pendingRichTextContentEncoder = nil
        richTextContentData = committedRichTextContentData
        guard await vm.commitNoteEditForProduction(
            note,
            title: title,
            content: content,
            richTextContentData: committedRichTextContentData,
            structuralFormattingProjection: structuralFormattingProjection
        ) else {
            // Keep the pending mutation owned by this editor so a later flush can retry it.
            hasPendingNoteCommit = true
            return false
        }
        hasPendingNoteCommit = false
        vm.recordNoteEdited(note)
        if editorBufferOwner == .localEditing {
            editorBufferOwner = .idle
        }
        lastSnapshot = currentNoteSnapshot()
        vm.resumePendingConvergencePresentationIfNeeded()
        fileOperationBridge?.notifyPersistenceSucceeded(noteID: note.id)
        return true
    }

    private func flushPendingNoteEditForFileOperation() async -> EditorLocalFlushOutcome {
        guard await commitPendingNoteEdit() else {
            return .failed(message: "Unable to save the current note.")
        }
        return .succeeded
    }

    private func handleEditorChange() {
        guard editorBufferOwner != .applyingRemoteSync else { return }
        let currentSnapshot = currentNoteSnapshot()
        guard currentSnapshot != lastSnapshot else {
            refreshUndoState()
            return
        }

        let recordsRecentTextActivity =
            currentSnapshot.title != lastSnapshot.title
            || !NoteSequenceStateExactText.matches(
                currentSnapshot.content,
                lastSnapshot.content
            )
        if !isApplyingUndo {
            undoHistory.append(lastSnapshot)
            redoHistory.removeAll()
            if undoHistory.count > 200 {
                undoHistory.removeFirst(undoHistory.count - 200)
            }
        }
        lastSnapshot = currentSnapshot
        editorBufferOwner = .localEditing
        if recordsRecentTextActivity {
            vm.recordActiveNoteTextEdited(note)
        }
        scheduleNoteCommit()
        toolbarBridge?.title = title.isEmpty ? "Untitled" : title
        refreshUndoState()
        vm.resumePendingConvergencePresentationIfNeeded()
    }

    private func handleObservedTitleChange(_ observedTitle: String) {
        if activeEditorSyncUpdateHandler.consumeMatchingRemoteTitlePublication(observedTitle) {
            return
        }

        handleEditorChange()
    }

    private func canonicalDerivedRichTextContentData() -> Data? {
        guard let projection = structuralFormattingProjection else {
            return EditorRichTextCommitPolicy.committedRichTextContentData(
                currentData: richTextContentData,
                pendingEncoder: pendingRichTextContentEncoder
            )
        }
        let textView = editorSyncBridge.textView
        let baseFont = textView?.font ?? EditorTypography.defaultTextFont
        let traitCollection = textView?.traitCollection ?? UITraitCollection.current
        let attributed = EditorStructuralFormattingAdapter.render(
            projection: projection,
            baseBodyFont: baseFont,
            traitCollection: traitCollection
        )
        return RTFCoding.encode(attributed)
    }

    private func handleContentChanged(_ plainText: String, _ richTextUpdate: EditorRichTextContentUpdate) {
        content = plainText
        switch richTextUpdate {
        case .immediate(let richTextData):
            pendingRichTextContentEncoder = nil
            richTextContentData = richTextData
        case .deferred(let encoder):
            pendingRichTextContentEncoder = encoder
        }
        handleEditorChange()
    }

    private func handleActiveEditorSyncUpdate(_ update: ActiveEditorSyncUpdate?) {
        activeEditorSyncUpdateHandler.handle(update)
    }

    private func publishRemoteTitle(_ remoteTitle: String) -> Bool {
        title = remoteTitle
        toolbarBridge?.title = remoteTitle.isEmpty ? "Untitled" : remoteTitle
        return false
    }

    private func alignLastSnapshotTitle(_ remoteTitle: String) {
        lastSnapshot = lastSnapshot.replacingTitle(remoteTitle)
    }

    private var activeEditorSyncUpdateHandler: ActiveEditorSyncUpdateHandler {
        ActiveEditorSyncUpdateHandler(
            environment: ActiveEditorSyncUpdateHandler.Environment(
                stateDecision: { update in
                    ActiveEditorApplicationPolicy.stateDecision(
                        editorBufferOwner: editorBufferOwner,
                        hasPendingNoteCommit: hasPendingNoteCommit,
                        hasActivePinnedTextEdit: hasActivePinnedThoughtEdit,
                        hasMarkedText: editorSyncBridge.hasMarkedText,
                        isApplyingUndo: isApplyingUndo,
                        selectedNoteMatches: update.noteID == note.id && vm.currentNote?.id == note.id
                    )
                },
                batchDecision: { batch in
                    ActiveEditorApplicationPolicy.decision(
                        editorBufferOwner: editorBufferOwner,
                        hasPendingNoteCommit: hasPendingNoteCommit,
                        hasActivePinnedTextEdit: hasActivePinnedThoughtEdit,
                        hasMarkedText: editorSyncBridge.hasMarkedText,
                        isApplyingUndo: isApplyingUndo,
                        editorAvailable: editorSyncBridge.textView != nil,
                        selectedNoteMatches: batch.noteID == note.id && vm.currentNote?.id == note.id
                    )
                },
                beginRemoteBatchApply: {
                    editorBufferOwner = .applyingRemoteSync
                },
                clearRemoteBatchApplyIfNeeded: {
                    if editorBufferOwner == .applyingRemoteSync {
                        editorBufferOwner = .idle
                    }
                },
                finishFailedRemoteBatchApply: {
                    editorBufferOwner = .idle
                },
                applyBatch: { batch in
                    editorSyncBridge.apply(batch, selectedNoteID: note.id)
                },
                currentContent: { content },
                currentTitle: { title },
                performReload: { reason in
                    applyRemoteNoteRefresh(reason: reason)
                },
                applySuccessfulBatchSnapshot: {
                    lastSnapshot = currentNoteSnapshot()
                },
                publishTitle: { remoteTitle in
                    publishRemoteTitle(remoteTitle)
                },
                recordPendingTitlePublication: { marker in
                    pendingRemoteTitlePublication = marker
                },
                clearPendingTitlePublication: {
                    pendingRemoteTitlePublication = nil
                },
                pendingTitlePublication: {
                    pendingRemoteTitlePublication
                },
                isCurrentNote: { noteID in
                    noteID == note.id
                },
                alignPublishedTitle: { remoteTitle in
                    alignLastSnapshotTitle(remoteTitle)
                    toolbarBridge?.title = remoteTitle.isEmpty ? "Untitled" : remoteTitle
                },
                refreshUndoState: {
                    refreshUndoState()
                },
                acknowledge: { update, result in
                    vm.acknowledgeActiveEditorSyncUpdate(id: update.id, noteID: update.noteID, result: result)
                }
            )
        )
    }

    private func applyRemoteNoteRefresh(reason: ActiveEditorReloadReason) {
        guard vm.currentNote?.id == note.id,
              let refreshedNote = vm.refreshedNote(withID: note.id) else { return }
        cancelPendingNoteCommit()
#if DEBUG
        editorSyncBridge.fullDocumentMetrics?.recordWholeNoteReload()
#endif
        editorBufferOwner = .applyingRemoteSync
        title = refreshedNote.title
        content = refreshedNote.content
        structuralFormattingProjection =
            vm.editorStructuralFormattingProjection(for: refreshedNote)
        richTextContentData = vm.editorRichTextContentData(for: refreshedNote)
        restoreContentToggleToken += 1
        editingPinnedThoughtID = nil
        focusedPinnedThoughtID = nil
        editingPinnedTextDraftText = ""
        if refreshedNote.requiresAtomicPinnedTextBootstrap == true ||
            lastSnapshot.pinnedThoughts != currentNoteSnapshot().pinnedThoughts { clearTransferUndoHistory() }
        lastSnapshot = currentNoteSnapshot()
        toolbarBridge?.title = title.isEmpty ? "Untitled" : title
        refreshUndoState()
        DispatchQueue.main.async {
            if editorBufferOwner == .applyingRemoteSync {
                editorBufferOwner = .idle
            }
        }
    }

    private func publishRemoteAttributedText(_ attributedText: NSAttributedString) {
        content = attributedText.string
        pendingRichTextContentEncoder = nil
#if DEBUG
        editorSyncBridge.fullDocumentMetrics?.recordRichTextEncode()
#endif
        if vm.editorUsesStructuralFormattingAuthority(for: note) {
            structuralFormattingProjection =
                vm.editorStructuralFormattingProjection(for: note)
            richTextContentData = vm.editorRichTextContentData(for: note)
        } else {
            structuralFormattingProjection = nil
            richTextContentData = RichTextContentCodec.encode(attributedText)
        }
        if note.requiresAtomicPinnedTextBootstrap == true ||
            lastSnapshot.pinnedThoughts != currentNoteSnapshot().pinnedThoughts { clearTransferUndoHistory() }
        lastSnapshot = currentNoteSnapshot()
        toolbarBridge?.title = title.isEmpty ? "Untitled" : title
        refreshUndoState()
    }

    private func handleFormattingStateChanged(_ state: EditorFormattingState) {
        formattingState = state
        guard !showingFormattingControls else { return }

        if let color = state.foregroundColor {
            selectedTextUIColor = color
        } else {
            selectedTextUIColor = nil
        }
    }

    private func undoLastEdit() {
        if !undoHistory.isEmpty {
            undoSnapshotEdit()
            return
        }

        if activeUndoManager?.canUndo == true {
            isApplyingUndo = true
            activeUndoManager?.undo()
            DispatchQueue.main.async {
                NativeUndoCompletionResume.perform {
                    isApplyingUndo = false
                    lastSnapshot = currentNoteSnapshot()
                    trimUndoHistory(afterRestoring: lastSnapshot)
                    refreshUndoState()
                } resumePendingPresentation: {
                    vm.resumePendingConvergencePresentationIfNeeded()
                }
            }
            return
        }

        undoSnapshotEdit()
    }

    private func undoSnapshotEdit() {
        guard let snapshot = undoHistory.popLast() else {
            refreshUndoState()
            return
        }

        let currentSnapshot = currentNoteSnapshot()
        redoHistory.append(currentSnapshot)

        isApplyingUndo = true
        restore(snapshot)
        DispatchQueue.main.async {
            isApplyingUndo = false
            refreshUndoState()
            vm.resumePendingConvergencePresentationIfNeeded()
        }
    }

    private func redoLastEdit() {
        if !redoHistory.isEmpty {
            redoSnapshotEdit()
            return
        }

        if activeUndoManager?.canRedo == true {
            isApplyingUndo = true
            activeUndoManager?.redo()
            DispatchQueue.main.async {
                isApplyingUndo = false
                lastSnapshot = currentNoteSnapshot()
                refreshUndoState()
                vm.resumePendingConvergencePresentationIfNeeded()
            }
            return
        }

        redoSnapshotEdit()
    }

    private func redoSnapshotEdit() {
        guard let snapshot = redoHistory.popLast() else {
            refreshUndoState()
            return
        }

        let currentSnapshot = currentNoteSnapshot()
        undoHistory.append(currentSnapshot)

        isApplyingUndo = true
        restore(snapshot)
        DispatchQueue.main.async {
            isApplyingUndo = false
            refreshUndoState()
            vm.resumePendingConvergencePresentationIfNeeded()
        }
    }

    private func clearTransferUndoHistory() {
        // Snapshot and native undo are body-only owners. Neither may reverse
        // a committed pin/body transfer or recreate its independently synced pins.
        undoHistory.removeAll()
        redoHistory.removeAll()
        activeUndoManager?.removeAllActions()
        editorSyncBridge.textView?.undoManager?.removeAllActions()
        canUndo = false
        canRedo = false
        refreshUndoState()
    }

    private func restore(_ snapshot: NoteSnapshot) {
        guard snapshot.pinnedThoughts == currentNoteSnapshot().pinnedThoughts else {
            clearTransferUndoHistory()
            lastSnapshot = currentNoteSnapshot()
            return
        }
        editorBufferOwner = .restoringHistory
        title = snapshot.title
        content = snapshot.content
        richTextContentData = snapshot.richTextContentData
        structuralFormattingProjection =
            snapshot.structuralFormattingProjection
        restoreContentToggleToken += 1
        lastSnapshot = snapshot
        cancelPendingNoteCommit()
        Task { @MainActor in
            guard await vm.commitNoteEditForProduction(
                note,
                title: snapshot.title,
                content: snapshot.content,
                richTextContentData: snapshot.richTextContentData,
                structuralFormattingProjection:
                    snapshot.structuralFormattingProjection
            ) else {
                return
            }
            vm.recordNoteEdited(note)
            editorBufferOwner = .idle
            vm.resumePendingConvergencePresentationIfNeeded()
        }
    }

    private func performUndo() {
        commitActivePinnedThoughtEdit()
        if canUndo {
            undoLastEdit()
        } else {
            vm.undoLastAction()
        }
        refreshUndoState()
    }

    private func performRedo() {
        commitActivePinnedThoughtEdit()
        redoLastEdit()
        refreshUndoState()
    }

    private func trimUndoHistory(afterRestoring snapshot: NoteSnapshot) {
        guard let restoredIndex = undoHistory.lastIndex(of: snapshot) else { return }
        undoHistory.removeSubrange(restoredIndex...)
    }

    private func importImageFiles(from urls: [URL]) {
        var addedAttachment = false
        for url in urls {
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            guard let data = try? Data(contentsOf: url),
                  let normalizedData = normalizedImageData(from: data) else {
                continue
            }

            vm.addPhotoAttachment(to: note, imageData: normalizedData)
            addedAttachment = true
        }

        if addedAttachment {
            areAttachmentsExpanded = true
        }
    }

    private func importSelectedPickerItems(_ items: [PhotosPickerItem]) async {
        var addedAttachment = false
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let normalizedData = normalizedImageData(from: data) else {
                continue
            }

            vm.addPhotoAttachment(to: note, imageData: normalizedData)
            addedAttachment = true
        }

        if addedAttachment {
            areAttachmentsExpanded = true
        }
    }

    private func normalizedImageData(from data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: 0.85) ?? data
    }

    private func openNearbySync(onFallback: (() -> Void)? = nil) {
        // Legacy Catalyst does not open Nearby Sync from the embedded editor shell.
        if MyRAMPlatform.isMacCatalyst {
            onFallback?()
        } else if syncController != nil {
            showingNearbySync = true
        } else {
            onFallback?()
        }
    }

    private func copySyncConflict(_ conflict: SyncConflictVersion) {
        UIPasteboard.general.string = conflict.remoteText
    }

    private var collapsedEditorControls: some View {
        desktopOrMobileEditorControls
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                if editorChromeStyle == .chromeAccent {
                    Capsule().fill(chromeAccentGradient(for: colorScheme))
                } else {
                    Capsule().fill(editorChromeStyle.toolbarFillColor)
                }
            }
            .overlay {
                if editorChromeStyle == .chromeAccent {
                    Capsule()
                        .stroke(chromeAccentToolbarTrimGradient(for: colorScheme), lineWidth: 0.9)
                } else {
                    Capsule()
                        .stroke(editorChromeStyle.toolbarStrokeColor, lineWidth: 1)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("keyboard-control-bar")
    }

    @ViewBuilder
    private var desktopOrMobileEditorControls: some View {
#if targetEnvironment(macCatalyst)
        // Legacy Catalyst exposes desktop inline formatting controls; native macOS will define its own editor chrome.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                inlineActionButton(systemImage: "pin", identifier: "keyboard-control-pin") {
                    pinSelectionToggleToken += 1
                }
                .disabled(!SyncPinnedTextTransferTransportCapability.isEnabled || activePinnedTextTransferID != nil)

                desktopInlineFormattingControls
            }
        }
        .frame(maxWidth: 560)
#else
        HStack(spacing: 8) {
            inlineActionButton(
                systemImage: isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard",
                identifier: "keyboard-control-toggle"
            ) {
                if isKeyboardVisible {
                    dismissKeyboard()
                } else {
                    keyboardFocusToggleToken += 1
                }
            }
            inlineActionButton(systemImage: "arrow.uturn.backward.circle", identifier: "keyboard-control-history") {
                showingUndoRedoActions = true
            }
            .opacity((canPerformUndo || canPerformRedo) ? 1 : 0.4)
            .disabled(!canPerformUndo && !canPerformRedo)

            inlineActionButton(systemImage: "pin", identifier: "keyboard-control-pin") {
                pinSelectionToggleToken += 1
            }
            .disabled(!SyncPinnedTextTransferTransportCapability.isEnabled || activePinnedTextTransferID != nil)
            inlineActionButton(systemImage: "book", identifier: "keyboard-control-define") {
                lookupSelectionToggleToken += 1
            }

            inlineActionButton(systemImage: "scissors", identifier: "keyboard-control-cut") {
                performResponderAction(#selector(UIResponder.cut(_:)))
            }
            inlineActionButton(systemImage: "doc.on.doc", identifier: "keyboard-control-copy") {
                performKeyboardAction(
                    #selector(UIResponder.copy(_:)),
                    toast: KeyboardToast(message: "Copied")
                )
            }
            inlinePasteMenu
            inlineActionButton(systemImage: "selection.pin.in.out", identifier: "keyboard-control-select-all") {
                selectAllToggleToken += 1
            }
            inlineActionButton(systemImage: "checkmark.square", identifier: "keyboard-control-checklist") {
                checklistToggleToken += 1
            }

            NativeEditorButton(identifier: "keyboard-control-overflow-toggle", title: showingFormattingControls ? "Hide Formatting" : "Show Formatting") {
                captureSelectionToggleToken += 1
                withAnimation(.easeInOut(duration: 0.2)) {
                    showingFormattingControls.toggle()
                }
            } label: {
                Image(systemName: showingFormattingControls ? "xmark.circle" : "ellipsis.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 7))
            }
            .frame(width: 26, height: 26)
        }
#endif
    }

    private var desktopInlineFormattingControls: some View {
        HStack(spacing: 8) {
            formattingToggleButton(
                label: "B",
                isActive: formattingState.bold,
                identifier: "format-bold-toggle"
            ) {
                boldToggleToken += 1
            }
            formattingToggleButton(
                label: "I",
                isActive: formattingState.italic,
                identifier: "format-italic-toggle"
            ) {
                italicToggleToken += 1
            }
            formattingToggleButton(
                label: "U",
                isActive: formattingState.underline,
                identifier: "format-underline-toggle"
            ) {
                underlineToggleToken += 1
            }
            formattingToggleButton(
                label: "S",
                isActive: formattingState.strikethrough,
                identifier: "format-strikethrough-toggle",
                isStrikethroughLabel: true
            ) {
                strikethroughToggleToken += 1
            }

            inlineActionButton(systemImage: "checkmark.square", identifier: "format-checklist-toggle") {
                checklistToggleToken += 1
            }

            textColorMenu(controlSize: 26, swatchSize: 18)
        }
    }

    private func textColorMenu(controlSize: CGFloat, swatchSize: CGFloat) -> some View {
        Menu {
            Button {
                applyDefaultTextColor()
            } label: {
                Label("Auto Text Color", systemImage: "textformat")
            }
            .accessibilityIdentifier("format-color-default")

            ForEach(textColorSwatches) { swatch in
                Button {
                    applyTextColor(swatch.uiColor)
                } label: {
                    Label(swatch.name, systemImage: "circle.fill")
                }
                .accessibilityIdentifier("format-color-\(swatch.id)")
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color(uiColor: selectedTextUIColor ?? editorChromeStyle.editorTextUIColor))
                    .frame(width: swatchSize, height: swatchSize)
                    .overlay {
                        Circle()
                            .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                    }
                Text("A")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(editorChromeStyle.editorSurfaceColor)
            }
            .frame(width: controlSize, height: controlSize)
            .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("format-color-menu")
        .accessibilityLabel("Text Color")
    }

    private var overflowFormattingControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                formattingToggleButton(
                    label: "B",
                    isActive: formattingState.bold,
                    identifier: "format-bold-toggle"
                ) {
                    boldToggleToken += 1
                }
                formattingToggleButton(
                    label: "I",
                    isActive: formattingState.italic,
                    identifier: "format-italic-toggle"
                ) {
                    italicToggleToken += 1
                }
                formattingToggleButton(
                    label: "U",
                    isActive: formattingState.underline,
                    identifier: "format-underline-toggle"
                ) {
                    underlineToggleToken += 1
                }
                formattingToggleButton(
                    label: "S",
                    isActive: formattingState.strikethrough,
                    identifier: "format-strikethrough-toggle",
                    isStrikethroughLabel: true
                ) {
                    strikethroughToggleToken += 1
                }

                Button {
                    checklistToggleToken += 1
                } label: {
                    Image(systemName: "checkmark.square")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .modifier(ChromeControlPlate(style: editorChromeStyle))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("format-checklist-toggle")

                Button {
                    decreaseFontSizeToggleToken += 1
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 26, height: 34)
                        .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 7))
                }
                .accessibilityIdentifier("format-font-smaller")

                Text("\(Int(formattingState.fontSize.rounded()))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .frame(width: 30, height: 34)

                Button {
                    increaseFontSizeToggleToken += 1
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 26, height: 34)
                        .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 7))
                }
                .accessibilityIdentifier("format-font-larger")
            }

            HStack(spacing: 5) {
                Button {
                    applyDefaultTextColor()
                } label: {
                    Circle()
                        .fill(Color(uiColor: editorChromeStyle.editorTextUIColor))
                        .frame(width: 22, height: 22)
                        .overlay {
                            Text("A")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(editorChromeStyle.editorSurfaceColor)
                        }
                        .overlay {
                            Circle()
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("format-color-default")
                .accessibilityLabel("Auto Text Color")

                ForEach(textColorSwatches) { swatch in
                    Button {
                        applyTextColor(swatch.uiColor)
                    } label: {
                        Circle()
                            .fill(swatch.color)
                            .frame(width: isSelectedTextColor(swatch.uiColor) ? 20 : 18, height: isSelectedTextColor(swatch.uiColor) ? 20 : 18)
                            .frame(width: 20, height: 22)
                            .overlay {
                                if isSelectedTextColor(swatch.uiColor) {
                                    Circle()
                                        .stroke(Color.primary, lineWidth: 2)
                                        .padding(-2)
                                }
                            }
                            .overlay {
                                Circle()
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("format-color-\(swatch.id)")
                    .accessibilityLabel(swatch.name)
                }
            }
            .accessibilityIdentifier("format-color-swatches")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            if editorChromeStyle.isChromeAccent {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(chromeAccentGradient(for: colorScheme))
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(editorChromeStyle.toolbarFillColor)
            }
        }
        .overlay {
            if editorChromeStyle.isChromeAccent {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(chromeAccentToolbarTrimGradient(for: colorScheme), lineWidth: 0.9)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(editorChromeStyle.toolbarStrokeColor, lineWidth: 1)
            }
        }
        .frame(maxWidth: min(UIScreen.main.bounds.width * 0.9, 340))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keyboard-control-overflow-panel")
    }
    
    private func dismissKeyboard() {
        performResponderAction(#selector(UIResponder.resignFirstResponder))
    }


    private func formattingToggleButton(
        label: String,
        isActive: Bool,
        identifier: String,
        isStrikethroughLabel: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let names = ["format-bold-toggle": "Bold", "format-italic-toggle": "Italic",
                     "format-underline-toggle": "Underline", "format-strikethrough-toggle": "Strikethrough"]
        return NativeEditorButton(identifier: identifier, title: names[identifier] ?? label, selected: isActive, action: action) {
            Text(label)
                .font(.headline.weight(.semibold))
                .strikethrough(isStrikethroughLabel)
                .frame(width: 34, height: 34)
                .modifier(ChromeControlPlate(style: editorChromeStyle, isActive: isActive))
        }
        .frame(width: 34, height: 34)
    }

    private var textColorSwatches: [TextColorSwatch] {
        [
            TextColorSwatch(name: "Red", uiColor: .systemRed),
            TextColorSwatch(name: "Orange", uiColor: .systemOrange),
            TextColorSwatch(name: "Yellow", uiColor: .systemYellow),
            TextColorSwatch(name: "Green", uiColor: .systemGreen),
            TextColorSwatch(name: "Mint", uiColor: .systemMint),
            TextColorSwatch(name: "Blue", uiColor: .systemBlue),
            TextColorSwatch(name: "Purple", uiColor: .systemPurple),
            TextColorSwatch(name: "Pink", uiColor: .systemPink),
            TextColorSwatch(name: "Brown", uiColor: .systemBrown),
            TextColorSwatch(name: "Gray", uiColor: .systemGray),
            TextColorSwatch(name: "Black", uiColor: .black),
            TextColorSwatch(name: "White", uiColor: .white)
        ]
    }

    private func applyTextColor(_ color: UIColor) {
        pendingTextUIColor = color
        pendingTextColorUsesDefault = false
        selectedTextUIColor = color
        textColorToggleToken += 1
    }

    private func applyDefaultTextColor() {
        pendingTextUIColor = nil
        pendingTextColorUsesDefault = true
        selectedTextUIColor = nil
        textColorToggleToken += 1
    }

    private func isSelectedTextColor(_ color: UIColor) -> Bool {
        guard let selectedTextUIColor else { return false }
        return EditorColorComparison.isApproximatelyEqual(selectedTextUIColor, to: color)
    }

    private var inlinePasteMenu: some View {
        Menu {
            Button {
                performResponderAction(#selector(UIResponder.paste(_:)))
            } label: {
                Label("Paste", systemImage: "doc.on.clipboard")
            }
            .accessibilityIdentifier("keyboard-control-paste-standard")

            Button {
                pasteAndMatchFormattingToggleToken += 1
            } label: {
                Label("Paste and Match Destination Formatting", systemImage: "paintbrush")
            }
            .accessibilityIdentifier("keyboard-control-paste-match-formatting")
        } label: {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 26, height: 26)
                .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityIdentifier("keyboard-control-paste")
    }

    private func inlineActionButton(
        systemImage: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 26, height: 26)
                .modifier(ChromeControlPlate(style: editorChromeStyle, cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityIdentifier(identifier)
    }

    private func performResponderAction(_ action: Selector) {
        UIApplication.shared.sendAction(action, to: nil, from: nil, for: nil)
    }

    private func performKeyboardAction(_ action: Selector, toast: KeyboardToast) {
        performResponderAction(action)
        showKeyboardToast(toast)
    }

    private func showKeyboardToast(_ toast: KeyboardToast) {
        keyboardToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) {
            keyboardToast = toast
        }
        keyboardToastTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.15)) {
                    keyboardToast = nil
                }
            }
        }
    }

    private func presentLookup(for selectedText: String) {
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showKeyboardToast(KeyboardToast(message: "Select text to define"))
            return
        }
        lookupRequest = LookupRequest(term: trimmed)
    }

    private func exportCurrentNote() {
        do {
            let exportURLs = try vm.exportNotesForSharing([note])
            sharePayload = NoteSharePayload(urls: exportURLs)
        } catch {
            exportErrorMessage = (error as? LocalizedError)?.errorDescription
                ?? "An unknown export error occurred."
        }
    }

    private func prepareMarkdownExport() {
        Task { @MainActor in
            do {
                let prepared = try await MarkdownExportPreparationCoordinator().prepare(
                    flush: flushPendingNoteEditForFileOperation,
                snapshot: {
                    (title: title, source: content)
                }
            )
            markdownExportDocument = MarkdownExportDocument(data: prepared.data)
            markdownExportFilename = prepared.filename
            showingMarkdownExporter = true
        } catch {
            markdownExportErrorMessage = "The current note could not be saved before export."
        }
        }
    }

    @ViewBuilder
    private func overflowMenuItem(for action: NoteEditorOverflowAction) -> some View {
        switch action {
        case .exportMarkdown:
            Button {
                prepareMarkdownExport()
            } label: {
                Label("Export Markdown", systemImage: "doc.badge.arrow.up")
            }
            .foregroundStyle(.primary)
        case .exportNote:
            Button {
                commitActivePinnedThoughtEdit()
                Task { @MainActor in
                    guard await commitPendingNoteEdit() else { return }
                    exportCurrentNote()
                }
            } label: {
                Label("Export Note", systemImage: "square.and.arrow.up")
            }
            .foregroundStyle(.primary)
        case .attachments:
            Menu {
                attachmentImportMenuItems
            } label: {
                Label("Attachments", systemImage: "paperclip")
            }
            .foregroundStyle(.primary)
        case .newNote:
            Button {
                commitActivePinnedThoughtEdit()
                Task { @MainActor in
                    guard await commitPendingNoteEdit() else { return }
                    if let newNote = vm.createNewNote() {
                        onNewNote(newNote)
                    }
                }
            } label: {
                Label("New Note", systemImage: "square.and.pencil")
            }
            .foregroundStyle(.primary)
        case .newFolder:
            Button {
                newFolderName = ""
                showingCreateFolderPrompt = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
            .foregroundStyle(.primary)
        case .search:
            Button {
                presentCurrentNoteSearch()
            } label: {
                Label("Search Note", systemImage: "magnifyingglass")
            }
            .foregroundStyle(.primary)
            .disabled(interactionState.isPreviewOrPending)
        case .deleteNote:
            Button(role: .destructive) {
                vm.deleteNote(note)
                dismiss()
            } label: {
                Label("Delete Note", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var attachmentImportMenuItems: some View {
        Button {
            showingPhotoPicker = true
        } label: {
            Label("Photo Library", systemImage: "photo")
        }
        .foregroundStyle(.primary)

        Button {
            showingFileImporter = true
        } label: {
            Label("Import Image", systemImage: "square.and.arrow.down")
        }
        .foregroundStyle(.primary)
    }
}

enum NoteEditorOverflowAction: String, CaseIterable {
    case newNote
    case newFolder
    case search
    case exportMarkdown
    case exportNote
    case attachments
    case deleteNote

    static let priorityOrder: [NoteEditorOverflowAction] = [
        .search,
        .newNote,
        .newFolder,
        .exportMarkdown,
        .exportNote,
        .attachments,
        .deleteNote
    ]
}

private struct TopBarActionLayout {
    let visibleActions: [NoteEditorOverflowAction]
    let overflowActions: [NoteEditorOverflowAction]
}

private struct NoteSharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct LookupRequest: Identifiable {
    let id = UUID()
    let term: String
}

private struct TextColorSwatch: Identifiable {
    let name: String
    let uiColor: UIColor

    var id: String {
        name.lowercased()
    }

    var color: Color {
        Color(uiColor: uiColor)
    }
}

final class TextFormattingController: ObservableObject {
    fileprivate var applyTextColorHandler: ((UIColor?) -> Void)?

    func applyTextColor(_ color: UIColor?) {
        applyTextColorHandler?(color)
    }
}

final class NoteEditorToolbarBridge: ObservableObject {
    @Published var title = "Untitled"
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var isEditorFocused = false

    var editTitle: (() -> Void)?
    var undo: (() -> Void)?
    var redo: (() -> Void)?
    var newNote: (() -> Void)?
    var newFolder: (() -> Void)?
    var exportNote: (() -> Void)?
    var exportMarkdown: (() -> Void)?
    var importFromPhotoLibrary: (() -> Void)?
    var importImageFile: (() -> Void)?
    var deleteNote: (() -> Void)?

    func reset() {
        title = "Untitled"
        canUndo = false
        canRedo = false
        isEditorFocused = false
        editTitle = nil
        undo = nil
        redo = nil
        newNote = nil
        newFolder = nil
        exportNote = nil
        exportMarkdown = nil
        importFromPhotoLibrary = nil
        importImageFile = nil
        deleteNote = nil
    }
}

private struct NoteSnapshot: Equatable {
    var title: String = ""
    var content: String = ""
    var richTextContentData: Data?
    var structuralFormattingProjection: NoteStructuralFormattingProjection?
    var pinnedThoughts: [PinnedThoughtSnapshot] = []

    func replacingTitle(_ title: String) -> NoteSnapshot {
        var snapshot = self
        snapshot.title = title
        return snapshot
    }
}

private struct PinnedThoughtSnapshot: Equatable {
    let id: UUID
    let modifiedAt: Date
    let text: String
    let order: Int
    let isCollapsed: Bool
}

enum PinnedHighlightColor: String, CaseIterable, Identifiable {
    case yellow
    case mint
    case blue
    case purple
    case slate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .yellow:
            "Yellow"
        case .mint:
            "Mint"
        case .blue:
            "Blue"
        case .purple:
            "Purple"
        case .slate:
            "Slate"
        }
    }
}

enum PinnedHighlightPalette {
    static let appIconOrange = Color(red: 249 / 255, green: 167 / 255, blue: 19 / 255)
    static let highlightUIColor = UIColor(red: 250 / 255, green: 185 / 255, blue: 66 / 255, alpha: 1)
    static let textUIColor = UIColor(red: 28 / 255, green: 28 / 255, blue: 30 / 255, alpha: 1)

    static let highlight = Color(uiColor: highlightUIColor)
    static let text = Color(uiColor: textUIColor)
    static let placeholderText = Color(uiColor: textUIColor.withAlphaComponent(0.68))

    static func highlightUIColor(for color: PinnedHighlightColor) -> UIColor {
        switch color {
        case .yellow:
            highlightUIColor
        case .mint:
            UIColor(red: 122 / 255, green: 225 / 255, blue: 191 / 255, alpha: 1)
        case .blue:
            UIColor(red: 85 / 255, green: 161 / 255, blue: 238 / 255, alpha: 1)
        case .purple:
            UIColor(red: 173 / 255, green: 136 / 255, blue: 232 / 255, alpha: 1)
        case .slate:
            UIColor(red: 65 / 255, green: 78 / 255, blue: 96 / 255, alpha: 1)
        }
    }

    static func textUIColor(for color: PinnedHighlightColor) -> UIColor {
        readableTextUIColor(on: highlightUIColor(for: color))
    }

    static func placeholderTextUIColor(for color: PinnedHighlightColor) -> UIColor {
        textUIColor(for: color).withAlphaComponent(0.68)
    }

    static func highlight(for color: PinnedHighlightColor) -> Color {
        Color(uiColor: highlightUIColor(for: color))
    }

    static func text(for color: PinnedHighlightColor) -> Color {
        Color(uiColor: textUIColor(for: color))
    }

    static func placeholderText(for color: PinnedHighlightColor) -> Color {
        Color(uiColor: placeholderTextUIColor(for: color))
    }

    private static func readableTextUIColor(on background: UIColor) -> UIColor {
        let whiteContrast = contrastRatio(foreground: .white, background: background)
        let darkContrast = contrastRatio(foreground: textUIColor, background: background)
        if max(whiteContrast, darkContrast) >= 4.5 {
            return whiteContrast > darkContrast ? .white : textUIColor
        }
        let components = rgbaComponents(from: background)
        return components.luminance < 0.5 ? .white : textUIColor
    }

    private static func contrastRatio(foreground: UIColor, background: UIColor) -> CGFloat {
        let lighter = max(relativeLuminance(foreground), relativeLuminance(background))
        let darker = min(relativeLuminance(foreground), relativeLuminance(background))
        return (lighter + 0.05) / (darker + 0.05)
    }

    private static func relativeLuminance(_ color: UIColor) -> CGFloat {
        let components = rgbaComponents(from: color)
        func convert(_ component: CGFloat) -> CGFloat {
            component <= 0.03928
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
        }
        return (0.2126 * convert(components.red))
            + (0.7152 * convert(components.green))
            + (0.0722 * convert(components.blue))
    }

    private static func rgbaComponents(from color: UIColor) -> PinnedHighlightRGBAComponents {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return PinnedHighlightRGBAComponents(red: red, green: green, blue: blue, alpha: alpha)
        }

        var white: CGFloat = 0
        if color.getWhite(&white, alpha: &alpha) {
            return PinnedHighlightRGBAComponents(red: white, green: white, blue: white, alpha: alpha)
        }

        let ciColor = CIColor(color: color)
        return PinnedHighlightRGBAComponents(red: ciColor.red, green: ciColor.green, blue: ciColor.blue, alpha: ciColor.alpha)
    }
}

private struct PinnedHighlightRGBAComponents {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    var luminance: CGFloat {
        (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
    }
}

private struct KeyboardToast: Equatable {
    let message: String
}

private struct ReorderDragHandle: View {
    let payload: String
    @Binding var activePayload: String?
    let accessibilityIdentifier: String
    let onChanged: (CGPoint, CGSize) -> Void
    let onEnded: () -> Void

    var body: some View {
        ReorderGripDots()
            .frame(width: 24, height: 30)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        if activePayload == nil {
                            activePayload = payload
                        }
                        onChanged(value.location, value.translation)
                    }
                    .onEnded { _ in
                        onEnded()
                    }
            )
            .accessibilityIdentifier(accessibilityIdentifier)
            .accessibilityLabel("Reorder")
    }
}

private struct ReorderGripDots: View {
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle()
                            .fill(Color.primary.opacity(0.45))
                            .frame(width: 4, height: 4)
                    }
                }
            }
        }
        .frame(width: 24, height: 30)
    }
}

private struct ReorderInsertionIndicator: View {
    var body: some View {
        Capsule()
            .fill(Color.accentColor)
            .frame(height: 3)
            .padding(.leading, 32)
            .padding(.trailing, 8)
            .padding(.vertical, 2)
            .accessibilityHidden(true)
    }
}

private extension View {
    func reorderItemFrame(payload: String) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ReorderItemFramePreferenceKey.self,
                    value: [payload: proxy.frame(in: .global)]
                )
            }
        }
    }
}

private struct ReorderItemFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct AttachmentThumbnail: View {
    let attachment: NotePhotoAttachment
    let size: CGFloat

    var body: some View {
        if let image = UIImage(data: attachment.imageData) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                }
        } else {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.secondary.opacity(0.2))
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
        }
    }
}

private struct AttachmentStrip: View {
    let attachments: [NotePhotoAttachment]
    @Binding var isExpanded: Bool
    let backgroundColor: Color
    let onOpen: (NotePhotoAttachment) -> Void
    let onDelete: (NotePhotoAttachment) -> Void

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(attachments, id: \.id) { attachment in
                        AttachmentStripItem(
                            attachment: attachment,
                            onOpen: onOpen,
                            onDelete: onDelete
                        )
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 8) {
                Label("Attachments", systemImage: "paperclip")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text("\(attachments.count)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.2))
                    .clipShape(Capsule())
            }
        }
        .tint(.primary)
        .padding(10)
        .background(backgroundColor)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct AttachmentStripItem: View {
    let attachment: NotePhotoAttachment
    let onOpen: (NotePhotoAttachment) -> Void
    let onDelete: (NotePhotoAttachment) -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            AttachmentThumbnail(attachment: attachment, size: 64)
                .onTapGesture {
                    onOpen(attachment)
                }

            Button {
                onDelete(attachment)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.white, .black.opacity(0.7))
                    .padding(4)
            }
        }
    }
}

private struct ExpandedPhotoView: View {
    let attachment: NotePhotoAttachment
    let onDismiss: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            if let image = UIImage(data: attachment.imageData) {
                LiveTextImageView(image: image, imageID: attachment.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                    .background(Color.black)
            } else {
                ContentUnavailableView(
                    "Photo Unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text("This attachment could not be loaded.")
                )
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close Attachment")
            .padding(.top, 18)
            .padding(.trailing, 18)
        }
        .contentShape(Rectangle())
        .frame(
            minWidth: 320,
            idealWidth: 900,
            maxWidth: .infinity,
            minHeight: 320,
            idealHeight: 700,
            maxHeight: .infinity
        )
    }
}

private struct ReferenceLookupView: UIViewControllerRepresentable {
    let term: String

    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    func updateUIViewController(
        _ uiViewController: UIReferenceLibraryViewController,
        context: Context
    ) {}
}

@MainActor
private struct LiveTextImageView: UIViewRepresentable {
    let image: UIImage
    let imageID: UUID

    func makeUIView(context: Context) -> LiveTextEnabledImageView {
        LiveTextEnabledImageView(frame: .zero)
    }

    func updateUIView(_ imageView: LiveTextEnabledImageView, context: Context) {
        imageView.setAnalyzedImage(image, id: imageID)
    }
}

@MainActor
private final class LiveTextEnabledImageView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private let liveTextInteraction = ImageAnalysisInteraction()
    private let analyzer = ImageAnalyzer()
    private var analysisTask: Task<Void, Never>?
    private var sourceImage: UIImage?
    private var sourceImageID: UUID?

    override init(frame: CGRect) {
        super.init(frame: frame)

        delegate = self
        minimumZoomScale = 1.0
        maximumZoomScale = 5.0
        bouncesZoom = true
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false

        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        liveTextInteraction.preferredInteractionTypes = [.textSelection, .dataDetectors]
        imageView.addInteraction(liveTextInteraction)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if zoomScale <= minimumZoomScale + 0.0001 {
            fitImageToBounds()
        } else {
            centerImageIfNeeded()
        }
    }

    func setAnalyzedImage(_ image: UIImage, id: UUID) {
        guard sourceImageID != id else { return }

        sourceImageID = id
        sourceImage = image
        imageView.image = image
        setZoomScale(1.0, animated: false)
        fitImageToBounds()

        analysisTask?.cancel()
        analysisTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
                let analysis = try await analyzer.analyze(image, configuration: configuration)
                guard !Task.isCancelled else { return }
                liveTextInteraction.analysis = analysis
            } catch {
                liveTextInteraction.analysis = nil
            }
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageIfNeeded()
    }

    private func fitImageToBounds() {
        guard let image = sourceImage else { return }
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return }

        let widthScale = bounds.width / imageSize.width
        let heightScale = bounds.height / imageSize.height
        let scale = min(widthScale, heightScale)
        let fittedSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)

        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        contentSize = fittedSize
        centerImageIfNeeded()
    }

    private func centerImageIfNeeded() {
        let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
        let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
            x: contentSize.width * 0.5 + offsetX,
            y: contentSize.height * 0.5 + offsetY
        )
    }
}

struct SelectableTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var richTextContentData: Data?
    @Binding var structuralFormattingProjection: NoteStructuralFormattingProjection?
    let syncBridge: UIKitEditorSyncBridge
    let markdownEditorMode: MarkdownEditorMode
    let pendingPreviewFocusRequest: MarkdownPreviewFocusRequest?
    let onFocusResignationAcknowledged: (UUID) -> Void
    let keyboardFocusToggleToken: Int
    let captureSelectionToggleToken: Int
    let selectAllToggleToken: Int
    let pinSelectionToggleToken: Int
    let lookupSelectionToggleToken: Int
    let restoreContentToggleToken: Int
    let boldToggleToken: Int
    let italicToggleToken: Int
    let underlineToggleToken: Int
    let strikethroughToggleToken: Int
    let checklistToggleToken: Int
    let pasteAndMatchFormattingToggleToken: Int
    let increaseFontSizeToggleToken: Int
    let decreaseFontSizeToggleToken: Int
    let textColorToggleToken: Int
    let pendingTextUIColor: UIColor?
    let pendingTextColorUsesDefault: Bool
    let searchHighlightRange: NSRange?
    let formattingController: TextFormattingController
    let backgroundColor: UIColor
    let textColor: UIColor
    let tintColor: UIColor?
    let onContentChanged: (String, EditorRichTextContentUpdate) -> Void
    let onRemoteAttributedTextPublished: (NSAttributedString) -> Void
    let onMarkedTextEnded: () -> Void
    let onUndoManagerChanged: (UndoManager?) -> Void
    let onFormattingStateChanged: (EditorFormattingState) -> Void
    let onEditingFocusChanged: (Bool) -> Void
    let onEditorScrolled: () -> Void
    let onPinSelection: (UITextView, NSRange, NSAttributedString) -> Void
    let onLookupSelection: (String) -> Void

    func makeUIView(context: Context) -> UITextView {
        let textView = EditorTextViewFactory.makeEditorTextView(
            backgroundColor: backgroundColor,
            textColor: textColor,
            tintColor: tintColor
        )
        context.coordinator.textView = textView
        syncBridge.textView = textView
        syncBridge.publishAttributedText = onRemoteAttributedTextPublished
        syncBridge.onMarkedTextEnded = onMarkedTextEnded
        context.coordinator.installFormattingControllerHandler()
        context.coordinator.installChecklistTapRecognizer(on: textView)
        textView.delegate = context.coordinator
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        let updateUIViewSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
        os_signpost(.begin, log: EditorSelectionProfiling.log, name: "SelectableTextView.updateUIView", signpostID: updateUIViewSignpostID)
        defer {
            os_signpost(.end, log: EditorSelectionProfiling.log, name: "SelectableTextView.updateUIView", signpostID: updateUIViewSignpostID)
        }
        context.coordinator.textView = textView
        syncBridge.textView = textView
        syncBridge.publishAttributedText = onRemoteAttributedTextPublished
        syncBridge.onMarkedTextEnded = onMarkedTextEnded
        context.coordinator.formattingController = formattingController
        context.coordinator.installFormattingControllerHandler()
        context.coordinator.installChecklistTapRecognizer(on: textView)
        context.coordinator.isUpdatingUIView = true
        defer {
            context.coordinator.isUpdatingUIView = false
        }

        context.coordinator.updateEditorLayout(in: textView)
        context.coordinator.ensureEditorTypingParagraphStyle(in: textView)
        textView.backgroundColor = backgroundColor
        textView.tintColor = tintColor
        context.coordinator.defaultTextColor = textColor

        let hasPendingFormattingMutation = context.coordinator.hasPendingFormattingMutation(
            boldToggleToken: boldToggleToken,
            italicToggleToken: italicToggleToken,
            underlineToggleToken: underlineToggleToken,
            strikethroughToggleToken: strikethroughToggleToken,
            checklistToggleToken: checklistToggleToken,
            pasteAndMatchFormattingToggleToken: pasteAndMatchFormattingToggleToken,
            increaseFontSizeToggleToken: increaseFontSizeToggleToken,
            decreaseFontSizeToggleToken: decreaseFontSizeToggleToken,
            textColorToggleToken: textColorToggleToken
        )

        let boundAttributedText = context.coordinator.normalizedBoundAttributedText(
            plainText: text,
            richTextContentData: richTextContentData,
            in: textView
        )
        let synchronizationGeneration = context.coordinator.synchronizationGenerationOwner.current
        let appliedContentState = context.coordinator.appliedContentState
        let reconciliationInput = MarkdownPreviewUIKitPostResignationReconciliation.Input(
            synchronizationGeneration: synchronizationGeneration,
            isSynchronizationGenerationCurrent: synchronizationGeneration.map {
                context.coordinator.synchronizationGenerationOwner.isCurrent($0)
            } ?? true,
            nativePlainText: textView.text ?? "",
            nativeAttributedText: NSAttributedString(attributedString: textView.attributedText),
            boundPlainText: text,
            boundRichTextData: richTextContentData,
            boundAttributedText: boundAttributedText,
            appliedContentState: appliedContentState,
            nativeMatchesLatestEditorPublication: appliedContentState.ownsNativeContent(
                generation: synchronizationGeneration,
                nativePlainText: textView.text ?? ""
            ),
            restoreRequest: context.coordinator.restoreRequest(
                for: MarkdownPreviewUIKitRestoreToken(rawValue: restoreContentToggleToken),
                requestedAttributedText: boundAttributedText
            ),
            formattingState: .init(
                hasPendingNativeFormattingMutation: hasPendingFormattingMutation,
                pendingFormattingToken: hasPendingFormattingMutation ? textColorToggleToken : nil
            ),
            focusState: .init(
                isFirstResponder: textView.isFirstResponder,
                isHandlingUserFocusChange: context.coordinator.isHandlingUserFocusChange,
                isResigningForPreview: context.coordinator.isResigningForPreview,
                hasMarkedText: textView.markedTextRange != nil
            ),
            isPreviewTransitionPending: pendingPreviewFocusRequest != nil,
            isPreviewVisible: markdownEditorMode == .preview
        )
        MarkdownPreviewUIKitPostResignationReconciliation.reconcile(
            textView: textView,
            input: reconciliationInput,
            dependencies: .init(
                willApplyReplacement: {
                    context.coordinator.beginApplyingReconciledContent()
                },
                didApplyReplacement: { previousSelection in
                    context.coordinator.finishApplyingReconciledContent(
                        previousSelection: previousSelection,
                        in: textView
                    )
                },
                markRestoreHandled: { token, generation in
                    context.coordinator.markRestoreHandled(
                        token: token,
                        generation: generation
                    )
                    context.coordinator.reportUndoManagerChanged(textView.undoManager)
                },
                supersedeEditorSynchronizationForAcceptedRestore: {
                    context.coordinator.supersedeEditorSynchronizationForAcceptedRestore()
                },
                clearAppliedContentIfOwned: { generation, boundPlainText, boundRichTextData in
                    context.coordinator.clearAppliedContentIfOwned(
                        by: generation,
                        boundPlainText: boundPlainText,
                        boundRichTextData: boundRichTextData
                    )
                }
            )
        )
        context.coordinator.text = $text
        context.coordinator.richTextContentData = $richTextContentData
        context.coordinator.structuralFormattingProjection = $structuralFormattingProjection
        context.coordinator.syncBridge = syncBridge
        context.coordinator.onContentChanged = onContentChanged
        context.coordinator.onRemoteAttributedTextPublished = onRemoteAttributedTextPublished
        context.coordinator.onUndoManagerChanged = onUndoManagerChanged
        context.coordinator.onFormattingStateChanged = onFormattingStateChanged
        context.coordinator.onEditingFocusChanged = onEditingFocusChanged
        context.coordinator.onFocusResignationAcknowledged = onFocusResignationAcknowledged
        context.coordinator.onEditorScrolled = onEditorScrolled
        context.coordinator.onPinSelection = onPinSelection
        context.coordinator.onLookupSelection = onLookupSelection
        context.coordinator.applySearchHighlight(searchHighlightRange, in: textView)

        let interactionState = MarkdownPreviewInteractionPolicy.state(
            requestedMode: markdownEditorMode,
            committedMode: markdownEditorMode,
            hasPendingFocusRequest: pendingPreviewFocusRequest != nil
        )
        let commandDisposition = MarkdownPreviewCommandConsumptionPolicy.disposition(forState: interactionState)

        if commandDisposition == .consumeWithoutExecution {
            context.coordinator.keyboardFocusToggleToken = keyboardFocusToggleToken
            context.coordinator.boldToggleToken = boldToggleToken
            context.coordinator.italicToggleToken = italicToggleToken
            context.coordinator.underlineToggleToken = underlineToggleToken
            context.coordinator.strikethroughToggleToken = strikethroughToggleToken
            context.coordinator.checklistToggleToken = checklistToggleToken
            context.coordinator.pasteAndMatchFormattingToggleToken = pasteAndMatchFormattingToggleToken
            context.coordinator.increaseFontSizeToggleToken = increaseFontSizeToggleToken
            context.coordinator.decreaseFontSizeToggleToken = decreaseFontSizeToggleToken
            context.coordinator.textColorToggleToken = textColorToggleToken
            context.coordinator.captureSelectionToggleToken = captureSelectionToggleToken
            context.coordinator.selectAllToggleToken = selectAllToggleToken
            context.coordinator.pinSelectionToggleToken = pinSelectionToggleToken
            context.coordinator.lookupSelectionToggleToken = lookupSelectionToggleToken
        } else {
            if context.coordinator.captureSelectionToggleToken != captureSelectionToggleToken {
                context.coordinator.captureSelectionToggleToken = captureSelectionToggleToken
                context.coordinator.captureCurrentSelection(in: textView)
            }

            if context.coordinator.keyboardFocusToggleToken != keyboardFocusToggleToken {
                context.coordinator.keyboardFocusToggleToken = keyboardFocusToggleToken
                if !textView.isFirstResponder {
                    textView.becomeFirstResponder()
                }
            }
        }

        if let request = pendingPreviewFocusRequest, context.coordinator.activePreviewFocusRequestID != request.id {
            context.coordinator.activePreviewFocusRequestID = request.id
            if textView.isFirstResponder {
                context.coordinator.isResigningForPreview = true
                context.coordinator.pendingPreviewFocusRequestID = request.id
                MarkdownPreviewUIKitEditorResignation.resignIfOwned(textView)
            } else {
                let ack = onFocusResignationAcknowledged
                MarkdownPreviewAcknowledgmentDispatcher.dispatch(requestID: request.id) { reqID in
                    ack(reqID)
                }
            }
        }

        if context.coordinator.selectAllToggleToken != selectAllToggleToken {
            context.coordinator.selectAllToggleToken = selectAllToggleToken
            let fullLength = textView.textStorage.length
            if fullLength > 0 && textView.selectedRange.location == 0 && textView.selectedRange.length == fullLength {
                textView.selectedRange = NSRange(location: fullLength, length: 0)
            } else {
                textView.selectAll(nil)
            }
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.pinSelectionToggleToken != pinSelectionToggleToken {
            context.coordinator.pinSelectionToggleToken = pinSelectionToggleToken
            context.coordinator.pinCurrentSelection(in: textView)
        }

        if context.coordinator.lookupSelectionToggleToken != lookupSelectionToggleToken {
            context.coordinator.lookupSelectionToggleToken = lookupSelectionToggleToken
            context.coordinator.lookupCurrentSelection(in: textView)
        }

        if context.coordinator.boldToggleToken != boldToggleToken {
            context.coordinator.boldToggleToken = boldToggleToken
            context.coordinator.toggleBold(in: textView)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.italicToggleToken != italicToggleToken {
            context.coordinator.italicToggleToken = italicToggleToken
            context.coordinator.toggleItalic(in: textView)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.underlineToggleToken != underlineToggleToken {
            context.coordinator.underlineToggleToken = underlineToggleToken
            context.coordinator.toggleUnderline(in: textView)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.strikethroughToggleToken != strikethroughToggleToken {
            context.coordinator.strikethroughToggleToken = strikethroughToggleToken
            context.coordinator.toggleStrikethrough(in: textView)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.checklistToggleToken != checklistToggleToken {
            context.coordinator.checklistToggleToken = checklistToggleToken
            context.coordinator.toggleChecklistItem(in: textView)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.pasteAndMatchFormattingToggleToken != pasteAndMatchFormattingToggleToken {
            context.coordinator.pasteAndMatchFormattingToggleToken = pasteAndMatchFormattingToggleToken
            context.coordinator.pasteAndMatchDestinationFormatting(in: textView)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.increaseFontSizeToggleToken != increaseFontSizeToggleToken {
            context.coordinator.increaseFontSizeToggleToken = increaseFontSizeToggleToken
            context.coordinator.adjustFontSize(in: textView, by: 1)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.decreaseFontSizeToggleToken != decreaseFontSizeToggleToken {
            context.coordinator.decreaseFontSizeToggleToken = decreaseFontSizeToggleToken
            context.coordinator.adjustFontSize(in: textView, by: -1)
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        if context.coordinator.textColorToggleToken != textColorToggleToken {
            context.coordinator.textColorToggleToken = textColorToggleToken
            context.coordinator.applyTextColor(
                in: textView,
                color: pendingTextUIColor,
                usesDefaultColor: pendingTextColorUsesDefault
            )
            context.coordinator.reportUndoManagerChanged(textView.undoManager)
        }

        context.coordinator.normalizeTypingAttributes(in: textView)
        context.coordinator.reportFormattingState(from: textView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            formattingController: formattingController,
            syncBridge: syncBridge,
            text: $text,
            richTextContentData: $richTextContentData,
            structuralFormattingProjection: $structuralFormattingProjection,
            onContentChanged: onContentChanged,
            onRemoteAttributedTextPublished: onRemoteAttributedTextPublished,
            onUndoManagerChanged: onUndoManagerChanged,
            onFormattingStateChanged: onFormattingStateChanged,
            onEditingFocusChanged: onEditingFocusChanged,
            onEditorScrolled: onEditorScrolled,
            onPinSelection: onPinSelection,
            onLookupSelection: onLookupSelection
        )
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var formattingController: TextFormattingController
        var syncBridge: UIKitEditorSyncBridge
        var text: Binding<String>
        var richTextContentData: Binding<Data?>
        var structuralFormattingProjection: Binding<NoteStructuralFormattingProjection?>
        var onContentChanged: (String, EditorRichTextContentUpdate) -> Void
        var onRemoteAttributedTextPublished: (NSAttributedString) -> Void
        var onUndoManagerChanged: (UndoManager?) -> Void
        var onFormattingStateChanged: (EditorFormattingState) -> Void
        var onEditingFocusChanged: (Bool) -> Void
        var onFocusResignationAcknowledged: ((UUID) -> Void)?
        var onEditorScrolled: () -> Void
        var onPinSelection: (UITextView, NSRange, NSAttributedString) -> Void
        var onLookupSelection: (String) -> Void
        var defaultTextColor: UIColor = .label
        weak var textView: UITextView?
        var captureSelectionToggleToken = 0
        var keyboardFocusToggleToken = 0
        var activePreviewFocusRequestID: UUID?
        var pendingPreviewFocusRequestID: UUID?
        var isResigningForPreview = false
        var selectAllToggleToken = 0
        var pinSelectionToggleToken = 0
        var lookupSelectionToggleToken = 0
        let synchronizationGenerationOwner = MarkdownPreviewUIKitSyncGenerationOwner()
        private let restoreGenerationOwner = MarkdownPreviewUIKitRestoreGenerationOwner()
        private var pendingRestoreToken: MarkdownPreviewUIKitRestoreToken?
        private var pendingRestoreGeneration: MarkdownPreviewUIKitRestoreGeneration?
        private var lastHandledRestoreToken = MarkdownPreviewUIKitRestoreToken(rawValue: 0)
        private var lastAppliedRestoreGeneration: MarkdownPreviewUIKitRestoreGeneration?
        var boldToggleToken = 0
        var italicToggleToken = 0
        var underlineToggleToken = 0
        var strikethroughToggleToken = 0
        var checklistToggleToken = 0
        var pasteAndMatchFormattingToggleToken = 0
        var increaseFontSizeToggleToken = 0
        var decreaseFontSizeToggleToken = 0
        var textColorToggleToken = 0
        let searchHighlighter = EditorSearchHighlighter()
        private var lastReportedFormattingState: EditorFormattingState?
        private var selectionFormattingCache = EditorSelectionFormattingCache()
        private var sessionSelectionRange: NSRange?
        var lastKnownSelectionRange = NSRange(location: 0, length: 0)
        var isUpdatingUIView = false
        var isHandlingUserFocusChange = false
        private var isApplyingBoundContent = false
        private var focusAcquisitionSelectionRange: NSRange?
        private var appliedContentAwaitingBinding = MarkdownPreviewUIKitAppliedContentState()
        private weak var checklistTapRecognizer: UITapGestureRecognizer?

        init(
            formattingController: TextFormattingController,
            syncBridge: UIKitEditorSyncBridge,
            text: Binding<String>,
            richTextContentData: Binding<Data?>,
            structuralFormattingProjection: Binding<NoteStructuralFormattingProjection?>,
            onContentChanged: @escaping (String, EditorRichTextContentUpdate) -> Void,
            onRemoteAttributedTextPublished: @escaping (NSAttributedString) -> Void,
            onUndoManagerChanged: @escaping (UndoManager?) -> Void,
            onFormattingStateChanged: @escaping (EditorFormattingState) -> Void,
            onEditingFocusChanged: @escaping (Bool) -> Void,
            onEditorScrolled: @escaping () -> Void,
            onPinSelection: @escaping (UITextView, NSRange, NSAttributedString) -> Void,
            onLookupSelection: @escaping (String) -> Void
        ) {
            self.formattingController = formattingController
            self.syncBridge = syncBridge
            self.text = text
            self.richTextContentData = richTextContentData
            self.structuralFormattingProjection = structuralFormattingProjection
            self.onContentChanged = onContentChanged
            self.onRemoteAttributedTextPublished = onRemoteAttributedTextPublished
            self.onUndoManagerChanged = onUndoManagerChanged
            self.onFormattingStateChanged = onFormattingStateChanged
            self.onEditingFocusChanged = onEditingFocusChanged
            self.onEditorScrolled = onEditorScrolled
            self.onPinSelection = onPinSelection
            self.onLookupSelection = onLookupSelection
            super.init()
        }

        deinit {
            formattingController.applyTextColorHandler = nil
        }

        func installFormattingControllerHandler() {
            formattingController.applyTextColorHandler = { [weak self] color in
                guard let self, let textView = self.textView else { return }
                self.applyTextColor(in: textView, color: color)
                self.reportUndoManagerChanged(textView.undoManager)
            }
        }

        func installChecklistTapRecognizer(on textView: UITextView) {
#if DEBUG
            if EditorSelectionProfiling.disablesCustomGestures {
                if let previous = checklistTapRecognizer {
                    previous.view?.removeGestureRecognizer(previous)
                    checklistTapRecognizer = nil
                }
                return
            }
#endif
            if checklistTapRecognizer?.view === textView {
                return
            }

            if let previous = checklistTapRecognizer {
                previous.view?.removeGestureRecognizer(previous)
            }

            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleChecklistTap(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            textView.addGestureRecognizer(recognizer)
            checklistTapRecognizer = recognizer
        }

        @objc
        private func handleChecklistTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = textView else { return }

            let locationInView = recognizer.location(in: textView)
            let location = CGPoint(
                x: locationInView.x - textView.textContainerInset.left,
                y: locationInView.y - textView.textContainerInset.top
            )

            guard location.x >= 0,
                  location.x <= ChecklistItemEditor.gutterTapWidth else { return }

            let layoutManager = textView.layoutManager
            let container = textView.textContainer
            let characterIndex = layoutManager.characterIndex(
                for: location,
                in: container,
                fractionOfDistanceBetweenInsertionPoints: nil
            )
            guard characterIndex < textView.attributedText.length else { return }
            guard ChecklistItemEditor.isChecklistLine(
                at: characterIndex,
                in: textView.attributedText.string as NSString
            ) else { return }

            toggleChecklistItem(
                in: textView,
                selection: NSRange(location: characterIndex, length: 0),
                animated: true
            )
            reportUndoManagerChanged(textView.undoManager)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            syncBridge.observeMarkedTextState(textView.markedTextRange != nil)
            guard !syncBridge.isApplyingRemoteSync else { return }
            let textChangeSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.textViewDidChange", signpostID: textChangeSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.textViewDidChange", signpostID: textChangeSignpostID)
            }
            applyChecklistRendering(in: textView)
            updateEditorLayout(in: textView)
            syncContent(from: textView, serializesRichTextImmediately: false)
            markSelectionFormattingDirty(from: textView)
            reportFormattingState(from: textView)
            onUndoManagerChanged(textView.undoManager)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            syncBridge.observeMarkedTextState(textView.markedTextRange != nil)
            let selectionChangeSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.textViewDidChangeSelection", signpostID: selectionChangeSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.textViewDidChangeSelection", signpostID: selectionChangeSignpostID)
            }
            if isApplyingBoundContent {
                selectionFormattingCache.markDirty(range: safeSelectedRange(in: textView))
                return
            }

            if isHandlingUserFocusChange {
                // UIKit can emit a transient end-of-document selection while a
                // text view becomes first responder. Keep it provisional until
                // the focus pass confirms whether native click placement stuck.
                selectionFormattingCache.markDirty(range: focusAcquisitionSelectionRange ?? sessionSelectionRange ?? safeSelectedRange(in: textView))
                return
            }

            cacheSelectionFormattingRange(from: textView)
        }

        func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
            isHandlingUserFocusChange = true
            return true
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            onEditingFocusChanged(true)
            focusAcquisitionSelectionRange = safeSelectedRange(in: textView)
            RunLoop.main.perform { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.applyPendingFocusTapSelection(in: textView)
                self.reportFormattingState(from: textView)
            }
            reportFormattingState(from: textView)
            onUndoManagerChanged(textView.undoManager)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            isHandlingUserFocusChange = false
            focusAcquisitionSelectionRange = nil
            onEditingFocusChanged(false)
            updateLastKnownSelectionRange(from: textView)

            let disposition = MarkdownPreviewResignationPolicy.disposition(
                isPreviewResignation: isResigningForPreview,
                boundPlainText: text.wrappedValue,
                nativePlainText: textView.text ?? ""
            )

            switch disposition {
            case .acknowledgeWithoutPublication:
                isResigningForPreview = false
                text.wrappedValue = textView.text ?? ""
                if let requestID = pendingPreviewFocusRequestID {
                    let reqID = requestID
                    let ack = onFocusResignationAcknowledged
                    MarkdownPreviewAcknowledgmentDispatcher.dispatch(requestID: reqID) { rID in
                        ack?(rID)
                    }
                    pendingPreviewFocusRequestID = nil
                }

            case .publishFinalizedUserEditThenAcknowledge:
                isResigningForPreview = false
                let reqID = pendingPreviewFocusRequestID
                let ack = onFocusResignationAcknowledged
                pendingPreviewFocusRequestID = nil

                syncContent(from: textView) {
                    if let reqID {
                        MarkdownPreviewAcknowledgmentDispatcher.dispatch(requestID: reqID) { rID in
                            ack?(rID)
                        }
                    }
                }

            case .ordinaryEndEditing:
                syncContent(from: textView)
            }

            reportFormattingState(from: textView)
            onUndoManagerChanged(textView.undoManager)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            os_signpost(.event, log: EditorSelectionProfiling.log, name: "Coordinator.scrollViewWillBeginDragging")
            onEditorScrolled()
        }

        // Keep search highlights aligned through live scrolling, programmatic
        // scroll animation completion, and deceleration settling.
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let scrollSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.scrollViewDidScroll", signpostID: scrollSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.scrollViewDidScroll", signpostID: scrollSignpostID)
            }
            guard let textView = scrollView as? UITextView,
                  searchHighlighter.hasActiveHighlight else { return }
            searchHighlighter.reposition(in: textView)
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            guard let textView = scrollView as? UITextView,
                  searchHighlighter.hasActiveHighlight else { return }
            searchHighlighter.reposition(in: textView)
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            guard let textView = scrollView as? UITextView,
                  searchHighlighter.hasActiveHighlight else { return }
            searchHighlighter.reposition(in: textView)
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            // Legacy Catalyst keeps the desktop text edit menu; real iPhone/iPad uses app-owned controls.
            if MyRAMPlatform.isMacCatalyst {
                return UIMenu(children: suggestedActions)
            }
            return UIMenu(children: [])
        }

        func hasPendingFormattingMutation(
            boldToggleToken: Int,
            italicToggleToken: Int,
            underlineToggleToken: Int,
            strikethroughToggleToken: Int,
            checklistToggleToken: Int,
            pasteAndMatchFormattingToggleToken: Int,
            increaseFontSizeToggleToken: Int,
            decreaseFontSizeToggleToken: Int,
            textColorToggleToken: Int
        ) -> Bool {
            self.boldToggleToken != boldToggleToken
                || self.italicToggleToken != italicToggleToken
                || self.underlineToggleToken != underlineToggleToken
                || self.strikethroughToggleToken != strikethroughToggleToken
                || self.checklistToggleToken != checklistToggleToken
                || self.pasteAndMatchFormattingToggleToken != pasteAndMatchFormattingToggleToken
                || self.increaseFontSizeToggleToken != increaseFontSizeToggleToken
                || self.decreaseFontSizeToggleToken != decreaseFontSizeToggleToken
                || self.textColorToggleToken != textColorToggleToken
        }

        func toggleBold(in textView: UITextView) {
            toggleFontTrait(.traitBold, in: textView)
        }

        func toggleItalic(in textView: UITextView) {
            toggleFontTrait(.traitItalic, in: textView)
        }

        func toggleUnderline(in textView: UITextView) {
            toggleTextDecoration(in: textView, key: .underlineStyle)
        }

        func toggleStrikethrough(in textView: UITextView) {
            toggleTextDecoration(in: textView, key: .strikethroughStyle)
        }

        func toggleChecklistItem(in textView: UITextView) {
            toggleChecklistItem(in: textView, selection: textView.selectedRange, animated: false)
        }

        func pasteAndMatchDestinationFormatting(in textView: UITextView) {
            guard let pastedText = UIPasteboard.general.string,
                  !pastedText.isEmpty else { return }

            let selectedRange = safeSelectedRange(in: textView)
            let mutable = NSMutableAttributedString(attributedString: textView.attributedText)
            let replacement = EditorPasteFormatter.attributedString(
                matchingDestinationFormattingFor: pastedText,
                typingAttributes: textView.typingAttributes,
                defaultAttributes: defaultTextAttributes(for: textView)
            )
            mutable.replaceCharacters(in: selectedRange, with: replacement)
            applyAttributedText(
                mutable,
                in: textView,
                selectedRange: NSRange(location: selectedRange.location + replacement.length, length: 0)
            )
            textView.becomeFirstResponder()
        }

        private func toggleChecklistItem(in textView: UITextView, selection: NSRange, animated: Bool) {
            let mutable = NSMutableAttributedString(attributedString: textView.attributedText)
            let updatedSelection = ChecklistItemEditor.applyChecklistAction(
                in: mutable,
                selection: selection
            )
            applyAttributedText(mutable, in: textView, selectedRange: updatedSelection, animated: animated)
        }

        func adjustFontSize(in textView: UITextView, by delta: CGFloat) {
            let selectedRange = formattingActionRange(in: textView)
            let fontSizePlan = EditorFormattingCommandResolver.fontSizePlan(range: selectedRange, delta: delta)
            let fallbackFont = textView.font ?? EditorTypography.defaultTextFont

            if selectedRange.length == 0 {
                textView.typingAttributes = EditorFormattingMutationApplier.applyingFontSizePlan(
                    fontSizePlan,
                    to: textView.typingAttributes,
                    fallbackFont: fallbackFont
                )
                markSelectionFormattingDirty(from: textView)
                reportFormattingState(from: textView)
                return
            }

            let mutable = EditorFormattingMutationApplier.applyingFontSizePlan(
                fontSizePlan,
                to: textView.attributedText,
                fallbackFont: fallbackFont
            )
            applyAttributedText(mutable, in: textView, selectedRange: selectedRange)
        }

        func applyTextColor(
            in textView: UITextView,
            color: UIColor?,
            usesDefaultColor: Bool = false
        ) {
            let selectedRange = formattingActionRange(in: textView)
            let colorPlan = EditorFormattingCommandResolver.colorPlan(
                range: selectedRange,
                color: color,
                usesDefaultColor: usesDefaultColor
            )

            if selectedRange.length == 0 {
                textView.typingAttributes = EditorFormattingMutationApplier.applyingColorPlan(
                    colorPlan,
                    to: textView.typingAttributes,
                    defaultTextColor: defaultTextColor,
                    fallbackTextColor: textView.textColor
                )
                textView.becomeFirstResponder()
                markSelectionFormattingDirty(from: textView)
                reportFormattingState(from: textView)
                return
            }

            let mutable = EditorFormattingMutationApplier.applyingColorPlan(
                colorPlan,
                to: textView.attributedText,
                defaultTextColor: defaultTextColor,
                fallbackTextColor: textView.textColor
            )
            applyAttributedText(mutable, in: textView, selectedRange: selectedRange)
        }

        private func registerFormattingUndo(
            in textView: UITextView,
            previousText: NSAttributedString,
            previousSelection: NSRange
        ) {
            guard let undoManager = textView.undoManager else { return }
            let currentText = NSAttributedString(attributedString: textView.attributedText)
            let currentSelection = textView.selectedRange

            undoManager.registerUndo(withTarget: self) { target in
                target.restoreFormattingUndoState(
                    in: textView,
                    previousText: currentText,
                    previousSelection: currentSelection,
                    restoredText: previousText,
                    restoredSelection: previousSelection
                )
            }
            undoManager.setActionName("Format")
        }

        private func restoreFormattingUndoState(
            in textView: UITextView,
            previousText: NSAttributedString,
            previousSelection: NSRange,
            restoredText: NSAttributedString,
            restoredSelection: NSRange
        ) {
            applyAttributedText(
                restoredText,
                in: textView,
                selectedRange: restoredSelection,
                registersUndo: false
            )
            registerFormattingUndo(
                in: textView,
                previousText: previousText,
                previousSelection: previousSelection
            )
            reportUndoManagerChanged(textView.undoManager)
        }

        func normalizeTypingAttributes(in textView: UITextView) {
            let normalizeTypingSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.normalizeTypingAttributes", signpostID: normalizeTypingSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.normalizeTypingAttributes", signpostID: normalizeTypingSignpostID)
            }

            var typingAttributes = textView.typingAttributes
#if DEBUG
            guard !EditorSelectionProfiling.disablesChecklistRendering else {
                typingAttributes[.paragraphStyle] = ChecklistItemEditor.bodyParagraphStyle(hasChecklistItems: false)
                textView.typingAttributes = typingAttributes
                return
            }
#endif
            typingAttributes[.paragraphStyle] = ChecklistItemEditor.bodyParagraphStyle(
                hasChecklistItems: ChecklistItemEditor.containsChecklistItems(in: textView.text as NSString)
            )
            textView.typingAttributes = typingAttributes
        }

        func applySearchHighlight(_ range: NSRange?, in textView: UITextView) {
            searchHighlighter.apply(range: range, in: textView)
        }

        func syncContent(
            from textView: UITextView,
            serializesRichTextImmediately: Bool = true,
            completion: @escaping @MainActor () -> Void = {}
        ) {
            let syncSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.syncContent", signpostID: syncSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.syncContent", signpostID: syncSignpostID)
            }
            let plainText = textView.text ?? ""
            let storageText = storageAttributedText(from: textView)
            let projection = EditorStructuralFormattingAdapter.project(
                storageText,
                baseBodyFont: textView.font ?? EditorTypography.defaultTextFont,
                traitCollection: textView.traitCollection
            )
            let hasStructuralFormattingMutation =
                structuralFormattingProjection.wrappedValue != projection
            let encodedRichText: Data? = serializesRichTextImmediately
                ? RichTextContentCodec.encode(storageText)
                : nil
            let richTextBindingDisposition: MarkdownPreviewUIKitRichTextBindingDisposition =
                serializesRichTextImmediately
                    ? .replace(encodedRichText)
                    : .preserveExisting
            let richTextUpdate: EditorRichTextContentUpdate = serializesRichTextImmediately
                ? .immediate(encodedRichText)
                : .deferred(deferredRichTextContentEncoder(for: textView))

            let deps = MarkdownPreviewUIKitSyncDependencies(
                isAvailable: { [weak self, weak textView] in
                    self != nil && textView != nil
                },
                getBoundPlainText: { [weak self] in self?.text.wrappedValue ?? "" },
                getBoundRichTextData: { [weak self] in self?.richTextContentData.wrappedValue },
                setBoundPlainText: { [weak self] plain in self?.text.wrappedValue = plain },
                setBoundRichTextData: { [weak self] data in self?.richTextContentData.wrappedValue = data },
                publish: { [weak self] plain, update in
                    guard let self else { return }
                    // Publish authoritative formatting with the same generation and
                    // deferred ordering as body edits, never during updateUIView.
                    self.structuralFormattingProjection.wrappedValue = projection
                    self.onContentChanged(plain, update)
                },
                recordAppliedContentIfCurrent: { [weak self] generation, owner, plain, richTextWrite in
                    guard let self else { return false }
                    return self.appliedContentAwaitingBinding.recordAppliedContentIfCurrent(
                        generation: generation,
                        generationOwner: owner,
                        plainText: plain,
                        richTextWrite: richTextWrite
                    )
                },
                clearAppliedContentIfOwned: { [weak self] generation, boundPlainText, boundRichTextData in
                    guard let self else { return false }
                    return self.appliedContentAwaitingBinding.clearAppliedContentIfOwned(
                        by: generation,
                        boundPlainText: boundPlainText,
                        boundRichTextData: boundRichTextData
                    )
                },
                discardAppliedContentSuperseded: { [weak self] generation, owner in
                    guard let self else { return false }
                    return self.appliedContentAwaitingBinding.discardAppliedContentSuperseded(
                        by: generation,
                        generationOwner: owner
                    )
                },
                scheduleDeferred: MarkdownPreviewUIKitDeferredScheduler.enqueue
            )
            MarkdownPreviewUIKitSyncExecutor.synchronize(
                nativePlainText: plainText,
                richTextBindingDisposition: richTextBindingDisposition,
                richTextUpdate: richTextUpdate,
                requiresPublication: hasStructuralFormattingMutation,
                isUpdatingUIView: isUpdatingUIView,
                generationOwner: synchronizationGenerationOwner,
                dependencies: deps,
                completion: completion
            )
        }

        private func deferredRichTextContentEncoder(for textView: UITextView) -> DeferredRichTextContentEncoder {
            DeferredRichTextContentEncoder { [weak self, weak textView] in
                guard let self, let textView else { return nil }
                let deferredEncoderSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
                os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.deferredRichTextContentEncoder", signpostID: deferredEncoderSignpostID)
                defer {
                    os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.deferredRichTextContentEncoder", signpostID: deferredEncoderSignpostID)
                }
                return RichTextContentCodec.encode(self.storageAttributedText(from: textView))
            }
        }

        private func storageAttributedText(from textView: UITextView) -> NSAttributedString {
            let storageAttributedTextSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.storageAttributedText", signpostID: storageAttributedTextSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.storageAttributedText", signpostID: storageAttributedTextSignpostID)
            }
            let mutable = NSMutableAttributedString(attributedString: textView.attributedText)
            let fullRange = NSRange(location: 0, length: mutable.length)

            // Auto text is painted with defaultTextColor for the live editor so
            // UIKit does not show black attributed text in dark mode. Before
            // save/sync, remove that display-only color so Auto is stored as no
            // explicit foreground attribute.
            mutable.enumerateAttribute(.autoTextColorDisplay, in: fullRange) { value, range, _ in
                guard value != nil else { return }
                mutable.removeAttribute(.foregroundColor, range: range)
                stripDefaultDecorationColor(.underlineColor, in: mutable, range: range, textView: textView)
                stripDefaultDecorationColor(.strikethroughColor, in: mutable, range: range, textView: textView)
                mutable.removeAttribute(.autoTextColorDisplay, range: range)
            }
            mutable.removeAttribute(.autoTextColorDisplay, range: fullRange)

            return mutable
        }

        private func stripDefaultDecorationColor(
            _ key: NSAttributedString.Key,
            in attributedText: NSMutableAttributedString,
            range: NSRange,
            textView: UITextView
        ) {
            attributedText.enumerateAttribute(key, in: range) { value, range, _ in
                guard let color = value as? UIColor,
                      isEditorDefaultTextColor(color, in: textView) else { return }
                attributedText.removeAttribute(key, range: range)
            }
        }

        private func isEditorDefaultTextColor(_ color: UIColor, in textView: UITextView) -> Bool {
            EditorColorComparison.isApproximatelyEqual(
                color.resolvedColor(with: textView.traitCollection),
                to: defaultTextColor.resolvedColor(with: textView.traitCollection)
            )
        }

        var appliedContentState: MarkdownPreviewUIKitAppliedContentState {
            appliedContentAwaitingBinding
        }

        func supersedeEditorSynchronizationForAcceptedRestore()
            -> MarkdownPreviewUIKitSyncGeneration {
            MarkdownPreviewUIKitAcceptedRestoreSupersession.perform(
                generationOwner: synchronizationGenerationOwner,
                appliedContentState: &appliedContentAwaitingBinding
            )
        }

        func clearAppliedContentIfOwned(
            by generation: MarkdownPreviewUIKitSyncGeneration,
            boundPlainText: String,
            boundRichTextData: Data?
        ) {
            _ = appliedContentAwaitingBinding.clearAppliedContentIfOwned(
                by: generation,
                boundPlainText: boundPlainText,
                boundRichTextData: boundRichTextData
            )
        }

        func reportFormattingState(from textView: UITextView, allowsLargeSelectionScan: Bool = false) {
            let reportFormattingStateSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.reportFormattingState", signpostID: reportFormattingStateSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.reportFormattingState", signpostID: reportFormattingStateSignpostID)
            }

#if DEBUG
            if EditorSelectionProfiling.disablesFormattingUpdates {
                return
            }
#endif
            let state = EditorFormattingStateResolver.formattingState(
                from: textView,
                selectedRange: effectiveSelectionRange(in: textView),
                cache: &selectionFormattingCache,
                allowsLargeSelectionScan: allowsLargeSelectionScan
            )
            guard state != lastReportedFormattingState else { return }
            lastReportedFormattingState = state
            if isUpdatingUIView {
                RunLoop.main.perform { [weak self] in
                    guard let self, self.lastReportedFormattingState == state else { return }
                    self.onFormattingStateChanged(state)
                }
                return
            }
            onFormattingStateChanged(state)
        }

        func reportUndoManagerChanged(_ undoManager: UndoManager?) {
            if isUpdatingUIView {
                RunLoop.main.perform { [weak self] in
                    self?.onUndoManagerChanged(undoManager)
                }
                return
            }
            onUndoManagerChanged(undoManager)
        }

        func normalizedBoundAttributedText(
            plainText: String,
            richTextContentData: Data?,
            in textView: UITextView
        ) -> NSAttributedString {
            let desiredAttributedText = RichTextContentCodec.decode(
                richTextData: richTextContentData,
                plainText: plainText,
                baseFont: textView.font ?? EditorTypography.defaultTextFont
            )
            return RichTextContentCodec.normalizedForDisplay(
                desiredAttributedText,
                traitCollection: textView.traitCollection,
                defaultTextColor: defaultTextColor
            )
        }

        func beginApplyingReconciledContent() {
            isApplyingBoundContent = true
        }

        func finishApplyingReconciledContent(
            previousSelection: NSRange,
            in textView: UITextView
        ) {
            defer { isApplyingBoundContent = false }
            applyChecklistRendering(in: textView)
            let newLength = textStorageLength(in: textView)
            let restoredRange = EditorSelectionRangeResolver.clampedSelectionRange(
                previousSelection,
                textLength: newLength
            )
            restoreSelectionWithoutScrolling(restoredRange, in: textView)
            lastKnownSelectionRange = restoredRange
            reportFormattingState(from: textView)
        }

        func restoreRequest(
            for token: MarkdownPreviewUIKitRestoreToken,
            requestedAttributedText: NSAttributedString
        ) -> MarkdownPreviewUIKitPostResignationReconciliation.RestoreRequest? {
            guard token != lastHandledRestoreToken else {
                pendingRestoreToken = nil
                pendingRestoreGeneration = nil
                return nil
            }
            if pendingRestoreToken != token {
                pendingRestoreToken = token
                pendingRestoreGeneration = restoreGenerationOwner.begin()
            }
            guard let generation = pendingRestoreGeneration else { return nil }
            return .init(
                token: token,
                lastHandledToken: lastHandledRestoreToken,
                generation: generation,
                lastAppliedGeneration: lastAppliedRestoreGeneration,
                requestedAttributedText: requestedAttributedText
            )
        }

        func markRestoreHandled(
            token: MarkdownPreviewUIKitRestoreToken,
            generation: MarkdownPreviewUIKitRestoreGeneration
        ) {
            guard pendingRestoreToken == token,
                  pendingRestoreGeneration == generation else {
                return
            }
            lastHandledRestoreToken = token
            lastAppliedRestoreGeneration = generation
            pendingRestoreToken = nil
            pendingRestoreGeneration = nil
        }

        func captureCurrentSelection(in textView: UITextView) {
            let selectedRange = textView.selectedRange
            guard selectedRange.length > 0 else { return }
            lastKnownSelectionRange = selectedRange
            reportFormattingState(from: textView)
        }

        func lookupCurrentSelection(in textView: UITextView) {
            let selectedText = selectedPlainText(in: textView)

            // This function is triggered from updateUIView after SwiftUI sees
            // lookupSelectionToggleToken change. Do not mutate parent @State
            // synchronously during updateUIView; defer so the sheet presentation
            // is scheduled after the representable update completes.
            RunLoop.main.perform { [weak self] in
                self?.onLookupSelection(selectedText)
            }

            // Do not immediately refocus the editor here. Refocusing can fight
            // SwiftUI sheet presentation for the dictionary controller.
            reportFormattingState(from: textView)
        }

        func pinCurrentSelection(in textView: UITextView) {
            let selection = textView.selectedRange
            onPinSelection(textView, selection, NSAttributedString(attributedString: textView.attributedText))
        }

        private func selectedPlainText(in textView: UITextView) -> String {
            let fullText = textView.text as NSString
            let currentRange = safeSelectedRange(in: textView)
            if currentRange.length > 0,
               EditorSelectionRangeResolver.isValidRange(currentRange, textLength: fullText.length) {
                lastKnownSelectionRange = currentRange
                return fullText.substring(with: currentRange)
            }

            let cachedRange = lastKnownSelectionRange
            if cachedRange.length > 0,
               EditorSelectionRangeResolver.hasPositiveLengthResolvedRange(cachedRange, textLength: fullText.length) {
                restoreSelectionWithoutScrolling(cachedRange, in: textView)
                return fullText.substring(with: cachedRange)
            }

            return ""
        }

        func ensureEditorTypingParagraphStyle(in textView: UITextView) {
            guard textView.typingAttributes[.paragraphStyle] == nil else { return }
            var typingAttributes = textView.typingAttributes
            typingAttributes[.paragraphStyle] = ChecklistItemEditor.bodyParagraphStyle(
                hasChecklistItems: ChecklistItemEditor.containsChecklistItems(in: textView.text as NSString)
            )
            textView.typingAttributes = typingAttributes
        }

        private func defaultTextAttributes(for textView: UITextView) -> [NSAttributedString.Key: Any] {
            [
                .font: textView.font ?? EditorTypography.defaultTextFont,
                .foregroundColor: defaultTextColor,
                .paragraphStyle: ChecklistItemEditor.bodyParagraphStyle(
                    hasChecklistItems: ChecklistItemEditor.containsChecklistItems(in: textView.text as NSString)
                )
            ]
        }

        private func toggleFontTrait(_ trait: UIFontDescriptor.SymbolicTraits, in textView: UITextView) {
            let selectedRange = formattingActionRange(in: textView)
            let fallbackFont = textView.font ?? EditorTypography.defaultTextFont

            if selectedRange.length == 0 {
                let baseFont = (textView.typingAttributes[.font] as? UIFont) ?? fallbackFont
                let traitPlan = EditorFormattingCommandResolver.collapsedTraitPlan(
                    range: selectedRange,
                    baseFont: baseFont,
                    trait: trait
                )
                textView.typingAttributes = EditorFormattingMutationApplier.applyingTraitPlan(
                    traitPlan,
                    to: textView.typingAttributes,
                    fallbackFont: fallbackFont
                )
                markSelectionFormattingDirty(from: textView)
                reportFormattingState(from: textView)
                return
            }

            let attributedText = textView.attributedText ?? NSAttributedString()
            let traitPlan = EditorFormattingCommandResolver.traitPlan(
                in: attributedText,
                range: selectedRange,
                trait: trait
            )
            let mutable = EditorFormattingMutationApplier.applyingTraitPlan(
                traitPlan,
                to: attributedText,
                fallbackFont: fallbackFont
            )
            applyAttributedText(mutable, in: textView, selectedRange: selectedRange)
        }

        private func toggleTextDecoration(in textView: UITextView, key: NSAttributedString.Key) {
            let selectedRange = formattingActionRange(in: textView)

            if selectedRange.length == 0 {
                let currentValue = textView.typingAttributes[key] as? Int ?? 0
                let decorationPlan = EditorFormattingCommandResolver.collapsedDecorationPlan(
                    range: selectedRange,
                    key: key,
                    currentValue: currentValue
                )
                textView.typingAttributes = EditorFormattingMutationApplier.applyingDecorationPlan(
                    decorationPlan,
                    to: textView.typingAttributes
                )
                markSelectionFormattingDirty(from: textView)
                reportFormattingState(from: textView)
                return
            }

            let attributedText = textView.attributedText ?? NSAttributedString()
            let decorationPlan = EditorFormattingCommandResolver.decorationPlan(
                in: attributedText,
                range: selectedRange,
                key: key
            )
            let mutable = EditorFormattingMutationApplier.applyingDecorationPlan(
                decorationPlan,
                to: attributedText
            )
            applyAttributedText(mutable, in: textView, selectedRange: selectedRange)
        }

        private func applyAttributedText(
            _ attributedText: NSAttributedString,
            in textView: UITextView,
            selectedRange: NSRange,
            animated: Bool = false,
            registersUndo: Bool = true
        ) {
            let previousText = NSAttributedString(attributedString: textView.attributedText)
            let previousSelection = textView.selectedRange
            let styledText = NSMutableAttributedString(attributedString: attributedText)
            _ = ChecklistItemEditor.applyEditorRendering(in: styledText)
            let previousTypingAttributes = textView.typingAttributes

            let applyUpdates = {
                textView.attributedText = styledText
                self.restoreSelectionWithoutScrolling(selectedRange, in: textView)
                if selectedRange.length == 0 {
                    textView.typingAttributes = previousTypingAttributes
                }
                self.updateEditorLayout(in: textView)
            }

            if animated {
                UIView.transition(
                    with: textView,
                    duration: 0.16,
                    options: [.transitionCrossDissolve, .allowUserInteraction]
                ) {
                    applyUpdates()
                }
            } else {
                applyUpdates()
            }

            lastKnownSelectionRange = selectedRange
            syncContent(from: textView)
            if registersUndo {
                registerFormattingUndo(
                    in: textView,
                    previousText: previousText,
                    previousSelection: previousSelection
                )
            }
            markSelectionFormattingDirty(from: textView)
            reportFormattingState(from: textView)
        }

        func applyChecklistRendering(in textView: UITextView) {
#if DEBUG
            if EditorSelectionProfiling.disablesChecklistRendering {
                return
            }
#endif
            let checklistRenderingSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.applyChecklistRendering", signpostID: checklistRenderingSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.applyChecklistRendering", signpostID: checklistRenderingSignpostID)
            }
            let mutable = NSMutableAttributedString(attributedString: textView.attributedText)
            guard ChecklistItemEditor.applyEditorRendering(in: mutable) else {
                updateEditorLayout(in: textView)
                return
            }

            let selectedRange = textView.selectedRange
            textView.attributedText = mutable
            updateEditorLayout(in: textView)
            let newLength = textStorageLength(in: textView)
            let safeRange = EditorSelectionRangeResolver.clampedRenderedSelectionRange(
                selectedRange,
                textLength: newLength
            )
            restoreSelectionWithoutScrolling(safeRange, in: textView)
            lastKnownSelectionRange = safeRange
        }

        func updateEditorLayout(in textView: UITextView) {
#if DEBUG
            if EditorSelectionProfiling.disablesChecklistRendering {
                return
            }
#endif
            let editorLayoutSignpostID = OSSignpostID(log: EditorSelectionProfiling.log)
            os_signpost(.begin, log: EditorSelectionProfiling.log, name: "Coordinator.updateEditorLayout", signpostID: editorLayoutSignpostID)
            defer {
                os_signpost(.end, log: EditorSelectionProfiling.log, name: "Coordinator.updateEditorLayout", signpostID: editorLayoutSignpostID)
            }
            let hasChecklistItems = ChecklistItemEditor.containsChecklistItems(in: textView.text as NSString)
            let desiredInsets = ChecklistItemEditor.textContainerInsets(hasChecklistItems: hasChecklistItems)
            if textView.textContainerInset != desiredInsets {
                textView.textContainerInset = desiredInsets
            }
        }

        private func effectiveSelectionRange(in textView: UITextView) -> NSRange {
            let currentRange = textView.selectedRange
            let fullLength = textStorageLength(in: textView)
            if let policyRange = EditorFocusSelectionPolicy.cachedSelectionRange(
                currentRange: currentRange,
                isFirstResponder: textView.isFirstResponder,
                cachedRange: lastKnownSelectionRange,
                textLength: fullLength
            ) {
                return policyRange
            }

            return currentRange
        }

        private func formattingActionRange(in textView: UITextView) -> NSRange {
            let currentRange = safeSelectedRange(in: textView)
            let fullLength = textStorageLength(in: textView)
            guard let policyRange = EditorFocusSelectionPolicy.cachedSelectionRange(
                currentRange: currentRange,
                isFirstResponder: textView.isFirstResponder,
                cachedRange: lastKnownSelectionRange,
                textLength: fullLength
            ) else {
                return currentRange
            }

            if policyRange == currentRange {
                lastKnownSelectionRange = currentRange
                return currentRange
            }

            restoreSelectionWithoutScrolling(policyRange, in: textView)
            return policyRange
        }

        private func updateLastKnownSelectionRange(from textView: UITextView) {
            let range = safeSelectedRange(in: textView)
            if EditorFocusSelectionPolicy.shouldCacheSelection(range: range, isFirstResponder: textView.isFirstResponder) {
                lastKnownSelectionRange = range
                sessionSelectionRange = range
            }
        }

        private func cacheSelectionFormattingRange(from textView: UITextView) {
            let range = safeSelectedRange(in: textView)
            if EditorFocusSelectionPolicy.shouldCacheSelection(range: range, isFirstResponder: textView.isFirstResponder) {
                lastKnownSelectionRange = range
                sessionSelectionRange = range
            }
            // Selection drags can fire hundreds of callbacks. Keep the live
            // callback to cached range bookkeeping; formatting is refreshed on
            // demand by commands and focus changes.
            selectionFormattingCache.markDirty(range: range)
        }

        private func markSelectionFormattingDirty(from textView: UITextView) {
            selectionFormattingCache.markDirty(range: effectiveSelectionRange(in: textView))
        }

        private func applyPendingFocusTapSelection(in textView: UITextView) {
            let currentRange = textView.selectedRange
            let decision = EditorFocusSelectionPolicy.focusRestoreDecision(
                currentRange: currentRange,
                focusAcquisitionRange: focusAcquisitionSelectionRange,
                sessionRange: sessionSelectionRange,
                textLength: textStorageLength(in: textView)
            )

            switch decision {
            case let .restoreSessionFallback(fallbackRange):
                restoreSelectionWithoutScrolling(fallbackRange, in: textView)
                lastKnownSelectionRange = fallbackRange
            case let .restoreFocusAcquisition(focusAcquisitionSelectionRange):
                restoreSelectionWithoutScrolling(focusAcquisitionSelectionRange, in: textView)
                lastKnownSelectionRange = focusAcquisitionSelectionRange
                sessionSelectionRange = focusAcquisitionSelectionRange
            case .acceptCurrent:
                updateLastKnownSelectionRange(from: textView)
            }
            self.focusAcquisitionSelectionRange = nil
            isHandlingUserFocusChange = false
        }

        private func safeSelectedRange(in textView: UITextView) -> NSRange {
            EditorSelectionRangeResolver.clampedSelectionRange(
                textView.selectedRange,
                textLength: textStorageLength(in: textView)
            )
        }

        private func restoreSelectionWithoutScrolling(_ range: NSRange, in textView: UITextView) {
            let previousOffset = textView.contentOffset
            restoreSelection(range, preserving: previousOffset, in: textView)
        }

        private func restoreSelection(_ range: NSRange, preserving contentOffset: CGPoint, in textView: UITextView) {
            textView.selectedRange = range
            textView.setContentOffset(contentOffset, animated: false)
        }

        private func textStorageLength(in textView: UITextView) -> Int {
            textView.textStorage.length
        }

    }
}

struct ChromeActionBar<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle
    let cornerRadius: CGFloat
    let content: Content

    init(
        style: EditorChromeStyle,
        cornerRadius: CGFloat = 12,
        @ViewBuilder content: () -> Content
    ) {
        self.style = style
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 8) {
            content
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background {
            if style == .chromeAccent {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(chromeAccentGradient(for: colorScheme))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(style.toolbarFillColor)
            }
        }
        .overlay {
            if style == .chromeAccent {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(chromeAccentToolbarTrimGradient(for: colorScheme), lineWidth: 0.9)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(style.toolbarStrokeColor, lineWidth: 1)
            }
        }
    }
}

private struct ChromeEditorTrim: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle

    func body(content: Content) -> some View {
        content
            .overlay {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(chromeAccentTrimGradient(for: colorScheme), lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .inset(by: 3)
                        .stroke(Color.white.opacity(colorScheme == .dark ? 0.10 : 0.42), lineWidth: 0.8)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: style.isChromeAccent ? Color.black.opacity(colorScheme == .dark ? 0.28 : 0.10) : .clear,
                radius: style.isChromeAccent ? 12 : 0,
                x: 0,
                y: style.isChromeAccent ? 6 : 0
            )
    }
}

private struct ChromeControlPlate: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle
    var isActive = false
    var cornerRadius: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .background {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(chromeAccentControlGradient(for: colorScheme, isActive: isActive))
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(isActive ? Color.primary.opacity(0.18) : style.toolbarControlFillColor)
                }
            }
            .overlay {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(chromeAccentStrokeColor(for: colorScheme), lineWidth: 0.75)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct ChromePinnedPanel: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle

    func body(content: Content) -> some View {
        content
            .background {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(chromeAccentGradient(for: colorScheme))
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                }
            }
            .overlay {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(chromeAccentToolbarTrimGradient(for: colorScheme), lineWidth: 0.9)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(
                color: style.isChromeAccent ? Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08) : .clear,
                radius: style.isChromeAccent ? 8 : 0,
                x: 0,
                y: style.isChromeAccent ? 4 : 0
            )
    }
}

private struct ChromePinnedSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle
    let pinnedColor: PinnedHighlightColor

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(PinnedHighlightPalette.highlight(for: pinnedColor))
                    .overlay {
                        if style.isChromeAccent {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(chromeAccentPinnedShineGradient(for: colorScheme))
                                .blendMode(.screen)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            .overlay {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(chromeAccentPinnedStrokeColor(for: colorScheme), lineWidth: 1)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct ChromePinnedBadge: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle
    let pinnedColor: PinnedHighlightColor

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(PinnedHighlightPalette.highlight(for: pinnedColor))
                    .overlay {
                        if style.isChromeAccent {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(chromeAccentPinnedShineGradient(for: colorScheme))
                                .blendMode(.screen)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .overlay {
                if style.isChromeAccent {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(chromeAccentPinnedStrokeColor(for: colorScheme), lineWidth: 1)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(
                color: style.isChromeAccent ? Color.black.opacity(colorScheme == .dark ? 0.20 : 0.08) : .clear,
                radius: style.isChromeAccent ? 5 : 0,
                x: 0,
                y: style.isChromeAccent ? 2 : 0
            )
    }
}

private struct ChromeCountBadge: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let style: EditorChromeStyle

    func body(content: Content) -> some View {
        content
            .background {
                if style.isChromeAccent {
                    Capsule().fill(chromeAccentControlGradient(for: colorScheme))
                } else {
                    Capsule().fill(Color.secondary.opacity(0.18))
                }
            }
            .overlay {
                if style.isChromeAccent {
                    Capsule()
                        .stroke(chromeAccentStrokeColor(for: colorScheme), lineWidth: 0.7)
                }
            }
            .clipShape(Capsule())
    }
}

func chromeAccentGradient(for colorScheme: ColorScheme) -> LinearGradient {
    if colorScheme == .dark {
        return LinearGradient(
            colors: [
                Color(red: 0.34, green: 0.35, blue: 0.39),
                Color(red: 0.19, green: 0.20, blue: 0.23),
                Color(red: 0.30, green: 0.31, blue: 0.35)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    return LinearGradient(
        colors: [
            Color(red: 0.95, green: 0.95, blue: 0.96),
            Color(red: 0.81, green: 0.82, blue: 0.85),
            Color(red: 0.92, green: 0.92, blue: 0.94)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

func chromeAccentControlGradient(for colorScheme: ColorScheme, isActive: Bool = false) -> LinearGradient {
    if colorScheme == .dark {
        return LinearGradient(
            colors: [
                Color(red: isActive ? 0.44 : 0.39, green: isActive ? 0.45 : 0.40, blue: isActive ? 0.50 : 0.45),
                Color(red: isActive ? 0.25 : 0.21, green: isActive ? 0.26 : 0.22, blue: isActive ? 0.30 : 0.26),
                Color(red: isActive ? 0.38 : 0.33, green: isActive ? 0.39 : 0.34, blue: isActive ? 0.44 : 0.39)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    return LinearGradient(
        colors: [
            Color(red: isActive ? 1.00 : 0.98, green: isActive ? 1.00 : 0.98, blue: isActive ? 1.00 : 0.99),
            Color(red: isActive ? 0.74 : 0.79, green: isActive ? 0.76 : 0.81, blue: isActive ? 0.82 : 0.86),
            Color(red: isActive ? 0.96 : 0.93, green: isActive ? 0.97 : 0.94, blue: isActive ? 1.00 : 0.96)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

func chromeAccentTrimGradient(for colorScheme: ColorScheme) -> LinearGradient {
    if colorScheme == .dark {
        return LinearGradient(
            colors: [
                Color.white.opacity(0.30),
                Color(red: 0.36, green: 0.38, blue: 0.43).opacity(0.70),
                Color.black.opacity(0.35)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    return LinearGradient(
        colors: [
            Color.white.opacity(0.92),
            Color(red: 0.63, green: 0.66, blue: 0.72).opacity(0.82),
            Color.white.opacity(0.64)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

func chromeAccentToolbarTrimGradient(for colorScheme: ColorScheme) -> LinearGradient {
    if colorScheme == .dark {
        return LinearGradient(
            colors: [
                Color.black.opacity(0.38),
                Color.white.opacity(0.32),
                Color.black.opacity(0.30)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    return LinearGradient(
        colors: [
            Color(red: 0.56, green: 0.58, blue: 0.64).opacity(0.78),
            Color.white.opacity(0.94),
            Color(red: 0.62, green: 0.64, blue: 0.70).opacity(0.72)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

func chromeAccentStrokeColor(for colorScheme: ColorScheme) -> Color {
    Color.white.opacity(colorScheme == .dark ? 0.22 : 0.44)
}

func chromeAccentPinnedStrokeColor(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
        ? Color.white.opacity(0.26)
        : Color(red: 0.60, green: 0.62, blue: 0.68).opacity(0.78)
}

@MainActor
final class EditorContentSyncCompletionGate {
    private var didComplete = false
    private let completion: @MainActor () -> Void

    init(completion: @escaping @MainActor () -> Void) {
        self.completion = completion
    }

    func complete() {
        guard !didComplete else { return }
        didComplete = true
        completion()
    }

    deinit {
        if !didComplete {
            let comp = completion
            Task { @MainActor in
                comp()
            }
        }
    }
}

func chromeAccentPinnedShineGradient(for colorScheme: ColorScheme) -> LinearGradient {
    LinearGradient(
        colors: [
            Color.white.opacity(colorScheme == .dark ? 0.06 : 0.14),
            Color.white.opacity(colorScheme == .dark ? 0.22 : 0.36),
            Color.white.opacity(colorScheme == .dark ? 0.02 : 0.07)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

/// A real control with SwiftUI chrome and a stable UIKit primary action.
private final class EditorActionButton: UIButton {
    override func accessibilityActivate() -> Bool {
        guard isEnabled, isUserInteractionEnabled, !isHidden, window != nil else { return false }
        sendActions(for: .primaryActionTriggered)
        return true
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.55 : 1 }
    }
}

struct NativeEditorButton<Label: View>: UIViewRepresentable {
    let identifier: String
    let title: String
    let value: String?
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.isEnabled) private var enabled

    init(identifier: String, title: String, value: String? = nil, selected: Bool = false,
         action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.identifier = identifier
        self.title = title
        self.value = value
        self.selected = selected
        self.action = action
        self.label = label
    }

    final class Coordinator {
        var action: (() -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = EditorActionButton(frame: .zero)
        button.isAccessibilityElement = true
        button.addAction(UIAction { [weak coordinator = context.coordinator, weak button] _ in
            guard button?.isEnabled == true else { return }
            coordinator?.action?()
        }, for: .primaryActionTriggered)
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        guard let content = uiView.subviews.first(where: { $0 is UIContentView }) else { return nil }
        let target = CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
        return content.systemLayoutSizeFitting(target, withHorizontalFittingPriority: proposal.width == nil ? .fittingSizeLevel : .required,
                                              verticalFittingPriority: proposal.height == nil ? .fittingSizeLevel : .required)
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = enabled
        button.isSelected = selected
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = title
        button.accessibilityValue = value
        button.accessibilityTraits = [.button]
        if selected { button.accessibilityTraits.insert(.selected) }
        if !enabled { button.accessibilityTraits.insert(.notEnabled) }
        let configuration = UIHostingConfiguration { label().disabled(!enabled) }.margins(.all, 0)
        if let content = button.subviews.first(where: { $0 is UIContentView }) as? UIContentView {
            content.configuration = configuration
        } else {
            let content = configuration.makeContentView()
            content.isUserInteractionEnabled = false
            content.frame = button.bounds
            content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            button.addSubview(content)
        }
    }
}

struct NativeEditorPanel<Content: View>: UIViewRepresentable {
    let identifier: String
    var fitsProposedWidth = false
    @ViewBuilder let content: () -> Content

    func makeUIView(context: Context) -> UIView {
        let panel = UIHostingConfiguration { content() }.margins(.all, 0).makeContentView()
        panel.accessibilityIdentifier = identifier
        return panel
    }

    func updateUIView(_ panel: UIView, context: Context) {
        (panel as? UIContentView)?.configuration = UIHostingConfiguration { content() }.margins(.all, 0)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        guard fitsProposedWidth, let width = proposal.width, width.isFinite else { return nil }
        guard width > 0 else { return .zero }
        // Measure hosted SwiftUI content at the allocated width, not its
        // unconstrained intrinsic width. Preserve the full wrapped height.
        let size = uiView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: width, height: ceil(size.height))
    }
}
