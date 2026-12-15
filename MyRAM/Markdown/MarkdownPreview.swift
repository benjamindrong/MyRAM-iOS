// MarkdownPreview.swift
// Shared across the iOS application target and the native Mac application target.
// Owns: mode enum, reminder copy, parser result, parser, block projection, and SwiftUI preview surface.
// Does NOT own: note content, persistence, sync, file I/O, or editor state.

import Foundation
import SwiftUI

// MARK: - Mode

/// Presentation-only mode for the note editor. Must not be persisted, encoded, or added to Note.
enum MarkdownEditorMode: String, CaseIterable, Identifiable {
    case edit
    case preview

    var id: Self { self }
}

// MARK: - Reminder copy

/// Centralizes the exact Jira-approved reminder string. Both platforms must display this verbatim.
enum MarkdownPreviewCopy {
    static let reminder =
        "Markdown Preview only renders formatting written as Markdown syntax. " +
        "Formatting applied with MyRAM's rich-text controls will not appear here " +
        "or in exported .md files."
}

// MARK: - Parser result

/// Explicit success/fallback value. Parser errors never leak into the editor surface.
enum MarkdownPreviewContent: Equatable {
    /// Foundation successfully parsed the source. Rendered as attributed text.
    case rendered(AttributedString)
    /// Foundation threw a parse error. The exact unmodified source is shown as selectable plain text.
    case plainText(String)
}

// MARK: - Parser

/// Pure, deterministic, Foundation-based Markdown parser.
/// No persistence, view-model, sync, platform, or file-I/O dependencies.
/// Never inspects richTextContentData.
struct MarkdownPreviewParser {
    typealias ParseOperation = (String) throws -> AttributedString

    private let parseOperation: ParseOperation

    init(parseOperation: @escaping ParseOperation = Self.defaultFoundationParse) {
        self.parseOperation = parseOperation
    }

    private static func defaultFoundationParse(_ source: String) throws -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .throwError,
            languageCode: nil
        )
        return try AttributedString(markdown: source, options: options)
    }

    /// Returns the inline-attributed parse result. Used by parser contract tests.
    func parse(_ source: String) -> MarkdownPreviewContent {
        do {
            let attributed = try parseOperation(source)
            return .rendered(attributed)
        } catch {
            // Contract: exact plain-text fallback on any Foundation parse failure.
            // Do not trim, normalize, or modify source.
            return .plainText(source)
        }
    }

    /// Returns the immutable block projection used by MarkdownPreviewView.
    func parseDocument(_ source: String) -> MarkdownPreviewResult {
        do {
            let attributed = try parseOperation(source)
            let document = MarkdownPreviewDocument(from: attributed)
            return .rendered(document)
        } catch {
            return .plainTextFallback(source)
        }
    }
}

// MARK: - Block projection result

/// The result type used by MarkdownPreviewView. Separates Foundation-failure fallback from
/// projection success, so an unrecognized presentation intent never triggers plain-text fallback.
enum MarkdownPreviewResult: Equatable {
    case rendered(MarkdownPreviewDocument)
    case plainTextFallback(String)
}


// MARK: - Block projection

/// Immutable, shared block model derived solely from Foundation AttributedString + presentation intents.
/// Supported block types: paragraph, heading, orderedListItem, unorderedListItem,
/// blockQuote, codeBlock, and table.
/// Inline semantics (emphasis, strong, links, inline code) remain AttributedString attributes
/// inside each block. They are never separate block cases.
/// Unknown/future Foundation intents render as .paragraph — never trigger plain-text fallback.
/// Never inspects or tokenizes the raw Markdown source string.
struct MarkdownPreviewDocument: Equatable {
    let blocks: [MarkdownPreviewBlock]

    init(from attributed: AttributedString) {
        self.blocks = Self.extractBlocks(from: attributed)
    }

    private init(blocks: [MarkdownPreviewBlock]) {
        self.blocks = blocks
    }

    static let empty = MarkdownPreviewDocument(blocks: [])

