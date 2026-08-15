import Foundation

/// Cheap follow-up chips after a note answer (Compass FollowUpSuggester).
enum NoteFollowUps {
    static func suggest(question: String, answer: String, note: String, max: Int = 3) -> [String] {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !a.isEmpty else { return [] }

        let lowerQ = q.lowercased()
        let lowerA = a.lowercased()
        let lowerN = note.lowercased()
        var out: [String] = []

        if lowerN.contains("need to") || lowerN.contains("follow up") || lowerA.contains("action") {
            out.append("What are the action items?")
        }
        if lowerN.contains("decid") || lowerQ.contains("decid") {
            out.append("What was decided?")
        }
        out.append("Who needs to do what?")
        if a.count > 220 {
            out.append("Give me a shorter version")
        }
        if lowerQ.contains("who") || lowerA.contains("priya") {
            out.append("What did they commit to?")
        }
        if !lowerQ.contains("block") && (lowerN.contains("block") || lowerN.contains("stuck")) {
            out.append("What is blocked?")
        }
        out.append("What should I do next?")

        var seen = Set<String>()
        var unique: [String] = []
        for s in out {
            let key = s.lowercased()
            guard seen.insert(key).inserted else { continue }
            if key == q.lowercased() { continue }
            unique.append(s)
            if unique.count == max { break }
        }
        return unique
    }
}
