import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs voices (optional, paid)

struct ElevenLabsVoice: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String

    /// With the eleven_flash_v2_5 model, all voices also speak German.
    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "XB0fDUnXU5powFXDhCwa", name: "Charlotte", description: "Warm, female"),
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm, female"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft, female"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young, female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Balanced, male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep, male"),
        ElevenLabsVoice(id: "TxGEqnHWrfWFTfGW9XjX", name: "Josh", description: "Young, male"),
        ElevenLabsVoice(id: "pNInz6obpgDQGcFmaJgB", name: "Adam", description: "Clear, male"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

/// Direct ElevenLabs call from the iPhone (when a key is stored in the app; otherwise the PC may send the audio)
struct ElevenLabsTTSClient {
    let apiKey: String

    func synthesize(text: String, voiceId: String) async throws -> Data {
        guard !voiceId.isEmpty, voiceId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream") else {
            throw ElevenLabsError.invalidVoiceID
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": String(text.prefix(2500)),
            "model_id": "eleven_flash_v2_5",
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.75],
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            // Provider error text only goes to the log, not the UI
            print("[Speech] ElevenLabs error: \(String(data: data, encoding: .utf8) ?? "-")")
            throw ElevenLabsError.rejected(status)
        }
        return data
    }
}

enum ElevenLabsError: LocalizedError {
    case invalidVoiceID
    case rejected(Int)

    var errorDescription: String? {
        switch self {
        case .invalidVoiceID: return "the voice ID may only contain letters and numbers"
        case .rejected(401): return "error 401: check the key, its Text to Speech permission and your credits"
        case .rejected(429): return "error 429: too many requests, try again shortly"
        case .rejected(let status): return "error \(status): this voice is probably not available for your account"
        }
    }
}

// MARK: - MP3 playback

@MainActor
final class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    /// Plays in the existing voice chat session – no switching to `.playback`
    /// (that broke the Bluetooth route on the glasses).
    func play(data: Data, completion: @escaping () -> Void) {
        stop()
        do {
            try AudioSessionManager.shared.configureForVoiceChat()
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            self.player = player
            self.completion = completion
            if !player.play() { finish() }
        } catch {
            print("[Audio] Playback failed: \(error)")
            completion()
        }
    }

    /// Cancels without triggering the completion callback (otherwise listening would start twice).
    func stop() {
        completion = nil
        player?.stop()
        player = nil
    }

    private func finish() {
        let done = completion
        completion = nil
        player = nil
        done?()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.finish() }
    }
}

// MARK: - Speech input and output

/// Listening mode: standby (waits for “Hey Claude”/“Claudi”) or command (records the sentence).
enum ListenMode: Equatable {
    case standby
    case command
    /// While Claude is talking: only listens for "stop" / the wake word (barge-in)
    case interrupt
}

@MainActor
final class SpeechManager: NSObject, ObservableObject {
    @Published private(set) var transcribedText: String = ""
    @Published private(set) var listenMode: ListenMode?
    @Published private(set) var isSpeaking: Bool = false

    var isListening: Bool { listenMode != nil }

    /// Recognized command after a speech pause
    var onSpeechPause: ((String) -> Void)?
    /// Wake word recognized – the command is now being recorded
    var onWakeWord: (() -> Void)?
    /// Speech output finished naturally (not on cancellation)
    var onSpeechFinished: (() -> Void)?
    /// Short diagnostic note when the PC's voice audio could not be used (shown in the transcript)
    var onVoiceNote: ((String) -> Void)?
    /// Command listening ended without a command (error, timeout, nothing said)
    var onListeningStopped: ((String?) -> Void)?

    /// Wake word active? Then it returns to standby after every command.
    var wakeWordEnabled = false
    /// Experimental barge-in: listen for "stop" while speaking
    var bargeInEnabled = false
    /// Use private on-device recognition (if supported); off = Apple's online recognition
    var preferOnDevice = false
    /// "Stop" (or wake word) heard while speaking - speech was cut off
    var onBargeIn: (() -> Void)?

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    /// Recording runs continuously (also with the iPhone locked) – only the recognition switches.
    /// It used to be stopped after every sentence; in the background iOS then won't let it restart.
    private let audioEngine = AVAudioEngine()
    private let sink = RecognitionSink()
    private var tapInstalled = false
    private var languageCode: String = ClaudeConfig.defaultLanguage
    /// Voice picked in Settings (empty = automatic)
    var voiceIdentifier: String = ""

    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = ElevenLabsVoice.allVoices[0].id
    private let appleSynthesizer = AVSpeechSynthesizer()

