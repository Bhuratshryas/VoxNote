import Foundation

/// Weak verification + constitutional critique for note summaries and answers.
/// Grounding check: claims should share content words with the source note
/// (Compass verifier, adapted; no web sources).
enum NoteFaithfulness {
    struct Critique: Sendable {
        var issues: [String]
        var severity: Double

        var needsRevision: Bool { severity >= 0.34 || issues.contains(where: { $0.contains("invent") || $0.contains("empty") }) }

        var revisionBlock: String {
            if issues.isEmpty { return "No major issues; tighten clarity if possible." }
            return issues.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        }
    }

    struct ScoredCandidate: Sendable {
        let summary: StructuredSummary
        let score: Double
    }

    static func score(_ summary: StructuredSummary, source: String) -> Double {
        var score = 0.4
        let src = contentWords(source)
        if !summary.summary.isEmpty { score += 0.15 }
        let summaryLen = summary.summary.split(whereSeparator: \.isWhitespace).count
        if (12...80).contains(summaryLen) { score += 0.1 }

        let groundedHighlights = summary.keyHighlights.filter { overlap($0, src) >= 0.25 }
        score += 0.05 * Double(min(5, groundedHighlights.count))

        let groundedActions = summary.actionItems.filter { overlap($0, src) >= 0.25 }
        let invented = summary.actionItems.count - groundedActions.count
        score += 0.08 * Double(min(5, groundedActions.count))
        score -= 0.12 * Double(invented)

        if summary.actionItems.isEmpty, sourceLooksTaskFree(source) { score += 0.08 }
        if overlap(summary.summary, src) >= 0.2 { score += 0.1 }
        return min(1.0, max(0, score))
    }

    static func dropUngrounded(_ summary: StructuredSummary, source: String) -> StructuredSummary {
        let src = contentWords(source)
        var actions = summary.actionItems.filter { overlap($0, src) >= 0.22 }
        if sourceLooksTaskFree(source) {
            actions = []
        }
        return StructuredSummary(
            summary: summary.summary,
            keyHighlights: summary.keyHighlights.filter { overlap($0, src) >= 0.18 },
            actionItems: actions
        )
    }

    static func critique(summary: StructuredSummary, source: String) -> Critique {
        var issues: [String] = []
        var severity = 0.0
        let src = contentWords(source)

        if summary.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("Provide a real 1–3 sentence summary; do not leave it empty.")
            severity += 0.5
        }
        if overlap(summary.summary, src) < 0.12, !summary.summary.isEmpty {
            issues.append("Ground the summary in the note. Drop invented details.")
            severity += 0.3
        }
        let inventedActions = summary.actionItems.filter { overlap($0, src) < 0.22 }
        if !inventedActions.isEmpty {
            issues.append("Remove action items that are not in the note. Do not invent tasks.")
            severity += 0.35
        }
        if summary.actionItems.isEmpty, sourceHasExplicitTasks(source) {
            issues.append("The note contains tasks or follow-ups. Add those action items.")
            severity += 0.28
        }
        if summary.keyHighlights.count > 5 {
            issues.append("Keep at most 5 key highlights.")
            severity += 0.1
        }
        let waffle = ["this note", "the user", "the transcript", "this recording"]
        if waffle.contains(where: { summary.summary.lowercased().contains($0) }) {
            issues.append("Do not refer to the note as a note or transcript. Write the content directly.")
            severity += 0.15
        }
        return Critique(issues: issues, severity: min(1.0, severity))
    }

    static func critiqueAnswer(question: String, answer: String, source: String) -> Critique {
        var issues: [String] = []
        var severity = 0.0
        let a = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty {
            issues.append("Provide a real answer to the question.")
            severity += 0.5
        }
        let qWords = contentWords(question)
        if !qWords.isEmpty, overlap(answer, qWords) < 0.08, a.count > 20 {
            issues.append("Address the question's key terms more directly.")
            severity += 0.2
        }
        if overlap(answer, contentWords(source)) < 0.1, !a.lowercased().contains("does not"), !a.lowercased().contains("doesn't") {
            issues.append("Stick to facts in the note; if it is missing, say so briefly.")
            severity += 0.25
        }
        let fillers = ["sure", "great question", "as an ai"]
        if fillers.contains(where: { a.lowercased().hasPrefix($0) }) {
            issues.append("Drop filler and lead with the answer.")
            severity += 0.2
        }
        return Critique(issues: issues, severity: min(1.0, severity))
    }

    static func selectBest(_ candidates: [ScoredCandidate]) -> StructuredSummary? {
        candidates.max(by: { $0.score < $1.score })?.summary
    }

    static func answersAgree(_ a: String, _ b: String) -> Bool {
        normalize(a) == normalize(b)
    }

    // MARK: - Helpers

    private static func sourceLooksTaskFree(_ source: String) -> Bool {
        !sourceHasExplicitTasks(source)
    }

    private static func sourceHasExplicitTasks(_ source: String) -> Bool {
        let lower = source.lowercased()
        let cues = [
            "need to", "have to", "has to", "remember to", "don't forget", "dont forget",
            "follow up", "todo", "to-do", "deadline", "action item",
            "i should", "we should", "you should", "can you",
            "call ", "email ", "book the", "pick up", "buy ",
        ]
        return cues.contains(where: { lower.contains($0) })
    }

    private static func contentWords(_ text: String) -> Set<String> {
        let stop: Set<String> = [
            "the", "a", "an", "is", "are", "was", "were", "be", "to", "of", "in", "for",
            "on", "with", "at", "by", "from", "and", "but", "or", "if", "that", "this",
            "it", "its", "i", "we", "you", "they", "he", "she", "my", "our", "your",
        ]
        return Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count > 2 && !stop.contains($0) }
        )
    }

    private static func overlap(_ text: String, _ sourceWords: Set<String>) -> Double {
        let words = contentWords(text)
        guard !words.isEmpty, !sourceWords.isEmpty else { return 0 }
        return Double(words.intersection(sourceWords).count) / Double(words.count)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(24)
            .joined(separator: " ")
    }
}
