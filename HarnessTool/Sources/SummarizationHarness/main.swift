import Foundation
@preconcurrency import Speech
#if canImport(FoundationModels)
import FoundationModels
#endif

// End-to-end test harness for Flow Pad's transcription + summarization pipeline.
// It compiles the REAL app services (TranscriptionService, SummarizationService)
// and exercises them on real spoken audio synthesized with `say`.

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

func printModelAvailability() {
    #if canImport(FoundationModels)
    if #available(macOS 26.0, *) {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            log("FoundationModels: AVAILABLE (on-device LLM will be used)")
        case .unavailable(let reason):
            log("FoundationModels: UNAVAILABLE (\(reason)) -> extractive fallback will be used")
        @unknown default:
            log("FoundationModels: unknown availability")
        }
    } else {
        log("FoundationModels: requires macOS 26")
    }
    #else
    log("FoundationModels: not importable on this platform")
    #endif
}

func requestSpeechAuth() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { cont in
        SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
    }
}

// Synthesize spoken audio for a script using macOS `say`, returning the .m4a URL.
func synthesizeVoice(_ text: String, name: String) throws -> URL {
    let tmp = FileManager.default.temporaryDirectory
    let aiff = tmp.appendingPathComponent("\(name).aiff")
    let m4a = tmp.appendingPathComponent("\(name).m4a")
    try? FileManager.default.removeItem(at: aiff)
    try? FileManager.default.removeItem(at: m4a)

    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-o", aiff.path, text]
    try say.run()
    say.waitUntilExit()

    // Convert AIFF -> m4a (AAC) to match what the app records.
    let conv = Process()
    conv.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
    conv.arguments = [aiff.path, "-f", "m4af", "-d", "aac", m4a.path]
    try conv.run()
    conv.waitUntilExit()
    return m4a
}

struct Sample { let name: String; let script: String }

let samples: [Sample] = [
    Sample(name: "standup", script: """
    Okay so this is the morning standup for the payments team. Um, yesterday I finished the refactor of the checkout service and I merged it after review. Today I'm going to start on the refund flow, which is honestly the trickiest part because we have to handle partial refunds and currency conversion. I think I'm a bit blocked on the Stripe webhook because the staging keys expired, so someone needs to rotate those. Also, reminder, we need to decide by Friday whether we're shipping the new fraud model in this release or waiting for the next one. Priya, can you follow up with the data science team about the false positive rate? And we should schedule a quick sync before the release on Thursday.
    """),
    Sample(name: "idea", script: """
    I just had an idea for a feature. What if the app could automatically detect when I'm rambling and just give me a clean summary with action items? Like, I record a voice note while I'm walking and by the time I get home it's already turned into a nice to-do list. The key thing is it has to work offline and it has to be private, nothing leaves the phone. I should probably prototype this over the weekend and show it to the team on Monday.
    """),
    // A reflective note with NO tasks — action items should come back empty, not hallucinated.
    Sample(name: "reflection", script: """
    I went for a long walk this evening and just thought about how the last few months have felt. It's strange, I feel calmer than I have in a while, even though nothing really changed on the outside. The trees near the river were turning and it was quiet. I think I've just been more accepting of things I can't control. That's it really, no big conclusion, just wanted to remember how this evening felt.
    """),
    // A very short note.
    Sample(name: "trivial", script: "Remember to buy milk and call the dentist tomorrow."),
    // A long, multi-topic note (>3500 chars) to exercise chunking + hierarchical merge.
    Sample(name: "longtrip", script: String(repeating: "", count: 0) + """
    Okay this is my planning brain dump for the Japan trip in October, there is a lot so bear with me. First on flights, I found a decent option on ANA that leaves on the fifth and comes back on the nineteenth, it's about fourteen hundred dollars which is more than I wanted but the timing is good and it's a direct flight so I think it's worth it. I need to book that by the end of this week because the price is creeping up. Second, accommodation. In Tokyo I'm thinking we stay in Shinjuku for the first four nights because it's central and easy for trains, then move to a ryokan in Hakone for two nights to see Fuji and do the hot springs, and then Kyoto for four nights near Gion. I still need to actually reserve the ryokan, those book out really early so that's urgent. Third, the rail pass. The seven day JR pass got way more expensive after the price change so I need to do the math on whether it's actually cheaper than just buying individual tickets, especially since we're not moving around every day. I'll make a spreadsheet. Fourth, things I want to do. In Tokyo, definitely teamLab, the Ghibli museum if I can get tickets which are a nightmare, a day in Akihabara, and I want to do an early morning trip to the Tsukiji outer market for breakfast. In Kyoto, Fushimi Inari early before the crowds, Arashiyama bamboo grove, and I'd love to do a tea ceremony. Someone told me Nara is an easy day trip to see the deer so maybe that too. Fifth, budget. I'm trying to keep the whole thing under four thousand five hundred dollars per person including flights, and right now my rough estimate is a bit over, so I either need to trim a couple of the nicer dinners or find cheaper accommodation in Kyoto. Sixth, practical stuff. I need to renew my passport because it expires in February and some places want six months validity, so that's actually the most urgent thing on this whole list. I need to get a travel adapter, set up an eSIM or pocket wifi, and download the offline maps and a translation app. Oh and I should tell my bank I'm traveling so my card doesn't get frozen. I also want to learn a tiny bit of basic Japanese, just greetings and please and thank you, so maybe I'll do fifteen minutes a day until we leave. Last thing, I promised I'd send the itinerary to my sister once it's roughly set so she can decide if she's joining for the Kyoto leg, so I should pull all of this into a shared doc by next weekend.
    """),
]

