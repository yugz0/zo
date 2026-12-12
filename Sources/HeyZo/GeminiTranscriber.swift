import AVFoundation
import Foundation

/// Oreilles en ligne, même mécanisme que HeyClicky : une session Gemini Live (gemini-3.5-transcribe-live) par appui,
/// son du micro en PCM 16 bits 16 kHz, début et fin de parole marqués à la main (appui = parole), texte provisoire
/// puis texte final. Environ 0,9 centime la minute. Si la session échoue, SpeechListener garde le texte d'Apple.
/// La clé vient du trousseau, n'est jamais écrite dans le journal (l'URL qui la porte n'est jamais journalisée).
final class GeminiTranscriber {
    static let model = "gemini-3.5-transcribe-live"

    /// Texte provisoire (finals + hypothèse en cours), rappelé sur le fil principal.
    var onText: ((String) -> Void)?

    private let queue = DispatchQueue(label: "heyzo.gemini-ears")
    private var socket: URLSessionWebSocketTask?
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var ready = false
    private var pending: [Data] = [] // son reçu avant setupComplete
    private var finals = ""
    private var interim = ""
    private var failure: String?
    private var ended = false
    private var lastFinalAt: Date?
    private let started = Date()

    /// Oreilles en ligne activées (defaults write com.enzo.heyzo cloudEars -bool NO pour revenir à Apple seul).
    static var enabled: Bool { UserDefaults.standard.object(forKey: "cloudEars") as? Bool ?? true }

    /// Nil si pas de clé : Apple seul.
    init?(terms: [String]) {
        guard Self.enabled, let key = Secrets.read(.geminiAPIKey),
              let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(key)")
        else { return nil }
        let socket = URLSession.shared.webSocketTask(with: url)
        self.socket = socket
        socket.resume()
        send(Self.setup(terms: terms))
        receive()
    }

    /// Premier message de la session (fonction pure, testée dans SelfTest).
    static func setup(terms: [String]) -> [String: Any] {
        ["setup": [
            "model": "models/\(model)",
            "generationConfig": ["responseModalities": ["TEXT"]],
            "inputAudioTranscription": ["languageCodes": ["fr-FR"], "customVocabulary": Array(terms.prefix(100))],
            "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]], // l'appui dit quand on parle
        ]]
    }

    /// Un tampon du micro (fil audio) → 16 kHz mono 16 bits, envoyé dès que la session est prête.
    func append(_ buffer: AVAudioPCMBuffer) {
        if converter == nil { converter = AVAudioConverter(from: buffer.format, to: target) }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let data = Data(bytes: samples, count: Int(out.frameLength) * 2)
        queue.async {
            guard !self.ended else { return }
            if self.ready { self.sendAudio(data) } else { self.pending.append(data) }
        }
    }

    /// Fin de l'appui : on marque la fin de parole et on attend le texte final (2 s au plus).
    /// Nil si Gemini n'a rien donné : SpeechListener garde Apple.
    func finish() async -> String? {
        queue.sync {
            ended = true
            if ready { send(["realtimeInput": ["activityEnd": [:]]]) }
        }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let done: Bool = queue.sync {
                if failure != nil || !ready { return failure != nil }
                // Final reçu et plus rien depuis 0,3 s : c'est fini.
                if let last = lastFinalAt, Date().timeIntervalSince(last) > 0.3 { return true }
                return false
            }
            if done { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let (text, why): (String, String?) = queue.sync {
            let text = Self.joined(finals, interim: lastFinalAt == nil ? interim : "")
            return (text, failure)
        }
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
        if let why { Log.write("oreilles gemini : échec (\(why)), texte d'Apple") }
        Log.write("oreilles gemini : \(text.count) caractères, session \(seconds) s")
        return text.isEmpty ? nil : text
    }

    func cancel() {
        queue.sync { ended = true }
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    // MARK: Réseau

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message), let text = String(data: data, encoding: .utf8) else { return }
        socket?.send(.string(text)) { [weak self] error in
            if let error { self?.queue.async { self?.failure = self?.failure ?? "envoi : \(error.localizedDescription)" } }
        }
    }

    private func sendAudio(_ data: Data) {
        send(["realtimeInput": ["audio": ["data": data.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
    }

    private func receive() {
        socket?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                let said = self.socket?.closeReason.flatMap { String(data: $0, encoding: .utf8) }
                self.queue.async { if self.socket != nil, self.failure == nil, !self.finalReceived { self.failure = Self.reason(error, said: said) } }
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let raw): data = raw
                @unknown default: data = nil
                }
                if let data { self.queue.async { self.handle(data) } }
                self.receive()
            }
        }
    }

    private var finalReceived: Bool { lastFinalAt != nil }

    private func handle(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if json["setupComplete"] != nil {
            ready = true
            send(["realtimeInput": ["activityStart": [:]]])
            for chunk in pending { sendAudio(chunk) }
            pending = []
            Log.write("oreilles gemini : session prête en \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
            if ended { send(["realtimeInput": ["activityEnd": [:]]]) }
            return
        }
        if json["goAway"] != nil { Log.write("oreilles gemini : le serveur ferme bientôt la session") }
        if let error = json["error"] as? [String: Any] { failure = String(describing: error["message"] ?? "erreur").prefix(160).description }
        guard let content = json["serverContent"] as? [String: Any] else { return }
        if let piece = (content["inputTranscription"] as? [String: Any])?["text"] as? String {
            finals = Self.joined(finals, interim: piece)
            interim = ""
            lastFinalAt = Date()
        }
        if let piece = (content["interimInputTranscription"] as? [String: Any])?["text"] as? String { interim = piece }
        let shown = Self.joined(finals, interim: interim)
        DispatchQueue.main.async { self.onText?(shown) }
    }

    /// Raccorde deux morceaux de texte avec une espace (fonction pure, testée dans SelfTest).
    static func joined(_ a: String, interim b: String) -> String {
        let left = a.trimmingCharacters(in: .whitespaces), right = b.trimmingCharacters(in: .whitespaces)
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        return left + " " + right
    }

    /// Raison lisible, sans jamais reprendre l'URL (elle contient la clé).
    private static func reason(_ error: Error, said: String?) -> String {
        "connexion fermée (\((error as NSError).code))" + (said.map { ", « \($0.prefix(160)) »" } ?? "")
    }
}