    private var silenceTimer: Timer?
    private var noSpeechTimer: Timer?
    private var standbyRefreshTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    private var pauseHandled = false
    /// Command came via the wake word → only the part after it counts
    private var viaWakeWord = false
    /// Every recognition session gets a number – callbacks from old sessions are ignored
    private var generation = 0
    /// Number of the current listening phase. One phase can span several recognition sessions, its timers keep running.
    private var listeningID = 0
    /// The sentence so far, across several recognition sessions
    private var utterance = UtteranceText()
    private var lastTextChange = Date.distantPast
    private var segmentStart = Date.distantPast
    private var segmentRetries = 0
    /// While a voice can still be heard, wait at most this much longer than the speech pause (background noise)
    private let maxVoiceHold: TimeInterval = 4
    /// Recognition sessions shorter than this count as failed attempts
    private let minSegmentDuration: TimeInterval = 3
    private let maxSegmentRetries = 8
    private var standbyRetries = 0

    /// Restart standby regularly: recognition via Apple's servers is limited to about a minute;
    /// on-device the limit doesn't apply – then less often (otherwise the text grows endlessly, and in the
    /// background every restart is more likely to fail)
    private let standbyRefreshInterval: TimeInterval = 50
    private let onDeviceStandbyRefreshInterval: TimeInterval = 240
    /// How long to wait for the command after the wake word
    private let wakeCommandTimeout: TimeInterval = 7

