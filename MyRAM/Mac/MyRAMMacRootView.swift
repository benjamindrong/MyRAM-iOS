#if os(macOS)
import AppKit
import SwiftUI

@MainActor
enum MyRAMMacProcessSyncCompositionRoot {
    static let conflictStore = SyncConflictStore()
    static let syncController = MacSyncBatchController(
        context: PersistenceManager.shared.context,
        conflictStore: conflictStore,
        startsNetworking: false
    )
}

#if DEBUG
@MainActor
private enum PhysicalSyncVerificationClaim {
    static var started = false
}
private enum PhysicalSyncVerificationFailure: Error {
    case timeout(String)
}
#endif

struct MyRAMMacRootView: View {
    @StateObject private var startupCoordinator = MacStartupCoordinator()
    @StateObject private var syncController: MacSyncBatchController
    @StateObject private var editorSyncBridge = MacEditorSyncBridge()
    @StateObject private var formattingController = MacFormattingController()
    @State private var syncConvergenceCoordinator: MacSyncConvergenceCoordinator?
    @State private var notes: [Note] = []
    @State private var selectedNoteID: UUID?
    @State private var attributedText = NSAttributedString(string: "")
    @State private var draftTitle = ""
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saveTask: Task<Void, Never>?
    @State private var hasUnsavedChanges = false
    @State private var editorRevision = UUID()
    @State private var saveSingleFlight = MacNoteSaveSingleFlight()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarCollapseState: MacSidebarCollapsePolicy.CollapseState = .expanded
    @State private var isApplyingAutomaticVisibilityChange = false
    @State private var isExpandingWindowForSidebar = false
    @EnvironmentObject private var externalImportCoordinator: MacMarkdownExternalImportCoordinator
    @EnvironmentObject private var externalOpenDispatcher: MyRAMExternalOpenDispatcher
    @EnvironmentObject private var widgetCoordinator: MyRAMWidgetHostCoordinator
    /// Stable in-memory identity for this scene. Used only to associate an
    /// external Open With URL with the scene that received it. Not persisted.
    @State private var markdownSceneID = UUID()
    @State private var fileOperationState = MacSceneLocalFileOperationState()
    @State private var activeExternalFileRequestID: UUID?

    init() {
        _syncController = StateObject(wrappedValue: MyRAMMacProcessSyncCompositionRoot.syncController)
    }

    private var syncConflictStore: SyncConflictStore {
        syncController.conflictStore
    }

    // MYR-195 Slice 2: scene-local mode state. Not persisted, not Codable, not added to Note.
    // Each window/scene owns its mode independently.
    @State private var markdownEditorMode: MarkdownEditorMode = .edit
    /// Scene-local presentation state shared by Edit and Preview. It is never persisted.
    @State private var noteViewZoom: CGFloat = MacNoteViewZoom.actualSize
    // Resign-only seam forwarded to MacTextViewRepresentable. Incrementing causes the text
    // view to relinquish first responder without save, flush, or onTextChanged.
    @State private var macResignFocusToggleToken = 0

