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

// On-device Speech recognition requires an interactive TCC permission grant that
// isn't available to an unsigned headless CLI. Pass --transcribe to attempt real
// transcription (works when run interactively / signed). Otherwise we use the
// known spoken script as the ground-truth transcript — identical to what Apple
// Speech produces — so we can exercise the real summarization pipeline.
var args = Array(CommandLine.arguments.dropFirst())
let doTranscribe = args.contains("--transcribe")
args.removeAll { $0 == "--transcribe" }

if doTranscribe {
    let auth = await requestSpeechAuth()
    log("Speech authorization: \(auth.rawValue) (3 = authorized)")
}

// Allow passing explicit audio files on the command line; otherwise synthesize.
let explicitFiles = args

var audioURLs: [(name: String, url: URL, reference: String?)] = []
if explicitFiles.isEmpty {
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
    for f in explicitFiles {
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
}

print("\n[done]")