    private static func extractBlocks(from attributed: AttributedString) -> [MarkdownPreviewBlock] {
        guard !attributed.characters.isEmpty else { return [] }

        var blocks: [MarkdownPreviewBlock] = []
        var pendingRuns: [AttributedString] = []
        var pendingTable: MarkdownTableAccumulator?
        var currentIntent: PresentationIntent? = nil
        var currentKind: MarkdownBlockKind = .paragraph

        func flushPendingRuns() {
            guard !pendingRuns.isEmpty else { return }
            var merged = AttributedString()
            for run in pendingRuns { merged += run }
            blocks.append(MarkdownPreviewBlock(kind: currentKind, content: merged))
            pendingRuns = []
        }

        func flushPendingTable() {
            guard let table = pendingTable?.makeTable() else { return }
            blocks.append(
                MarkdownPreviewBlock(
                    kind: .table(table),
                    content: AttributedString()
                )
            )
            pendingTable = nil
        }

        for run in attributed.runs {
            let intent = run.presentationIntent

            if let tableMetadata = MarkdownTableRunMetadata(intent: intent) {
                flushPendingRuns()
                currentIntent = nil
                currentKind = .paragraph

                if pendingTable?.identity != tableMetadata.tableIdentity {
                    flushPendingTable()
                    pendingTable = MarkdownTableAccumulator(
                        identity: tableMetadata.tableIdentity,
                        columnCount: tableMetadata.columnCount
                    )
                }

                pendingTable?.append(
                    AttributedString(attributed[run.range]),
                    metadata: tableMetadata
                )
                continue
            }

            flushPendingTable()

            let kind = MarkdownBlockKind(from: intent)

            // Group runs ONLY when their presentation intent identity and block kind match.
            // Distinct list items or separate paragraphs have different intents and will NOT be merged.
            if intent != currentIntent || kind != currentKind {
                flushPendingRuns()
                currentIntent = intent
                currentKind = kind
            }
            pendingRuns.append(AttributedString(attributed[run.range]))
        }

        flushPendingRuns()
        flushPendingTable()
        return blocks
    }
}

struct MarkdownPreviewBlock: Equatable, Identifiable {
    let id = UUID()
    let kind: MarkdownBlockKind
    let content: AttributedString

    static func == (lhs: MarkdownPreviewBlock, rhs: MarkdownPreviewBlock) -> Bool {
        lhs.kind == rhs.kind && lhs.content == rhs.content
    }
}

struct MarkdownListMetadata: Equatable {
    enum Style: Equatable {
        case ordered(ordinal: Int)
        case unordered
    }

    let style: Style
    let depth: Int
}

struct MarkdownPreviewTable: Equatable {
    let columnCount: Int
    let rows: [MarkdownPreviewTableRow]
}

struct MarkdownPreviewTableRow: Equatable {
    let index: Int
    let isHeader: Bool
    let cells: [MarkdownPreviewTableCell]
}

struct MarkdownPreviewTableCell: Equatable {
    let columnIndex: Int
    let content: AttributedString
}

private struct MarkdownTableRunMetadata {
    let tableIdentity: Int
    let columnCount: Int
    let rowIndex: Int
    let isHeader: Bool
    let columnIndex: Int

    init?(intent: PresentationIntent?) {
        guard let intent else { return nil }

        var tableIdentity: Int?
        var columnCount: Int?
        var rowIndex: Int?
        var isHeader = false
        var columnIndex: Int?

        for component in intent.components {
            switch component.kind {
            case .table(let columns):
                tableIdentity = component.identity
                columnCount = columns.count
            case .tableHeaderRow:
                rowIndex = 0
                isHeader = true
            case .tableRow(let index):
                rowIndex = index
            case .tableCell(let index):
                columnIndex = index
            default:
                break
            }
        }

        guard let tableIdentity,
              let columnCount,
              columnCount > 0,
              let rowIndex,
              rowIndex >= 0,
              let columnIndex,
              columnIndex >= 0,
              columnIndex < columnCount else {
            return nil
        }

        self.tableIdentity = tableIdentity
        self.columnCount = columnCount
        self.rowIndex = rowIndex
        self.isHeader = isHeader
        self.columnIndex = columnIndex
    }
}

private struct MarkdownTableAccumulator {
    let identity: Int
    let columnCount: Int
    private var rows: [Int: MarkdownTableRowAccumulator] = [:]

