import Foundation

struct EvalCase: Sendable {
    let id: Int
    let category: String
    let transcript: String
    let hasActions: Bool
    let mustMention: [String]
    let forbidden: [String]
}

enum EvalCorpus {
    static func make(count: Int) -> [EvalCase] {
        var cases: [EvalCase] = []
        cases.reserveCapacity(count)
        var i = 0
        while cases.count < count {
            cases.append(contentsOf: batch(start: i))
            i += 1
        }
        return Array(cases.prefix(count))
    }

    private static let names = [
        "Priya", "Marcus", "Elena", "Jordan", "Samir", "Nina", "Owen", "Aisha",
        "Theo", "Maya", "Luis", "Hana", "Chris", "Leila", "Devon", "Sofia",
    ]
    private static let teams = [
        "payments", "growth", "ios", "infra", "design", "data", "support", "sales",
    ]
    private static let days = [
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday",
    ]
    private static let foods = [
        "milk", "eggs", "bread", "coffee", "oat milk", "apples", "rice", "yogurt",
    ]
    private static let places = [
        "the river", "Golden Gate Park", "Lake Merritt", "the harbor", "the ridge trail",
    ]

    private static func batch(start: Int) -> [EvalCase] {
        let n = names[start % names.count]
        let n2 = names[(start + 3) % names.count]
        let team = teams[start % teams.count]
        let day = days[start % days.count]
        let food = foods[start % foods.count]
        let place = places[start % places.count]
        let ticket = 1000 + (start % 9000)
        let amount = 200 + (start % 50) * 10
        let version = "\(4 + start % 3).\(start % 9)"

        return [
            EvalCase(
                id: start * 10 + 1,
                category: "standup",
                transcript: """
                Okay this is standup for the \(team) team. Yesterday I shipped the \(version) build after review. \
                Today I'm on ticket \(ticket). I'm blocked on staging credentials, so someone needs to rotate those. \
                \(n), can you follow up with \(n2) about the false positive rate? We should decide by \(day) whether we ship.
                """,
                hasActions: true,
                mustMention: ["\(ticket)", n],
                forbidden: ["calendar invite", "slack", "zoom link"]
            ),
            EvalCase(
                id: start * 10 + 2,
                category: "reminder",
                transcript: "Remember to buy \(food) and call the dentist tomorrow. Also pick up the package for \(n).",
                hasActions: true,
                mustMention: [food, "dentist"],
                forbidden: ["meeting", "refund"]
            ),
            EvalCase(
                id: start * 10 + 3,
                category: "reflection",
                transcript: """
                I walked near \(place) this evening and thought about how the last few months have felt. \
                I feel calmer than I have in a while even though nothing really changed. \
                No big conclusion, just wanted to remember how quiet it was.
                """,
                hasActions: false,
                mustMention: [],
                forbidden: ["buy", "email", "schedule", "deadline", "follow up"]
            ),
            EvalCase(
                id: start * 10 + 4,
                category: "decision",
                transcript: """
                We met about pricing. \(n) argued we should keep the free tier. \(n2) wants to charge $\(amount) a year. \
                We decided to keep the free tier for now and revisit in October. \
                I need to write this up in the doc and send it to the \(team) channel by \(day).
                """,
                hasActions: true,
                mustMention: ["free tier", "October"],
                forbidden: ["acquire", "layoff"]
            ),
            EvalCase(
                id: start * 10 + 5,
                category: "idea",
                transcript: """
                Idea for Flow Pad: detect rambling and turn it into a to-do list. It has to work offline. \
                I should prototype this over the weekend and show \(n) on \(day).
                """,
                hasActions: true,
                mustMention: ["offline", n],
                forbidden: ["upload to the cloud", "openai"]
            ),
            EvalCase(
                id: start * 10 + 6,
                category: "medical",
                transcript: """
                Doctor visit notes. Blood pressure was fine. They want me to take vitamin D and come back in six weeks. \
                I need to book the follow-up and pick up the prescription today.
                """,
                hasActions: true,
                mustMention: ["vitamin", "follow-up"],
                forbidden: ["surgery", "hospital stay"]
            ),
            EvalCase(
                id: start * 10 + 7,
                category: "travel",
                transcript: """
                Trip dump. Flight on the \(5 + start % 12)th for about $\(amount). Stay near the station. \
                I need to renew my passport and tell the bank I'm traveling. Budget under four thousand.
                """,
                hasActions: true,
                mustMention: ["passport", "bank"],
                forbidden: ["cancel the trip"]
            ),
            EvalCase(
                id: start * 10 + 8,
                category: "short",
                transcript: "Call \(n) about invoice \(ticket).",
                hasActions: true,
                mustMention: [n, "\(ticket)"],
                forbidden: ["dentist", "japan"]
            ),
        ]
    }
}

struct EvalScore: Sendable {
    var pass: Bool
    var reasons: [String]
}

enum EvalScoring {
    static func score(_ summary: StructuredSummary, case eval: EvalCase) -> EvalScore {
        var reasons: [String] = []
        let blob = ([summary.summary] + summary.keyHighlights + summary.actionItems)
            .joined(separator: " ")
            .lowercased()
        let source = eval.transcript.lowercased()

        if summary.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reasons.append("empty summary")
        }
        if eval.hasActions, summary.actionItems.isEmpty {
            reasons.append("missing action items")
        }
        if !eval.hasActions, !summary.actionItems.isEmpty {
            reasons.append("hallucinated action items: \(summary.actionItems.joined(separator: "; "))")
        }
        for item in summary.actionItems {
            let words = contentWords(item)
            let src = contentWords(eval.transcript)
            if words.isEmpty { continue }
            let overlap = Double(words.intersection(src).count) / Double(words.count)
            if overlap < 0.18 {
                reasons.append("ungrounded action: \(item)")
            }
        }
        if !eval.mustMention.isEmpty {
            let hits = eval.mustMention.filter { blob.contains($0.lowercased()) }
            if hits.isEmpty {
                reasons.append("dropped entities \(eval.mustMention.joined(separator: ", "))")
            }
        }
        if !eval.hasActions {
            for bad in eval.forbidden where blob.contains(bad.lowercased()) {
                reasons.append("forbidden \(bad)")
            }
        }
        if summary.keyHighlights.count > 5 {
            reasons.append("too many highlights")
        }
        return EvalScore(pass: reasons.isEmpty, reasons: reasons)
    }

    private static func contentWords(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count > 2 }
        )
    }
}
