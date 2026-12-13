import AVFoundation
import Foundation
import Testing
@testable import VoxType

@Suite struct AntiHallucinationTests {
    @Test func filtersYouTubeAndCaptionPhantoms() {
        #expect(TranscriptRepair.isPhantomHallucination("Thanks for watching!", speechSeconds: 1.0, noSpeechProb: 0.1, rawRMS: 0.03))
        #expect(TranscriptRepair.isPhantomHallucination("Subtitles by Amara.org", speechSeconds: 2.0, noSpeechProb: 0.1, rawRMS: 0.03))
        #expect(TranscriptRepair.isPhantomHallucination("Thank you.", speechSeconds: 0.9, noSpeechProb: 0.35, rawRMS: 0.02))
        #expect(TranscriptRepair.isPhantomHallucination("Thank you.", speechSeconds: 0.9, noSpeechProb: 0.05, rawRMS: 0.005))
        #expect(TranscriptRepair.isPhantomHallucination("you", speechSeconds: 0.4, noSpeechProb: 0.05, rawRMS: 0.005))
    }

    @Test func preservesGenuineSpeech() {
        #expect(!TranscriptRepair.isPhantomHallucination("Thank you.", speechSeconds: 0.9, noSpeechProb: 0.05, rawRMS: 0.04))
        #expect(!TranscriptRepair.isPhantomHallucination("Deploy the release to production.", speechSeconds: 2.4, noSpeechProb: 0.02, rawRMS: 0.04))
        #expect(!TranscriptRepair.isPhantomHallucination("Yes", speechSeconds: 0.5, noSpeechProb: 0.04, rawRMS: 0.03))
    }

    @Test func filtersPromptAndGlossaryEchoes() {
        let base = "Okay, I've organised the notes from today's meeting."
        let vocab = ["Kubernetes", "TypeScript", "Nodio"]
        #expect(TranscriptRepair.isPromptEcho("Okay, I've organised the notes", vocabulary: vocab, basePrompt: base, speechSeconds: 1.5, noSpeechProb: 0.1))
        #expect(TranscriptRepair.isPromptEcho("Terms: Kubernetes, TypeScript", vocabulary: vocab, basePrompt: base, speechSeconds: 1.5, noSpeechProb: 0.1))
        #expect(TranscriptRepair.isPromptEcho("Kubernetes TypeScript", vocabulary: vocab, basePrompt: base, speechSeconds: 1.0, noSpeechProb: 0.1))
        #expect(!TranscriptRepair.isPromptEcho("Deploy Kubernetes with TypeScript", vocabulary: vocab, basePrompt: base, speechSeconds: 2.0, noSpeechProb: 0.05))
    }

    @Test func collapsesRepeatLoops() {
        let words = ["I", "I", "I", "I", "I", "think", "so"]
        #expect(TranscriptRepair.collapseRepeats(words) == ["I", "think", "so"])
    }
}

@Suite struct EncryptedHistoryTests {
    @Test func encryptsAtRestAndMigratesLegacyPlaintext() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nodio-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Seed legacy plaintext history.json
        let legacyEntry = HistoryEntry(date: Date(), text: "Secret quarterly forecast", app: "Notes", seconds: 3.2)
        let plainData = try JSONEncoder().encode([legacyEntry])
        let legacyURL = dir.appendingPathComponent("history.json")
        try plainData.write(to: legacyURL)

        let store = HistoryStore(directory: dir)
        store.flushForTesting()
        #expect(store.entries.count == 1)
        #expect(store.entries.first?.text == "Secret quarterly forecast")

        // Plaintext file must be removed and encrypted file must not contain plaintext bytes.
        let encURL = dir.appendingPathComponent("history.enc")
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(FileManager.default.fileExists(atPath: encURL.path))
        let encBytes = try Data(contentsOf: encURL)
        #expect(String(data: encBytes, encoding: .utf8)?.contains("Secret quarterly forecast") != true)

        // Add another entry and verify reload decrypts both.
        store.add("Follow-up note", app: "Slack", seconds: 1.5)
        store.flushForTesting()

        let reloaded = HistoryStore(directory: dir)
        #expect(reloaded.entries.count == 2)
        #expect(reloaded.entries[0].text == "Follow-up note")
        #expect(reloaded.entries[1].text == "Secret quarterly forecast")
    }
}

