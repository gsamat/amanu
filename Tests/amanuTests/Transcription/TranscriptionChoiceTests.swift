import Foundation
import Testing

@testable import amanu

/// The setup window's two switches against the config's one `engine` string.
///
/// This is the translation the whole redesign rests on: a person answers "may
/// audio leave this Mac" and "keep the local model ready", and those two
/// answers have to come back out of the config file as the same two answers
/// next time the window opens.
struct TranscriptionChoiceTests {
    private static func read(
        _ engine: String,
        cloud: String = "assemblyai",
        enabled: Bool = true,
        localModels: Bool = true,
        localEngine: String = "parakeet"
    ) -> TranscriptionChoice {
        TranscriptionChoice.read(
            engine: engine, cloudProvider: cloud, enabled: enabled,
            localModels: localModels, localEngine: localEngine)
    }

    private static func written(_ choice: TranscriptionChoice) -> [String: String] {
        var out: [String: String] = [:]
        for update in choice.updates {
            let key = update.path.joined(separator: ".")
            out[key] = update.value.map { "\($0)" } ?? "nil"
        }
        return out
    }

    @Test("Both switches on is auto, and auto is both switches on")
    func autoIsBoth() {
        let choice = Self.read("auto")
        #expect(choice.cloud)
        #expect(choice.local)

        let written = Self.written(choice)
        #expect(written["transcription.engine"] == "nil")
        #expect(written["transcription.enabled"] == "nil")
    }

    /// The footer asks whether the local model is missing, and it has to ask
    /// the switch. Asked of the engine string — which is absent whenever both
    /// switches are on — the window said nothing at all in the commonest
    /// setting there is, and went back to promising that everything amanu
    /// needs is here while the model it would transcribe with was not.
    @Test("Both switches on still wants the local model on disk")
    func bothSwitchesStillWantTheModel() {
        #expect(Self.read("auto").needsLocalModel(downloaded: false))
        #expect(!Self.read("auto").needsLocalModel(downloaded: true))
        #expect(Self.read("parakeet").needsLocalModel(downloaded: false))
        // Cloud only, or nothing at all, is not asking for it.
        #expect(!Self.read("assemblyai").needsLocalModel(downloaded: false))
        #expect(!Self.read("auto", enabled: false).needsLocalModel(downloaded: false))
        // And a Mac that cannot run it is not missing it.
        #expect(!Self.read("auto", localModels: false).needsLocalModel(downloaded: false))
    }