    var body: some View {
        Group {
            switch startupCoordinator.state {
            case .idle, .running:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.red)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                readyContent
            }
        }
        .frame(minWidth: 260, minHeight: 280)
        .onAppear {
            startupCoordinator.startIfNeeded(actions: startupActions)
        }
        .onDisappear {
            Task { await flushPendingSave() }
        }
        .onOpenURL { url in
            _ = externalOpenDispatcher.enqueue(url: url, platform: .macOS)
            drainPendingExternalOpenRequestsIfReady()
        }
        .onChange(of: startupCoordinator.state) { _, _ in
            drainPendingExternalOpenRequestsIfReady()
        }
        .onChange(of: externalImportCoordinator.revision) { _, _ in
            drainPendingExternalOpenRequestsIfReady()
        }
        .onChange(of: syncController.pinnedTextRevision) { _, _ in
            // Marker-only refresh never reloads the body buffer or title draft.
            refreshNotesAfterSave()
        }
        .focusedSceneValue(\.markdownCommandActions, markdownCommandActions)
        .focusedSceneValue(\.macFormattingActions, macFormattingActions)
        .focusedSceneValue(\.macNoteViewZoom, $noteViewZoom)
        .alert(
            "Markdown File Error",
            isPresented: Binding(
                get: { externalImportCoordinator.shouldPresentError(in: markdownSceneID) },
                set: { isPresented in
                    if !isPresented {
                        externalImportCoordinator.acknowledgeError(sceneID: markdownSceneID)
                        completeActiveExternalFileRequest()
                        drainPendingExternalOpenRequestsIfReady()
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(externalImportCoordinator.pendingError?.message ?? "")
        }
        .alert(
            "Markdown File Error",
            isPresented: Binding(
                get: { fileOperationState.panelErrorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        fileOperationState.clearPanelError()
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(fileOperationState.panelErrorMessage ?? "")
        }
    }

    private var readyContent: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MacNoteListView(
                notes: notes,
                selectedNoteID: selectedNoteID,
                syncController: syncController,
                widgetCoordinator: widgetCoordinator,
                conflictStore: syncConflictStore,
                resolveConflict: resolveMacSyncConflict,
                onSelect: selectNote,
                onCreateNote: createNote
            )
        } detail: {
            selectedNoteEditor
        }
        .navigationSplitViewStyle(.balanced)
        #if DEBUG
        .task { await runPhysicalSyncVerificationIfRequested() }
        #endif
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            handleWidthChange(width)
        }
        .onChange(of: columnVisibility) { _, newValue in
            handleColumnVisibilityChange(newValue)
        }
    }

    private var selectedNoteEditor: MacNoteEditorView {
        let pinSelection: ((UUID) throws -> MacPinSelectionAction)?
        let unpin: ((UUID, MacLegacyOutboundOwner.PinPreimage) async throws -> Void)?
        if SyncPinnedTextTransferTransportCapability.isEnabled {
            pinSelection = { noteID in try self.pinSelectedBodyText(noteID) }
            unpin = { noteID, pin in try await self.unpinBodyText(noteID, pin) }
        } else {
            pinSelection = nil
            unpin = nil
        }
        return MacNoteEditorView(
            note: selectedNote,
            title: macTitleBinding,
            attributedText: $attributedText,
            markdownEditorMode: macModeBinding,
            syncBridge: editorSyncBridge,
            formattingController: formattingController,
            loadError: loadError,
            saveError: saveError,
            onTextChanged: scheduleSave,
            resignFocusToggleToken: macResignFocusToggleToken,
            noteViewZoom: noteViewZoom,
            pinnedTextEnabled: syncController.applicationSyncEnabled,
            mutatePinnedText: performPinnedTextMutation,
            pinSelection: pinSelection,
            unpin: unpin,
            pinHasConflict: { pinID in
                syncConflictStore.hasActiveConflict(entityType: .pinnedThought, entityID: pinID, field: .pinnedText)
            }
        )
    }

    #if DEBUG
    /// Drive the existing scene's edit/save owner in the signed isolated Test Host.
    /// Never directly change storage, batch queues or acknowledgement state.
    @MainActor
    private func runPhysicalSyncVerificationIfRequested() async {
        let env = ProcessInfo.processInfo.environment
        guard Bundle.main.bundleIdentifier == "com.northsignalstudio.myram.mac.myr227.test.verification",
              let token = env["MYRAM_PHYSICAL_SYNC_TOKEN"],
              token.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              let phase = env["MYRAM_PHYSICAL_SYNC_PHASE"],
              ["roundtrip", "restore", "pintransfer", "pinreconnect"].contains(phase),
              let candidate = env["MYRAM_PHYSICAL_SYNC_CANDIDATE"],
              candidate.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
              MyRAMSyncRuntimeConfiguration.current().applicationSyncEnabled,
              MyRAMSyncRuntimeConfiguration.current().testHostCandidate() == candidate,
              !PhysicalSyncVerificationClaim.started else { return }
        PhysicalSyncVerificationClaim.started = true

        func emit(_ event: String, _ fields: [String: String] = [:]) {
            var record = fields
            record["event"] = event
            record["token"] = token
            record["candidate"] = candidate
            record["pid"] = String(ProcessInfo.processInfo.processIdentifier)
            if let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys) {
                FileHandle.standardOutput.write(Data("MYRAM_PHYSICAL_SYNC ".utf8) + data + Data("\n".utf8))
            }
        }
        func title(_ step: String) -> String { "Sync \(token) \(step)" }
        let initial = "Sync \(token) body"
        let combined = initial + " Mac"
        let insertion = " iPhone"
        func validSourceEdit(_ body: String) -> Bool {
            body.utf8.count == combined.utf8.count + insertion.utf8.count
                && body.replacingOccurrences(of: insertion, with: "") == combined
        }
        func wait(_ label: String, until condition: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(180))
            while !condition() {
                guard clock.now < deadline else {
                    throw PhysicalSyncVerificationFailure.timeout(label)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func presented(_ id: UUID, _ expectedTitle: String, _ body: String) -> Bool {
            selectedNoteID == id && selectedNote?.title == expectedTitle
                && selectedNote?.content == body && draftTitle == expectedTitle
                && attributedText.string == body && !hasUnsavedChanges
                && editorSyncBridge.textView?.string == body
        }
        func drained() -> Bool {
            let lines = Set(syncController.readOnlySyncDiagnostics.split(separator: "\n").map(String.init))
            return ["unsent_count=0", "pending_incoming_count=0",
                    "pending_local_obligation_count=0", "pending_incoming_transport_count=0",
                    "processing_incoming=false"].allSatisfy { lines.contains($0) }
        }
        func emitState(_ event: String) {
            emit(event, ["title": draftTitle, "body": attributedText.string])
        }

        do {
            if phase == "pintransfer" || phase == "pinreconnect" {
                try await runPhysicalPinnedTextVerification(phase: phase, token: token, env: env,
                    emit: emit, wait: wait, drained: drained)
                return
            }
            if phase == "restore" {
                guard let final = env["MYRAM_PHYSICAL_SYNC_EXPECTED_BODY"], validSourceEdit(final),
                      let note = notes.first(where: { $0.title == title("E") }),
                      note.content == final else {
                    throw PhysicalSyncVerificationFailure.timeout("final note at fresh startup")
                }
                selectNote(note)
                try await wait("restored editor") { presented(note.id, title("E"), final) }
                let diagnostics = syncController.readOnlySyncDiagnostics
                guard diagnostics.split(separator: "\n").contains("mc_session_connected_count=0"),
                      drained() else {
                    throw PhysicalSyncVerificationFailure.timeout("offline restoration and drained queues")
                }
                emit("restored", ["title": draftTitle, "body": attributedText.string, "diagnostics": diagnostics])
                return
            }
            guard !notes.contains(where: { $0.title.hasPrefix("Sync \(token) ") }) else {
                throw PhysicalSyncVerificationFailure.timeout("fresh unique fixture")
            }
            emit("ready", ["device": MacSyncDeviceIdentityProvider().currentIdentity().id.uuidString])
            try await wait("iPhone-created synthetic note") {
                notes.contains { $0.title == title("A") && $0.content == initial }
            }
            let matches = notes.filter { $0.title == title("A") && $0.content == initial }
            guard matches.count == 1, let note = matches.first else {
                throw PhysicalSyncVerificationFailure.timeout("unique synthetic note")
            }
            selectNote(note)
            try await wait("initial editor") { presented(note.id, title("A"), initial) }
            emitState("seed-received")

            macTitleBinding.wrappedValue = title("B")
            try await wait("Mac title-only save") { presented(note.id, title("B"), initial) }
            emitState("mac-title-saved")
            try await wait("iPhone title-only convergence") { presented(note.id, title("C"), initial) }
            emitState("iphone-title-received")

            // Both edits enter the existing debounce/revision owner before yielding.
            guard let editor = editorSyncBridge.textView, editor.string == initial else {
                throw PhysicalSyncVerificationFailure.timeout("native editor ownership")
            }
            macTitleBinding.wrappedValue = title("D")
            editor.insertText(" Mac", replacementRange: NSRange(location: initial.utf16.count, length: 0))
            try await wait("Mac combined save") { presented(note.id, title("D"), combined) }
            emitState("mac-combined-saved")
            try await wait("iPhone combined convergence") {
                guard let body = selectedNote?.content, validSourceEdit(body) else { return false }
                return presented(note.id, title("E"), body)
            }
            let final = attributedText.string
            emitState("iphone-combined-received")
            try await wait("Mac durable queue drainage") {
                drained() && presented(note.id, title("E"), final)
            }
            emit("drained", ["title": draftTitle, "body": attributedText.string,
                             "diagnostics": syncController.readOnlySyncDiagnostics])
        } catch {
            emit("failed", ["reason": String(describing: error)])
        }
    }

    /// MYR-226 live acceptance. Drives only the production editor actions
    /// (formatting command, Pin Selection, Delete) and observes convergence;
    /// never writes storage, queues or acknowledgement state directly.
    @MainActor
    private func runPhysicalPinnedTextVerification(
        phase: String, token: String, env: [String: String],
        emit: (String, [String: String]) -> Void,
        wait: (String, () -> Bool) async throws -> Void,
        drained: @escaping () -> Bool
    ) async throws {
        let title = "Pin \(token)"
        let initial = "Alpha 🌱 Beta Gamma"
        let macPin = "🌱 Beta "
        func note() -> Note? {
            let matches = notes.filter { $0.title == title }
            return matches.count == 1 ? matches.first : nil
        }
        func pins() -> [String] {
            (note()?.pinnedThoughts ?? []).sorted { $0.order < $1.order }.map(\.text)
        }
        func body() -> String { attributedText.string }
        func settled(_ expected: String) -> Bool {
            guard let note = note() else { return false }
            return selectedNoteID == note.id && note.content == expected && body() == expected
                && editorSyncBridge.textView?.string == expected && !hasUnsavedChanges
        }
        // Formatting outside every moved range must survive each remote
        // transfer, and formatting inside the moved text must move with it.
        func gammaBold() -> Bool { bodyWordBold("Gamma") }
        func betaBold() -> Bool { bodyWordBold("Beta") }
        func pinBetaBold() -> Bool {
            guard let pin = note()?.pinnedThoughts.first, let formatting = pin.formatting else { return false }
            let range = (pin.text as NSString).range(of: "Beta")
            guard range.location != NSNotFound else { return false }
            return formatting.runs.contains {
                $0.startUTF16Offset <= range.location
                    && range.location + range.length <= $0.startUTF16Offset + $0.utf16Length
                    && $0.assignments.contains(.init(key: .bold, value: .enabled))
            }
        }
        func bodyWordBold(_ word: String) -> Bool {
            let text = attributedText.string as NSString
            let range = text.range(of: word)
            guard range.location != NSNotFound else { return false }
            var bold = true
            attributedText.enumerateAttribute(.font, in: range) { value, _, _ in
                let font = value as? NSFont
                if font?.fontDescriptor.symbolicTraits.contains(.bold) != true { bold = false }
            }
            return bold
        }
        // A move removes exactly one occurrence of the pinned characters.
        func removedOnce(_ before: String, _ pin: String, _ after: String) -> Bool {
            var search = before.startIndex..<before.endIndex
            while let found = before.range(of: pin, range: search) {
                var candidate = before
                candidate.removeSubrange(found)
                if candidate == after { return true }
                search = before.index(after: found.lowerBound)..<before.endIndex
            }
            return false
        }
        func state(_ event: String, _ extra: [String: String] = [:]) {
            var fields = extra
            fields["title"] = title
            fields["body"] = body()
            fields["pins"] = pins().joined(separator: "\u{1F}")
            fields["pin_count"] = String(pins().count)
            fields["gamma_bold"] = String(gammaBold())
            fields["beta_bold"] = String(betaBold())
            fields["pin_beta_bold"] = String(pinBetaBold())
            emit(event, fields)
        }

        if phase == "pinreconnect" {
            guard let expected = env["MYRAM_PHYSICAL_PIN_EXPECTED_BODY"],
                  let offlineBody = env["MYRAM_PHYSICAL_PIN_OFFLINE_BODY"],
                  let offlinePin = env["MYRAM_PHYSICAL_PIN_OFFLINE_PIN"],
                  let restored = note(), restored.content == expected, pins().isEmpty else {
                throw PhysicalSyncVerificationFailure.timeout("restored pinned-text fixture at fresh startup")
            }
            selectNote(restored)
            try await wait("restored editor") { settled(expected) && gammaBold() }
            let diagnostics = syncController.readOnlySyncDiagnostics
            guard diagnostics.split(separator: "\n").contains("mc_session_connected_count=0"), drained(),
                  diagnostics.split(separator: "\n").contains("legacy_pending_count=0") else {
                throw PhysicalSyncVerificationFailure.timeout("offline Mac restoration and drained queues")
            }
            state("restored", ["diagnostics": diagnostics,
                              "device": MacSyncDeviceIdentityProvider().currentIdentity().id.uuidString])
            try await wait("iPhone offline transfer after reconnect") {
                settled(offlineBody) && pins() == [offlinePin]
            }
            state("offline-transfer-received")
            try await wait("Mac durable queue drainage after reconnect") {
                drained() && settled(offlineBody) && pins() == [offlinePin]
                    && syncController.readOnlySyncDiagnostics.split(separator: "\n").contains("legacy_pending_count=0")
            }
            state("drained", ["diagnostics": syncController.readOnlySyncDiagnostics])
            return
        }

        guard !notes.contains(where: { $0.title.hasPrefix("Pin \(token)") }) else {
            throw PhysicalSyncVerificationFailure.timeout("fresh unique pinned-text fixture")
        }
        emit("ready", ["device": MacSyncDeviceIdentityProvider().currentIdentity().id.uuidString])
        try await wait("iPhone-created pinned-text note") { note()?.content == initial }
        guard let fixture = note() else { throw PhysicalSyncVerificationFailure.timeout("unique note") }
        selectNote(fixture)
        try await wait("initial editor") { settled(initial) && pins().isEmpty }
        guard let editor = editorSyncBridge.textView else {
            throw PhysicalSyncVerificationFailure.timeout("native editor ownership")
        }
        state("seed-received")

        editor.setSelectedRange((initial as NSString).range(of: "Gamma"))
        formattingController.perform(.bold)
        try await wait("Mac Gamma formatting save") { settled(initial) && gammaBold() }
        editor.setSelectedRange((initial as NSString).range(of: "Beta"))
        formattingController.perform(.bold)
        try await wait("Mac Beta formatting save") { settled(initial) && gammaBold() && betaBold() }
        state("mac-bold-saved")

        let pinRange = (initial as NSString).range(of: macPin)
        guard pinRange.location != NSNotFound else { throw PhysicalSyncVerificationFailure.timeout("pin range") }
        editor.setSelectedRange(pinRange)
        let pinAction = try pinSelectedBodyText(fixture.id)
        try await pinAction()
        let afterMacPin = "Alpha Gamma"
        try await wait("Mac Pin Selection commit") {
            settled(afterMacPin) && pins() == [macPin] && gammaBold() && pinBetaBold()
        }
        state("mac-pinned")

        let afterUnpin = afterMacPin + "\n\n" + macPin
        try await wait("iPhone Unpin convergence") {
            settled(afterUnpin) && pins().isEmpty && gammaBold() && betaBold()
        }
        state("iphone-unpin-received")

        try await wait("iPhone Pin Selection convergence") {
            guard pins().count == 1, let pin = pins().first, let current = note()?.content else { return false }
            return settled(current) && removedOnce(afterUnpin, pin, current) && gammaBold() && pinBetaBold()
        }
        state("iphone-pin-received")

        let beforeDelete = body()
        guard let pinned = note()?.pinnedThoughts.first else {
            throw PhysicalSyncVerificationFailure.timeout("pinned text to delete")
        }
        try await performPinnedTextMutation(fixture.id, .remove(.init(pinned)))
        try await wait("Mac Delete commit") { settled(beforeDelete) && pins().isEmpty && gammaBold() }
        state("mac-deleted")

        try await wait("Mac durable queue drainage") {
            drained() && settled(beforeDelete) && pins().isEmpty
                && syncController.readOnlySyncDiagnostics.split(separator: "\n").contains("legacy_pending_count=0")
        }
        state("drained", ["diagnostics": syncController.readOnlySyncDiagnostics])
    }
    #endif

    private var startupActions: MacStartupCoordinator.Actions {
        MacStartupCoordinator.Actions(
            migrateNoteSequenceStates: {
                try await NoteSequenceStateBootstrapMigrator(
                    container: PersistenceManager.shared.container,
                    legacyFormattingProjection: { data, _ in
                        await MainActor.run {
                            MacStructuralFormattingAdapter.strictLegacyProjection(
                                data: data
                            )
                        }
                    },
                    renderDerivedFormattingCache: { sequence, marks in
                        try await MainActor.run {
                            let attributed = try MacStructuralFormattingAdapter.render(
                                sequence: sequence,
                                marks: marks
                            )
                            return RTFCoding.encode(attributed)
                        }
                    }
                ).runToCompletion()
            },
            loadNotesCreatingFirstIfNeeded: {
                try loadNotesSelectingFirstForStartup()
            },
            configureConvergenceIfNeeded: {
                configureSyncConvergenceIfNeeded()
            },
            startNetworkingIfNeeded: {
                syncController.startNetworkingIfNeeded()
            },
            resumePendingConvergence: {
                resumeSyncConvergence()
            }
        )
    }

    private var selectedNote: Note? {
        guard let selectedNoteID else { return nil }
        return notes.first { $0.id == selectedNoteID }
    }

    private var macTitleBinding: Binding<String> {
        Binding(
            get: { draftTitle },
            set: { newTitle in
                guard selectedNoteID != nil, draftTitle != newTitle else { return }
                draftTitle = newTitle
                scheduleSave()
            }
        )
    }

    private var macFormattingActions: MacFormattingSceneActions {
        MacFormattingSceneActions(
            enabled: startupCoordinator.state == .ready && selectedNoteID != nil && markdownEditorMode == .edit,
            perform: { command in formattingController.perform(command) },
            showColors: { formattingController.showColors() }
        )
    }

    private var markdownCommandActions: MacMarkdownCommandActions {
        MacMarkdownCommandActionsBuilder.build(
            isReady: startupCoordinator.state == .ready,
            hasSelectedNote: selectedNoteID != nil,
            isOperationInProgress: fileOperationState.isOperationInProgress,
            importMarkdown: beginMarkdownImportWithPanel,
            exportMarkdown: beginMarkdownExportWithPanel
        )
    }

    // MARK: - MYR-195 Slice 2: mode management

    /// Narrow selection-change helper. Applies the mode-reset rule:
    ///   oldID != newID  →  reset to Edit
    ///   oldID == newID  →  preserve mode
    /// Do not call for same-note reloads, attributedText changes, editorRevision bumps,
    /// save state changes, or sync state changes — those are not selection changes.
    private func updateMarkdownModeForSelectionChange(from oldID: UUID?, to newID: UUID?) {
        markdownEditorMode = MarkdownPreviewSelectionPolicy.modeAfterSelectionChange(
            currentMode: markdownEditorMode,
            oldID: oldID,
            newID: newID
        )
    }

    /// Routes user mode changes through the same production seam used by hosted tests.
    private var macModeBinding: Binding<MarkdownEditorMode> {
        let standardBinding = MacMarkdownModeBindingFactory.make(
            mode: $markdownEditorMode,
            resignFocusToggleToken: $macResignFocusToggleToken,
            prepareForPreview: {
                guard let textView = editorSyncBridge.textView else { return }
                MacMarkdownPreviewFocusResignation.finalizeAndResignIfOwned(
                    window: textView.window,
                    textView: textView
                )
            }
        )
        return Binding(
            get: { markdownEditorMode },
            set: { target in
                guard target != markdownEditorMode else { return }
                guard target == .preview && hasUnsavedChanges else {
                    standardBinding.wrappedValue = target
                    return
                }
                let originalNoteID = selectedNoteID
                Task { @MainActor in
                    guard await flushPendingSave(),
                          selectedNoteID == originalNoteID,
                          markdownEditorMode == .edit else { return }
                    standardBinding.wrappedValue = target
                }
            }
        )
    }

    private func handleWidthChange(_ width: CGFloat) {
        guard !isExpandingWindowForSidebar else { return }

        let nextState = MacSidebarCollapsePolicy.stateAfterWidthChange(
            currentState: sidebarCollapseState,
            availableWidth: width
        )
        guard nextState != sidebarCollapseState else { return }

        sidebarCollapseState = nextState
        isApplyingAutomaticVisibilityChange = true
        withAnimation(.easeInOut(duration: 0.25)) {
            columnVisibility = nextState == .expanded ? .all : .detailOnly
        }
    }

    private func handleColumnVisibilityChange(_ newValue: NavigationSplitViewVisibility) {
        if isApplyingAutomaticVisibilityChange {
            isApplyingAutomaticVisibilityChange = false
            return
        }

        if sidebarCollapseState == .autoCollapsed, newValue == .all {
            reopenAutoCollapsedSidebarAfterWindowExpansion()
            return
        }

        sidebarCollapseState = MacSidebarCollapsePolicy.stateAfterManualVisibilityChange(
            isSidebarVisible: newValue == .all
        )
    }

    private func loadNotesSelectingFirstForStartup() throws {
        let loadedNotes = try MacNotePersistenceAdapter().loadNotesCreatingFirstIfNeeded()
        notes = loadedNotes
        let newID = loadedNotes.first?.id
        updateMarkdownModeForSelectionChange(from: selectedNoteID, to: newID)
        selectedNoteID = newID
        draftTitle = loadedNotes.first?.title ?? ""
        attributedText = loadedNotes.first.map {
            MacNotePersistenceAdapter().attributedContent(for: $0)
        } ?? NSAttributedString(string: "")
        hasUnsavedChanges = false
        editorRevision = UUID()
        loadError = nil
        widgetCoordinator.publishNow()
    }

    private func loadNotesKeepingSelection() {
        do {
            let loadedNotes = try MacNotePersistenceAdapter().loadNotesCreatingFirstIfNeeded()
            notes = loadedNotes
            if let selectedNoteID, loadedNotes.contains(where: { $0.id == selectedNoteID }) {
                // Same note still exists: reload buffer but do NOT reset mode.
                draftTitle = selectedNote?.title ?? ""
                attributedText = selectedNote.map {
                    MacNotePersistenceAdapter().attributedContent(for: $0)
                } ?? NSAttributedString(string: "")
            } else {
                // Note disappeared: fall back to first note — this is a selection change.
                let newID = loadedNotes.first?.id
                updateMarkdownModeForSelectionChange(from: selectedNoteID, to: newID)
                selectedNoteID = newID
                draftTitle = loadedNotes.first?.title ?? ""
                attributedText = loadedNotes.first.map {
                    MacNotePersistenceAdapter().attributedContent(for: $0)
                } ?? NSAttributedString(string: "")
            }
            hasUnsavedChanges = false
            editorRevision = UUID()
            loadError = nil
        } catch {
            loadError = "Unable to load notes: \(error.localizedDescription)"
        }
    }

    private func refreshNotesList() {
        do {
            let loadedNotes = try MacNotePersistenceAdapter().loadNotesCreatingFirstIfNeeded()
            notes = loadedNotes
            guard let selectedNoteID, loadedNotes.contains(where: { $0.id == selectedNoteID }) else {
                // Selected note disappeared: fallback is a real selection change.
                let newID = loadedNotes.first?.id
                updateMarkdownModeForSelectionChange(from: selectedNoteID, to: newID)
                selectedNoteID = newID
                draftTitle = loadedNotes.first?.title ?? ""
                attributedText = loadedNotes.first.map {
                    MacNotePersistenceAdapter().attributedContent(for: $0)
                } ?? NSAttributedString(string: "")
                hasUnsavedChanges = false
                editorRevision = UUID()
                return
            }
            if !hasUnsavedChanges {
                draftTitle = loadedNotes.first(where: { $0.id == selectedNoteID })?.title ?? draftTitle
            }
            loadError = nil
        } catch {
            loadError = "Unable to load notes: \(error.localizedDescription)"
        }
    }

    private func configureSyncConvergenceIfNeeded() {
        guard syncController.applicationSyncEnabled, syncConvergenceCoordinator == nil else { return }

        let presentationSurface = MacSyncConvergencePresentationSurface(
            selectedNoteID: { selectedNoteID },
            hasUnsavedChanges: { hasUnsavedChanges },
            refreshNotesList: { refreshNotesList() },
            closeRemovedSelectedEditor: { noteID in
                guard selectedNoteID == noteID else { return }
                let oldID = selectedNoteID
                selectedNoteID = nil
                updateMarkdownModeForSelectionChange(from: oldID, to: nil)
                draftTitle = ""
                attributedText = NSAttributedString(string: "")
                hasUnsavedChanges = false
                editorRevision = UUID()
            },
            applyIncremental: { actions, noteID, authoritativeBody in
                editorSyncBridge.applyBatch(actions, selectedNoteID: noteID, authoritativeBody: authoritativeBody)
            },
            reloadSelectedEditor: { noteID in
                guard selectedNoteID == noteID else { return true }
                return reloadSelectedEditor(reason: .unsafeIncrementalApply)
            },
            currentEditorBody: { attributedText.string }
        )
        let boundarySurface = MacSyncIncomingLocalBoundarySurface(
            prepareForIncomingBodyMutation: { noteIDs in
                await MacIncomingBoundaryPreparer(
                    selectedNoteID: { selectedNoteID },
                    hasUnsavedChanges: { hasUnsavedChanges },
                    saveSelectedNoteForBoundary: { noteID in
                        await saveNoteForIncomingBoundary(id: noteID, attributedContent: attributedText)
                    },
                    takePendingObligations: { noteID in
                        try await syncController.recordAndTakeBoundaryObligations(
                            adding: [],
                            affecting: noteID
                        )
                    }
                ).prepare(affecting: noteIDs)
            },
            admitPreparedLocalObligations: { collection in
                await syncController.admitPreparedLocalObligations(collection)
            }
        )
        syncConvergenceCoordinator = MacSyncConvergenceCoordinator(
            context: PersistenceManager.shared.context,
            syncController: syncController,
            conflictStore: syncConflictStore,
            presentationSurface: presentationSurface,
            incomingBoundarySurface: boundarySurface
        )
    }

    private func resolveMacSyncConflict(
        _ conflict: SyncConflictVersion,
        action: MacSyncConflictResolutionAction
    ) async throws {
        if selectedNoteID == conflict.noteID ||
            (conflict.entityType == .note && selectedNoteID == conflict.entityID) {
            guard await flushPendingSave() else {
                throw MyRAMSyncConflictResolutionError.modelSaveFailed
            }
        }
        let service = MyRAMSyncConflictService(
            context: PersistenceManager.shared.context,
            store: syncConflictStore
        )
        switch action {
        case .keepLocal:
            _ = try await service.keepLocalChecked(conflict, activeNoteID: selectedNoteID)
        case .acceptIncoming:
            _ = try await service.acceptIncomingChecked(conflict, activeNoteID: selectedNoteID)
        case .saveMerged(let text):
            _ = try await service.saveMergedTextChecked(
                conflict,
                text: text,
                activeNoteID: selectedNoteID
            )
        }
        loadNotesKeepingSelection()
        if selectedNoteID == conflict.noteID ||
            (conflict.entityType == .note && selectedNoteID == conflict.entityID) {
            reloadSelectedEditor(reason: .unsafeIncrementalApply)
        }
        await syncController.resumeBootstrapAfterConflictResolution()
        resumeSyncConvergence()
    }

    private func resumeSyncConvergence() {
        Task { await syncConvergenceCoordinator?.resumePendingWork() }
    }

    @discardableResult
    private func reloadSelectedEditor(reason: MacSelectedEditorReloadReason) -> Bool {
        let outcome = MacSelectedEditorReloader.reload(
            hasUnsavedChanges: hasUnsavedChanges,
            selectedNote: selectedNote,
            recordWholeNoteReload: {
                #if DEBUG
                editorSyncBridge.fullDocumentMetrics?.recordWholeNoteReload()
                #endif
            },
            loadAttributedContent: { note in
                MacNotePersistenceAdapter().attributedContent(for: note)
            },
            applyAttributedContent: { attributedContent in
                attributedText = attributedContent
            }
        )

        guard outcome != .deferredForUnsavedChanges else {
            saveError = "Incoming sync is waiting for local edits to save."
            return false
        }

        guard outcome == .reloaded else { return false }
        draftTitle = selectedNote?.title ?? ""
        if selectedNote?.requiresAtomicPinnedTextBootstrap == true,
           let view = editorSyncBridge.textView {
            (view.delegate?.undoManager?(for: view) ?? view.undoManager)?.removeAllActions()
        }
        editorRevision = UUID()
        saveError = nil
        return true
    }

    private func selectNote(_ note: Note) {
        guard note.id != selectedNoteID else { return }

        Task { @MainActor in
            guard await flushPendingSave() else { return }
            let oldID = selectedNoteID
            selectedNoteID = note.id
            updateMarkdownModeForSelectionChange(from: oldID, to: note.id)
            draftTitle = note.title
            attributedText = MacNotePersistenceAdapter().attributedContent(for: note)
            hasUnsavedChanges = false
            editorRevision = UUID()
            saveError = nil
            resumeSyncConvergence()
        }
    }

    private func createNote() {
        Task { @MainActor in
            guard await flushPendingSave() else { return }

            do {
                let newNote = try MacNotePersistenceAdapter().createNote()
                let capturedCreate = SyncConvergenceCapturedLocalChange(
                    change: SyncBatchNoteChangeCapture.noteCreated(
                        noteID: newNote.id,
                        title: newNote.title,
                        body: newNote.content,
                        folderID: newNote.folder?.id,
                        createdAt: newNote.createdAt,
                        modifiedAt: newNote.modifiedAt
                    ),
                    evidence: nil
                )
                await syncController.record(capturedCreate, at: newNote.modifiedAt)
                notes = try MacNotePersistenceAdapter().loadNotesCreatingFirstIfNeeded()
                let oldID = selectedNoteID
                selectedNoteID = newNote.id
                updateMarkdownModeForSelectionChange(from: oldID, to: newNote.id)
                draftTitle = newNote.title
                attributedText = MacNotePersistenceAdapter().attributedContent(for: newNote)
                hasUnsavedChanges = false
                editorRevision = UUID()
                loadError = nil
                saveError = nil
                resumeSyncConvergence()
            } catch {
                loadError = "Unable to create note: \(error.localizedDescription)"
            }
        }
    }

    private func beginMarkdownImportWithPanel() {
        guard startupCoordinator.state == .ready,
              fileOperationState.beginOperation() else {
            return
        }
        Task { @MainActor in
            do {
                let result = try await MacMarkdownFileOperationCoordinator().performImport(
                    flush: { await flushPendingSave() },
                    selectSource: {
                        let panel = NSOpenPanel()
                        panel.title = "Import Markdown"
                        panel.allowedContentTypes = [MarkdownFileClassifier.markdownContentType]
                        panel.allowsMultipleSelection = false
                        panel.canChooseDirectories = false
                        return panel.runModal() == .OK ? panel.url : nil
                    },
                    consume: consumeMarkdownFile,
                    publish: publishImportedMarkdown,
                    present: presentImportedMarkdown
                )
                finishMarkdownPanelImportOperation(result)
            } catch {
                finishMarkdownFileOperation(errorMessage: markdownErrorMessage(for: error))
            }
        }
    }

    private func beginMarkdownExportWithPanel() {
        guard startupCoordinator.state == .ready,
              selectedNoteID != nil,
              fileOperationState.beginOperation() else {
            return
        }
        Task { @MainActor in
            do {
                _ = try await MacMarkdownFileOperationCoordinator().performExport(
                    flush: { await flushPendingSave() },
                    loadSource: {
                        guard let selectedNoteID,
                              let note = try MacNotePersistenceAdapter().loadNote(id: selectedNoteID) else {
                            return nil
                        }
                        return MacMarkdownExportSource(title: note.title, source: note.content)
                    },
                    selectDestination: { filename in
                        let panel = NSSavePanel()
                        panel.title = "Export Markdown"
                        panel.allowedContentTypes = [MarkdownFileClassifier.markdownContentType]
                        panel.nameFieldStringValue = filename
                        return panel.runModal() == .OK ? panel.url : nil
                    },
                    write: { source, url in
                        let didStartAccessing = url.startAccessingSecurityScopedResource()
                        defer {
                            if didStartAccessing {
                                url.stopAccessingSecurityScopedResource()
                            }
                        }
                        try MarkdownFileWriter().write(source: source, to: url)
                    }
                )
                finishMarkdownFileOperation()
            } catch {
                finishMarkdownFileOperation(errorMessage: markdownErrorMessage(for: error))
            }
        }
    }

    private func drainPendingExternalOpenRequestsIfReady() {
        if activeExternalFileRequestID != nil {
            drainPendingMarkdownOpenURLsIfReady()
            return
        }

        guard let request = externalOpenDispatcher.claimNextIfReady(
            startupIsReady: startupCoordinator.state == .ready,
            externalOperationIsAvailable: !fileOperationState.isOperationInProgress
                && externalImportCoordinator.activeRequest == nil
                && externalImportCoordinator.pendingError == nil
        ) else {
            return
        }

        switch request.kind {
        case .file(let url):
            activeExternalFileRequestID = request.id
            externalImportCoordinator.enqueue(url: url, sceneID: markdownSceneID)
            drainPendingMarkdownOpenURLsIfReady()

        case .widgetNote(let noteID):
            Task { @MainActor in
                let outcome = await MyRAMWidgetMacNoteRouter().route(
                    noteID: noteID,
                    flushPendingSave: flushPendingSave,
                    fetchActiveNote: { noteID in
                        try MacNotePersistenceAdapter().loadNote(id: noteID)
                    },
                    present: presentWidgetNote
                )
                switch outcome {
                case .completed:
                    externalOpenDispatcher.complete(requestID: request.id)
                    drainPendingExternalOpenRequestsIfReady()
                case .retainedForRetry:
                    externalOpenDispatcher.retainForRetry(requestID: request.id)
                }
            }
        }
    }

    private func drainPendingMarkdownOpenURLsIfReady() {
        guard !fileOperationState.isOperationInProgress else { return }
        guard let request = externalImportCoordinator.claimNext(
            sceneID: markdownSceneID,
            startupIsReady: startupCoordinator.state == .ready
        ) else {
            return
        }

        _ = fileOperationState.beginOperation()
        let url = request.url
        let requestID = request.id
        Task { @MainActor in
            do {
                let result = try await MacMarkdownFileOperationCoordinator().performImport(
                    flush: { await flushPendingSave() },
                    selectSource: { url },
                    consume: consumeMarkdownFile,
                    publish: publishImportedMarkdown,
                    present: presentImportedMarkdown
                )
                finishMarkdownImportOperation(result, requestID: requestID)
            } catch {
                externalImportCoordinator.complete(
                    requestID: requestID,
                    errorMessage: markdownErrorMessage(for: error)
                )
                finishMarkdownFileOperation()
            }
        }
    }

    private func consumeMarkdownFile(from url: URL) throws -> Note {
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard MarkdownFileClassifier().kind(for: url) == .markdown else {
            throw MarkdownFileIOError.unsupportedFileType
        }

        let document = try MarkdownFileReader().read(from: url)
        return try MacNotePersistenceAdapter().createNote(
            title: document.suggestedTitle,
            body: document.source,
            richTextContentData: nil
        )
    }

    private func publishImportedMarkdown(_ importedNote: Note) async {
        let capturedCreate = SyncConvergenceCapturedLocalChange(
            change: SyncBatchNoteChangeCapture.noteCreated(
                noteID: importedNote.id,
                title: importedNote.title,
                body: importedNote.content,
                folderID: nil,
                createdAt: importedNote.createdAt,
                modifiedAt: importedNote.modifiedAt
            ),
            evidence: nil
        )
        await syncController.record(capturedCreate, at: importedNote.modifiedAt)
    }

    private func presentImportedMarkdown(_ importedNote: Note) throws {
        let adapter = MacNotePersistenceAdapter()
        notes = try adapter.loadNotesCreatingFirstIfNeeded()
        let oldID = selectedNoteID
        selectedNoteID = importedNote.id
        updateMarkdownModeForSelectionChange(from: oldID, to: importedNote.id)
        draftTitle = importedNote.title
        attributedText = adapter.attributedContent(for: importedNote)
        hasUnsavedChanges = false
        editorRevision = UUID()
        loadError = nil
        saveError = nil
        resumeSyncConvergence()
    }

    private func presentWidgetNote(_ note: Note) throws {
        let adapter = MacNotePersistenceAdapter()
        notes = try adapter.loadNotesCreatingFirstIfNeeded()
        let oldID = selectedNoteID
        selectedNoteID = note.id
        updateMarkdownModeForSelectionChange(from: oldID, to: note.id)
        draftTitle = note.title
        attributedText = adapter.attributedContent(for: note)
        hasUnsavedChanges = false
        editorRevision = UUID()
        loadError = nil
        saveError = nil
        resumeSyncConvergence()
    }

    /// Cleans up after a File-menu panel import or export. Does not touch the external coordinator.
    private func finishMarkdownFileOperation(errorMessage: String? = nil) {
        fileOperationState.finishOperation(errorMessage: errorMessage)
        drainPendingExternalOpenRequestsIfReady()
    }

    /// Cleans up after a File-menu panel import result. Does not touch the external coordinator.
    private func finishMarkdownPanelImportOperation(_ result: MacMarkdownImportResult) {
        switch result {
        case .cancelled, .importedAndPresented:
            finishMarkdownFileOperation()
        case .importedButPresentationFailed:
            finishMarkdownFileOperation(
                errorMessage: "The Markdown note was imported, but MyRAM could not open it automatically."
            )
        }
    }

    private func finishMarkdownImportOperation(
        _ result: MacMarkdownImportResult,
        requestID: UUID
    ) {
        switch result {
        case .cancelled, .importedAndPresented:
            externalImportCoordinator.complete(requestID: requestID, errorMessage: nil)
            finishMarkdownFileOperation()
            completeActiveExternalFileRequest()
            drainPendingExternalOpenRequestsIfReady()
        case .importedButPresentationFailed:
            externalImportCoordinator.complete(
                requestID: requestID,
                errorMessage: "The Markdown note was imported, but MyRAM could not open it automatically."
            )
            finishMarkdownFileOperation()
        }
    }

    private func completeActiveExternalFileRequest() {
        guard let requestID = activeExternalFileRequestID else { return }
        externalOpenDispatcher.complete(requestID: requestID)
        activeExternalFileRequestID = nil
    }

    private func markdownErrorMessage(for error: Error) -> String {
        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    private func scheduleSave() {
        guard let noteID = selectedNoteID else { return }
        let contentToSave = NSAttributedString(attributedString: attributedText)
        let titleToSave = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        editorRevision = UUID()
        hasUnsavedChanges = true

        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, selectedNoteID == noteID else { return }
            _ = await saveNote(
                id: noteID,
                attributedContent: contentToSave,
                proposedTitle: titleToSave,
                publication: .ordinary
            )
        }
    }

    private enum PinnedTextActionError: LocalizedError {
        case staleEditor, pendingSave, missingSelection, mutationRejected

        var errorDescription: String? {
            switch self {
            case .staleEditor: return "The selected note or editor changed. Try again."
            case .pendingSave: return "Save the current note before changing pinned text."
            case .missingSelection: return "Select some text in the note body first."
            case .mutationRejected: return "Pinned text changed or could not be saved. Your draft has been kept."
            }
        }
    }

    private func performPinnedTextMutation(_ noteID: UUID,
                                           _ mutation: MacLegacyOutboundOwner.Mutation) async throws {
        guard selectedNoteID == noteID, syncController.applicationSyncEnabled else {
            throw PinnedTextActionError.staleEditor
        }
        let capturedRevision = editorRevision
        guard await flushPendingSave() else { throw PinnedTextActionError.pendingSave }
        guard selectedNoteID == noteID, editorRevision == capturedRevision, !hasUnsavedChanges else {
            throw PinnedTextActionError.staleEditor
        }
        do {
            try syncController.mutatePinnedText(noteID: noteID, mutation)
        } catch {
            throw PinnedTextActionError.mutationRejected
        }
    }

    private func pinSelectedBodyText(_ noteID: UUID) throws -> MacPinSelectionAction {
        guard selectedNoteID == noteID, markdownEditorMode == .edit,
              syncController.applicationSyncEnabled,
              let view = editorSyncBridge.textView,
              !view.hasMarkedText(),
              let capturedText = formattingController.selectedTextForPin(noteID: noteID) else {
            throw PinnedTextActionError.missingSelection
        }
        let capturedRange = view.selectedRange()
        let capturedRevision = editorRevision
        let capturedBody = NSAttributedString(attributedString: view.attributedString())
        return {
            try await performPinnedTextTransfer(noteID: noteID, view: view, body: capturedBody,
                revision: capturedRevision, request: .pinSelection(range: capturedRange, expectedText: capturedText),
                selection: capturedRange, caret: capturedRange.location)
        }
    }

    private func unpinBodyText(_ noteID: UUID, _ pin: MacLegacyOutboundOwner.PinPreimage) async throws {
        guard selectedNoteID == noteID, markdownEditorMode == .edit,
              let view = editorSyncBridge.textView, !view.hasMarkedText() else {
            throw PinnedTextActionError.staleEditor
        }
        try await performPinnedTextTransfer(noteID: noteID, view: view,
            body: NSAttributedString(attributedString: view.attributedString()), revision: editorRevision,
            request: .unpin(pin), selection: nil, caret: nil)
    }

    private func performPinnedTextTransfer(noteID: UUID, view: NSTextView, body: NSAttributedString,
                                           revision: UUID, request: MacLegacyOutboundOwner.TransferRequest,
                                           selection: NSRange?, caret: Int?) async throws {
        func stillOwnsEditor() -> Bool {
            selectedNoteID == noteID && editorRevision == revision && markdownEditorMode == .edit &&
                editorSyncBridge.textView === view && !view.hasMarkedText() &&
                view.attributedString().isEqual(to: body) &&
                (selection == nil || view.selectedRange() == selection)
        }
        guard stillOwnsEditor() else { throw PinnedTextActionError.staleEditor }
        guard await flushPendingSave() else { throw PinnedTextActionError.pendingSave }
        guard stillOwnsEditor(), !hasUnsavedChanges else { throw PinnedTextActionError.staleEditor }
        do {
            try await syncController.commitPinnedTextTransfer(noteID: noteID, expectedBody: body.string,
                request: request, validateEditor: { stillOwnsEditor() && !hasUnsavedChanges },
                didCommit: { committed in
                    let rendered = MacNotePersistenceAdapter().attributedContent(for: committed)
                    let display = MacStructuralFormattingAdapter.applyingDefaultBodyFontIfMissing(
                        MacEditorTextColorPolicy.normalizedForDisplay(rendered))
                    editorSyncBridge.publishCommittedTransfer(display, caret: caret ?? display.length)
                    attributedText = display
                    editorRevision = UUID()
                    hasUnsavedChanges = false
                    saveError = nil
                    formattingController.refreshSelection()
                })
        } catch {
            throw PinnedTextActionError.mutationRejected
        }
    }

    private func flushPendingSave() async -> Bool {
        saveTask?.cancel()
        saveTask = nil

        guard hasUnsavedChanges, let selectedNoteID else { return true }
        let result = await saveNote(
            id: selectedNoteID,
            attributedContent: attributedText,
            proposedTitle: draftTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            publication: .ordinary
        )
        return MacEditorSaveOwnership.flushMayProceed(for: result)
    }


    private func saveNoteForIncomingBoundary(
        id noteID: UUID,
        attributedContent: NSAttributedString
    ) async -> MacIncomingBoundaryResult {
        let attempt = MacEditorSaveAttempt(
            noteID: noteID,
            editorRevision: editorRevision,
            attributedContent: NSAttributedString(attributedString: attributedContent),
            proposedTitle: draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let completion = await completeSaveAttempt(attempt, publication: .incomingBoundary)
        return await boundaryResult(for: completion, requestedAttempt: attempt)
    }

    private func saveNote(
        id noteID: UUID,
        attributedContent: NSAttributedString,
        proposedTitle: String,
        publication: MacLocalSavePublication
    ) async -> MacPendingSaveResult {
        let attempt = MacEditorSaveAttempt(
            noteID: noteID,
            editorRevision: editorRevision,
            attributedContent: NSAttributedString(attributedString: attributedContent),
            proposedTitle: proposedTitle
        )
        let completion = await completeSaveAttempt(attempt, publication: publication)
        return pendingSaveResult(for: completion, requestedAttempt: attempt)
    }

    private func completeSaveAttempt(
        _ attempt: MacEditorSaveAttempt,
        publication: MacLocalSavePublication
    ) async -> MacNoteSaveOperationCompletion {
        await saveSingleFlight.complete(
            attempt: attempt,
            stillOwnsAttempt: { stillOwnsEditorState(attempt) },
            operation: { await executeSaveAttempt(attempt, publication: publication) }
        )
    }

    private func executeSaveAttempt(
        _ attempt: MacEditorSaveAttempt,
        publication: MacLocalSavePublication
    ) async -> MacNoteSaveOperationCompletion {
        guard stillOwnsEditorState(attempt) else {
            return .supersededBeforeStart(attempt: attempt)
        }

        let adapter = MacNotePersistenceAdapter()
        let prepared: MacPreparedLocalNoteEdit
        do {
            prepared = try await adapter.prepareProductionLocalNoteEdit(
                noteID: attempt.noteID,
                proposedAttributedContent: attempt.attributedContent,
                proposedTitle: attempt.proposedTitle
            )
        } catch MacPendingSaveFailure.noteMissing {
            return .failed(attempt: attempt, failure: .noteMissing(noteID: attempt.noteID))
        } catch {
            return .failed(attempt: attempt, failure: .captureFailed(noteID: attempt.noteID))
        }

        // Preparing may suspend. Discard a snapshot superseded by later title/body edits.
        guard stillOwnsEditorState(attempt) else {
            return .supersededBeforeStart(attempt: attempt)
        }
        guard prepared.hasAnyAuthoritativeMutation || prepared.previousRichTextContentData != prepared.proposedRichTextContentData else {
            return .completed(attempt: attempt, mutationKind: .none, publication: .none)
        }

        do {
            try adapter.persistPreparedLocalNoteEdit(prepared)
        } catch MacPendingSaveFailure.noteMissing {
            return .failed(attempt: attempt, failure: .noteMissing(noteID: attempt.noteID))
        } catch {
            return .failed(attempt: attempt, failure: .persistenceFailed(noteID: attempt.noteID))
        }

        let publicationOutcome: MacNoteSavePublicationOutcome
        switch publication {
        case .ordinary:
            await syncController.record(prepared.capturedChanges, at: prepared.modifiedAt)
            publicationOutcome = .ordinaryRecorded
        case .incomingBoundary:
            do {
                let obligations = try await syncController.recordAndTakeBoundaryObligations(
                    adding: prepared.capturedChanges,
                    affecting: attempt.noteID,
                    at: prepared.modifiedAt
                )
                publicationOutcome = .boundaryExtracted(obligations)
            } catch {
                return .failed(attempt: attempt, failure: .captureFailed(noteID: attempt.noteID))
            }
        }

        return .completed(
            attempt: attempt,
            mutationKind: prepared.hasBodyMutation ? .body : .nonBodyOnly,
            publication: publicationOutcome
        )
    }

    private func pendingSaveResult(
        for completion: MacNoteSaveOperationCompletion,
        requestedAttempt: MacEditorSaveAttempt
    ) -> MacPendingSaveResult {
        if case .completed = completion {
            refreshNotesAfterSave()
        }
        var state = editorSaveState
        let result = state.pendingResult(for: completion, requestedAttempt: requestedAttempt)
        applyEditorSaveState(state)
        if case .completed(let attempt, _, _) = completion,
           stillOwnsEditorState(attempt),
           !hasUnsavedChanges {
            draftTitle = selectedNote?.title ?? draftTitle
        }
        switch result {
        case .noChanges, .savedWithoutBodyMutation, .savedWithPendingBodyMutation:
            resumeSyncConvergence()
            drainPendingExternalOpenRequestsIfReady()
        case .superseded, .failed:
            break
        }
        return result
    }

    private func boundaryResult(
        for completion: MacNoteSaveOperationCompletion,
        requestedAttempt: MacEditorSaveAttempt
    ) async -> MacIncomingBoundaryResult {
        switch completion {
        case .failed(let attempt, let failure):
            var state = editorSaveState
            state.setSaveError(for: attempt, failure: failure)
            applyEditorSaveState(state)
            return .failed(failure)
        case .supersededBeforeStart:
            return .staleLocalState(noteID: requestedAttempt.noteID)
        case .completed(let attempt, _, let publication):
            refreshNotesAfterSave()
            let obligations: SyncPreparedLocalObligationCollection?
            switch publication {
            case .boundaryExtracted(let extracted):
                obligations = extracted
            case .ordinaryRecorded, .none:
                // An ordinary save proves publication completed, not that no pending body evidence remains.
                do {
                    obligations = try await syncController.recordAndTakeBoundaryObligations(
                        adding: [],
                        affecting: attempt.noteID
                    )
                } catch {
                    var state = editorSaveState
                    state.setSaveError(for: attempt, failure: .captureFailed(noteID: attempt.noteID))
                    applyEditorSaveState(state)
                    return .failed(.captureFailed(noteID: attempt.noteID))
                }
            }
            let result = MacIncomingBoundaryCompletionPolicy.result(
                for: completion,
                obligations: obligations,
                requestedAttemptStillOwnsEditor: stillOwnsEditorState(requestedAttempt),
                completingAttemptStillOwnsEditor: stillOwnsEditorState(attempt)
            )
            var state = editorSaveState
            state.markBoundaryReadyIfOwned(
                requestedAttempt: requestedAttempt,
                completingAttempt: attempt,
                result: result
            )
            applyEditorSaveState(state)
            return result
        }
    }

    private func stillOwnsEditorState(_ attempt: MacEditorSaveAttempt) -> Bool {
        MacEditorSaveOwnership.owns(
            selectedNoteID: selectedNoteID,
            editorRevision: editorRevision,
            attempt: attempt
        )
    }

    private var editorSaveState: MacEditorSaveState {
        MacEditorSaveState(
            selectedNoteID: selectedNoteID,
            editorRevision: editorRevision,
            hasUnsavedChanges: hasUnsavedChanges,
            saveError: saveError
        )
    }

    private func applyEditorSaveState(_ state: MacEditorSaveState) {
        hasUnsavedChanges = state.hasUnsavedChanges
        saveError = state.saveError
    }

    private func refreshNotesAfterSave() {
        do {
            notes = try MacNotePersistenceAdapter().loadNotesCreatingFirstIfNeeded()
        } catch {
            loadError = "Unable to load notes: \(error.localizedDescription)"
        }
    }

    private func reopenAutoCollapsedSidebarAfterWindowExpansion() {
        isApplyingAutomaticVisibilityChange = true
        columnVisibility = .detailOnly

        guard let window = NSApp.keyWindow else {
            showAutoCollapsedSidebar()
            return
        }

        let visibleFrame = window.screen?.visibleFrame ?? window.frame
        let expandedFrame = MacSidebarCollapsePolicy.windowFrameExpandingSidebarToLeft(
            currentFrame: window.frame,
            visibleFrame: visibleFrame
        )

        guard expandedFrame != window.frame else {
            showAutoCollapsedSidebar()
            return
        }

        isExpandingWindowForSidebar = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            window.animator().setFrame(expandedFrame, display: true)
        } completionHandler: {
            showAutoCollapsedSidebar()
        }
    }

    private func showAutoCollapsedSidebar() {
        isExpandingWindowForSidebar = false
        sidebarCollapseState = .expanded
        isApplyingAutomaticVisibilityChange = true
        withAnimation(.easeInOut(duration: 0.2)) {
            columnVisibility = .all
        }
    }
}

@MainActor
enum MacSelectedEditorReloadOutcome: Equatable {
    case reloaded
    case deferredForUnsavedChanges
    case noSelectedNote
}

@MainActor
struct MacSelectedEditorReloader {
    static func reload(
        hasUnsavedChanges: Bool,
        selectedNote: Note?,
        recordWholeNoteReload: () -> Void,
        loadAttributedContent: (Note) -> NSAttributedString,
        applyAttributedContent: (NSAttributedString) -> Void
    ) -> MacSelectedEditorReloadOutcome {
        guard !hasUnsavedChanges else {
            return .deferredForUnsavedChanges
        }

        guard let selectedNote else {
            return .noSelectedNote
        }

        recordWholeNoteReload()
        applyAttributedContent(loadAttributedContent(selectedNote))
        return .reloaded
    }
}

private struct MacNoteListView: View {
    let notes: [Note]
    let selectedNoteID: UUID?
    @ObservedObject var syncController: MacSyncBatchController
    @ObservedObject var widgetCoordinator: MyRAMWidgetHostCoordinator
    let conflictStore: SyncConflictStore
    let resolveConflict: (SyncConflictVersion, MacSyncConflictResolutionAction) async throws -> Void
    let onSelect: (Note) -> Void
    let onCreateNote: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Sync controls are independent of the selectable note list.
            // A selection row must never intercept diagnostic or recovery actions.
            MacSyncStatusView(syncController: syncController)
            Divider()

            List(selection: selectedBinding) {
                Section {
                    MacSyncConflictSummaryView(
                        store: conflictStore,
                        refreshToken: syncController.lastSyncAt,
                        resolve: resolveConflict
                    )
                }

                ForEach(notes, id: \.id) { note in
                    Button {
                        onSelect(note)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(displayTitle(for: note))
                                .font(.headline)
                                .lineLimit(1)
                            Text(displayPreview(for: note))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(selectionBackground(for: note))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .tag(note.id)
                    .contextMenu {
                        MyRAMWidgetSelectionButton(
                            coordinator: widgetCoordinator,
                            noteID: note.id
                        )
                    }
                }
            }
        }
        .safeAreaInset(edge: .top) {
            HStack {
                Text("Notes")
                    .font(.headline)
                Spacer()
                MacNewNoteActionButton(onCreate: onCreateNote)
                    .fixedSize()
                    .help("New Note")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .navigationSplitViewColumnWidth(ideal: 260, max: 360)
    }

    private var selectedBinding: Binding<UUID?> {
        Binding(
            get: { selectedNoteID },
            set: { selectedID in
                guard let selectedID, let note = notes.first(where: { $0.id == selectedID }) else { return }
                onSelect(note)
            }
        )
    }

    private func displayTitle(for note: Note) -> String {
        if !note.title.isEmpty {
            return note.title
        }

        let trimmedContent = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedContent.isEmpty ? "Untitled" : trimmedContent
    }

    private func displayPreview(for note: Note) -> String {
        let trimmedContent = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedContent.isEmpty ? "No additional text" : trimmedContent
    }

    @ViewBuilder
    private func selectionBackground(for note: Note) -> some View {
        if note.id == selectedNoteID {
            Color.accentColor.opacity(0.18)
        } else {
            Color.clear
        }
    }
}

private struct MacSyncStatusView: View {
    @ObservedObject var syncController: MacSyncBatchController
    @State private var showingSyncDiagnostics = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sync")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    syncController.flushPendingBatch()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderless)
                .help("Sync Now")
                .disabled(!syncController.hasConnectedPeers)
            }

            Text(syncController.connectionSummary)
                .font(.caption)
                .foregroundStyle(.secondary)

            if syncController.requiresExclusivePeerAuthorization {
                Text(syncController.authorizedCapturePeer == nil
                    ? "Exclusive capture: authorize one intended iPhone before sync."
                    : "Exclusive capture: one peer authorized for this launch.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mac-sync-exclusive-capture-status")
            }

            if !syncController.availablePeers.isEmpty {
                ForEach(syncController.availablePeers) { peer in
                    HStack {
                        Text(peer.displayName)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Button(syncController.requiresExclusivePeerAuthorization
                            ? (syncController.requiresIPhoneInitiation(peer)
                                ? "Authorize; pair on iPhone" : "Authorize and connect")
                            : (syncController.requiresIPhoneInitiation(peer)
                                ? "Pair from iPhone" : "Pair")) {
                            if syncController.requiresExclusivePeerAuthorization {
                                syncController.authorizeExclusivePeerForCapture(peer)
                            } else {
                                syncController.invite(peer)
                            }
                        }
                        .disabled(syncController.requiresExclusivePeerAuthorization &&
                            syncController.authorizedCapturePeer != nil)
                        .buttonStyle(.borderless)
                        .controlSize(.mini)
                    }
                }
            }

            Text(syncController.lastConnectionEvent)
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let legacyError = syncController.legacyDeliveryError {
                Text(legacyError).font(.caption2).foregroundStyle(.red)
            }
            if let error = syncController.lastErrorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            Button("Sync diagnostics (read only)") {
                showingSyncDiagnostics = true
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("mac-sync-show-diagnostics")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .sheet(isPresented: $showingSyncDiagnostics) {
            MacSyncReadOnlyDiagnosticsSheet(syncController: syncController)
        }
    }
}

private struct MacSyncReadOnlyDiagnosticsSheet: View {
    @ObservedObject var syncController: MacSyncBatchController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Sync diagnostics")
                    .font(.headline)
                Spacer()
                Button("Copy diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        syncController.readOnlySyncDiagnostics, forType: .string
                    )
                }
                .accessibilityIdentifier("mac-sync-copy-diagnostics")
                Button("Close") { dismiss() }
            }
            ScrollView {
                Text(syncController.readOnlySyncDiagnostics)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("mac-sync-readonly-diagnostics")
            }
        }
        .padding()
        .frame(minWidth: 520, minHeight: 360)
    }
}