// MARK: - Run

printModelAvailability()

var args = Array(CommandLine.arguments.dropFirst())
let doEval = args.contains("--eval")
args.removeAll { $0 == "--eval" }
let doTranscribe = args.contains("--transcribe")
args.removeAll { $0 == "--transcribe" }

if doEval {
    await runThousandEval()
} else {
    await runVoiceSamples(doTranscribe: doTranscribe, extraFiles: args)
}

func runVoiceSamples(doTranscribe: Bool, extraFiles: [String]) async {
    if doTranscribe {
        let auth = await requestSpeechAuth()
        log("Speech authorization: \(auth.rawValue) (3 = authorized)")
    }

    var audioURLs: [(name: String, url: URL, reference: String?)] = []
    if extraFiles.isEmpty {
        for s in samples {
            do {
                let url = try synthesizeVoice(s.script, name: s.name)
                audioURLs.append((s.name, url, s.script))
                log("Synthesized \(s.name): \(url.path)")
            } catch {
                log("Failed to synthesize \(s.name): \(error)")
            }
        }
    } else {
        for f in extraFiles {
            audioURLs.append((URL(fileURLWithPath: f).lastPathComponent, URL(fileURLWithPath: f), nil))
        }
    }

    for item in audioURLs {
        print("\n================ SAMPLE: \(item.name) ================")
        var transcript = ""
        if doTranscribe {
            do {
                transcript = try await TranscriptionService.shared.transcribe(audioURL: item.url)
            } catch {
                log("Transcription failed for \(item.name): \(error). Falling back to reference text if available.")
                transcript = item.reference ?? ""
            }
        }
        if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transcript = item.reference ?? ""
        }

        print("\n--- TRANSCRIPT ---\n\(transcript)")

        let structured = await SummarizationService.shared.generateStructuredSummary(transcript)
        let title = await SummarizationService.shared.generateTwoWordTitle(transcript)

        print("\n--- TITLE ---\n\(title)")
        print("\n--- SUMMARY ---\n\(structured.summary)")
        print("\n--- KEY HIGHLIGHTS ---")
        for h in structured.keyHighlights { print("• \(h)") }
        print("\n--- ACTION ITEMS ---")
        if structured.actionItems.isEmpty { print("(none)") }
        for a in structured.actionItems { print("• \(a)") }

        if item.name == "standup" {
            let asked = await SummarizationService.shared.askDetailed(
                question: "What is blocked, and who needs to follow up?",
                context: transcript
            )
            print("\n--- ASK ---\n\(asked.text)")
            print("\n--- FOLLOW-UPS ---")
            for f in asked.followUps { print("• \(f)") }
        }
    }
    print("\n[done]")
}