    init(identity: Int, columnCount: Int) {
        self.identity = identity
        self.columnCount = columnCount
    }

    mutating func append(
        _ content: AttributedString,
        metadata: MarkdownTableRunMetadata
    ) {
        guard metadata.tableIdentity == identity,
              metadata.columnCount == columnCount else {
            return
        }

        var row = rows[metadata.rowIndex]
            ?? MarkdownTableRowAccumulator(isHeader: metadata.isHeader)
        row.isHeader = row.isHeader || metadata.isHeader
        row.append(content, columnIndex: metadata.columnIndex)
        rows[metadata.rowIndex] = row
    }

    func makeTable() -> MarkdownPreviewTable {
        let projectedRows = rows.keys.sorted().map { rowIndex in
            let row = rows[rowIndex]!
            let cells = (0..<columnCount).map { columnIndex in
                MarkdownPreviewTableCell(
                    columnIndex: columnIndex,
                    content: row.cells[columnIndex] ?? AttributedString()
                )
            }
            return MarkdownPreviewTableRow(
                index: rowIndex,
                isHeader: row.isHeader,
                cells: cells
            )
        }

        return MarkdownPreviewTable(
            columnCount: columnCount,
            rows: projectedRows
        )
    }
}

private struct MarkdownTableRowAccumulator {
    var isHeader: Bool
    var cells: [Int: AttributedString] = [:]

    mutating func append(_ content: AttributedString, columnIndex: Int) {
        var cell = cells[columnIndex] ?? AttributedString()
        cell += content
        cells[columnIndex] = cell
    }
}

/// Shared block classifications derived from Foundation presentation intents.
/// Unknown or future Foundation presentation intents map to .paragraph.
enum MarkdownBlockKind: Equatable {
    case paragraph
    case heading(level: Int)
    case orderedListItem(MarkdownListMetadata)
    case unorderedListItem(MarkdownListMetadata)
    case blockQuote
    case codeBlock
    case table(MarkdownPreviewTable)
}

extension MarkdownBlockKind {
    init(from intent: PresentationIntent?) {
        guard let intent else {
            self = .paragraph
            return
        }

        var headingLevel: Int? = nil
        var isQuote = false
        var isCode = false

        // Track list containers in path order to select innermost list style
        enum ListContainerType {
            case ordered
            case unordered
        }
        var listContainers: [ListContainerType] = []
        var depth = 0
        var foundOrdinal: Int? = nil

        for component in intent.components {
            switch component.kind {
            case .header(let level):
                headingLevel = level
            case .orderedList:
                listContainers.append(.ordered)
                depth += 1
            case .unorderedList:
                listContainers.append(.unordered)
                depth += 1
            case .listItem(let ordinal):
                // Foundation emits nested presentation components innermost-first, so the first
                // positive list-item ordinal belongs to the innermost list container rendered here.
                if foundOrdinal == nil, ordinal > 0 {
                    foundOrdinal = ordinal
                }
            case .blockQuote:
                isQuote = true
            case .codeBlock:
                isCode = true
            case .paragraph:
                break
            case .thematicBreak, .table, .tableHeaderRow, .tableRow, .tableCell:
                break
            @unknown default:
                break
            }
        }

        if let level = headingLevel {
            self = .heading(level: level)
            return
        }
        if isCode {
            self = .codeBlock
            return
        }
        if isQuote {
            self = .blockQuote
            return
        }

        // Innermost list container takes precedence for marker style (Foundation lists components innermost-first)
        if let innermost = listContainers.first {
            let effectiveDepth = max(1, depth)

            switch innermost {
            case .ordered:
                guard let ordinal = foundOrdinal, ordinal > 0 else {
                    self = .paragraph
                    return
                }
                self = .orderedListItem(MarkdownListMetadata(style: .ordered(ordinal: ordinal), depth: effectiveDepth))
                return

            case .unordered:
                self = .unorderedListItem(MarkdownListMetadata(style: .unordered, depth: max(1, depth)))
                return
            }
        }

        self = .paragraph
    }
}

// MARK: - Shared Preview surface

