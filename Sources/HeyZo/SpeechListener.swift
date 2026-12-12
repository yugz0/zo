import AVFoundation
import Speech

/// Écoute le micro pendant l'appui et transcrit en direct. Comme HeyClicky : Gemini Live d'abord (GeminiTranscriber),
/// et le moteur Apple (fr-FR, local) tourne en même temps sur le même son, en secours si Gemini échoue ou se tait.
final class SpeechListener {
    var onPartialTranscript: ((String) -> Void)?
    var onAudioLevel: ((Float) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latestTranscript = ""
    private var finalContinuation: CheckedContinuation<String, Never>?
    private var cloud: GeminiTranscriber?
    private var cloudText = ""
    private var committed = "" // morceaux déjà clos par Apple pendant l'appui
    private var holding = false
    /// Change à chaque début et chaque annulation : une attente ou un délai d'une écoute précédente ne touche pas la suivante.
    private var generation = 0
    private let lock = NSLock()

    static func requestPermissions() async -> Bool {
        let speechAllowed = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status == .authorized) }
        }
        let microphoneAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        Log.write("permissions parole=\(speechAllowed) micro=\(microphoneAllowed)")
        return speechAllowed && microphoneAllowed
    }

    func start(terms: [String] = []) throws {
        generation += 1
        stopEngine()
        latestTranscript = ""
        cloudText = ""
        cloud?.cancel()
        cloud = GeminiTranscriber(terms: terms)
        cloud?.onText = { [weak self] text in
            guard let self else { return }
            self.cloudText = text
            if !text.isEmpty { self.onPartialTranscript?(text) }
        }
        guard let recognizer, recognizer.isAvailable else { throw ListenerError.recognizerUnavailable }
        committed = ""
        holding = true
        startTask(recognizer, terms: terms)

        Microphones.apply(to: audioEngine)
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        let cloud = self.cloud
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock(); let request = self.request; self.lock.unlock()
            request?.append(buffer)
            cloud?.append(buffer)
            self.reportLevel(of: buffer)
        }
        audioEngine.prepare()
        try audioEngine.start()
        Log.write("écoute démarrée (gemini=\(cloud != nil), apple local=\(recognizer.supportsOnDeviceRecognition))")
    }

    /// Apple clôt sa reconnaissance d'elle-même après un silence : tant que l'appui dure, on garde le morceau
    /// et on en relance une nouvelle, pour que l'écoute ne s'arrête qu'au relâché.
    private func startTask(_ recognizer: SFSpeechRecognizer, terms: [String]) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = terms // noms propres à reconnaître (dictée)
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        lock.lock(); self.request = request; lock.unlock()
        var segment = ""
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                segment = result.bestTranscription.formattedString
                self.latestTranscript = GeminiTranscriber.joined(self.committed, interim: segment)
                DispatchQueue.main.async { if self.cloudText.isEmpty { self.onPartialTranscript?(self.latestTranscript) } }
            }
            guard result?.isFinal == true || error != nil else { return }
            DispatchQueue.main.async {
                guard self.request === request else { return } // tâche déjà remplacée
                if self.holding {
                    self.committed = GeminiTranscriber.joined(self.committed, interim: segment)
                    Log.write("écoute : Apple a clos un morceau, relancée (appui toujours tenu)")
                    self.startTask(recognizer, terms: terms)
                } else {
                    self.finish()
                }
            }
        }
    }
    private var finalTimeout: DispatchWorkItem?

    /// Arrête le micro et attend la transcription finale (1,2 s max, sinon on garde la dernière partielle).
    /// Avec Gemini : son texte final s'il arrive (2 s au plus), sinon celui d'Apple.
    func stopAndGetTranscript() async -> String {
        holding = false
        stopEngine()
        request?.endAudio()
        let cloud = self.cloud
        self.cloud = nil
        let generation = self.generation
        async let apple: String = withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard generation == self.generation else { continuation.resume(returning: ""); return } // annulée entre-temps
                self.finalContinuation = continuation
                // gardé pour être annulé : sinon il résoudrait trop tôt l'attente du relâché suivant
                let timeout = DispatchWorkItem { [weak self] in self?.finish(generation) }
                self.finalTimeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: timeout)
            }
        }
        let gemini = await cloud?.finish()
        let local = await apple
        if cloud != nil { Log.write("transcription retenue : \(gemini != nil ? "gemini" : "apple")") }
        return gemini ?? local
    }

    /// Tout de suite (pas en différé) : un start() juste après ne doit pas voir sa tâche neuve annulée par celle-ci.
    func cancel() {
        generation += 1
        holding = false
        cloud?.cancel()
        cloud = nil
        stopEngine()
        task?.cancel()
        finalTimeout?.cancel()
        finalTimeout = nil
        if let continuation = finalContinuation {
            finalContinuation = nil
            continuation.resume(returning: latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func finish(_ generation: Int? = nil) {
        DispatchQueue.main.async {
            guard generation == nil || generation == self.generation else { return }
            self.finalTimeout?.cancel()
            self.finalTimeout = nil
            guard let continuation = self.finalContinuation else { return }
            self.finalContinuation = nil
            self.task?.cancel()
            continuation.resume(returning: self.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func stopEngine() {
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func reportLevel(of buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var sumOfSquares: Float = 0
        for index in 0..<count { sumOfSquares += samples[index] * samples[index] }
        let rms = sqrt(sumOfSquares / Float(count))
        let normalized = min(1, rms * 12)
        DispatchQueue.main.async { self.onAudioLevel?(normalized) }
    }

    enum ListenerError: Error { case recognizerUnavailable }
}
