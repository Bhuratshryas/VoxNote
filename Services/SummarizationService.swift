import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

struct StructuredSummary {
    var summary: String
    var keyHighlights: [String]
    var actionItems: [String]
}

struct NoteAnswer {
    var text: String
    var followUps: [String]
}

final class SummarizationService: @unchecked Sendable {
    static let shared = SummarizationService()
    private let llmChunkCharacterLimit = 3500

    private init() {}

    func summarize(_ text: String) async -> String {
        let s = await generateStructuredSummary(text)
        return s.summary
    }

    /// Two-word title for the note (e.g. "Team Standup", "Project Ideas").
    func generateTwoWordTitle(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "New Note" }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), let result = await generateTwoWordTitleWithLLM(trimmed) {
            return result
        }
        #endif
        return fallbackTitle(from: trimmed)
    }

    /// Answer a question about the note using the given context (summary + transcript/content).
    func ask(question: String, context: String) async -> String {
        await askDetailed(question: question, context: context).text
    }

    func askDetailed(question: String, context: String) async -> NoteAnswer {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !c.isEmpty else { return NoteAnswer(text: "", followUps: []) }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), let result = await askWithLLM(question: q, context: c) {
            let cleaned = NoteResponseCleaner.clean(result)
            return NoteAnswer(
                text: cleaned,
                followUps: NoteFollowUps.suggest(question: q, answer: cleaned, note: c)
            )
        }
        #endif
        return NoteAnswer(
            text: "Ask is available when Apple Intelligence is enabled on this device.",
            followUps: []
        )
    }

    /// Summary paragraph, key highlights, and action items.
    func generateStructuredSummary(_ text: String) async -> StructuredSummary {
        await generateStructuredSummary(text, budget: nil)
    }

    /// `budget` overrides adaptive test-time compute (used by the eval harness).
    func generateStructuredSummary(_ text: String, budget: NoteDifficulty?) async -> StructuredSummary {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return StructuredSummary(summary: "", keyHighlights: [], actionItems: [])
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), let result = await generateStructuredSummaryWithLLM(trimmed, budget: budget) {
            var cleaned = NoteFaithfulness.dropUngrounded(NoteResponseCleaner.cleanSummary(result), source: trimmed)
            cleaned = mergeExtractiveActions(cleaned, source: trimmed)
            return cleaned
        }
        #endif
        return fallbackStructuredSummary(trimmed)
    }

    // MARK: - Apple Foundation Models (on-device LLM, iOS 26+, Apple Intelligence)

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    @Generable
    struct GeneratedTitle {
        @Guide(description: "A concise, natural title for the note: 2 to 4 real words in Title Case, no punctuation. Use only words that fit the note's actual topic; never invent or blend words.")
        var title: String
    }

    @available(iOS 26.0, *)
    private func generateTwoWordTitleWithLLM(_ text: String) async -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        let instructions = Instructions("""
            You create a short, natural title that captures the main topic of a note.
            Use 2 to 4 real words in Title Case. Do not use punctuation. Do not invent or
            blend words together — only use words appropriate to the note's topic.
            """)
        let session = LanguageModelSession(instructions: instructions)
        let input = String(text.prefix(1500))
        do {
            let response = try await session.respond(to: input, generating: GeneratedTitle.self)
            return sanitizeTitle(response.content.title)
        } catch {
            // Fall back to free-text if guided generation is unavailable.
            do {
                let response = try await session.respond(to: input)
                return sanitizeTitle(response.content)
            } catch {
                return nil
            }
        }
    }

    private func sanitizeTitle(_ raw: String) -> String? {
        let allowed = CharacterSet.letters.union(.whitespaces).union(CharacterSet(charactersIn: "-&"))
        let cleaned = String(raw.unicodeScalars.filter { allowed.contains($0) })
        let words = cleaned.split(whereSeparator: { $0 == " " || $0 == "\n" }).prefix(4).map(String.init)
        let joined = words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return joined.isEmpty ? nil : joined.capitalized
    }

    /// Guided-generation schema for the on-device model. Using @Generable makes the
    /// model return a typed object directly, so we never have to scrape free text for
    /// bullet characters or section headers (the previous, fragile approach).
    @available(iOS 26.0, *)
    @Generable
    struct GeneratedNoteSummary {
        @Guide(description: "A dense, specific 1-3 sentence summary of the note. Mention the concrete people, decisions, numbers, dates, blockers, and outcomes that actually appear. Avoid generic filler and do not restate that it is a note or recording.")
        var summary: String

        @Guide(description: "Between 2 and 5 short bullet points, each a specific fact, decision, or topic from the note. Plain text only, no leading dashes or bullet symbols.")
        var keyHighlights: [String]

        @Guide(description: "Concrete action items explicitly present in the note: tasks, follow-ups, commitments, or deadlines. Phrase each as a short imperative starting with a verb, e.g. 'Rotate the Stripe staging keys'. Leave this empty if the note contains no tasks. Never invent items that are not in the note.")
        var actionItems: [String]
    }

    @available(iOS 26.0, *)
    private func generateStructuredSummaryWithLLM(_ text: String, budget: NoteDifficulty? = nil) async -> StructuredSummary? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }

        let difficulty = budget ?? NoteDifficultyEstimator.estimateNote(text)
        let instructions = Instructions(NotePersona.summarySystem)
        let chunks = chunkText(text, maxCharacters: llmChunkCharacterLimit)

        let draft: StructuredSummary?
        if chunks.count <= 1 {
            draft = await bestOfSummary(text, instructions: instructions, difficulty: difficulty, source: text)
        } else {
            // Long note: summarize each chunk, then hierarchically merge (context-aware merge).
            var partials: [StructuredSummary] = []
            for chunk in chunks {
                if let partial = await generateStructuredSummaryChunkWithLLM(chunk, instructions: instructions) {
                    partials.append(NoteFaithfulness.dropUngrounded(partial, source: chunk))
                }
            }
            guard !partials.isEmpty else { return nil }
            if partials.count == 1 {
                draft = partials[0]
            } else {
                var merged = ""
                for (i, p) in partials.enumerated() {
                    merged += "SECTION \(i + 1) SUMMARY: \(p.summary)\n"
                    if !p.keyHighlights.isEmpty {
                        merged += "SECTION \(i + 1) HIGHLIGHTS:\n" + p.keyHighlights.map { "- \($0)" }.joined(separator: "\n") + "\n"
                    }
                    if !p.actionItems.isEmpty {
                        merged += "SECTION \(i + 1) ACTIONS:\n" + p.actionItems.map { "- \($0)" }.joined(separator: "\n") + "\n"
                    }
                    merged += "\n"
                }
                let combinedPrompt = """
                The following are summaries of consecutive sections of one long note. Combine them
                into a single coherent summary of the whole note. Merge duplicate points, keep all
                distinct decisions and action items, and preserve chronological order.

                \(merged)
                """
                draft = await generateStructuredSummaryChunkWithLLM(combinedPrompt, instructions: instructions)
                    ?? StructuredSummary(
                        summary: partials.map(\.summary).joined(separator: " "),
                        keyHighlights: Array(partials.flatMap(\.keyHighlights).prefix(5)),
                        actionItems: Array(partials.flatMap(\.actionItems).prefix(5))
                    )
            }
        }

        guard var result = draft else { return nil }
        result = NoteFaithfulness.dropUngrounded(NoteResponseCleaner.cleanSummary(result), source: text)

        var rounds = 0
        while rounds < difficulty.maxRevisionRounds {
            let critique = NoteFaithfulness.critique(summary: result, source: text)
            guard critique.needsRevision else { break }
            if let revised = await reviseSummary(result, source: text, critique: critique) {
                result = NoteFaithfulness.dropUngrounded(NoteResponseCleaner.cleanSummary(revised), source: text)
            } else {
                break
            }
            rounds += 1
        }
        return result
    }

    @available(iOS 26.0, *)
    private func bestOfSummary(
        _ text: String,
        instructions: Instructions,
        difficulty: NoteDifficulty,
        source: String
    ) async -> StructuredSummary? {
        let n = difficulty.sampleCount
        var candidates: [NoteFaithfulness.ScoredCandidate] = []
        for i in 0..<n {
            let input = i == 0 ? text : text + "\n\n(Produce a denser, more specific draft. Keep only facts from the note.)"
            guard let draft = await generateStructuredSummaryChunkWithLLM(input, instructions: instructions) else { continue }
            let cleaned = NoteFaithfulness.dropUngrounded(NoteResponseCleaner.cleanSummary(draft), source: source)
            let score = NoteFaithfulness.score(cleaned, source: source)
            candidates.append(.init(summary: cleaned, score: score))
            if score >= 0.85, candidates.count >= 1 { break }
        }
        if difficulty.allowsAdaptiveExtraSample, candidates.count >= 2 {
            let a = candidates[0].summary.summary
            let b = candidates[1].summary.summary
            if !NoteFaithfulness.answersAgree(a, b) {
                if let extra = await generateStructuredSummaryChunkWithLLM(
                    text + "\n\n(Be decisive. Capture every named person, date, and task.)",
                    instructions: instructions
                ) {
                    let cleaned = NoteFaithfulness.dropUngrounded(NoteResponseCleaner.cleanSummary(extra), source: source)
                    candidates.append(.init(summary: cleaned, score: NoteFaithfulness.score(cleaned, source: source)))
                }
            }
        }
        return NoteFaithfulness.selectBest(candidates)
            ?? candidates.first?.summary
    }

    @available(iOS 26.0, *)
    private func reviseSummary(
        _ draft: StructuredSummary,
        source: String,
        critique: NoteFaithfulness.Critique
    ) async -> StructuredSummary? {
        let prompt = """
        Note:
        \(String(source.prefix(8000)))

        Draft:
        SUMMARY: \(draft.summary)
        KEY HIGHLIGHTS:
        \(draft.keyHighlights.map { "- \($0)" }.joined(separator: "\n"))
        ACTION ITEMS:
        \(draft.actionItems.map { "- \($0)" }.joined(separator: "\n"))

        Critique to address:
        \(critique.revisionBlock)
        """
        let session = LanguageModelSession(instructions: Instructions(NotePersona.revisionSystem))
        do {
            let response = try await session.respond(to: prompt, generating: GeneratedNoteSummary.self)
            let g = response.content
            return StructuredSummary(
                summary: g.summary.trimmingCharacters(in: .whitespacesAndNewlines),
                keyHighlights: g.keyHighlights.map { cleanBullet($0) }.filter { !$0.isEmpty },
                actionItems: g.actionItems.map { cleanBullet($0) }.filter { !$0.isEmpty }
            )
        } catch {
            return await generateStructuredSummaryChunkFreeText(prompt)
        }
    }

    @available(iOS 26.0, *)
    private func generateStructuredSummaryChunkWithLLM(
        _ text: String,
        instructions: Instructions
    ) async -> StructuredSummary? {
        let session = LanguageModelSession(instructions: instructions)
        do {
            let response = try await session.respond(to: text, generating: GeneratedNoteSummary.self)
            let g = response.content
            let summary = g.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let highlights = g.keyHighlights.map { cleanBullet($0) }.filter { !$0.isEmpty }
            let actions = g.actionItems.map { cleanBullet($0) }.filter { !$0.isEmpty }
            // If guided generation returned nothing useful, treat as failure so callers fall back.
            if summary.isEmpty && highlights.isEmpty && actions.isEmpty { return nil }
            return StructuredSummary(
                summary: summary,
                keyHighlights: Array(highlights.prefix(5)),
                actionItems: Array(actions.prefix(5))
            )
        } catch {
            // Guided generation unavailable/failed: fall back to free-text + robust parsing.
            return await generateStructuredSummaryChunkFreeText(text)
        }
    }

    @available(iOS 26.0, *)
    private func generateStructuredSummaryChunkFreeText(_ text: String) async -> StructuredSummary? {
        let instructions = Instructions("""
            \(NotePersona.summarySystem)

            Output exactly three sections using these labels, nothing else:

            SUMMARY:
            <one short paragraph>

            KEY HIGHLIGHTS:
            - <point>
            - <point>

            ACTION ITEMS:
            - <imperative task>
            - <imperative task>
            """)
        let session = LanguageModelSession(instructions: instructions)
        do {
            let response = try await session.respond(to: text)
            let parsed = parseStructuredOutput(response.content)
            if parsed.summary.isEmpty && parsed.keyHighlights.isEmpty && parsed.actionItems.isEmpty {
                return nil
            }
            return parsed
        } catch {
            return nil
        }
    }

    private func parseStructuredOutput(_ raw: String) -> StructuredSummary {
        var summary = ""
        var keyHighlights: [String] = []
        var actionItems: [String] = []
        let lines = raw.components(separatedBy: .newlines)
        var section = ""
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }

            if let rest = headerBody(t, matching: ["SUMMARY", "OVERVIEW", "TL;DR"]) {
                section = "summary"
                if !rest.isEmpty { summary = summary.isEmpty ? rest : "\(summary) \(rest)" }
                continue
            }
            if let rest = headerBody(t, matching: ["KEY HIGHLIGHTS", "HIGHLIGHTS", "KEY POINTS", "MAIN POINTS"]) {
                section = "highlights"
                if let b = bulletBody(rest) { keyHighlights.append(b) }
                continue
            }
            if let rest = headerBody(t, matching: ["ACTION ITEMS", "ACTIONS", "TODO", "TO-DO", "NEXT STEPS", "TASKS"]) {
                section = "items"
                if let b = bulletBody(rest) { actionItems.append(b) }
                continue
            }

            switch section {
            case "summary":
                summary = summary.isEmpty ? t : "\(summary) \(t)"
            case "highlights":
                if let b = bulletBody(t) { keyHighlights.append(b) }
            case "items":
                if let b = bulletBody(t) { actionItems.append(b) }
            default:
                break
            }
        }
        return StructuredSummary(
            summary: summary.isEmpty ? (raw.components(separatedBy: .newlines).first ?? "") : summary,
            keyHighlights: keyHighlights.isEmpty && summary.isEmpty
                ? extractiveSummarize(raw).components(separatedBy: .newlines).map { cleanBullet($0) }.filter { !$0.isEmpty }
                : keyHighlights,
            actionItems: actionItems
        )
    }

    /// If `line` is one of the given section headers (tolerating markdown like
    /// `**Key Highlights:**`, `### Summary`, leading numbers, and a trailing colon),
    /// returns whatever text follows the header on the same line (possibly empty).
    private func headerBody(_ line: String, matching keys: [String]) -> String? {
        var normalized = line
        while let first = normalized.first, "#*>-• \t".contains(first) {
            normalized.removeFirst()
        }
        let upper = normalized.uppercased()
        for key in keys {
            if upper.hasPrefix(key) {
                let after = upper.dropFirst(key.count).drop { $0 == " " || $0 == "*" }
                if after.first == ":" || after.isEmpty {
                    let idx = normalized.index(normalized.startIndex, offsetBy: key.count)
                    var rest = String(normalized[idx...])
                    rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " :*"))
                    return rest
                }
            }
        }
        return nil
    }

    /// Returns the cleaned content of a bullet/numbered line, or nil if the line
    /// isn't a list item.
    private func bulletBody(_ line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let markers = ["•", "-", "*", "·", "‣", "◦", "–", "—"]
        if markers.contains(where: { t.hasPrefix($0) }) {
            let cleaned = cleanBullet(t)
            return cleaned.isEmpty ? nil : cleaned
        }
        // Numbered lists like "1." "1)" "(1)".
        if let re = try? NSRegularExpression(pattern: "^\\(?\\d{1,2}[.)]\\s+"),
           re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil {
            let cleaned = cleanBullet(t)
            return cleaned.isEmpty ? nil : cleaned
        }
        return nil
    }

    private func cleanBullet(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        // Strip a leading list marker (bullet symbol or number).
        if let re = try? NSRegularExpression(pattern: "^(\\(?\\d{1,2}[.)]|[•\\-*·‣◦–—])\\s*"),
           let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let r = Range(m.range, in: t) {
            t.removeSubrange(r)
        }
        // Strip surrounding markdown bold/italic markers.
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " *_"))
        return t.trimmingCharacters(in: .whitespaces)
    }

    @available(iOS 26.0, *)
    private func askWithLLM(question: String, context: String) async -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        let difficulty = NoteDifficultyEstimator.estimateQuestion(question, noteLength: context.count)

        var system = NotePersona.askSystem
        if difficulty.usesChainOfThought {
            system += "\nThink privately about which sentences in the note answer the question, then write the answer."
        }
        if difficulty.usesPlanThenSolve {
            system += "\nFor multi-part questions, answer each part in order."
        }

        let n = difficulty.sampleCount
        var drafts: [(text: String, score: Double)] = []
        for i in 0..<n {
            let nudge = i == 0 ? "" : "\nBe more specific and use names from the note."
            let prompt = """
            Note:
            \(String(context.prefix(12000)))

            Question: \(question)\(nudge)
            """
            let session = LanguageModelSession(instructions: Instructions(system))
            do {
                let response = try await session.respond(to: prompt)
                let cleaned = NoteResponseCleaner.clean(response.content)
                let critique = NoteFaithfulness.critiqueAnswer(question: question, answer: cleaned, source: context)
                drafts.append((cleaned, 1.0 - critique.severity))
            } catch {
                continue
            }
        }
        guard var best = drafts.max(by: { $0.score < $1.score })?.text else { return nil }

        var rounds = 0
        while rounds < difficulty.maxRevisionRounds {
            let critique = NoteFaithfulness.critiqueAnswer(question: question, answer: best, source: context)
            guard critique.needsRevision else { break }
            let session = LanguageModelSession(instructions: Instructions(NotePersona.revisionSystem))
            let prompt = """
            Note:
            \(String(context.prefix(8000)))

            Question: \(question)

            Draft answer:
            \(best)

            Critique to address:
            \(critique.revisionBlock)
            """
            do {
                let response = try await session.respond(to: prompt)
                best = NoteResponseCleaner.clean(response.content)
            } catch {
                break
            }
            rounds += 1
        }
        return best
    }

    #endif

    private func fallbackTitle(from text: String) -> String {
        var first = ""
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, stop in
            if let s = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                first = String(s.prefix(50))
                stop = true
            }
        }
        let words = first.split(separator: " ").prefix(2).map(String.init)
        return words.joined(separator: " ").isEmpty ? "New Note" : words.joined(separator: " ")
    }

    private func mergeExtractiveActions(_ summary: StructuredSummary, source: String) -> StructuredSummary {
        guard summary.actionItems.isEmpty else { return summary }
        let extracted = extractiveActionItems(source)
        guard !extracted.isEmpty else { return summary }
        return StructuredSummary(
            summary: summary.summary,
            keyHighlights: summary.keyHighlights,
            actionItems: Array(extracted.prefix(5))
        )
    }

    func fallbackStructuredSummary(_ text: String) -> StructuredSummary {
        let bullets = extractiveSummarize(text)
        let lines = bullets.components(separatedBy: .newlines).map { cleanBullet($0) }.filter { !$0.isEmpty }
        let summary = lines.first ?? compressSentence(text)
        return StructuredSummary(
            summary: "• \(summary)",
            keyHighlights: Array(lines.prefix(5)),
            actionItems: extractiveActionItems(text)
        )
    }

    // MARK: - Extractive Fallback

    private let stopWords: Set<String> = [
        "the", "a", "an", "is", "are", "was", "were", "be", "been", "being",
        "have", "has", "had", "do", "does", "did", "will", "would", "could",
        "should", "may", "might", "shall", "can", "need", "dare", "ought",
        "used", "to", "of", "in", "for", "on", "with", "at", "by", "from",
        "as", "into", "through", "during", "before", "after", "above", "below",
        "between", "out", "off", "over", "under", "again", "further", "then",
        "once", "here", "there", "when", "where", "why", "how", "all", "both",
        "each", "few", "more", "most", "other", "some", "such", "no", "nor",
        "not", "only", "own", "same", "so", "than", "too", "very", "just",
        "now", "and", "but", "or", "if", "while", "that", "this", "these",
        "those", "it", "its", "i", "me", "my", "we", "our", "you", "your",
        "he", "him", "his", "she", "her", "they", "them", "their", "what",
        "which", "who", "whom", "um", "uh", "like", "know", "think", "well",
        "yeah", "okay", "ok", "right", "going", "gonna", "got", "get", "don",
        "really", "actually", "basically", "just", "stuff", "thing", "things",
    ]

    private func extractiveActionItems(_ text: String) -> [String] {
        let cues = [
            "need to", "have to", "has to", "should", "remind", "remember to", "follow up",
            "don't forget", "dont forget", "can you", "pick up", "call the", "call ",
            "book the", "write this", "send it", "rotate", "schedule", "come back",
        ]
        var items: [String] = []
        var seen = Set<String>()
        for sentence in splitSentences(text) {
            let lower = sentence.lowercased()
            guard cues.contains(where: { lower.contains($0) }) else { continue }
            let cleaned = compressSentence(sentence)
            let key = cleaned.lowercased()
            guard !cleaned.isEmpty, seen.insert(key).inserted else { continue }
            items.append(cleaned)
            if items.count == 5 { break }
        }
        if items.isEmpty {
            let words = text.split(whereSeparator: \.isWhitespace)
            let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let imperative = ["call ", "email ", "buy ", "book ", "send ", "pick ", "text ", "pay ", "message "]
            if words.count <= 28, imperative.contains(where: { lower.hasPrefix($0) }) || lower.contains("remember to") {
                let cleaned = compressSentence(text)
                if !cleaned.isEmpty { items.append(cleaned) }
            }
        }
        return items
    }

    private func extractiveSummarize(_ text: String) -> String {
        let sentences = splitSentences(text)
        guard sentences.count > 1 else {
            return "• \(compressSentence(text))"
        }

        let frequencies = wordFrequencies(in: text)
        var scored: [(index: Int, sentence: String, score: Double)] = sentences
            .enumerated()
            .map { index, sentence in
                var score = sentenceScore(sentence, frequencies: frequencies)
                if index == 0 { score *= 1.3 }
                if index == sentences.count - 1 { score *= 1.1 }
                let wordCount = sentence.split(separator: " ").count
                if wordCount < 4 { score *= 0.3 }
                if wordCount > 6 && wordCount < 25 { score *= 1.2 }
                return (index, sentence, score)
            }

        let targetCount = min(5, max(2, sentences.count * 3 / 10))
        scored.sort { $0.score > $1.score }

        let topKeywords = frequencies.sorted { $0.value > $1.value }.prefix(6).map(\.key)
        let keywordSet = Set(topKeywords)

        let selected = scored.prefix(targetCount)
            .sorted { $0.index < $1.index }
            .map { "• \(boldKeywords(compressSentence($0.sentence), keywords: keywordSet))" }

        return selected.joined(separator: "\n")
    }

    private func compressSentence(_ sentence: String) -> String {
        let fillers = [
            "I think that ", "I think ", "I was thinking ", "I mean ",
            "you know ", "I guess ", "so basically ", "basically ",
            "actually ", "like ", "well ", "so ", "and then ",
            "I was like ", "it's like ", "kind of ", "sort of ",
            "I feel like ", "to be honest ", "at the end of the day ",
            "the thing is ", "what I'm saying is ",
        ]
        var r = sentence
        for f in fillers where r.lowercased().hasPrefix(f.lowercased()) {
            r = String(r.dropFirst(f.count))
            r = r.prefix(1).uppercased() + r.dropFirst()
            break
        }
        let words = r.split(separator: " ")
        if words.count > 15 { r = words.prefix(14).joined(separator: " ") + "..." }
        return r.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func boldKeywords(_ text: String, keywords: Set<String>) -> String {
        var r = text
        for word in keywords.sorted(by: { $0.count > $1.count }).prefix(2) {
            let pat = "\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
            if let re = try? NSRegularExpression(pattern: pat, options: .caseInsensitive),
               let m = re.firstMatch(in: r, range: NSRange(r.startIndex..., in: r)),
               let sr = Range(m.range, in: r)
            {
                r = r.replacingCharacters(in: sr, with: "**\(String(r[sr]))**")
            }
        }
        return r
    }

    private func splitSentences(_ text: String) -> [String] {
        var s: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let v = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { s.append(v) }
        }
        return s.isEmpty ? [text] : s
    }

    private func wordFrequencies(in text: String) -> [String: Int] {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0) && $0.count > 2 }
        var f: [String: Int] = [:]
        for w in words { f[w, default: 0] += 1 }
        return f
    }

    private func sentenceScore(_ sentence: String, frequencies: [String: Int]) -> Double {
        let words = sentence.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0) }
        guard !words.isEmpty else { return 0 }
        return words.reduce(0.0) { $0 + Double(frequencies[$1] ?? 0) } / Double(words.count)
    }

    private func chunkText(_ text: String, maxCharacters: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return [trimmed] }

        func splitOversized(_ s: String) -> [String] {
            guard s.count > maxCharacters else { return [s] }
            var out: [String] = []
            var i = s.startIndex
            while i < s.endIndex {
                let j = s.index(i, offsetBy: maxCharacters, limitedBy: s.endIndex) ?? s.endIndex
                let part = String(s[i..<j]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !part.isEmpty { out.append(part) }
                i = j
            }
            return out.isEmpty ? [String(s.prefix(maxCharacters))] : out
        }

        var chunks: [String] = []
        var current = ""
        for sentence in splitSentences(trimmed) {
            for piece in splitOversized(sentence) {
                if current.isEmpty {
                    current = piece
                    continue
                }
                if current.count + piece.count + 1 <= maxCharacters {
                    current += " " + piece
                } else {
                    chunks.append(current)
                    current = piece
                }
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