/// Read-only, selectable SwiftUI Markdown preview surface. Shared across iOS and macOS targets.
/// Renders only from `source`. Never writes, normalizes, or persists. No remote content.
struct MarkdownPreviewView: View {
    let source: String

    var body: some View {
#if os(iOS)
        // A hosted UIKit panel's intrinsic content width must never determine
        // the enclosing editor width. The scroll view owns the document's
        // vertical extent; the editor owns the finite preview viewport.
        GeometryReader { viewport in
            previewContent
                .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
#else
        previewContent
#endif
    }

    private var previewContent: some View {
        VStack(spacing: 0) {
#if os(iOS)
            NativeEditorPanel(identifier: "markdown-preview-reminder", fitsProposedWidth: true) {
                MarkdownPreviewReminder()
            }
#else
            MarkdownPreviewReminder()
                .accessibilityIdentifier("markdown-preview-reminder")
#endif

            Divider()

            ScrollView {
                documentSurface
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("markdown-preview-body")
            }
        }
    }

    @ViewBuilder
    private var documentSurface: some View {
#if os(iOS)
        NativeEditorPanel(identifier: "markdown-preview-body", fitsProposedWidth: true) { previewBody }
#else
        previewBody
#endif
    }

    @ViewBuilder
    private var previewBody: some View {
        let result = MarkdownPreviewParser().parseDocument(source)
        switch result {
        case .rendered(let document):
            if document.blocks.isEmpty {
                EmptyView()
            } else {
                MarkdownDocumentView(document: document)
            }
        case .plainTextFallback(let text):
#if os(iOS)
            NativeEditorPanel(identifier: "markdown-preview-fallback", fitsProposedWidth: true) {
                Text(text).font(.body).textSelection(.enabled)
            }
#else
            Text(text).font(.body).textSelection(.enabled)
                .accessibilityIdentifier("markdown-preview-fallback")
#endif
        }
    }
}

// MARK: - Document renderer

private struct MarkdownDocumentView: View {
    let document: MarkdownPreviewDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(document.blocks) { block in
                MarkdownBlockView(block: block)
            }
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownPreviewBlock

    var body: some View {
        switch block.kind {
        case .paragraph:
            Text(block.content)
                .font(.body)
        case .heading(let level):
#if os(iOS)
            NativePreviewText(content: block.content, style: level == 1 ? .title1 : level == 2 ? .title2 : level == 3 ? .title3 : .headline,
                              identifier: "markdown-preview-heading", bold: true)
#else
            Text(block.content)
                .font(headingFont(level: level))
                .fontWeight(.bold)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(block.content.characters))
                .accessibilityIdentifier("markdown-preview-heading")
#endif
        case .orderedListItem(let metadata):
            HStack(alignment: .top, spacing: 6) {
                if case .ordered(let ordinal) = metadata.style {
                    Text("\(ordinal).")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 20, alignment: .trailing)
                }
#if os(iOS)
                NativePreviewText(content: block.content, style: .body,
                                  identifier: "markdown-preview-ordered-list-item", spoken: orderedAccessibilityLabel(metadata: metadata))
#else
                Text(block.content)
                    .font(.body)
#endif
            }
            .padding(.leading, CGFloat(max(0, metadata.depth - 1)) * 16)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(orderedAccessibilityLabel(metadata: metadata))
            .accessibilityIdentifier("markdown-preview-ordered-list-item")
        case .unorderedListItem(let metadata):
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 12, alignment: .center)
#if os(iOS)
                NativePreviewText(content: block.content, style: .body,
                                  identifier: "markdown-preview-unordered-list-item", spoken: "• \(String(block.content.characters))")
#else
                Text(block.content)
                    .font(.body)
#endif
            }
            .padding(.leading, CGFloat(max(0, metadata.depth - 1)) * 16)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("• \(String(block.content.characters))")
            .accessibilityIdentifier("markdown-preview-unordered-list-item")
        case .blockQuote:
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 3)
                Text(block.content)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        case .codeBlock:
            Text(block.content)
                .font(.system(.body, design: .monospaced))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        case .table(let table):
            MarkdownTableView(table: table)
        }
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .title
        case 2: return .title2
        case 3: return .title3
        default: return .headline
        }
    }

    private func orderedAccessibilityLabel(metadata: MarkdownListMetadata) -> String {
        guard case .ordered(let ordinal) = metadata.style else {
            return String(block.content.characters)
        }
        return "\(ordinal). \(String(block.content.characters))"
    }
}


