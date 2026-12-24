import Foundation

/// Puts one spoken sentence together from several recognition results.
///
/// Apple's recognition can end or start over in the middle of a sentence (after a short pause, after about
/// a minute, or when the Bluetooth route changes). The words heard so far must then not get lost.
struct UtteranceText {
    /// Text from recognition runs that have already ended
    private(set) var committed = ""
    /// Text of the current recognition run
    private(set) var segment = ""

    /// Everything said so far
    var full: String { Self.join(committed, segment) }

    /// New (partial) result of the current run
    mutating func update(_ text: String) {
        if Self.startedOver(from: segment, to: text) { commit() }
        segment = text
    }

    /// The current run has ended – keep its words and continue with the next run
    mutating func commit() {
        committed = full
        segment = ""
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .filter { !$0.isEmpty }
    }

    /// Joins both parts; if the new text already contains the earlier part, nothing is doubled
    static func join(_ earlier: String, _ later: String) -> String {
        if earlier.isEmpty { return later }
        if later.isEmpty { return earlier }
        let first = words(earlier)
        if words(later).starts(with: first) { return later }
        return earlier + " " + later
    }

    /// Within one run the text normally only grows. If it suddenly becomes much shorter and begins
    /// differently, the recognizer has dropped the earlier words and started a new sentence.
    static func startedOver(from old: String, to new: String) -> Bool {
        let before = words(old), after = words(new)
        guard before.count >= 3, let firstNew = after.first else { return false }
        return after.count * 2 <= before.count && firstNew != before.first
    }
}
