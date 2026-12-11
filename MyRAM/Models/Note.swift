// Note.swift
import Foundation
import SwiftData

@Model
final class Note {
    @Attribute(.unique) var id: UUID = UUID()
    var title: String
    var content: String
    @Attribute(.externalStorage) var richTextContentData: Data?
    var isPinned: Bool?
    var createdAt: Date
    var modifiedAt: Date
    var deletedAt: Date?
    // Once body and pinned text have moved atomically, a body-only bootstrap
    // must never again represent this note (including after delivery dequeue).
    // Optional for stores written before atomic transfers existed.
    var requiresAtomicPinnedTextBootstrap: Bool?
    var folder: Folder?
    @Relationship(deleteRule: .cascade, inverse: \NotePhotoAttachment.note)
    var photoAttachments: [NotePhotoAttachment] = []
    @Relationship(deleteRule: .cascade, inverse: \PinnedThought.note)
    var pinnedThoughts: [PinnedThought] = []

    init(title: String = "", content: String = "", folder: Folder? = nil) {
        self.title = title
        self.content = content
        self.richTextContentData = nil
        self.isPinned = false
        self.createdAt = .now
        self.modifiedAt = .now
        self.deletedAt = nil
        self.folder = folder
    }
}

@Model
final class PinnedThought {
    @Attribute(.unique) var id: UUID = UUID()
    /// Change only through `setText(_:formatting:)`, so formatting can never
    /// outlive the text it was authored for.
    private(set) var text: String
    var order: Int
    var isCollapsed: Bool
    var createdAt: Date
    var modifiedAt: Date
    var note: Note?
    /// Encoded `PinnedTextFormatting`, bound to `text`. Read it through
    /// `formatting`, which ignores formatting authored for any other text.
    var formattingData: Data?

    init(text: String, order: Int, note: Note? = nil) {
        self.text = text
        self.order = order
        self.isCollapsed = false
        self.createdAt = .now
        self.modifiedAt = .now
        self.note = note
    }

    /// Replace the text together with the formatting that belongs to it.
    /// Passing the current `formatting` keeps it only if the characters are
    /// unchanged, since it is bound to its exact text.
    func setText(_ newText: String, formatting newFormatting: PinnedTextFormatting?) {
        if !text.utf16.elementsEqual(newText.utf16) { text = newText }
        adoptFormatting(newFormatting)
    }
}

@Model
final class NotePhotoAttachment {
    @Attribute(.unique) var id: UUID = UUID()
    @Attribute(.externalStorage) var imageData: Data
    var createdAt: Date
    var note: Note?

    init(imageData: Data, note: Note? = nil) {
        self.imageData = imageData
        self.createdAt = .now
        self.note = note
    }
}
