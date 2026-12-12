import Foundation

/// Voix en ligne, une phrase de texte → du son PCM 16 bits, 24 kHz, mono. Gemini l'envoie au fil de l'eau (flux),
/// Azure d'un seul bloc.
/// Clés dans le trousseau, jamais affichées ni écrites dans le journal. Fournisseur choisi dans Réglages > Voix.
enum CloudVoice {
    enum Provider: String, CaseIterable {
        case system, azure, gemini
        var label: String {
            switch self {
            case .system: return "Voix du Mac (gratuite, hors ligne)"
            case .azure: return "Azure (gratuite jusqu'à 500 000 caractères par mois)"
            case .gemini: return "Gemini 3.8 Flash-Lite TTS (humaine, environ 0,15 centime par 10 s de son)"
            }
        }
        var key: Secrets.Key? {
            switch self {
            case .system: return nil
            case .azure: return .azureSpeechKey
            case .gemini: return .geminiAPIKey
            }
        }
    }

    /// Prête si un fournisseur en ligne est choisi et que sa clé est là (et la région pour Azure).
    static var isReady: Bool {
        let provider = AppSettings.voiceProvider
        guard let key = provider.key, Secrets.read(key) != nil else { return false }
        if let until = pausedUntil, Date() < until { return false }
        return provider != .azure || !AppSettings.azureRegion.isEmpty
    }

    /// Modèle de la bouche, comme HeyClicky : Flash-Lite, le moins cher (un quota par modèle chez Google).
    static let geminiModel = "gemini-3.8-flash-lite-tts"