func runThousandEval() async {
    let cases = EvalCorpus.make(count: 1000)
    log("Eval corpus: \(cases.count) labeled voice-note transcripts")

    var fallbackPass = 0
    var fallbackFail = 0
    var failReasons: [String: Int] = [:]
    var byCategory: [String: (pass: Int, total: Int)] = [:]

    for (i, evalCase) in cases.enumerated() {
        let summary = SummarizationService.shared.fallbackStructuredSummary(evalCase.transcript)
        let grounded = NoteFaithfulness.dropUngrounded(
            NoteResponseCleaner.cleanSummary(summary),
            source: evalCase.transcript
        )
        let result = EvalScoring.score(grounded, case: evalCase)
        var cat = byCategory[evalCase.category] ?? (0, 0)
        cat.total += 1
        if result.pass {
            fallbackPass += 1
            cat.pass += 1
        } else {
            fallbackFail += 1
            for r in result.reasons {
                let key = r.split(separator: ":").first.map(String.init) ?? r
                failReasons[key, default: 0] += 1
            }
        }
        byCategory[evalCase.category] = cat
        if i % 200 == 199 { log("fallback \(i + 1)/1000") }
    }

    print("\n===== 1000-SAMPLE FALLBACK + FAITHFULNESS =====")
    print("pass \(fallbackPass)/1000  fail \(fallbackFail)/1000  rate \(String(format: "%.1f", Double(fallbackPass) / 10.0))%")
    print("by category:")
    for key in byCategory.keys.sorted() {
        let v = byCategory[key]!
        print("  \(key): \(v.pass)/\(v.total)")
    }
    if !failReasons.isEmpty {
        print("top fail reasons:")
        for (k, v) in failReasons.sorted(by: { $0.value > $1.value }).prefix(12) {
            print("  \(v)× \(k)")
        }
    }

    // Stratified on-device LLM: 16 per category (8 categories × 16 = 128), plus
    // a 1000-run single-pass LLM sweep with a 12-minute budget.
    let categories = Array(Set(cases.map(\.category))).sorted()
    var llmCases: [EvalCase] = []
    for cat in categories {
        llmCases.append(contentsOf: cases.filter { $0.category == cat }.prefix(16))
    }

    print("\n===== ON-DEVICE LLM (stratified \(llmCases.count)) =====")
    var llmPass = 0
    var llmFail = 0
    var llmReasons: [String: Int] = [:]
    var llmCat: [String: (pass: Int, total: Int)] = [:]
    for (i, evalCase) in llmCases.enumerated() {
        let summary = await SummarizationService.shared.generateStructuredSummary(evalCase.transcript, budget: .easy)
        let result = EvalScoring.score(summary, case: evalCase)
        var cat = llmCat[evalCase.category] ?? (0, 0)
        cat.total += 1
        if result.pass {
            llmPass += 1
            cat.pass += 1
        } else {
            llmFail += 1
            for r in result.reasons {
                let key = r.split(separator: ":").first.map(String.init) ?? r
                llmReasons[key, default: 0] += 1
            }
            if llmFail <= 8 {
                print("FAIL \(evalCase.category)#\(evalCase.id): \(result.reasons.joined(separator: " | "))")
                print("  actions=\(summary.actionItems)")
            }
        }
        llmCat[evalCase.category] = cat
        if i % 16 == 15 { log("llm \(i + 1)/\(llmCases.count)") }
    }
    print("pass \(llmPass)/\(llmCases.count)  fail \(llmFail)/\(llmCases.count)")
    for key in llmCat.keys.sorted() {
        let v = llmCat[key]!
        print("  \(key): \(v.pass)/\(v.total)")
    }
    if !llmReasons.isEmpty {
        print("llm fail reasons:")
        for (k, v) in llmReasons.sorted(by: { $0.value > $1.value }) {
            print("  \(v)× \(k)")
        }
    }

    print("\n===== 1000-SAMPLE SINGLE-PASS LLM SWEEP =====")
    let start = Date()
    let budgetSeconds: TimeInterval = 11 * 60
    var sweepPass = 0
    var sweepDone = 0
    var sweepFail = 0
    var sweepReasons: [String: Int] = [:]
    for evalCase in cases {
        if Date().timeIntervalSince(start) > budgetSeconds {
            log("sweep stopped at \(sweepDone) after time budget")
            break
        }
        let summary = await SummarizationService.shared.generateStructuredSummary(evalCase.transcript, budget: .easy)
        let result = EvalScoring.score(summary, case: evalCase)
        sweepDone += 1
        if result.pass { sweepPass += 1 } else {
            sweepFail += 1
            for r in result.reasons {
                let key = r.split(separator: ":").first.map(String.init) ?? r
                sweepReasons[key, default: 0] += 1
            }
        }
        if sweepDone % 50 == 0 {
            let rate = Double(sweepDone) / Date().timeIntervalSince(start)
            log("sweep \(sweepDone)/1000  pass \(sweepPass)  \(String(format: "%.2f", rate))/s")
        }
    }
    print("completed \(sweepDone)/1000 in \(Int(Date().timeIntervalSince(start)))s")
    print("pass \(sweepPass)/\(sweepDone)  fail \(sweepFail)/\(sweepDone)")
    for (k, v) in sweepReasons.sorted(by: { $0.value > $1.value }).prefix(12) {
        print("  \(v)× \(k)")
    }
    print("\n[eval done]")
}
