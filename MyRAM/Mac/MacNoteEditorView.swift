#if os(macOS)
import AppKit
import SwiftUI

typealias MacPinSelectionAction = @MainActor () async throws -> Void

struct MacNoteEditorView: View {
    // One scene-local interaction gate shared by the header, native menu and draft.
    @State private var pinnedTextBusy = false
    @State private var pinnedTextExpanded = false
    @State private var pinnedTextDraft: String?
    @State private var pinnedTextError: String?
    private var canStartPinSelection: Bool {
        note != nil && pinnedTextEnabled && markdownEditorMode == .edit &&
            pinSelection != nil && !pinnedTextBusy && pinnedTextDraft == nil
    }

    private func beginPinSelection() {
        guard canStartPinSelection, let note, let pinSelection else { return }
        do {
            // Capture note, native selection and editor revision synchronously,
            // before scheduling the existing checked-save mutation.
            let action = try pinSelection(note.id)
            pinnedTextBusy = true
            pinnedTextError = nil
            Task { @MainActor in
                defer { pinnedTextBusy = false }
                do { try await action() }
                catch { pinnedTextError = error.localizedDescription }
            }
        } catch { pinnedTextError = error.localizedDescription }
    }

    let note: Note?
    @Binding var title: String
    @Binding var attributedText: NSAttributedString
    /// MYR-195 Slice 2: mode state owned by MyRAMMacRootView; passed as binding so
    /// each scene has independent mode state.
    @Binding var markdownEditorMode: MarkdownEditorMode
    @ObservedObject var syncBridge: MacEditorSyncBridge
    @ObservedObject var formattingController: MacFormattingController
    let loadError: String?
    let saveError: String?
    let onTextChanged: () -> Void
    /// MYR-195 Slice 2: resign-only seam token forwarded to MacTextViewRepresentable.
    let resignFocusToggleToken: Int
    let noteViewZoom: CGFloat
    /// Constructor-threaded test seam; production callers use the parser-backed default.
    let markdownPreviewBuilder: MacMarkdownPreviewDocumentBuilder
    let pinnedTextEnabled: Bool
    let mutatePinnedText: ((UUID, MacLegacyOutboundOwner.Mutation) async throws -> Void)?
    let pinSelection: ((UUID) throws -> MacPinSelectionAction)?
    let unpin: ((UUID, MacLegacyOutboundOwner.PinPreimage) async throws -> Void)?
    let pinHasConflict: (UUID) -> Bool