    /// Le fournisseur a dit d'attendre (quota du jour ou de la minute, 429) : aucune demande avant cette date,
    /// la voix du Mac prend le relais sans perdre un aller-retour par phrase. Gardé entre deux lancements, par modèle.
    static var pausedUntil: Date? {
        get { UserDefaults.standard.object(forKey: "voicePausedUntil." + geminiModel) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "voicePausedUntil." + geminiModel) }
    }

    /// « Please retry in 14h12m8s » → secondes (fonction pure, testée dans SelfTest).
    static func retryDelay(_ body: String) -> TimeInterval? {
        guard let match = body.range(of: #"retry in (\d+h)?(\d+m)?(\d+(\.\d+)?s)?"#, options: .regularExpression) else { return nil }
        var total = 0.0
        for part in body[match].dropFirst(9).matches(of: #/(\d+(?:\.\d+)?)([hms])/#) {
            total += (Double(part.1) ?? 0) * (part.2 == "h" ? 3600 : part.2 == "m" ? 60 : 1)
        }
        return total > 0 ? total : nil
    }

    /// Synthèse d'une phrase. Rappels sur le fil principal : onAudio pour chaque morceau de son, puis onEnd (nil si tout va bien, sinon la raison).
    /// Renvoie la tâche du flux : Voice l'annule à une coupure (sinon le son finit de se télécharger pour rien).
    @discardableResult
    static func stream(_ text: String, provider: CloudVoice.Provider = AppSettings.voiceProvider,
                       onAudio: @escaping (Data) -> Void, onEnd: @escaping (String?) -> Void) -> Task<Void, Never>? {
        guard let secret = provider.key, let key = Secrets.read(secret), let request = request(text, provider: provider, key: key) else {
            DispatchQueue.main.async { onEnd("clé manquante") }
            return nil
        }
        return Task.detached {
            let started = Date()
            var firstSound: TimeInterval?
            var total = 0
            var unknownLine: String?
            func deliver(_ chunk: Data) {
                if firstSound == nil { firstSound = Date().timeIntervalSince(started) }
                total += chunk.count
                DispatchQueue.main.async { onAudio(chunk) }
            }
            var failure: String?
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status != 200 {
                    failure = explain(status, provider: provider)
                    var body = ""
                    for try await line in bytes.lines { body += line; if body.count > 400 { break } }
                    Log.write("voix \(provider.rawValue) : refus \(status), « \(body.prefix(300)) »")
                    if status == 429 {
                        let delay = retryDelay(body) ?? 60
                        pausedUntil = Date().addingTimeInterval(delay)
                        Log.write("voix \(provider.rawValue) : en pause \(Int(delay / 60)) min, voix du Mac d'ici là")
                    }
                } else if provider == .gemini {
                    for try await line in bytes.lines {
                        if let chunk = geminiChunk(line) { deliver(chunk) } else if unknownLine == nil, line.hasPrefix("data:") { unknownLine = String(line.prefix(160)) }
                    }
                } else {
                    var data = Data()
                    for try await byte in bytes { data.append(byte) }
                    if !data.isEmpty { deliver(data) }
                }
                if failure == nil, total == 0 { failure = "réponse sans audio" }
            } catch {
                if Task.isCancelled {
                    Log.write("voix \(provider.rawValue) : flux annulé (coupure) après \(String(format: "%.1f", Double(total) / 48_000)) s de son")
                    return
                }
                failure = "réseau : \(error.localizedDescription)"
            }
            Log.write("voix \(provider.rawValue) : \(text.count) caractères, 1er son en \(firstSound.map { String(format: "%.2f", $0) } ?? "-") s, fin en \(String(format: "%.2f", Date().timeIntervalSince(started))) s, \(String(format: "%.1f", Double(total) / 48_000)) s de son\(failure.map { ", échec : \($0)" } ?? "")")
            if total == 0, let unknownLine { Log.write("voix gemini : ligne de flux non reconnue : \(unknownLine)") }
            let result = failure
            DispatchQueue.main.async { onEnd(result) }
        }
    }

    static func request(_ text: String, provider: Provider, key: String) -> URLRequest? {
        switch provider {
        case .system: return nil
        case .azure:
            guard let url = URL(string: "https://\(AppSettings.azureRegion).tts.speech.microsoft.com/cognitiveservices/v1") else { return nil }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
            request.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
            request.setValue("raw-24khz-16bit-mono-pcm", forHTTPHeaderField: "X-Microsoft-OutputFormat")
            request.setValue("HeyZo", forHTTPHeaderField: "User-Agent")
            request.httpBody = Data(ssml(text, voice: AppSettings.azureVoice).utf8)
            return request
        case .gemini:
            var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!, timeoutInterval: 12)
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: geminiBody(text, voice: AppSettings.geminiVoice))
            return request
        }
    }

    static func ssml(_ text: String, voice: String) -> String {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
        return "<speak version='1.0' xml:lang='fr-FR'><voice name='\(voice)'><prosody rate='+12%'>\(escaped)</prosody></voice></speak>"
    }

    /// Corps de l'API Interactions (doc Google, 14/11/2026). Le ton va dans style, le texte reste tel quel.
    static func geminiBody(_ text: String, voice: String) -> [String: Any] {
        [
            "model": geminiModel,
            "input": [["type": "user_input", "content": [["type": "text", "text": text,
                "annotations": [["type": "speech_metadata", "style": "naturel et chaleureux, comme un ami qui explique à côté de toi, débit rapide et énergique"]]]]]],
            "response_format": ["type": "audio"],
            "stream": true, // son au fil de l'eau : PCM brut 24 kHz, sans en-tête WAV
            "generation_config": ["speech_config": [["voice": voice]]],
        ]
    }

    /// Une ligne du flux SSE : « data: {...} ». Le son est dans les événements step.delta dont le delta est de type audio (base64).
    static func geminiChunk(_ line: String) -> Data? {
        guard line.hasPrefix("data:"),
              let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
              (json["event_type"] ?? json["type"]) as? String == "step.delta",
              let delta = json["delta"] as? [String: Any], delta["type"] as? String == "audio",
              let base64 = delta["data"] as? String else { return nil }
        return Data(base64Encoded: base64)
    }

    static func explain(_ status: Int, provider: Provider) -> String {
        switch (provider, status) {
        case (.azure, 401): return "clé refusée (ou clé d'une autre région)"
        case (.azure, 403): return "quota du palier gratuit atteint ou accès refusé"
        case (.azure, 400): return "voix inconnue pour cette région"
        case (.gemini, 400): return "clé ou demande refusée par Google"
        case (.gemini, 402): return "paiement requis : active la facturation du projet (ou recharge ses crédits)"
        case (.gemini, 403): return "clé sans accès à l'API Gemini"
        case (.gemini, 404): return "modèle introuvable pour cette clé"
        case (_, 429): return "quota atteint ou facturation non activée"
        default: return "erreur \(status)"
        }
    }
}
