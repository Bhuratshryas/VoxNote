import Foundation

/// Adaptive test-time compute (Snell et al. / Archon): spend extra inference
/// only when the note or question looks hard.
enum NoteDifficulty: String, Sendable {
    case easy
    case medium
    case hard

    var sampleCount: Int {
        switch self {
        case .easy, .medium: return 1
        case .hard: return 2
        }
    }

    var maxRevisionRounds: Int {
        switch self {
        case .easy: return 0
        case .medium: return 1
        case .hard: return 2
        }
    }

    var usesChainOfThought: Bool {
        switch self {
        case .easy: return false
        case .medium, .hard: return true
        }
    }

    var usesPlanThenSolve: Bool {
        self == .hard
    }

    var allowsAdaptiveExtraSample: Bool {
        self == .hard
    }
}

enum NoteDifficultyEstimator {
    static func estimateNote(_ text: String) -> NoteDifficulty {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        var score = 0
        if words.count >= 220 { score += 3 }
        else if words.count >= 80 { score += 2 }
        else if words.count >= 30 { score += 1 }

        let lower = trimmed.lowercased()
        let multiTopic = ["first", "second", "third", "also", "plus", "another", "then"]
        if multiTopic.filter({ lower.contains($0) }).count >= 2 { score += 1 }

        let taskCues = ["need to", "should", "remind", "follow up", "by friday", "deadline", "todo", "action"]
        if taskCues.contains(where: { lower.contains($0) }) { score += 1 }

        if score >= 4 { return .hard }
        if score >= 2 { return .medium }
        return .easy
    }

    static func estimateQuestion(_ question: String, noteLength: Int) -> NoteDifficulty {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = q.lowercased()
        let words = q.split(whereSeparator: \.isWhitespace)

        if ["hi", "hello", "thanks", "thank you"].contains(where: { lower == $0 }) {
            return .easy
        }

        var score = 0
        if words.count >= 16 { score += 2 }
        else if words.count >= 8 { score += 1 }
        if noteLength > 2500 { score += 1 }

        let multi = [" and ", "compare", "versus", "why", "how", "list all", "who needs", "what was decided"]
        if multi.contains(where: { lower.contains($0) }) { score += 2 }

        if score >= 4 { return .hard }
        if score >= 2 { return .medium }
        return .easy
    }
}