    init(
        note: Note?,
        title: Binding<String> = .constant(""),
        attributedText: Binding<NSAttributedString>,
        markdownEditorMode: Binding<MarkdownEditorMode>,
        syncBridge: MacEditorSyncBridge,
        formattingController: MacFormattingController,
        loadError: String?,
        saveError: String?,
        onTextChanged: @escaping () -> Void,
        resignFocusToggleToken: Int,
        noteViewZoom: CGFloat,
        markdownPreviewBuilder: MacMarkdownPreviewDocumentBuilder =
            MacMarkdownPreviewDocumentBuilder(),
        pinnedTextEnabled: Bool = false,
        mutatePinnedText: ((UUID, MacLegacyOutboundOwner.Mutation) async throws -> Void)? = nil,
        pinSelection: ((UUID) throws -> MacPinSelectionAction)? = nil,
        unpin: ((UUID, MacLegacyOutboundOwner.PinPreimage) async throws -> Void)? = nil,
        pinHasConflict: @escaping (UUID) -> Bool = { _ in false }
    ) {
        self.note = note
        _title = title
        _attributedText = attributedText
        _markdownEditorMode = markdownEditorMode
        self.syncBridge = syncBridge
        self.formattingController = formattingController
        self.loadError = loadError
        self.saveError = saveError
        self.onTextChanged = onTextChanged
        self.resignFocusToggleToken = resignFocusToggleToken
        self.noteViewZoom = noteViewZoom
        self.markdownPreviewBuilder = markdownPreviewBuilder
        self.pinnedTextEnabled = pinnedTextEnabled
        self.mutatePinnedText = mutatePinnedText
        self.pinSelection = pinSelection
        self.unpin = unpin
        self.pinHasConflict = pinHasConflict
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            // MYR-195 Slice 2: mode picker. Routes through MyRAMMacRootView's modeSelection binding.
            Picker("Editor Mode", selection: $markdownEditorMode) {
                Text("Edit").tag(MarkdownEditorMode.edit)
                    .accessibilityIdentifier("markdown-edit-mode")
                Text("Preview").tag(MarkdownEditorMode.preview)
                    .accessibilityIdentifier("markdown-preview-mode")
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("markdown-mode-picker")

            MacFormattingToolbar(controller: formattingController, enabled: note != nil && markdownEditorMode == .edit)

            if let note, let mutatePinnedText {
                MacPinnedTextSection(
                    note: note,
                    enabled: pinnedTextEnabled && markdownEditorMode == .edit,
                    hasSelection: formattingController.hasPinnableSelection,
                    mutate: mutatePinnedText,
                    pinSelection: beginPinSelection,
                    transferEnabled: pinSelection != nil,
                    unpin: unpin,
                    hasConflict: pinHasConflict,
                    isBusy: $pinnedTextBusy,
                    errorMessage: $pinnedTextError,
                    draft: $pinnedTextDraft,
                    expanded: $pinnedTextExpanded
                )
                .id(note.id)
            }

            // MYR-195 Slice 2: ZStack keeps the AppKit text view alive during Preview so its
            // undo manager, selection, and buffer are preserved across mode switches (§10.4).
            ZStack {
                MacTextViewRepresentable(
                    attributedText: $attributedText,
                    syncBridge: syncBridge,
                    formattingController: formattingController,
                    noteID: note?.id,
                    editorEnabled: markdownEditorMode == .edit,
                    onTextChanged: onTextChanged,
                    resignFocusToggleToken: resignFocusToggleToken,
                    zoom: noteViewZoom,
                    onPinSelection: canStartPinSelection ? beginPinSelection : nil
                )
                .frame(minWidth: 160, minHeight: 200)
                // Screen-space padding belongs outside NSScrollView magnification.
                .padding(.horizontal, MacNoteViewZoom.screenSpaceHorizontalInset)
                .padding(.vertical, MacNoteViewZoom.screenSpaceVerticalInset)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.separator, lineWidth: 1)
                }
                .opacity(markdownEditorMode == .edit ? 1 : 0)
                .allowsHitTesting(markdownEditorMode == .edit)
                .accessibilityHidden(markdownEditorMode != .edit)

                MacMarkdownPreviewTextView(
                    source: attributedText.string,
                    zoom: noteViewZoom,
                    isActive: markdownEditorMode == .preview,
                    builder: markdownPreviewBuilder
                )
                .frame(minWidth: 160, minHeight: 200)
                // Screen-space padding belongs outside NSScrollView magnification.
                .padding(.horizontal, MacNoteViewZoom.screenSpaceHorizontalInset)
                .padding(.vertical, MacNoteViewZoom.screenSpaceVerticalInset)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.separator, lineWidth: 1)
                }
                .opacity(markdownEditorMode == .preview ? 1 : 0)
                .allowsHitTesting(markdownEditorMode == .preview)
                .accessibilityHidden(markdownEditorMode != .preview)
            }
            .frame(minWidth: 160, minHeight: 200)

            if let loadError {
                Text(loadError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else if let saveError {
                Text(saveError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(minWidth: 200, minHeight: 280)
        .onChange(of: note?.id) { _, _ in
            pinnedTextExpanded = false
            pinnedTextDraft = nil
            pinnedTextError = nil
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("NOTE TITLE")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("Untitled", text: $title)
                .font(.title2.weight(.semibold))
                .textFieldStyle(.roundedBorder)
                .disabled(note == nil || markdownEditorMode != .edit)
                .help("Edit Title")
                .accessibilityLabel("Edit Title")
                .accessibilityIdentifier("mac-note-edit-title")
        }
    }
}

/// Row disclosure is scene-local presentation state. Global actions clear all
/// exceptions; individual row clicks never modify a persisted pin.
struct MacPinnedTextRowDisclosure {
    private var overrides: Set<UUID> = []

    func isExpanded(_ id: UUID, allExpanded: Bool) -> Bool {
        allExpanded != overrides.contains(id)
    }

    mutating func toggle(_ id: UUID) {
        if overrides.remove(id) == nil { overrides.insert(id) }
    }

    mutating func reset() { overrides.removeAll() }
}

/// A light surface in dark appearance and a dark surface in light appearance.
/// The same explicit ink is used for text and the native menu symbol.
struct MacPinnedTextPalette {
    let highlight: NSColor
    let ink: NSColor

    init(darkAppearance: Bool) {
        if darkAppearance {
            highlight = NSColor(srgbRed: 216.0 / 255, green: 219.0 / 255, blue: 224.0 / 255, alpha: 1)
            ink = NSColor(srgbRed: 28.0 / 255, green: 31.0 / 255, blue: 35.0 / 255, alpha: 1)
        } else {
            highlight = NSColor(srgbRed: 58.0 / 255, green: 64.0 / 255, blue: 74.0 / 255, alpha: 1)
            ink = NSColor(srgbRed: 248.0 / 255, green: 249.0 / 255, blue: 250.0 / 255, alpha: 1)
        }
    }

    /// A non-template symbol preserves its ink in the native menu label instead
    /// of inheriting the surrounding window's contrasting template color.
    func menuIcon() -> NSImage? {
        guard let image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil),
              let colored = image.withSymbolConfiguration(.init(paletteColors: [ink])) else { return nil }
        colored.isTemplate = false
        return colored
    }
}

/// Presentation owns only disclosure and an unsaved explicit draft. All model
/// writes go through the scene's save boundary and the process-owned journal.
struct MacPinnedTextSection: View {
    let note: Note
    let enabled: Bool
    let hasSelection: Bool
    let mutate: (UUID, MacLegacyOutboundOwner.Mutation) async throws -> Void
    let pinSelection: () -> Void
    let transferEnabled: Bool
    let unpin: ((UUID, MacLegacyOutboundOwner.PinPreimage) async throws -> Void)?
    let hasConflict: (UUID) -> Bool
    @Binding var isBusy: Bool
    @Binding var errorMessage: String?
    @Binding var draft: String?
    @Binding var expanded: Bool
    @State private var rowDisclosure = MacPinnedTextRowDisclosure()
    @Environment(\.colorScheme) private var colorScheme
    @State private var editingPin: MacLegacyOutboundOwner.PinPreimage?
    @FocusState private var draftFocused: Bool

    init(note: Note, enabled: Bool, hasSelection: Bool,
         mutate: @escaping (UUID, MacLegacyOutboundOwner.Mutation) async throws -> Void,
         pinSelection: @escaping () -> Void, transferEnabled: Bool = true,
         unpin: ((UUID, MacLegacyOutboundOwner.PinPreimage) async throws -> Void)? = nil,
         hasConflict: @escaping (UUID) -> Bool,
         isBusy: Binding<Bool>, errorMessage: Binding<String?>, draft: Binding<String?>,
         expanded: Binding<Bool>) {
        self.note = note
        self.enabled = enabled
        self.hasSelection = hasSelection
        self.mutate = mutate
        self.pinSelection = pinSelection
        self.transferEnabled = transferEnabled
        self.unpin = unpin
        self.hasConflict = hasConflict
        _isBusy = isBusy
        _errorMessage = errorMessage
        _draft = draft
        _expanded = expanded
    }

    private var pins: [PinnedThought] {
        note.pinnedThoughts.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    rowDisclosure.reset()
                    expanded.toggle()
                } label: {
                    Label("Pinned Text (\(pins.count))", systemImage: expanded ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Collapse all pinned text to one line each" : "Expand all pinned text")
                .accessibilityIdentifier("mac-pinned-text-disclosure")
                Spacer()
                Button("Pin Selection", action: pinSelection)
                    .disabled(!enabled || !transferEnabled || !hasSelection || isBusy || draft != nil)
                    .help("Select text in the note body, then pin it here or from the right-click menu.")
                    .accessibilityIdentifier("mac-pinned-text-pin-selection")
                Button("Add") {
                    editingPin = nil
                    draft = ""
                    errorMessage = nil
                }
                .disabled(!enabled || isBusy || draft != nil)
                .accessibilityLabel("Add pinned text")
                .accessibilityIdentifier("mac-pinned-text-add")
            }
            if !pins.isEmpty {
                ViewThatFits(in: .vertical) {
                    pinRows.fixedSize(horizontal: false, vertical: true)
                    ScrollView { pinRows }
                }
                .frame(maxHeight: 112)
            }
            if let _ = draft {
                Text(editingPin == nil ? "New pinned text" : "Edit pinned text")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("Enter pinned text…", text: Binding(get: { draft ?? "" }, set: { draft = $0 }), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(2...4)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(draftFocused ? Color.accentColor : Color(nsColor: .separatorColor),
                                          lineWidth: draftFocused ? 2 : 1)
                            .allowsHitTesting(false)
                    }
                    .focused($draftFocused)
                    .onAppear { draftFocused = true }
                    .accessibilityLabel("Pinned text draft")
                    .accessibilityIdentifier("mac-pinned-text-draft")
                    .disabled(!enabled || isBusy)
                HStack {
                    Button("Cancel") { draft = nil; editingPin = nil; errorMessage = nil }
                        .disabled(isBusy)
                    Button("Save") {
                        guard let text = draft else { return }
                        let mutation: MacLegacyOutboundOwner.Mutation = editingPin.map { .edit($0, text) } ?? .add(text)
                        run(clearDraft: true) { try await mutate(note.id, mutation) }
                    }
                    .disabled(!enabled || isBusy || (draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Save pinned text")
                    .accessibilityIdentifier("mac-pinned-text-save")
                }
            }
            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("mac-pinned-text-error")
            }
        }
        .font(.callout)
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    private var pinRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(pins.enumerated()), id: \.element.id) { index, pin in
                pinRow(pin, index: index, count: pins.count)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pinRow(_ pin: PinnedThought, index: Int, count: Int) -> some View {
        let preimage = MacLegacyOutboundOwner.PinPreimage(pin)
        let unavailable = !enabled || isBusy || draft != nil || hasConflict(pin.id)
        let palette = MacPinnedTextPalette(darkAppearance: colorScheme == .dark)
        let ink = Color(nsColor: palette.ink)
        let rowExpanded = rowDisclosure.isExpanded(pin.id, allExpanded: expanded)
        return HStack(alignment: .top, spacing: 4) {
            Button {
                rowDisclosure.toggle(pin.id)
            } label: {
                Text(pin.text.isEmpty ? "Pinned text" : pin.text)
                    .foregroundStyle(ink)
                    .lineLimit(rowExpanded ? nil : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            .accessibilityValue(rowExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(rowExpanded ? "Collapse this pinned text" : "Expand this pinned text")
            .accessibilityIdentifier("mac-pinned-text-row-\(pin.id.uuidString)")
            // Reserve only the width of one compact native menu, not four buttons.
            Menu {
                Button("Edit") { editingPin = preimage; draft = preimage.text; errorMessage = nil }
                Button("Move Up") { run { try await mutate(note.id, .move(preimage, up: true)) } }
                    .disabled(index == 0)
                Button("Move Down") { run { try await mutate(note.id, .move(preimage, up: false)) } }
                    .disabled(index == count - 1)
                Divider()
                if let unpin {
                    Button("Unpin") { run { try await unpin(note.id, preimage) } }
                }
                Button("Delete", role: .destructive) { run { try await mutate(note.id, .remove(preimage)) } }
            } label: {
                if let icon = palette.menuIcon() {
                    Image(nsImage: icon).renderingMode(.original)
                } else {
                    Image(systemName: "ellipsis.circle").foregroundStyle(ink)
                }
            }
            .menuStyle(.borderlessButton)
            .tint(ink)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(unavailable)
            .help("Edit, reorder or delete pinned text")
            .accessibilityLabel("Pinned text actions")
            .accessibilityIdentifier("mac-pinned-text-actions-\(pin.id.uuidString)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: palette.highlight), in: RoundedRectangle(cornerRadius: 5))
    }

    private func run(clearDraft: Bool = false, _ action: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        Task { @MainActor in
            defer { isBusy = false }
            do {
                try await action()
                if clearDraft { draft = nil; editingPin = nil }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
#endif