private struct MarkdownTableView: View {
    let table: MarkdownPreviewTable

    var body: some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(table.rows, id: \.index) { row in
                GridRow {
                    ForEach(row.cells, id: \.columnIndex) { cell in
                        tableCell(cell, in: row)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("markdown-preview-table")
    }

    @ViewBuilder
    private func tableCell(
        _ cell: MarkdownPreviewTableCell,
        in row: MarkdownPreviewTableRow
    ) -> some View {
        Group {
#if os(iOS)
            NativePreviewText(content: cell.content, style: row.isHeader ? .headline : .body,
                            identifier: "markdown-preview-table-cell-\(row.index)-\(cell.columnIndex)")
#else
            if row.isHeader {
                Text(cell.content)
                    .font(.body)
                    .fontWeight(.semibold)
            } else {
                Text(cell.content)
                    .font(.body)
            }
#endif
        }
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(row.isHeader ? Color.secondary.opacity(0.12) : Color.clear)
        .overlay(
            Rectangle()
                .stroke(Color.secondary.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(cell.content.characters))
        .accessibilityIdentifier(
            "markdown-preview-table-cell-\(row.index)-\(cell.columnIndex)"
        )
    }
}

// MARK: - Reminder

/// Persistent, non-scrolling reminder displayed above the preview body.
/// Never intercepts selection or link interaction in the body.
struct MarkdownPreviewReminder: View {
    var body: some View {
        Text(MarkdownPreviewCopy.reminder)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(reminderBackgroundColor)
            .accessibilityLabel(MarkdownPreviewCopy.reminder)
    }

    private var reminderBackgroundColor: Color {
#if os(macOS)
        Color(nsColor: .windowBackgroundColor)
#else
        Color(uiColor: .secondarySystemBackground)
#endif
    }
}

#if os(iOS)
import UIKit

private struct NativePreviewText: UIViewRepresentable {
    let content: AttributedString
    let style: UIFont.TextStyle
    let identifier: String
    var spoken: String? = nil
    var bold = false

    func makeUIView(context: Context) -> UITextView {
        let text = UITextView()
        text.isEditable = false
        text.isSelectable = true
        text.isScrollEnabled = false
        text.backgroundColor = .clear
        text.textContainerInset = .zero
        text.textContainer.lineFragmentPadding = 0
        text.adjustsFontForContentSizeCategory = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        guard width > 0 else { return .zero }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    func updateUIView(_ text: UITextView, context: Context) {
        let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: text.traitCollection)
        var styled = content
        for run in content.runs {
            let intent = run.inlinePresentationIntent ?? []
            // Resolve Markdown styling once. Otherwise UITextView can apply the
            // original inline intent again and replace the combined heading traits.
            styled[run.range].inlinePresentationIntent = nil
            var base = font
            if intent.contains(.code) {
                base = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
                styled[run.range].uiKit.backgroundColor = .secondarySystemBackground
            }
            var traits = base.fontDescriptor.symbolicTraits
            if bold || intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            let descriptor = base.fontDescriptor.withSymbolicTraits(traits) ?? base.fontDescriptor
            styled[run.range].uiKit.font = UIFont(descriptor: descriptor, size: base.pointSize)
            styled[run.range].uiKit.foregroundColor = .label
            if intent.contains(.strikethrough) {
                styled[run.range].uiKit.strikethroughStyle = .single
            }
        }
        let rendered = NSAttributedString(styled)
        // Reassigning attributedText on unrelated SwiftUI updates clears the selection.
        if !rendered.isEqual(to: text.attributedText) {
            text.attributedText = rendered
        }
        text.accessibilityIdentifier = identifier
        text.accessibilityLabel = spoken ?? String(content.characters)
        if bold { text.accessibilityTraits.insert(.header) }
        else { text.accessibilityTraits.remove(.header) }
    }
}
#endif