/// Owns the exact Edit/Preview transition ordering shared by the root and integration tests.
enum MacMarkdownModeBindingFactory {
    static func make(
        mode: Binding<MarkdownEditorMode>,
        resignFocusToggleToken: Binding<Int>,
        prepareForPreview: @escaping () -> Void
    ) -> Binding<MarkdownEditorMode> {
        Binding(
            get: { mode.wrappedValue },
            set: { requested in
                guard requested != mode.wrappedValue else { return }

                if requested == .preview {
                    prepareForPreview()
                    resignFocusToggleToken.wrappedValue &+= 1
                }

                mode.wrappedValue = requested
            }
        )
    }
}

private enum MacLocalSavePublication {
    case ordinary
    case incomingBoundary
}


private struct MacNewNoteActionButton: NSViewRepresentable {
    let onCreate: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let icon = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Note")!
        let button = NSButton(image: icon, target: context.coordinator, action: #selector(Coordinator.create))
        button.isBordered = false
        button.identifier = NSUserInterfaceItemIdentifier("notes-sidebar-new-note")
        button.setAccessibilityLabel("New Note")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.onCreate = onCreate
    }

    final class Coordinator: NSObject {
        var onCreate: () -> Void = {}
        @objc func create() { onCreate() }
    }
}

#endif