@Suite struct KeyboardLayoutTests {
    @Test func resolvesCoreLayoutKeysOnMain() async {
        await MainActor.run {
            KeyboardLayoutCache.shared.rebuildOnMain()
            let cache = KeyboardLayoutCache.shared
            #expect(cache.stroke(for: "a") != nil)
            #expect(cache.stroke(for: "A")?.shift == true)
            #expect(cache.stroke(for: "\n")?.code == 0x24)
            #expect(cache.stroke(for: "\t")?.code == 0x30)
            #expect(cache.pasteKeyCode < 128)
            #expect(cache.undoKeyCode < 128)
        }
    }
}

@Suite struct WhisperPipelineBenchmarkTests {
    private static func loadMono16kWAV(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: inBuf)
        if abs(file.processingFormat.sampleRate - 16_000) < 1.0 && file.processingFormat.channelCount == 1,
           let ch = inBuf.floatChannelData {
            return Array(UnsafeBufferPointer(start: ch[0], count: Int(inBuf.frameLength)))
        }
        guard let conv = AVAudioConverter(from: file.processingFormat, to: fmt) else { return [] }
        let outCap = AVAudioFrameCount(Double(inBuf.frameLength) * 16_000 / file.processingFormat.sampleRate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: outCap) else { return [] }
        var fed = false
        var err: NSError?
        _ = conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        guard let ch = outBuf.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(outBuf.frameLength)))
    }

    @Test func silenceAndNoiseProduceZeroPhantomsAndGreedyBeatsBeam() throws {
        let modelURL = WhisperModelStore.directory.appendingPathComponent(ModelFile.turbo.fileName)
        let vadURL = WhisperModelStore.directory.appendingPathComponent(ModelFile.vad.fileName)
        guard FileManager.default.fileExists(atPath: modelURL.path),
              FileManager.default.fileExists(atPath: vadURL.path) else {
            return
        }

        let recognizer = SpeechRecognizer()
        recognizer.configure(modelURL: modelURL)

        let baseConfig = SpeechRecognizer.Config(
            language: .english,
            vocabulary: ["Nodio", "Kubernetes", "TypeScript"],
            vadModelPath: vadURL.path,
            beamSearch: false
        )

        // 1. Pure silence (3 s) and low-level room noise (3 s) must yield empty string (0% phantoms).
        let silence = [Float](repeating: 0, count: 16_000 * 3)
        let (silText, _) = recognizer.transcribeForBenchmark(pcm16k: silence, config: baseConfig)
        #expect(silText.isEmpty)

        var noise = [Float](repeating: 0, count: 16_000 * 3)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        for i in noise.indices {
            seed = seed &* 6364136223846793005 &+ 1
            let unit = Float(Int32(truncatingIfNeeded: seed >> 33)) / Float(Int32.max)
            noise[i] = unit * 0.008
        }
        let (noiseText, _) = recognizer.transcribeForBenchmark(pcm16k: noise, config: baseConfig)
        #expect(noiseText.isEmpty)

        // 2. Real synthesized speech clip via macOS `say` comparing Greedy vs Beam Search.
        let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent("nodio-bench-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        proc.arguments = [
            "-o", wavURL.path, "--data-format=LEI16@16000",
            "Okay, let's deploy the Kubernetes release for TypeScript on Monday at 5 pm."
        ]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return }

        let speechPCM = try Self.loadMono16kWAV(wavURL)
        #expect(speechPCM.count > 16_000)

        // Warm-up run so Metal shaders are compiled.
        _ = recognizer.transcribeForBenchmark(pcm16k: speechPCM, config: baseConfig)

        var greedyConfig = baseConfig
        greedyConfig.beamSearch = false
        let (greedyText, greedyTiming) = recognizer.transcribeForBenchmark(pcm16k: speechPCM, config: greedyConfig)

        var beamConfig = baseConfig
        beamConfig.beamSearch = true
        let (beamText, beamTiming) = recognizer.transcribeForBenchmark(pcm16k: speechPCM, config: beamConfig)

        print(String(format: "[BENCH] Greedy: %.0f ms (enc %.0f / dec %.0f) -> %@",
                     greedyTiming.wallMs, greedyTiming.encodeMs, greedyTiming.decodeMs, greedyText))
        print(String(format: "[BENCH] Beam-5: %.0f ms (enc %.0f / dec %.0f) -> %@",
                     beamTiming.wallMs, beamTiming.encodeMs, beamTiming.decodeMs, beamText))

        #expect(greedyText.localizedCaseInsensitiveContains("Kubernetes"))
        #expect(greedyText.localizedCaseInsensitiveContains("TypeScript"))
        #expect(!beamText.isEmpty)
        #expect(greedyTiming.decodeMs <= beamTiming.decodeMs * 1.1)
    }
}