    override init() {
        super.init()
        appleSynthesizer.delegate = self
        setLanguage(languageCode)
        // Glasses connected/disconnected, phone call, etc.: the input format changes, the recording must be set up again
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.engineConfigurationChanged() }
        }
    }

    // MARK: Settings

    /// Language for recognition and voice (used to be fixed to English – German was not understood).
    func setLanguage(_ code: String) {
        languageCode = code
        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: code))
    }

    func configureElevenLabs(apiKey: String, voiceId: String) {
        elevenLabsClient = apiKey.isEmpty ? nil : ElevenLabsTTSClient(apiKey: apiKey)
        elevenLabsVoiceId = voiceId
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }

    func requestAuthorization() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech == .authorized && mic
    }

    // MARK: Listening (Apple speech recognition, on-device when possible)

    /// Waits for the wake word. Without the wake word setting, it just stops.
    func enterStandby() {
        guard wakeWordEnabled, !isSpeaking else {
            stopListening()
            return
        }
        do {
            try startListening(mode: .standby)
        } catch {
            scheduleStandbyRestart()
        }
    }

    /// - Parameter noSpeechTimeout: If no word comes within this time, listening ends (e.g. after an answer).
    func startListening(mode: ListenMode = .command, noSpeechTimeout: TimeInterval? = nil) throws {
        if isSpeaking && mode != .interrupt { stopSpeaking() }
        stopListening()

        pauseHandled = false
        viaWakeWord = false
        segmentRetries = 0
        try beginRecognition()
        listenMode = mode

        if mode == .standby {
            let phase = listeningID
            let onDevice = recognitionRequest?.requiresOnDeviceRecognition ?? false
            let interval = onDevice ? onDeviceStandbyRefreshInterval : standbyRefreshInterval
            standbyRefreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.listeningID == phase, self.listenMode == .standby else { return }
                    self.enterStandby()
                }
            }
        } else if let noSpeechTimeout {
            startNoSpeechTimer(noSpeechTimeout)
        }
    }

    /// Starts one recognition session. Listening mode, timers and the text so far stay untouched.
    private func beginRecognition() throws {
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw SpeechError.recognizerUnavailable(languageCode)
        }
        try ensureEngineRunning()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = WakeWord.contextualStrings
        if preferOnDevice && recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true // Privacy: speech does not leave the iPhone
        }
        recognitionRequest = request
        sink.set(request)

        generation += 1
        let session = generation
        segmentStart = Date()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.generation == session, self.listenMode != nil else { return }
                if let text { self.handleTranscript(text, isFinal: isFinal) }
                // The transcript may already have started a new session
                guard failed, self.generation == session, self.listenMode != nil, !self.pauseHandled else { return }
                self.handleRecognitionEnd()
            }
        }
    }

    func stopListening() {
        listeningID += 1 // timers of the old listening phase no longer count
        silenceTimer?.invalidate()
        silenceTimer = nil
        noSpeechTimer?.invalidate()
        noSpeechTimer = nil
        standbyRefreshTimer?.invalidate()
        standbyRefreshTimer = nil
        endRecognition()
        listenMode = nil
        utterance = UtteranceText()
        transcribedText = ""
    }

    private func endRecognition() {
        generation += 1 // discard in-flight callbacks
        sink.set(nil) // recording continues but no longer goes to any recognition
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    /// Recognition ended while the user may still be talking: keep the words and listen on.
    /// Only the speech pause decides when the sentence is finished.
    private func continueCommand() {
        guard listenMode == .command, !pauseHandled else { return }
        endRecognition()
        utterance.commit()
        viaWakeWord = false
        segmentRetries = Date().timeIntervalSince(segmentStart) >= minSegmentDuration ? 0 : segmentRetries + 1
        guard segmentRetries <= maxSegmentRetries else {
            // Recognition does not get going again: send what was heard, otherwise stop
            if transcribedText.isEmpty {
                stopListening()
                onListeningStopped?(nil)
            } else {
                handlePause()
            }
            return
        }
        guard segmentRetries > 1 else {
            restartRecognition()
            return
        }
        let phase = listeningID
        DispatchQueue.main.asyncAfter(deadline: .now() + min(0.25 * Double(segmentRetries), 1.5)) { [weak self] in
            Task { @MainActor in
                guard let self, self.listeningID == phase, self.listenMode == .command else { return }
                self.restartRecognition()
            }
        }
    }

    private func restartRecognition() {
        do {
            try beginRecognition()
        } catch {
            segmentStart = Date()
            continueCommand()
        }
    }

    // MARK: Recording (runs continuously while listening)

    /// Start recording if it isn't running yet – with the format of the active route
    /// (iPhone 48 kHz, glasses/HFP 8–16 kHz).
    private func ensureEngineRunning() throws {
        try AudioSessionManager.shared.configureForVoiceChat()
        if !tapInstalled {
            let inputNode = audioEngine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw SpeechError.inputNotReady
            }
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [sink] buffer, _ in
                sink.append(buffer)
            }
            tapInstalled = true
        }
        if !audioEngine.isRunning {
            audioEngine.prepare()
            try audioEngine.start()
        }
    }

    /// Release the microphone completely (no wake word, app disconnected) – the orange dot disappears too
    func releaseMicrophone() {
        stopListening()
        if audioEngine.isRunning { audioEngine.stop() }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    /// Route or format changed – set up recording again and continue where we left off
    private func engineConfigurationChanged() {
        let mode = listenMode
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }
        switch mode {
        case .standby: enterStandby()
        case .command: handleRecognitionEnd()
        case .interrupt: stopListening()
        case nil: break
        }
    }

    private func handleTranscript(_ text: String, isFinal: Bool) {
        switch listenMode {
        case .standby:
            standbyRetries = 0
            // Nothing is shown in standby – only listening for the wake word
            guard let command = WakeWord.command(in: text) else { return }
            listenMode = .command
            viaWakeWord = true
            standbyRefreshTimer?.invalidate()
            standbyRefreshTimer = nil
            Chime.shared.play()
            onWakeWord?()
            transcribedText = command
            if command.isEmpty {
                startNoSpeechTimer(wakeCommandTimeout)
            } else {
                utterance.update(command)
                lastTextChange = Date()
                resetSilenceTimer()
            }
            if isFinal { continueCommand() }
        case .command:
            utterance.update(viaWakeWord ? (WakeWord.command(in: text) ?? text) : text)
            let heard = utterance.full
            if !heard.isEmpty, heard != transcribedText || silenceTimer == nil {
                noSpeechTimer?.invalidate()
                noSpeechTimer = nil
                transcribedText = heard
                lastTextChange = Date()
                resetSilenceTimer()
            }
            // "Final" only means that Apple's recognition has ended – not that the user has finished
            if isFinal { continueCommand() }
        case .interrupt:
            guard Self.isStopCommand(text) else { return }
            stopListening()
            stopSpeaking()
            Chime.shared.play()
            onBargeIn?()
        case nil:
            break
        }
    }

    /// Recognition ended (error, silence, Apple's time limit)
    private func handleRecognitionEnd() {
        if listenMode == .interrupt {
            stopListening()
            return
        }
        if listenMode == .standby {
            scheduleStandbyRestart()
            return
        }
        continueCommand()
    }

    /// Restart standby with a growing pause if recognition fails repeatedly
    private func scheduleStandbyRestart() {
        stopListening()
        standbyRetries += 1
        let delay = min(0.3 * Double(standbyRetries), 5.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.listenMode == nil, !self.isSpeaking, self.wakeWordEnabled else { return }
            self.enterStandby()
        }
    }

    private func startNoSpeechTimer(_ timeout: TimeInterval, mayExtend: Bool = true) {
        noSpeechTimer?.invalidate()
        let phase = listeningID
        noSpeechTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.listeningID == phase, self.transcribedText.isEmpty else { return }
                // Just started talking, but the first words are not recognized yet → wait once more
                if mayExtend, self.sink.secondsSinceVoice < 1 {
                    self.startNoSpeechTimer(3, mayExtend: false)
                    return
                }
                self.stopListening()
                self.onListeningStopped?(nil)
            }
        }
    }

    private func resetSilenceTimer(after delay: TimeInterval? = nil) {
        silenceTimer?.invalidate()
        let phase = listeningID
        silenceTimer = Timer.scheduledTimer(withTimeInterval: delay ?? pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.listeningID == phase else { return }
                self.silenceElapsed()
            }
        }
    }

    /// No new words for a while. Recognized words arrive late (especially via Bluetooth), so also check
    /// whether a voice can still be heard – only then is the sentence really finished.
    private func silenceElapsed() {
        let quiet = sink.secondsSinceVoice
        let waited = Date().timeIntervalSince(lastTextChange)
        if quiet < pauseThreshold, waited < pauseThreshold + maxVoiceHold {
            resetSilenceTimer(after: max(0.2, pauseThreshold - quiet))
        } else {
            handlePause()
        }
    }

    /// Speech pause – passed on only ONCE per utterance (used to be doubled at times).
    private func handlePause() {
        guard !pauseHandled, listenMode == .command else { return }
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pauseHandled = true
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: Speaking

    /// Local speech output: ElevenLabs (if key set), otherwise the free iPhone voice.
    func speak(_ text: String) {
        stopSpeaking()
        isSpeaking = true
        beginBargeInWatch()
        if let client = elevenLabsClient {
            Task {
                do {
                    let audio = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                    guard isSpeaking else { return }
                    AudioDataPlayer.shared.play(data: audio) { [weak self] in self?.finishSpeaking() }
                } catch {
                    onVoiceNote?("ElevenLabs did not work (\(error.localizedDescription)) – using the iPhone voice")
                    guard isSpeaking else { return }
                    speakWithApple(text)
                }
            }
        } else {
            speakWithApple(text)
        }
    }

    /// Play voice audio (MP3) that arrived inside the PC's reply.
    func playAudioData(_ data: Data) {
        stopSpeaking()
        isSpeaking = true
        beginBargeInWatch()
        AudioDataPlayer.shared.play(data: data) { [weak self] in self?.finishSpeaking() }
    }

    /// Play audio generated by the PC (channel mode, with token header).
    func playRemoteAudio(request: URLRequest, fallbackText: String) {
        stopSpeaking()
        isSpeaking = true
        beginBargeInWatch()
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                guard isSpeaking else { return }
                AudioDataPlayer.shared.play(data: data) { [weak self] in self?.finishSpeaking() }
            } catch {
                print("[Speech] Audio from the PC could not be played (\(error.localizedDescription)) – iPhone voice")
                onVoiceNote?("Voice audio from the PC failed (\(error.localizedDescription)) – using the iPhone voice")
                guard isSpeaking else { return }
                speakWithApple(fallbackText)
            }
        }
    }

    func stopSpeaking() {
        AudioDataPlayer.shared.stop()
        if appleSynthesizer.isSpeaking { appleSynthesizer.stopSpeaking(at: .immediate) }
        isSpeaking = false
        if listenMode == .interrupt { stopListening() }
    }

    /// Barge-in: while speaking, listen only for "stop" / the wake word (experimental, off by default)
    private func beginBargeInWatch() {
        guard bargeInEnabled else { return }
        try? startListening(mode: .interrupt)
    }

    /// "Stop" words in English, Hindi/Urdu and German, or the wake word, among the last few words heard
    static let stopWords: Set<String> = ["stop", "wait", "enough", "cancel", "ruko", "ruk", "rukho", "bas", "bass", "chup", "halt", "stopp"]

    static func isStopCommand(_ text: String) -> Bool {
        if WakeWord.match(in: text) != nil { return true }
        var words: [String] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { substring, _, _, _ in
            if let substring { words.append(WakeWord.normalize(substring)) }
        }
        return words.suffix(3).contains { stopWords.contains($0) }
    }

    private func finishSpeaking() {
        guard isSpeaking else { return }
        isSpeaking = false
        if listenMode == .interrupt { stopListening() }
        onSpeechFinished?()
    }

    private func speakWithApple(_ text: String) {
        try? AudioSessionManager.shared.configureForVoiceChat()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = (voiceIdentifier.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: voiceIdentifier))
            ?? Self.bestVoice(for: languageCode)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        appleSynthesizer.speak(utterance)
    }

    /// Best installed voice for the language (Premium > Enhanced > Standard)
    private static func bestVoice(for code: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == code }
        return voices.first { $0.quality == .premium }
            ?? voices.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: code)
    }
}

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishSpeaking() }
    }
}

