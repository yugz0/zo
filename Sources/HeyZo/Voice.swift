import AVFoundation
import CryptoKit

/// Voix de Zo. Par défaut la voix locale Apple (gratuite, sans réseau) ; Azure ou Gemini si choisis dans les réglages.
/// Les phrases arrivent une par une. En ligne, elles sont groupées : toute la réponse part en une seule demande
/// (flush() en fin de réponse, ou au bout de 5 s si elle s'écrit encore), pour ménager le quota de Gemini (100 par jour).
/// Le son se joue dès qu'il a 0,25 s d'avance ; le début de chaque phrase (dessins) est estimé selon sa longueur.
final class Voice: NSObject, AVSpeechSynthesizerDelegate {
    var onAllFinished: (() -> Void)?
    /// Raison d'un échec de la voix en ligne (réglages : bouton Écouter).
    var onCloudFailure: ((String) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var pendingUtteranceCount = 0
    /// Ce qu'il faut faire quand une phrase précise commence (dessin synchronisé avec la voix).
    private var startActions: [ObjectIdentifier: () -> Void] = [:]

    /// Phrase en ligne : son PCM reçu mais pas encore envoyé au lecteur, et morceaux en cours de lecture.
    /// Une demande en ligne : une ou plusieurs phrases jouées d'un seul son.
    private final class CloudLine {
        let parts: [(text: String, onStart: (() -> Void)?)]
        var text: String { parts.map(\.text).joined(separator: " ") }
        var pcm = Data()
        var received = 0
        var finished = false
        var failure: String?
        var started = false
        var startedAt: Date?
        var nextPart = 1
        var playing = 0
        var task: Task<Void, Never>?
        init(parts: [(text: String, onStart: (() -> Void)?)]) { self.parts = parts }
        /// Durée du son : exacte une fois tout reçu, sinon estimée (Gemini ≈ 0,045 s par caractère, mesuré le 14/11).
        var seconds: Double {
            let heard = Double(received) / 48_000
            return finished ? heard : max(heard, Double(text.count) * 0.045)
        }
    }
    private var batch: [(text: String, onStart: (() -> Void)?)] = []
    private var batchTimer: DispatchWorkItem?
    private var ticker: Timer?
    static let batchWait = 5.0
    private var cloudLines: [CloudLine] = []
    // var : la baisse du son des autres apps demande un moteur neuf (le traitement vocal change le graphe)
    private var engine = AVAudioEngine()
    private var node = AVAudioPlayerNode()
    /// Débit de la voix en ligne, comme HeyClicky (1,25) : le son est accéléré sans changer la hauteur.
    /// defaults write com.enzo.heyzo voiceSpeed -float 1.25 pour aller plus vite.
    static var speed: Double { min(2, max(0.8, UserDefaults.standard.object(forKey: "voiceSpeed") as? Double ?? 1.0)) } // 1,25 comme HeyClicky jugé trop rapide par l'utilisateur (14/11, 23 h 30)
    private var pitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var engineWired = false
    private static let headStart = 12_000 // 0,25 s de son avant de commencer : évite les trous si le flux hoquette
    /// Fondu à la coupure : assez court pour paraître net, assez long pour éviter le claquement.
    static let cutFade = 0.04
    private var fadeGeneration = 0
    private var fading = false
    /// Moteur monté avec le traitement vocal, qui baisse le son des autres apps pendant que Zo parle (comme HeyClicky).
    private var ducking = false
    /// Une montée ratée (périphérique qui refuse) : plus d'essai jusqu'au prochain lancement.
    private static var duckingBroken = false
    /// Faux pour l'aperçu des réglages : un seul moteur à traitement vocal dans l'app.
    var allowsDucking = true
    private var configObserver: Any?
    private var wiredAt = Date.distantPast

    override init() {
        super.init()
        synthesizer.delegate = self
        let voice = Self.currentVoice()
        Log.write("voix : \(voice?.name ?? "défaut") qualité \(voice?.quality.rawValue ?? 0), en ligne : \(AppSettings.voiceProvider.rawValue)")
    }

    /// Meilleure voix française installée : premium > améliorée > défaut.
    static func bestFrenchVoice() -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "fr-FR" }
            .max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "fr-FR")
    }

    /// Voix choisie dans les réglages, sinon la meilleure installée.
    static func currentVoice() -> AVSpeechSynthesisVoice? {
        if let identifier = AppSettings.voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) { return voice }
        return bestFrenchVoice()
    }

    var isSpeaking: Bool { pendingUtteranceCount > 0 }
    /// Durée réelle de la phrase qui commence, quand tout son son est déjà reçu (voix en ligne) ; sinon nil.
    private(set) var startingSeconds: Double?

    func speak(_ sentence: String, onStart: (() -> Void)? = nil) {
        pendingUtteranceCount += 1
        guard CloudVoice.isReady else { speakLocally(sentence, onStart: onStart); return }
        if let pcm = Self.prepared[Self.phraseKey(sentence)] { // phrase préenregistrée : le son part sans attendre la synthèse
            flush()
            let line = CloudLine(parts: [(sentence, onStart)])
            line.pcm = pcm
            line.received = pcm.count
            line.finished = true
            cloudLines.append(line)
            pump()
            return
        }
        batch.append((sentence, onStart))
        if batch.count == 1 { // réponse longue (carte qui s'écrit) : on n'attend pas plus de 5 s pour commencer à parler
            let work = DispatchWorkItem { [weak self] in self?.flush() }
            batchTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.batchWait, execute: work)
        }
    }

    /// Fin de la réponse : les phrases en attente partent en une seule demande. Sans effet avec la voix du Mac.
    func flush() {
        batchTimer?.cancel()
        batchTimer = nil
        guard !batch.isEmpty else { return }
        let line = CloudLine(parts: batch)
        batch.removeAll()
        cloudLines.append(line)
        line.task = CloudVoice.stream(line.text, onAudio: { [weak self] chunk in
            line.pcm.append(chunk)
            line.received += chunk.count
            self?.pump()
        }, onEnd: { [weak self] failure in
            line.failure = failure
            line.finished = true
            self?.pump()
        })
    }

    /// Début estimé de chaque phrase dans un son groupé, au prorata des caractères (fonction pure, testée dans SelfTest).
    static func partStarts(_ lengths: [Int], total: Double) -> [Double] {
        let sum = max(1, lengths.reduce(0, +))
        var before = 0
        return lengths.map { length in
            defer { before += length }
            return total * Double(before) / Double(sum)
        }
    }

    /// Lance la phrase n d'un son groupé (bulle et dessins), avec sa durée estimée.
    private func startPart(_ line: CloudLine, _ index: Int) {
        let starts = Self.partStarts(line.parts.map(\.text.count), total: line.seconds)
        let end = index + 1 < starts.count ? starts[index + 1] : line.seconds
        startingSeconds = max(0.3, (end - starts[index]) / Self.speed)
        line.parts[index].onStart?()
        startingSeconds = nil
    }

    /// Suit la lecture et lance chaque phrase quand son début estimé est atteint.
    private func tick() {
        guard let line = cloudLines.first, let startedAt = line.startedAt else { ticker?.invalidate(); ticker = nil; return }
        let starts = Self.partStarts(line.parts.map(\.text.count), total: line.seconds)
        let elapsed = Date().timeIntervalSince(startedAt) * Self.speed // en temps du son
        while line.nextPart < line.parts.count, elapsed >= starts[line.nextPart] {
            startPart(line, line.nextPart)
            line.nextPart += 1
        }
    }

    private func speakLocally(_ sentence: String, onStart: (() -> Void)?) {
        let utterance = AVSpeechUtterance(string: sentence)
        if let onStart { startActions[ObjectIdentifier(utterance)] = onStart }
        utterance.voice = Self.currentVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.06
        utterance.postUtteranceDelay = 0.05
        synthesizer.speak(utterance)
    }

    /// Fait avancer la phrase de tête : démarre, envoie le son reçu au lecteur, passe à la suivante quand tout est joué.
    private func pump() {
        guard let line = cloudLines.first else { return }
        if !line.started {
            if line.finished && line.pcm.count < 2 {
                // Aucun son : cette phrase et les suivantes passent à la voix du Mac.
                let reason = line.failure ?? "aucun son reçu"
                Log.write("voix en ligne indisponible (\(reason)), voix du Mac pour la suite de la réponse")
                onCloudFailure?(reason)
                let rest = cloudLines
                cloudLines.removeAll()
                rest.forEach { $0.parts.forEach { speakLocally($0.text, onStart: $0.onStart) } }
                return
            }
            guard line.finished || line.pcm.count >= Self.headStart else { return }
            guard startPlayer() else { // moteur audio refusé : jouer sur un moteur arrêté planterait
                Log.write("voix : moteur audio arrêté, voix du Mac pour la suite de la réponse")
                let rest = cloudLines
                cloudLines.removeAll()
                rest.forEach { $0.task?.cancel(); $0.parts.forEach { speakLocally($0.text, onStart: $0.onStart) } }
                return
            }
            line.started = true
            line.startedAt = Date()
            startPart(line, 0)
            if line.parts.count > 1, ticker == nil {
                ticker = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
            }
        }
        schedule(line)
        if line.finished && line.playing == 0 {
            while line.nextPart < line.parts.count { startPart(line, line.nextPart); line.nextPart += 1 } // estimation trop lente
            cloudLines.removeFirst()
            if cloudLines.isEmpty { node.stop(); engine.pause() }
            line.parts.forEach { _ in finishedOne() }
            pump()
        }
    }

    private func startPlayer() -> Bool {
        if fading { // une coupure finissait de s'éteindre : on la termine net avant la nouvelle phrase
            fadeGeneration += 1
            fading = false
            node.stop()
            node.volume = 1
        }
        let wantDucking = allowsDucking && AppSettings.voiceDucking && !Self.duckingBroken && !SystemOutput.outputIsBluetooth()
        if engineWired, wantDucking != ducking { rebuildEngine() }
        if !engineWired { wire(ducking: wantDucking) }
        pitch.rate = Float(Self.speed)
        pitch.bypass = Self.speed == 1 // l'étirement (1,25 du 14/11) rendait la voix métallique : à 1,0 le son de Gemini passe tel quel
        if !engine.isRunning {
            do { try engine.start() } catch {
                Log.write("voix : moteur audio refusé (\(error.localizedDescription))\(ducking ? ", baisse du son des autres apps coupée jusqu'au prochain lancement" : "")")
                if ducking {
                    Self.duckingBroken = true
                    rebuildEngine()
                    wire(ducking: false)
                    try? engine.start()
                }
            }
        }
        guard engine.isRunning else { return false }
        if !node.isPlaying { node.play() }
        return true
    }

    /// Réglage de la baisse du son (fonction pure, testée dans SelfTest) : niveau minimal, ducking avancé coupé, comme HeyClicky.
    static func duckingConfiguration(level: String = AppSettings.voiceDuckingLevel) -> AVAudioVoiceProcessingOtherAudioDuckingConfiguration {
        let levels: [String: AVAudioVoiceProcessingOtherAudioDuckingConfiguration.Level] = ["mid": .mid, "max": .max]
        return AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: levels[level] ?? .min)
    }

    /// Branche lecteur, accélération et mixeur. Avec ducking : traitement vocal d'abord (il change les formats),
    /// puis le niveau de baisse, contrôle du format d'entrée et plafond de 4096 images par rendu (même ordre que HeyClicky).
    private func wire(ducking want: Bool) {
        if want {
            do {
                let input = engine.inputNode
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration = Self.duckingConfiguration()
                let inputFormat = input.outputFormat(forBus: 0)
                guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                    throw NSError(domain: "HeyZo.Voice", code: 1, userInfo: [NSLocalizedDescriptionKey: "format d'entrée vide"])
                }
                engine.mainMixerNode.auAudioUnit.maximumFramesToRender = 4096
                engine.outputNode.auAudioUnit.maximumFramesToRender = 4096
                ducking = true
                Log.write("voix : baisse du son des autres apps active (niveau \(AppSettings.voiceDuckingLevel))")
            } catch {
                Log.write("voix : baisse du son des autres apps impossible (\(error.localizedDescription)), voix normale")
                Self.duckingBroken = true
                try? engine.inputNode.setVoiceProcessingEnabled(false)
                engine = AVAudioEngine()
                node = AVAudioPlayerNode()
                pitch = AVAudioUnitTimePitch()
                ducking = false
            }
        }
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        engineWired = true
        wiredAt = Date()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            // le traitement vocal change lui-même les formats juste après le branchement : ce n'est pas une sortie changée
            if self.ducking, Date().timeIntervalSince(self.wiredAt) < 0.5 { return }
            self.outputChanged()
        }
    }

    private func rebuildEngine() {
        engine.stop()
        if ducking { try? engine.inputNode.setVoiceProcessingEnabled(false) }
        engine = AVAudioEngine()
        node = AVAudioPlayerNode()
        pitch = AVAudioUnitTimePitch()
        engineWired = false
        ducking = false
        fading = false
        fadeGeneration += 1 // un fondu en cours ne doit pas s'appliquer au nouveau moteur
    }

    /// Sortie audio changée en pleine phrase (casque branché, Bluetooth, traitement vocal) : le moteur s'est arrêté.
    /// La phrase en cours compte comme dite, la suite passe à la voix du Mac. Le prochain son remonte un moteur neuf.
    private func outputChanged() {
        Log.write("voix : sortie audio changée\(cloudLines.isEmpty ? "" : ", la suite de la réponse passe à la voix du Mac")")
        let lines = cloudLines
        cloudLines.removeAll()
        lines.forEach { $0.task?.cancel() }
        ticker?.invalidate()
        ticker = nil
        rebuildEngine()
        for (index, line) in lines.enumerated() {
            let from = index == 0 && line.started ? min(line.nextPart, line.parts.count) : 0
            for _ in 0..<from { finishedOne() }
            line.parts[from...].forEach { speakLocally($0.text, onStart: $0.onStart) }
        }
    }

    /// PCM 16 bits petit-boutiste → tampon flottant, joué à la suite des précédents.
    private func schedule(_ line: CloudLine) {
        let samples = line.pcm.count / 2
        guard samples > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples)
        let out = buffer.floatChannelData![0]
        line.pcm.withUnsafeBytes { raw in
            for i in 0..<samples { out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32_768 }
        }
        line.pcm = line.pcm.subdata(in: samples * 2..<line.pcm.count)
        line.playing += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                line.playing -= 1
                guard let self, self.cloudLines.first === line else { return } // phrase coupée par stop()
                self.pump()
            }
        }
    }

    // MARK: Phrases préenregistrées (phrases d'attente du premier étage)

    private static var prepared: [String: Data] = [:]
    private static let phraseFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/phrases", isDirectory: true)

    /// Clé = fournisseur + voix + texte : changer de voix refait les sons.
    private static func phraseKey(_ text: String) -> String {
        let provider = AppSettings.voiceProvider
        let voice = provider == .gemini ? AppSettings.geminiVoice : AppSettings.azureVoice
        let digest = SHA256.hash(data: Data("\(provider.rawValue)|\(voice)|\(text)".utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Charge les sons déjà faits et synthétise ceux qui manquent, un par un (Gemini refuse les demandes groupées : 429).
    /// Une seule fois par voix : les sons restent sur le disque. Fil principal.
    static func prepare(_ phrases: [String]) {
        guard CloudVoice.isReady, let phrase = phrases.first else { return }
        let rest = Array(phrases.dropFirst())
        try? FileManager.default.createDirectory(at: phraseFolder, withIntermediateDirectories: true)
        let key = phraseKey(phrase)
        let file = phraseFolder.appendingPathComponent(key + ".pcm")
        if let data = try? Data(contentsOf: file), data.count > 2_000 { prepared[key] = data; prepare(rest); return }
        var pcm = Data()
        CloudVoice.stream(phrase, onAudio: { pcm.append($0) }, onEnd: { failure in
            if failure == nil, pcm.count > 2_000 {
                prepared[key] = pcm
                try? pcm.write(to: file)
                Log.write("voix : « \(phrase) » préenregistrée")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { prepare(rest) }
        })
    }

    func stop() {
        pendingUtteranceCount = 0
        startActions.removeAll()
        synthesizer.stopSpeaking(at: .immediate)
        cloudLines.forEach { $0.task?.cancel() } // le son encore en route ne sert plus
        cloudLines.removeAll()
        batch.removeAll()
        batchTimer?.cancel()
        batchTimer = nil
        ticker?.invalidate()
        ticker = nil
        guard node.isPlaying, !fading else {
            if !fading { node.stop(); engine.pause() }
            return
        }
        // fondu en 4 pas ; pause du moteur à la fin (c'est elle qui rend leur volume aux autres apps)
        fadeGeneration += 1
        fading = true
        let generation = fadeGeneration
        for step in 1...4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.cutFade * Double(step) / 4) { [weak self] in
                guard let self, generation == self.fadeGeneration else { return }
                self.node.volume = Float(4 - step) / 4
                guard step == 4 else { return }
                self.fading = false
                self.node.stop()
                self.engine.pause()
                self.node.volume = 1
            }
        }
    }

    private func finishedOne() {
        pendingUtteranceCount = max(0, pendingUtteranceCount - 1)
        if pendingUtteranceCount == 0 { onAllFinished?() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        DispatchQueue.main.async { self.startActions.removeValue(forKey: key)?() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finishedOne() }
    }
}
