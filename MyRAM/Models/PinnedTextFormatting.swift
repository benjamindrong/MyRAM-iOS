import AnchoredSequenceCore
import Foundation

/// The structural formatting that belongs to one exact pinned text.
///
/// Formatting is bound to the text it was captured with. Any other text, such
/// as a plain-text edit, a merged remote edit or a resolved conflict, has no
/// formatting from this value, so runs can never be applied to characters they
/// were not authored for.
struct PinnedTextFormatting: Codable, Equatable, Sendable {
    enum ValidationError: Error, Equatable {
        case unsupportedVersion(Int)
        case runOutOfBounds
        case runsOverlapOrUnordered
        case emptyRun
        case redundantRun
        case invalidAssignment(SyncTextMarkKey)
        case unboundText
    }

    struct Assignment: Codable, Equatable, Sendable {
        let key: SyncTextMarkKey
        let value: SyncTextMarkAssignment
    }

    /// One maximal span of identical, non-clear formatting, in UTF-16 units
    /// relative to the start of `text`.
    struct Run: Codable, Equatable, Sendable {
        let startUTF16Offset: Int
        let utf16Length: Int
        /// Non-clear assignments in `SyncTextMarkKey.allCases` order.
        let assignments: [Assignment]
    }

    static let currentVersion = 1

    let version: Int
    let text: String
    let runs: [Run]

    private enum CodingKeys: String, CodingKey { case version, text, runs }

    init(text: String, runs: [Run]) throws {
        self.version = Self.currentVersion
        self.text = text
        self.runs = runs
        try validate()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        text = try container.decode(String.self, forKey: .text)
        runs = try container.decode([Run].self, forKey: .runs)
        try validate()
    }

    /// Stored formatting that describes exactly `text`, if any.
    static func stored(_ data: Data?, boundTo text: String) -> PinnedTextFormatting? {
        guard let data, let value = try? JSONDecoder().decode(PinnedTextFormatting.self, from: data),
              value.isBound(to: text) else { return nil }
        return value
    }

    func isBound(to candidate: String) -> Bool {
        NoteSequenceStateExactText.matches(text, candidate)
    }

    /// The formatting inside `range` of resolved body spans, rebased to the
    /// start of the range. Returns nil when the range carries no formatting.
    static func capture(
        from spans: [SyncTextResolvedMarkSpan], range: NSRange, text: String
    ) throws -> PinnedTextFormatting? {
        guard range.length == text.utf16.count else { throw ValidationError.runOutOfBounds }
        var runs: [Run] = []
        for span in spans {
            let start = max(span.startUTF16Offset, range.location)
            let end = min(span.startUTF16Offset + span.utf16Length, range.location + range.length)
            guard end > start else { continue }
            let assignments = canonical(span.assignments)
            guard !assignments.isEmpty else { continue }
            let offset = start - range.location
            if let last = runs.last, last.assignments == assignments,
               last.startUTF16Offset + last.utf16Length == offset {
                runs[runs.count - 1] = Run(startUTF16Offset: last.startUTF16Offset,
                                           utf16Length: last.utf16Length + end - start,
                                           assignments: assignments)
            } else {
                runs.append(Run(startUTF16Offset: offset, utf16Length: end - start, assignments: assignments))
            }
        }
        return runs.isEmpty ? nil : try PinnedTextFormatting(text: text, runs: runs)
    }

    /// Dense assignments for every UTF-16 unit of `text`, clearing what no
    /// run formats. Used to restore the text into a body exactly as captured.
    func denseRuns() -> [(utf16Length: Int, assignments: [SyncTextMarkKey: SyncTextMarkAssignment])] {
        var result: [(Int, [SyncTextMarkKey: SyncTextMarkAssignment])] = []
        var offset = 0
        for run in runs {
            if run.startUTF16Offset > offset { result.append((run.startUTF16Offset - offset, [:])) }
            result.append((run.utf16Length, Dictionary(uniqueKeysWithValues: run.assignments.map { ($0.key, $0.value) })))
            offset = run.startUTF16Offset + run.utf16Length
        }
        let total = text.utf16.count
        if total > offset { result.append((total - offset, [:])) }
        return result
    }

    private static func canonical(_ assignments: [SyncTextMarkKey: SyncTextMarkAssignment]) -> [Assignment] {
        SyncTextMarkKey.allCases.compactMap { key in
            guard let value = assignments[key], value != .clear else { return nil }
            return Assignment(key: key, value: value)
        }
    }

    private func validate() throws {
        guard version == Self.currentVersion else { throw ValidationError.unsupportedVersion(version) }
        let total = text.utf16.count
        var previousEnd = 0
        var previous: [Assignment]?
        for run in runs {
            guard run.utf16Length > 0, !run.assignments.isEmpty else { throw ValidationError.emptyRun }
            guard run.startUTF16Offset >= previousEnd else { throw ValidationError.runsOverlapOrUnordered }
            guard run.utf16Length <= total - run.startUTF16Offset else { throw ValidationError.runOutOfBounds }
            // Maximal runs keep one canonical encoding for each formatting.
            guard !(run.startUTF16Offset == previousEnd && previous == run.assignments) else {
                throw ValidationError.redundantRun
            }
            var lastKeyIndex = -1
            for assignment in run.assignments {
                guard let keyIndex = SyncTextMarkKey.allCases.firstIndex(of: assignment.key),
                      keyIndex > lastKeyIndex, assignment.value != .clear else {
                    throw ValidationError.invalidAssignment(assignment.key)
                }
                do { try assignment.value.validate(for: assignment.key) } catch {
                    throw ValidationError.invalidAssignment(assignment.key)
                }
                lastKeyIndex = keyIndex
            }
            previousEnd = run.startUTF16Offset + run.utf16Length
            previous = run.assignments
        }
    }
}

extension PinnedThought {
    /// The formatting of this exact text, if any.
    var formatting: PinnedTextFormatting? {
        PinnedTextFormatting.stored(formattingData, boundTo: text)
    }

    /// Adopt formatting authored for this pin's current text. Formatting for
    /// any other text does not describe these characters, so none is kept.
    func adoptFormatting(_ formatting: PinnedTextFormatting?) {
        guard let formatting, formatting.isBound(to: text) else {
            if formattingData != nil { formattingData = nil }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Only strings and integers: encoding a validated value cannot fail.
        guard let data = try? encoder.encode(formatting) else {
            preconditionFailure("PinnedTextFormatting must always encode")
        }
        if formattingData != data { formattingData = data }
    }
}