    @Test("One switch each way names an engine outright")
    func oneSided() {
        #expect(Self.read("parakeet") == TranscriptionChoice(
            cloud: false, local: true, provider: "assemblyai"))
        #expect(Self.read("assemblyai") == TranscriptionChoice(
            cloud: true, local: false, provider: "assemblyai"))
        #expect(Self.read("openai") == TranscriptionChoice(
            cloud: true, local: false, provider: "openai"))

        let cloudOnly = Self.written(
            TranscriptionChoice(cloud: true, local: false, provider: "openai"))
        let localOnly = Self.written(
            TranscriptionChoice(cloud: false, local: true, provider: "openai"))
        #expect(cloudOnly["transcription.engine"] == "openai")
        #expect(localOnly["transcription.engine"] == "parakeet")
    }

    @Test("Whisper can be the explicit local engine or auto's local fallback")
    func whisperSelection() {
        let explicit = Self.read("whisper")
        #expect(explicit == TranscriptionChoice(
            cloud: false, local: true, provider: "assemblyai", localEngine: "whisper"))

        let automatic = Self.read("auto", localEngine: "whisper")
        #expect(automatic.cloud)
        #expect(automatic.local)
        #expect(automatic.localEngine == "whisper")
        let written = Self.written(automatic)
        #expect(written["transcription.engine"] == "nil")
        #expect(written["transcription.local_engine"] == "whisper")

        let localOnly = Self.written(TranscriptionChoice(
            cloud: false, local: true, provider: "assemblyai", localEngine: "whisper"))
        #expect(localOnly["transcription.engine"] == "whisper")
    }

    /// The engine names the provider, so a config that says `openai` is read
    /// as openai whatever the separate `cloud` setting happens to hold.
    @Test("A named cloud engine outranks the cloud setting")
    func namedEngineWins() {
        #expect(Self.read("openai", cloud: "assemblyai").provider == "openai")
        #expect(Self.read("auto", cloud: "openai").provider == "openai")
    }

    /// Turning both off is "record only" — and it must not also throw away
    /// which engines were chosen, because turning one back on is one click.
    @Test("Neither switch means transcription off, and nothing else is touched")
    func neither() {
        let written = Self.written(
            TranscriptionChoice(cloud: false, local: false, provider: "openai"))
        #expect(written["transcription.enabled"] == "false")
        #expect(written["transcription.engine"] == nil)
        #expect(written["transcription.cloud"] == nil)

        let read = Self.read("auto", enabled: false)
        #expect(!read.cloud)
        #expect(!read.local)
        // Still remembered, so the cards show the right one while it is off.
        #expect(read.provider == "assemblyai")
    }

    /// And leaving record-only is one switch, so turning either one on has to
    /// take `enabled: false` back out. The window used to write it straight
    /// back: it started the model's download, redrew the two switches from a
    /// config that still said transcription was off, and then saved what the
    /// redraw had handed it — which is neither engine, which is off.
    @Test("Turning a switch on from record-only turns transcription back on")
    func leavingRecordOnly() {
        let off = Self.read("auto", enabled: false)
        #expect(!off.cloud)
        #expect(!off.local)

        for chosen in [
            TranscriptionChoice(cloud: false, local: true, provider: off.provider),
            TranscriptionChoice(cloud: true, local: false, provider: off.provider),
        ] {
            #expect(Self.written(chosen)["transcription.enabled"] == "nil")
        }
    }

    /// The default provider is removed rather than written out: a config file
    /// holding only what was actually chosen is one a person can read.
    @Test("Only a non-default provider is written to the config")
    func defaultProviderIsNotWritten() {
        let byDefault = Self.written(
            TranscriptionChoice(cloud: true, local: true, provider: "assemblyai"))
        let chosen = Self.written(
            TranscriptionChoice(cloud: true, local: true, provider: "openai"))
        #expect(byDefault["transcription.cloud"] == "nil")
        #expect(chosen["transcription.cloud"] == "openai")
    }

    /// Found by clicking the real window: a provider asked for while it had no
    /// key stayed "pending" after the key came back, so the form kept a key
    /// field open — focused, over a working key — and kept a card marked
    /// chosen that the config did not agree with.
    @Test("A pending provider stops pending once it has a key")
    func pendingClearsWhenTheKeyArrives() {
        #expect(TranscriptionChoice.stillPending("openai") { _ in true } == nil)
        #expect(TranscriptionChoice.stillPending("openai") { _ in false } == "openai")
        #expect(TranscriptionChoice.stillPending(nil) { _ in false } == nil)
        // Each provider answers for itself: assemblyai having a key says
        // nothing about openai waiting for one.
        #expect(TranscriptionChoice.stillPending("openai") { $0 == "assemblyai" } == "openai")
    }

    /// The key line says what the key would do, and the row says a key is
    /// missing only when that is what holds the switch down — a cloud already
    /// running through the other provider is not waiting for anything.
    @Test("What is asked for depends on what the key would do")
    func keyPromptWording() {
        #expect(TranscriptionChoice.keyPrompt(
            pending: nil, inForce: "assemblyai", cloudOn: true) == nil)
        #expect(TranscriptionChoice.keyPrompt(
            pending: "assemblyai", inForce: "assemblyai", cloudOn: false)
            == "paste a key to switch this on")
        #expect(TranscriptionChoice.keyPrompt(
            pending: "openai", inForce: "assemblyai", cloudOn: true)
            == "paste a key to move to OpenAI")

        #expect(TranscriptionChoice.rowNeedsKey(pending: "openai", cloudOn: false))
        #expect(!TranscriptionChoice.rowNeedsKey(pending: "openai", cloudOn: true))
        #expect(!TranscriptionChoice.rowNeedsKey(pending: nil, cloudOn: false))
    }

    @Test("A working key hides the field until someone asks to replace it")
    func keyFieldStaysHiddenUntilReplacement() {
        #expect(!TranscriptionChoice.showsKeyField(
            pending: nil, replacing: nil, inForceHasKey: true))
        #expect(TranscriptionChoice.showsKeyField(
            pending: nil, replacing: "openai", inForceHasKey: true))
        #expect(TranscriptionChoice.showsKeyField(
            pending: "openai", replacing: nil, inForceHasKey: false))
        #expect(TranscriptionChoice.showsKeyField(
            pending: nil, replacing: nil, inForceHasKey: false))
        #expect(TranscriptionChoice.showsKeyField(
            pending: nil, replacing: "assemblyai", inForceHasKey: true))
        #expect(TranscriptionChoice.showsKeyField(
            pending: nil, replacing: "elevenlabs", inForceHasKey: true))
    }

    @Test("Replacing a key names the provider whose secret will change")
    func replaceKeyPromptNamesTheProvider() {
        #expect(TranscriptionChoice.keyPrompt(
            pending: nil, replacing: "openai", inForce: "openai", cloudOn: true)
            == "paste a new OpenAI key to replace the saved one")
        #expect(TranscriptionChoice.keyPrompt(
            pending: nil, replacing: "assemblyai", inForce: "openai", cloudOn: true)
            == "paste a new AssemblyAI key to replace the saved one")
        #expect(TranscriptionChoice.keyPrompt(
            pending: nil, replacing: "elevenlabs", inForce: "openai", cloudOn: true)
            == "paste a new ElevenLabs key to replace the saved one")
        #expect(TranscriptionChoice.keyPrompt(
            pending: "openai", replacing: "assemblyai", inForce: "assemblyai", cloudOn: true)
            == "paste a key to move to OpenAI")
    }

    @Test("Replacing a saved key does not switch the provider")
    func replacementDoesNotSwitchProvider() {
        #expect(TranscriptionChoice.keyReplacementOnly(replacing: "openai", pending: nil))
        #expect(TranscriptionChoice.keyReplacementOnly(replacing: "elevenlabs", pending: nil))
        #expect(!TranscriptionChoice.keyReplacementOnly(replacing: nil, pending: "openai"))
        #expect(!TranscriptionChoice.keyReplacementOnly(replacing: nil, pending: nil))
        #expect(!TranscriptionChoice.keyReplacementOnly(
            replacing: "openai", pending: "assemblyai"))
    }

    /// The Intel half of the universal binary: Parakeet needs Apple Silicon,
    /// while Whisper and GigaAM run locally on x86_64 CPUs.
    @Test("Without local models the local switch is always off")
    func intel() {
        #expect(!Self.read("auto", localModels: false).local)
        #expect(!Self.read("parakeet", localModels: false).local)
        // And auto still means the cloud there — the engine that can run.
        #expect(Self.read("auto", localModels: false).cloud)
    }

    @Test("On Intel Macs Whisper and GigaAM stay available while Parakeet resolves to Whisper")
    func intelSupportsWhisperAndGigaAM() {
        #expect(Platform.supportsLocalEngine("whisper", appleSilicon: false))
        #expect(Platform.supportsLocalEngine("gigaam", appleSilicon: false))
        #expect(!Platform.supportsLocalEngine("parakeet", appleSilicon: false))
        #expect(Platform.resolvedLocalEngine("parakeet", appleSilicon: false) == "whisper")
        #expect(Platform.resolvedLocalEngine("gigaam", appleSilicon: false) == "gigaam")

        let choice = TranscriptionChoice.read(
            engine: "auto", cloudProvider: "assemblyai", enabled: true,
            localModels: true, localEngine: "parakeet", appleSilicon: false)
        #expect(choice.local)
        #expect(choice.localEngine == "whisper")

        let gigaam = TranscriptionChoice.read(
            engine: "gigaam", cloudProvider: "assemblyai", enabled: true,
            localModels: true, localEngine: "parakeet", appleSilicon: false)
        #expect(gigaam.local)
        #expect(!gigaam.cloud)
        #expect(gigaam.localEngine == "gigaam")
    }

    /// An engine name from a future version, or a typo, is auto — the same
    /// thing the coordinator falls back to, so the window never shows a state
    /// the transcription queue would not act on.
    @Test("An unknown engine reads as auto")
    func unknownIsAuto() {
        let choice = Self.read("future-engine")
        #expect(choice.cloud)
        #expect(choice.local)
    }
}