/// Passes the audio buffers of the continuous recording on to the currently active recognition.
/// Called from the audio thread – hence a lock instead of the main actor.
final class RecognitionSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    /// Background noise level in dB – adapts slowly
    private var noiseFloor: Float = -50
    private var lastVoice: TimeInterval = 0
    /// A voice is this much louder than the background noise
    private static let voiceMargin: Float = 10
    private static let minVoiceLevel: Float = -50
    private static let floorRisePerSecond: Float = 0.5

    /// Seconds since a voice was last heard (very large if never)
    var secondsSinceVoice: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastVoice
    }

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        if let level = Self.level(of: buffer) { track(level, seconds: Double(buffer.frameLength) / buffer.format.sampleRate) }
        lock.unlock()
        current?.append(buffer)
    }

    /// Only call while holding the lock
    private func track(_ level: Float, seconds: Double) {
        if level > max(noiseFloor + Self.voiceMargin, Self.minVoiceLevel) {
            lastVoice = ProcessInfo.processInfo.systemUptime
        }
        if level < noiseFloor {
            noiseFloor += (level - noiseFloor) * 0.3
        } else {
            noiseFloor = min(level, noiseFloor + Self.floorRisePerSecond * Float(seconds))
        }
        noiseFloor = max(noiseFloor, -80)
    }

    /// Loudness (RMS) in dB, 0 = full scale
    private static func level(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return nil }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<count { sum += samples[i * buffer.stride] * samples[i * buffer.stride] }
        return 10 * log10(max(sum / Float(count), 1e-10))
    }
}

enum SpeechError: LocalizedError {
    case recognizerUnavailable(String)
    case inputNotReady

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable(let code):
            return "Speech recognition for \(code) is not available – check the language in Settings"
        case .inputNotReady:
            return "Microphone not ready yet – please tap again"
        }
    }
}
