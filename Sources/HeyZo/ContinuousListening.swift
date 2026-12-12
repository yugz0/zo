import Foundation

/// Écoute continue au casque : après une réponse dite à une question parlée, Zo réécoute seul, sans appui.
/// Seulement au casque (Bluetooth ou prise casque) : sur les haut-parleurs, le micro réentendrait Zo.
enum ContinuousListening {
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "continuousHeadset") }
        set { UserDefaults.standard.set(newValue, forKey: "continuousHeadset") }
    }

    /// Réécouter après cette réponse ? (fonction pure, testée)
    static func shouldFollow(enabled: Bool, headset: Bool, spokenQuestion: Bool, busy: Bool) -> Bool {
        enabled && headset && spokenQuestion && !busy
    }

    /// Fin de phrase par le silence (fonction pure, testée) : parole entendue puis 1,2 s de calme = fini ;
    /// rien entendu en 6 s = personne ne parle, Zo se tait.
    struct Gate {
        enum Verdict: Equatable { case listening, finished, nobody }
        static let speechLevel: Float = 0.1 // niveau normalisé du micro (rms × 12), le bruit d'une pièce reste en dessous
        static let silenceAfterSpeech = 1.2
        static let nobodyAfter = 6.0
        private var started: Date?
        private var lastVoice: Date?

        mutating func feed(_ level: Float, at now: Date) -> Verdict {
            if started == nil { started = now }
            if level >= Self.speechLevel { lastVoice = now; return .listening }
            if let lastVoice { return now.timeIntervalSince(lastVoice) >= Self.silenceAfterSpeech ? .finished : .listening }
            return now.timeIntervalSince(started ?? now) >= Self.nobodyAfter ? .nobody : .listening
        }
    }
}
