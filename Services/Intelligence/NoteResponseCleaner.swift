import Foundation

/// Post-process on-device model output (Compass ResponseCleaner, adapted for notes).
enum NoteResponseCleaner {
    static func clean(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let openers = [
            "sure!", "sure,", "sure.", "great question", "of course",
            "certainly", "absolutely", "here's a summary", "here is a summary",
            "this note is about", "the user said", "the transcript says",
        ]
        let lower = s.lowercased()
        for opener in openers where lower.hasPrefix(opener) {
            s = String(s.dropFirst(opener.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = s.first {
                s = String(first).uppercased() + s.dropFirst()
            }
            break
        }
        s = s.replacingOccurrences(of: #"\s*\[[0-9]+\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[^\S\n]{2,}"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanSummary(_ summary: StructuredSummary) -> StructuredSummary {
        StructuredSummary(
            summary: clean(summary.summary),
            keyHighlights: summary.keyHighlights.map { clean($0) }.filter { !$0.isEmpty },
            actionItems: summary.actionItems.map { clean($0) }.filter { !$0.isEmpty }
        )
    }
}
