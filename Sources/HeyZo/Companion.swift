import AppKit
import SwiftUI

/// Chef d'orchestre de la boucle : appui → écoute → capture → cerveau → dessin + voix → disparition.
final class Companion {
    let overlay = OverlayController()
    let dictation = Dictation()
    private let listener = SpeechListener()
    private let voice = Voice()
    private(set) var brain: Brain?

    private var history: [ConversationTurn] = []
    /// Compaction : résumé des échanges les plus anciens, et combien d'échanges il couvre (history n'est jamais raccourci,
    /// ses indices servent à cut()).
    private var summary: String?
    private var summarized = 0
    private var compacting = false
    private var conversation = 0
    private var responseTask: Task<Void, Never>?
    private var isListening = false
    /// Entre le relâché et la transcription finale (1,2 s au plus) : Zo n'écoute plus mais la question n'est pas partie.
    private var isTranscribing = false
    private var streamFinished = true
    private var listeningScreen: NSScreen?
    private var interactionIdentifier = 0
    /// Dernier signe de vie de la réponse (début, outil, action) : le délai maximum repart de là.
    private var lastProgress = Date()
    private var escapeMonitor: Any?
    private var localEscapeMonitor: Any?
    /// Écoute continue au casque : la question en cours est venue de la voix ; l'écoute en cours s'est ouverte seule.
    private var spokenQuestion = false
    private var autoGate: ContinuousListening.Gate?
    /// Ce que Zo a dit à la dernière réponse (le guide en a besoin quand la voix finit).
    private var lastSpoken = ""
    /// Écoute, réponse ou voix en cours.
    var isBusy: Bool { isListening || isTranscribing || !streamFinished || voice.isSpeaking }

    /// La question en cours et les phrases dont la voix a commencé : à une coupure, Zo garde en mémoire ce qu'il a vraiment dit.
    private var currentQuestion = ""
    private var heard: [String] = []
    /// Tour en cours pas encore écrit dans history (réponse pas finie).
    private var turnOpen = false
    /// Tour déjà écrit mais dont la voix joue encore : une coupure le raccourcit à ce qui a été entendu.
    private var spokenTurnIndex: Int?

    enum CutReason: String {
        case newPress = "nouvel appui", escape = "Échap", stopButton = "arrêt", typedQuestion = "nouvelle question"
        case watchdog = "délai maximum", handoff = "commentaire vocal d'un envoi", nobody = "écoute continue sans parole"
    }

    /// Délais maximum : aucune étape ne doit attendre indéfiniment.
    static let maxListeningSeconds = 30.0
    static let maxResponseSeconds = 25.0
    /// Pendant une conduite, une action « attendre » peut durer 30 s : le délai sans signe de vie s'allonge (plafond total dans Takeover).
    static let maxDriveSilenceSeconds = 45.0
    private var responseLimit: Double {
        MainActor.assumeIsolated { Takeover.shared.isDriving } ? Self.maxDriveSilenceSeconds : Self.maxResponseSeconds
    }

    init() {
        listener.onPartialTranscript = { [weak self] text in self?.overlay.model.transcript = text }
        listener.onAudioLevel = { [weak self] level in self?.overlay.model.audioLevel = CGFloat(level); self?.autoLevel(level) }
        voice.onAllFinished = { [weak self] in self?.speechQueueDrained() }
        overlay.start()
        dictation.zoIsBusy = { [weak self] in (self?.isBusy ?? false) || MainActor.assumeIsolated { HandoffManager.shared.isActive } }
        dictation.onListening = { [weak self] text, level in
            guard let self else { return }
            self.overlay.show()
            self.overlay.model.isError = false
            self.overlay.model.phase = .listening
            self.overlay.model.transcript = text.isEmpty ? "Dictée…" : text
            self.overlay.model.audioLevel = CGFloat(level)
        }
        dictation.onEnd = { [weak self] message in
            guard let self else { return }
            self.overlay.model.audioLevel = 0
            if let message { self.showError(message) } else { self.overlay.hide() }
        }
        dictation.install()
        installEscapeMonitor()
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, !HandoffManager.isOurs(event) else { return event }
            return event.isARepeat || self.escape() ? nil : event
        }
        MainActor.assumeIsolated {
            HandoffManager.shared.silenceZo = { [weak self] in
                guard let self, self.isBusy else { return }
                self.cut(.handoff)
                self.overlay.hide()
            }
        }
        MainActor.assumeIsolated { Jobs.shared.onUpdate = { [weak self] job in self?.announce(job) } }
        MainActor.assumeIsolated {
            let takeover = Takeover.shared
            takeover.onAccepted = { [weak self] offer in self?.afterCurrentTurn { self?.beginDrive(offer) } }
            takeover.onDeclined = { [weak self] _ in
                self?.afterCurrentTurn { self?.ask("(prise de main refusée)", driveNote: Takeover.declineNote) }
            }
            takeover.onEnded = { [weak self] drive, end, summary in self?.driveEnded(drive, end: end, summary: summary) }
            takeover.onJobCard = { [weak self] title in self?.notify(title + ". Je le fais ?") }
        }
        MainActor.assumeIsolated {
            InkBoard.shared.overlay = self.overlay
            InkBoard.shared.isNarrating = { [weak self] in self?.voice.isSpeaking ?? false || !(self?.streamFinished ?? true) }
            InkBoard.shared.install()
            Guide.shared.onStep = { [weak self] note in self?.ask("Étape suivante du guide", guideNote: note) }
            Guide.shared.onEnd = { [weak self] reason in
                guard let reason else { return }
                self?.history.append(ConversationTurn(userText: "(mode guidé)", assistantText: reason))
            }
        }
    }

    /// Guet global d'Échap (Hey Zo en arrière-plan). Réinstallé à chaque question : un guet posé avant l'accord
    /// Accessibilité reste sourd jusqu'à ce qu'on le refasse. Hey Zo au premier plan : le guet local (init) et l'encoche.
    private func installEscapeMonitor() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat, !HandoffManager.isOurs(event) else { return }
            _ = self?.escape()
        }
    }

    enum EscapeLayer: Equatable { case handoff, drive, card, busy, ink, none }

    /// Échap, une couche à la fois, la plus haute d'abord (fonction pure, testée dans SelfTest) :
    /// envoi de zone → conduite (la main revient, le dessin reste) → carte d'accord (refusée) → Zo écoute, réfléchit
    /// ou parle (il se tait, le dessin reste) → dessin à l'écran → rien (l'encoche peut se replier).
    static func escapeLayer(handoff: Bool, driving: Bool, offered: Bool, busy: Bool, ink: Bool) -> EscapeLayer {
        if handoff { return .handoff }
        if driving { return .drive }
        if offered { return .card }
        if busy { return .busy }
        return ink ? .ink : .none
    }

    /// Les Échap que Zo tape lui-même portent sa marque et sont ignorés ; un Échap tenu ne descend pas les couches.
    /// shortcut: guets passifs (NSEvent), l'Échap arrive aussi à l'app au premier plan ; un tap actif qui l'avale est à faire.
    func escape() -> Bool {
        let layer = MainActor.assumeIsolated {
            Self.escapeLayer(handoff: HandoffManager.shared.isActive, driving: Takeover.shared.isDriving,
                             offered: Takeover.shared.isOffered, busy: isBusy, ink: InkBoard.shared.hasInk)
        }
        switch layer {
        case .handoff: _ = MainActor.assumeIsolated { HandoffManager.shared.escape() }
        case .drive:
            cut(.escape) // d'abord : « À toi. » part après la coupure de la voix
            MainActor.assumeIsolated { Takeover.shared.finish(.escape) }
        case .card: MainActor.assumeIsolated { _ = Takeover.shared.answer(yes: false, followUp: false) }
        case .busy:
            cut(.escape)
            overlay.hide()
            MainActor.assumeIsolated { Guide.shared.end(nil, quiet: true) }
        case .ink: MainActor.assumeIsolated { InkBoard.shared.clear("Échap") }
        case .none: return false
        }
        return true
    }

    /// Recrée le cerveau après un changement de clé, de modèle ou de préférence.
    func reloadBrain() {
        brain = BrainFactory.make()
        if let front = brain as? FrontBrain {
            front.guideNote = { goal in await MainActor.run { Guide.shared.begin(goal) } }
            front.startJob = { task, label in await MainActor.run { Jobs.shared.start(task, label: label) } }
            front.answerJob = { label, text in await MainActor.run { Jobs.shared.answer(label, with: text) } }
            front.jobsNote = { await MainActor.run { Jobs.shared.note } }
            front.pilotNote = { await MainActor.run { Takeover.shared.noteForFrontBrain() } }
            front.answerPilot = { yes in
                await MainActor.run { Takeover.shared.answer(yes: yes, consent: .spoken) ? "" : "Il n'y a rien à valider en ce moment." }
            }
            front.pilotDismiss = { await MainActor.run { Takeover.shared.dismissByVoice() } }
            front.drawingNote = { await MainActor.run { Card.shared.lastDrawing.map { "[Dernier dessin : « \($0.title) »\($0.saved == nil ? "" : ", déjà gardé")]" } } }
            front.keepDrawing = {
                await MainActor.run {
                    let outcome = Lessons.keepLast()
                    InkBoard.shared.changed()
                    return Lessons.sentence(outcome)
                }
            }
        }
        AppState.shared.brainName = brain?.displayName ?? "Aucun (ajoute une clé ou installe Claude Code)"
        Log.write("cerveau : \(brain?.displayName ?? "aucun")")
    }

    // MARK: Raccourci maintenu

    /// auto : écoute rouverte seule après une réponse (casque), close par le silence au lieu du relâché.
    func pressBegan(auto: Bool = false) {
        Prewarm.connections()
        MainActor.assumeIsolated { HandoffManager.shared.microphoneTaken(); Takeover.shared.userSpoke() }
        cut(.newPress)
        let screen = ScreenGrabber.screenUnderCursor()
        listeningScreen = screen
        overlay.resetTarget()
        overlay.model.transcript = ""
        overlay.model.caption = ""
        overlay.model.isError = false
        overlay.show()
        overlay.model.phase = .listening
        do {
            try listener.start(terms: CorrectionLearner.terms)
            isListening = true
            autoGate = auto ? ContinuousListening.Gate() : nil
            let identifier = interactionIdentifier
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxListeningSeconds) { [weak self] in
                guard let self, self.isListening, identifier == self.interactionIdentifier else { return }
                Log.write("écoute arrêtée après \(Int(Self.maxListeningSeconds)) s (relâchement jamais reçu)")
                self.pressEnded()
            }
        } catch {
            Log.write("écoute impossible : \(error)")
            showError("Micro ou reconnaissance vocale indisponible. Vérifie les permissions.")
        }
    }

    func pressEnded() {
        guard isListening else { return }
        isListening = false
        let wasAuto = autoGate != nil
        autoGate = nil
        overlay.model.audioLevel = 0
        overlay.model.phase = .thinking
        isTranscribing = true
        let identifier = interactionIdentifier
        Task { @MainActor in
            let transcript = await listener.stopAndGetTranscript()
            guard identifier == self.interactionIdentifier else { return }
            self.isTranscribing = false
            Log.write("transcription : « \(transcript) »")
            guard transcript.count > 1 else {
                if wasAuto { self.overlay.hide(); return } // écoute continue : du bruit sans mots, Zo se tait
                self.showError("Je n'ai rien entendu. Garde les touches enfoncées pendant que tu parles.")
                return
            }
            self.spokenQuestion = true
            self.ask(transcript)
        }
    }

    // MARK: Question → réponse

    /// Point d'entrée commun (voix ou question écrite pour les tests).
    /// heyzo://demo?file=…&out=… : rejoue un appel enregistré de l'outil carte, sans modèle ni clé (voix du Mac si besoin),
    /// puis écrit l'image du dessin dans out. Sert à tester tracé, placement et synchro quand l'API n'est pas joignable.
    /// screenJPEG : l'écran d'origine d'un dessin gardé (sinon capture de l'écran actuel). keep : le dessin reste comme une vraie réponse.
    func demo(file: URL, out: URL?, screenJPEG: URL? = nil, keep: Bool = false) {
        guard let data = try? Data(contentsOf: file), let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            Log.write("démo : fichier illisible")
            return
        }
        let saved = screenJPEG.flatMap { try? Data(contentsOf: $0) }
        let savedSize = saved.flatMap { NSBitmapImageRep(data: $0) }.map { ($0.pixelsWide, $0.pixelsHigh) }
        responseTask?.cancel()
        voice.stop()
        MainActor.assumeIsolated { Figure3D.shared.close(); Card.shared.close() }
        interactionIdentifier += 1
        let identifier = interactionIdentifier
        overlay.show()
        responseTask = Task { @MainActor in
            let primary = ScreenGrabber.screenUnderCursor()
            var snapshots: [ScreenSnapshot]
            // shortcut: les marques screen.* d'un dessin gardé se posent là où elles étaient, même si l'écran a changé depuis ;
            // à remplacer par une lecture dans une fenêtre (comme HeyClicky) si ça gêne.
            if let saved, let (width, height) = savedSize {
                snapshots = [ScreenSnapshot(jpegData: saved, pixelWidth: width, pixelHeight: height, screen: primary)]
            } else { do { snapshots = try await ScreenGrabber.captureAll(primary: primary) } catch {
                // La démo n'a pas besoin de voir l'écran : une image neutre de la même taille suffit pour placer et tracer.
                Log.write("démo : capture impossible (\(error)), image neutre à la place")
                let width = ScreenGrabber.maximumDimension, height = Int(CGFloat(width) * primary.frame.height / primary.frame.width)
                let blank = NSImage(size: CGSize(width: width, height: height), flipped: false) { rect in NSColor(white: 0.9, alpha: 1).setFill(); rect.fill(); return true }
                guard let tiff = blank.tiffRepresentation, let jpeg = NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:]) else { return }
                snapshots = [ScreenSnapshot(jpegData: jpeg, pixelWidth: width, pixelHeight: height, screen: primary)]
            } }
            TextFinder.prepare(snapshots)
            let parser = ResponseStreamParser()
            parser.onSentence = { [weak self] sentence, marks in
                guard let self, identifier == self.interactionIdentifier, !sentence.isEmpty else { return }
                self.voice.speak(sentence, onStart: { [weak self] in
                    guard let self, identifier == self.interactionIdentifier else { return }
                    self.overlay.say(sentence)
                    let seconds = self.voice.startingSeconds ?? Self.speechSeconds(sentence)
                    for case .cardBeat(let beat) in marks { Card.shared.reveal(beat, seconds: seconds) }
                })
            }
            let outcome = await Card.shared.show(input: input, snapshots: snapshots, id: "démo \(identifier)", onText: { parser.feed($0) })
            parser.finish()
            self.voice.flush()
            Log.write("démo : \(outcome.text)")
            while self.voice.isSpeaking { try? await Task.sleep(nanoseconds: 300_000_000) }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let out, identifier == self.interactionIdentifier { Log.write("démo : image \(Card.shared.render(to: out) ? "écrite" : "impossible")") }
            if !keep, identifier == self.interactionIdentifier { Card.shared.letMarksGo(after: 3) } // une démo ne laisse rien à l'écran
        }
    }

    /// Rejoue un dessin gardé (menu Dessins gardés, ou heyzo://rejouer?dossier=…) : son programme sur son écran d'origine, phrases redites.
    func replay(_ folder: URL) {
        Log.write("dessin gardé rejoué : \(folder.lastPathComponent)")
        MainActor.assumeIsolated { Card.shared.keptFolder = folder }
        demo(file: folder.appendingPathComponent("carte.json"), out: nil, screenJPEG: folder.appendingPathComponent("ecran.jpg"), keep: true)
    }

    /// guideNote : étape d'un guide (droit au modèle lourd avec cette note). driveNote : tour de conduite ou refus de prise de main.
    func ask(_ question: String, guideNote: String? = nil, driveNote: String? = nil) {
        if guideNote == nil, driveNote == nil, MainActor.assumeIsolated({ Guide.shared.isActive }) {
            let words = question.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            let isContinue = ["continue", "c'est fait", "c est fait", "suivant", "c'est bon", "ok", "vas-y", "fait"].contains { words.contains($0) } && words.count < 30
            if isContinue, MainActor.assumeIsolated({ !Guide.shared.isWatching }) {
                Log.write("guide : « \(question) » → étape suivante")
                MainActor.assumeIsolated { Guide.shared.continued() }
                return
            }
            MainActor.assumeIsolated { Guide.shared.end(nil, quiet: true) } // autre question : le guide s'efface
        }
        if guideNote != nil { MainActor.assumeIsolated { Guide.shared.stepStarting() } }
        guard AppState.shared.secretsLoaded else {
            showError("Je démarre. Si macOS te demande l'accès au trousseau, clique sur Toujours autoriser.")
            return
        }
        guard let brain else {
            showError("Aucun cerveau : ni clé API, ni Claude Code trouvé.")
            return
        }
        if !streamFinished || voice.isSpeaking {
            cut(.typedQuestion)
            overlay.resetTarget()
        }
        if driveNote == nil { MainActor.assumeIsolated { InkBoard.shared.clear("nouvelle question", sound: false) } }
        let screen = listeningScreen ?? ScreenGrabber.screenUnderCursor()
        overlay.show()
        overlay.model.caption = ""
        overlay.model.isError = false
        overlay.model.transcript = question
        overlay.model.phase = .thinking
        interactionIdentifier += 1
        let identifier = interactionIdentifier
        let takeoverTurn = MainActor.assumeIsolated { Takeover.shared.turnBegan(byUser: guideNote == nil && driveNote == nil) }
        streamFinished = false
        currentQuestion = question
        heard = []
        turnOpen = true
        spokenTurnIndex = nil

        installEscapeMonitor()
        let fromChat = AppState.shared.askedFromChat
        AppState.shared.askedFromChat = false
        WebSources.shared.begin()
        Spend.shared.begin()
        var record = InteractionRecord(date: Date(), question: question, answer: "", brainName: brain.displayName)
        AppState.shared.isBusy = true
        // Une lecture par question : Zo ne parle pas dans le vide. L'avis reste écrit (le dire ne servirait à rien).
        let silence = SystemOutput.current()
        overlay.model.silence = silence
        overlay.model.silenceAnswerCopied = false
        if let silence { Log.write("son du Mac : \(silence == .muted ? "en sourdine" : "volume à zéro"), avis affiché") }

        lastProgress = Date()
        armResponseWatchdog(identifier: identifier, question: question, brainName: brain.displayName)

        responseTask = Task { @MainActor in
            let startTime = Date()
            var turnOK = true
            // gardé : une réponse coupée qui finit après le début de la suivante ne doit pas remettre l'encoche au repos
            defer {
                Takeover.shared.turnEnded(takeoverTurn, ok: turnOK) // fin du tour sans terminer_pilotage : la main revient
                if identifier == self.interactionIdentifier { AppState.shared.isBusy = false; AppState.shared.activity = nil }
            }
            do {
                let snapshots = try await ScreenGrabber.captureAll(primary: screen)
                TextFinder.prepare(snapshots) // lu pendant que le modèle réfléchit, pour recaler les marques sur le vrai texte
                record.captureSeconds = Date().timeIntervalSince(startTime)
                if Captures.enabled, let first = snapshots.first { record.capture = Captures.save(first.jpegData, for: record.id) }
                Log.write("capture \(snapshots.map { "écran \($0.number) \($0.pixelWidth)x\($0.pixelHeight) \($0.jpegData.count / 1024) Ko" }.joined(separator: ", ")) en \(Self.elapsed(since: startTime))")

                let parser = ResponseStreamParser()
                parser.onHeadMarks = { [weak self] marks in
                    guard let self, identifier == self.interactionIdentifier else { return }
                    Log.write("balise reçue en \(Self.elapsed(since: startTime)) : \(marks.isEmpty ? "aucune" : "\(marks.count) dessin(s)")")
                    if case .draw(let annotation)? = marks.first { record.pointedLabel = annotation.label }
                    record.markSeconds = Date().timeIntervalSince(startTime)
                    self.overlay.play(marks, snapshots: snapshots, over: 0)
                }
                parser.onSentence = { [weak self] sentence, marks in
                    guard let self, identifier == self.interactionIdentifier else { return }
                    guard !sentence.isEmpty else { self.overlay.play(marks, snapshots: snapshots, over: 0); return }
                    // Bulle et dessins partent quand la voix commence cette phrase ; les dessins s'étalent sur sa durée.
                    let onStart = { [weak self] in
                        guard let self, identifier == self.interactionIdentifier else { return }
                        self.heard.append(sentence)
                        self.overlay.say(sentence)
                        let seconds = self.voice.startingSeconds ?? Self.speechSeconds(sentence)
                        for case .cardBeat(let beat) in marks { Card.shared.reveal(beat, seconds: seconds) }
                        self.overlay.play(marks.filter { if case .cardBeat = $0 { false } else { true } },
                                          snapshots: snapshots, over: seconds)
                    }
                    if self.overlay.model.phase != .speaking {
                        record.firstSpeechSeconds = Date().timeIntervalSince(startTime)
                        Log.write("première phrase en \(Self.elapsed(since: startTime))")
                        self.overlay.model.phase = .speaking
                    }
                    self.overlay.model.caption = parser.spokenText
                    self.voice.speak(sentence, onStart: onStart)
                }

                let onText: (String) -> Void = { chunk in DispatchQueue.main.async { parser.feed(chunk) } }
                let onTool: (String) -> Void = { [weak self] activity in
                    DispatchQueue.main.async {
                        guard let self, identifier == self.interactionIdentifier else { return }
                        self.lastProgress = Date()
                        guard !activity.isEmpty else { return } // simple signe de vie du flux
                        // Un outil part : le texte d'avant est complet. Sans ça, sa dernière phrase attend le texte suivant,
                        // et « ne touche pas la souris » se disait après la conduite. En conduite, la voix part tout de suite.
                        parser.finish()
                        if Takeover.shared.isDriving { self.voice.flush() }
                        if record.toolsUsed.last != activity { record.toolsUsed.append(activity) }
                        self.overlay.model.phase = .thinking
                        self.overlay.model.caption = activity
                        AppState.shared.activity = activity
                    }
                }
                let recent = (summary.map { [Compaction.turn($0)] } ?? []) + Array(history.suffix(3))
                // Étape de guide ou tour de conduite : droit au grand cerveau, sans premier étage ni phrase d'attente.
                // Conduire le Mac demande l'outil computer d'Anthropic : un cerveau OpenRouter passe la main à Claude.
                let driving = driveNote != nil && driveNote != Takeover.declineNote
                var heavy = (brain as? FrontBrain)?.heavy ?? brain as? HeavyBrain
                if driving, !(heavy is AnthropicAPIBrain), let driver = BrainFactory.driver { heavy = driver }
                if let note = guideNote ?? driveNote, let target = heavy {
                    if driving, !(target is AnthropicAPIBrain) { Log.write("pilotage : pas de clé Anthropic, le cerveau répond sans conduire") }
                    target.effortOverride = driving ? "medium" : "low" // un guide montre le prochain clic ; une conduite enchaîne plusieurs actions
                    defer { target.effortOverride = nil }
                    try await target.respond(snapshots: snapshots, question: question, history: recent, note: note, document: nil, onText: onText, onTool: onTool)
                } else {
                    try await brain.respond(snapshots: snapshots, question: question, history: recent, onText: onText, onTool: onTool)
                }
                guard identifier == self.interactionIdentifier else { return } // avant flush : ne pas vider la file de la question suivante
                parser.finish()
                self.voice.flush()
                Log.write("réponse complète en \(Self.elapsed(since: startTime)) : « \(parser.spokenText) »")
                if let totals = Spend.shared.finish() {
                    record.cost = totals.dollars
                    record.tokensIn = totals.input
                    record.tokensOut = totals.output
                    record.cacheRead = totals.cacheRead
                    record.cacheWrite = totals.cacheWrite
                }
                self.history.append(ConversationTurn(userText: question, assistantText: parser.spokenText))
                self.compactIfNeeded()
                self.turnOpen = false
                self.spokenTurnIndex = self.history.count - 1
                record.answer = parser.spokenText
                let sources = WebSources.shared.list
                if !sources.isEmpty {
                    record.sources = sources.map(\.host)
                    if !fromChat { SourcesPlate.shared.show(sources, under: Card.shared.panelFrame, on: Card.shared.screen ?? screen) }
                }
                self.lastSpoken = parser.spokenText
                if silence != nil, !parser.spokenText.isEmpty { self.copyUnheardAnswer(parser.spokenText, identifier: identifier) }
                record.totalSeconds = Date().timeIntervalSince(startTime)
                AppState.shared.history.insert(record, at: 0)
                self.streamFinished = true
                self.armSpeechWatchdog(for: parser.spokenText)
                if !self.voice.isSpeaking { self.speechQueueDrained() }
            } catch let error where Self.isCancellation(error) {
                turnOK = false
                Log.write("réponse annulée") // cut() a déjà fermé le compte de cette question
            } catch {
                turnOK = false
                Log.write("erreur cerveau : \(error)")
                guard identifier == self.interactionIdentifier else { return }
                if silence != nil { self.clearSilence(after: 12, identifier: identifier) }
                Spend.shared.finish()
                self.turnOpen = false
                self.streamFinished = true
                let message = Self.humanMessage(for: error)
                record.answer = message
                record.failed = true
                AppState.shared.history.insert(record, at: 0)
                self.showError(message)
            }
        }
    }

    /// Abandonne si rien ne bouge pendant `maxResponseSeconds` (45 s en conduite) ; chaque outil ou action relance le compte.
    private func armResponseWatchdog(identifier: Int, question: String, brainName: String) {
        let deadline = lastProgress.addingTimeInterval(responseLimit)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, deadline.timeIntervalSinceNow)) { [weak self] in
            guard let self, identifier == self.interactionIdentifier, !self.streamFinished else { return }
            if Date().timeIntervalSince(self.lastProgress) < self.responseLimit {
                self.armResponseWatchdog(identifier: identifier, question: question, brainName: brainName)
                return
            }
            Log.write("réponse abandonnée après \(Int(self.responseLimit)) s sans signe de vie")
            if self.turnOpen { Spend.shared.finish() }
            self.turnOpen = false // l'échec ci-dessous remplace le tour coupé
            self.cut(.watchdog)
            AppState.shared.history.insert(InteractionRecord(date: Date(), question: question,
                answer: "Pas de réponse en \(Int(Self.maxResponseSeconds)) s.", brainName: brainName, failed: true), at: 0)
            self.showError("Je n'ai pas eu de réponse à temps. Réessaie, ou vérifie ta connexion.")
        }
    }

    /// Filet de sécurité : si la synthèse ne signale jamais la fin, on coupe après une durée raisonnable.
    private func armSpeechWatchdog(for text: String) {
        let identifier = interactionIdentifier
        let words = Double(text.split(separator: " ").count)
        DispatchQueue.main.asyncAfter(deadline: .now() + words * 0.6 + 6) { [weak self] in
            guard let self, identifier == self.interactionIdentifier, self.voice.isSpeaking, !self.isListening else { return }
            Log.write("voix bloquée, coupée par le délai maximum")
            self.cut(.watchdog)
            self.overlay.hide()
        }
    }

    private func speechQueueDrained() {
        if streamFinished { spokenTurnIndex = nil } // tout a été dit : plus rien à raccourcir
        guard streamFinished, !isListening else { return }
        let identifier = interactionIdentifier
        let busy = MainActor.assumeIsolated { HandoffManager.shared.isActive || Takeover.shared.isDriving || Guide.shared.isActive }
        let follow = ContinuousListening.shouldFollow(enabled: ContinuousListening.enabled, headset: SystemOutput.outputIsHeadset(),
                                                      spokenQuestion: spokenQuestion, busy: busy)
        spokenQuestion = false
        if follow {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, identifier == self.interactionIdentifier, !self.voice.isSpeaking, !self.isListening, self.streamFinished else { return }
                Log.write("écoute continue : Zo réécoute (casque)")
                self.pressBegan(auto: true)
            }
        }
        // On laisse l'annotation visible un moment après la fin de la voix.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, identifier == self.interactionIdentifier, !self.voice.isSpeaking, !self.isListening else { return }
            self.overlay.hide()
            MainActor.assumeIsolated {
                Guide.shared.stepSpoken(self.lastSpoken)
            }
        }
    }

    /// Écoute continue : le silence ferme la phrase, personne en 6 s et Zo range tout sans rien dire.
    private func autoLevel(_ level: Float) {
        guard isListening, var gate = autoGate else { return }
        switch gate.feed(level, at: Date()) {
        case .listening: autoGate = gate
        case .finished: pressEnded()
        case .nobody: cut(.nobody); overlay.hide()
        }
    }

    /// Le tour tel qu'entendu : les phrases commencées puis « (coupé) ». Nil si rien n'avait commencé ni ne tournait.
    static func truncatedTurn(question: String, heard: [String], stillRunning: Bool) -> ConversationTurn? {
        guard !question.isEmpty, !heard.isEmpty || stillRunning else { return nil }
        let said = heard.isEmpty ? "(coupé avant que je parle)" : heard.joined(separator: " ") + " (coupé)"
        return ConversationTurn(userText: question, assistantText: said)
    }

    /// La seule façon de faire taire Zo (appui, Échap, Arrêter, question écrite), toujours dans le même ordre.
    /// Le dessin n'est pas touché ici : chaque appelant décide (le dessin reste à Échap, comme HeyClicky).
    func cut(_ reason: CutReason) {
        let started = Date()
        let wasSpeaking = voice.isSpeaking
        if turnOpen, let turn = Self.truncatedTurn(question: currentQuestion, heard: heard, stillRunning: !streamFinished) {
            history.append(turn)
            AppState.shared.history.insert(InteractionRecord(date: Date(), question: currentQuestion, answer: turn.assistantText,
                                                             brainName: brain?.displayName ?? "—", interrupted: true), at: 0)
            Spend.shared.finish()
        } else if wasSpeaking, let index = spokenTurnIndex, index < history.count,
                  let turn = Self.truncatedTurn(question: currentQuestion, heard: heard, stillRunning: true) {
            history[index] = turn // réponse finie mais pas toute dite (ou pas encore commencée à voix haute)
        }
        let wasActive = turnOpen || wasSpeaking || isListening || isTranscribing
        turnOpen = false
        isTranscribing = false
        spokenQuestion = false
        autoGate = nil
        overlay.model.silence = nil
        spokenTurnIndex = nil
        interactionIdentifier += 1
        responseTask?.cancel()
        responseTask = nil
        voice.stop()
        listener.cancel() // aussi pendant l'attente de la transcription finale d'un relâché
        isListening = false
        streamFinished = true
        AppState.shared.isBusy = false
        AppState.shared.activity = nil
        if wasActive {
            Log.write("coupure (\(reason.rawValue)) en \(Int(Date().timeIntervalSince(started) * 1000)) ms, dit : « \(heard.joined(separator: " ")) »")
        }
    }

    /// Réponse que personne n'a pu entendre : copiée (comme HeyClicky), avis retiré au bout de 12 s.
    /// shortcut: pas de pause du compte à rebours au survol de l'encoche (HeyClicky en a une).
    private func copyUnheardAnswer(_ text: String, identifier: Int) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        overlay.model.silenceAnswerCopied = true
        Log.write("réponse copiée dans le presse-papiers (Mac inaudible)")
        clearSilence(after: 12, identifier: identifier)
    }

    private func clearSilence(after seconds: Double, identifier: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, identifier == self.interactionIdentifier else { return }
            self.overlay.model.silence = nil
        }
    }

    /// Bouton Arrêter, heyzo://stop : tout part, dessin compris.
    func stop() {
        cut(.stopButton)
        overlay.hide()
        MainActor.assumeIsolated { Takeover.shared.abandon() }
        MainActor.assumeIsolated { Guide.shared.end(nil, quiet: true); InkBoard.shared.clear("arrêt", sound: false) }
        Log.write("arrêt demandé")
    }

    // MARK: Prise de main

    /// Après un oui (carte ou voix) : le tour de conduite part quand le tour en cours a fini (5 s au plus).
    /// Abandonné si une autre question a commencé entre-temps ou si l'utilisateur parle encore au bout des 5 s.
    private func afterCurrentTurn(waited: Double = 0, since: Int? = nil, _ work: @escaping () -> Void) {
        let since = since ?? interactionIdentifier
        guard interactionIdentifier == since else { Log.write("prise de main : suite abandonnée, une autre question a commencé"); return }
        guard (!streamFinished || isListening || isTranscribing) && waited < 5 else {
            guard !isListening, !isTranscribing else { Log.write("prise de main : suite abandonnée, il parle"); return }
            work(); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.afterCurrentTurn(waited: waited + 0.1, since: since, work) }
    }

    private func beginDrive(_ offer: Takeover.Offer) {
        // La main a pu revenir pendant l'attente (Échap, micro, filet de 15 s) : pas de tour « tu conduis » sans accord.
        guard MainActor.assumeIsolated({ Takeover.shared.awaitsDriveTurn(offer) }) else { Log.write("prise de main : tour de conduite annulé, la main est revenue"); return }
        switch offer.origin {
        case .voice: ask("(prise de main : \(offer.goal))", driveNote: Takeover.yesMessage(goal: offer.goal, job: nil))
        case .job(_, let label): ask("(prise de main pour « \(label) »)", driveNote: Takeover.yesMessage(goal: offer.goal, job: label))
        }
    }

    /// Échap : « À toi. ». Fin normale : la suite demandée part en tâche de fond avec ce que la conduite a produit.
    private func driveEnded(_ drive: Takeover.Drive, end: Takeover.End, summary: String) {
        if end == .escape { notify("À toi.", record: false) }
        guard end == .finished, drive.offer.origin == .voice, let then = drive.offer.then else { return }
        let task = then + (summary.isEmpty ? "" : "\n\nContexte : pendant la prise de main, Zo a fait : \(summary)")
        let line = MainActor.assumeIsolated { Jobs.shared.start(task, label: Takeover.label(for: then)) }
        notify(line)
    }

    /// Une phrase de l'app, dite quand Zo est libre (2 min d'attente au plus).
    private func notify(_ line: String, record: Bool = true, waited: Double = 0) {
        guard !isBusy || waited > 120 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.notify(line, record: record, waited: waited + 0.5) }
            return
        }
        if record { history.append(ConversationTurn(userText: "(app)", assistantText: line)) }
        overlay.show()
        overlay.model.isError = false
        overlay.model.phase = .speaking
        streamFinished = true
        voice.speak(line, onStart: { [weak self] in self?.overlay.say(line) })
        voice.flush()
        armSpeechWatchdog(for: line)
    }

    /// Une tâche de fond a fini ou pose une question : Zo le dit quand il est libre, et montre la carte de résultat.
    func announce(_ job: JobState, waited: Double = 0) {
        guard !isBusy || waited > 120 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.announce(job, waited: waited + 2) }
            return
        }
        let line: String
        switch job.status {
        case .waiting: line = "Ta tâche « \(job.label) » a une question : \(job.question ?? "")"
        case .done: line = job.summary ?? "Ta tâche « \(job.label) » est terminée."
        default: line = job.summary ?? "La tâche « \(job.label) » n'a pas abouti."
        }
        history.append(ConversationTurn(userText: "(tâche de fond « \(job.label) »)", assistantText: line))
        overlay.show()
        overlay.model.isError = false
        overlay.model.phase = .speaking
        streamFinished = true
        voice.speak(line, onStart: { [weak self] in self?.overlay.say(line) })
        voice.flush()
        armSpeechWatchdog(for: line)
        guard job.status == .done else { return }
        Task { @MainActor in
            guard let snapshots = try? await ScreenGrabber.captureAll(primary: ScreenGrabber.screenUnderCursor()) else { return }
            let program = Jobs.cardProgram(job)
            _ = await Card.shared.show(input: ["code": program.code, "title": "tâche", "heading": job.title ?? job.label,
                                               "w": 440, "h": program.height],
                                       snapshots: snapshots, id: "tâche \(job.id)", onText: { _ in })
            Card.shared.reveal(Int.max, seconds: 0.6)
        }
    }

    /// Passé le seuil, Haiku résume les échanges anciens en tâche de fond ; la question suivante part avec le résumé.
    private func compactIfNeeded() {
        guard !compacting, let parts = Compaction.split(Array(history.dropFirst(summarized))) else { return }
        compacting = true
        let covered = history.count - parts.kept.count, current = conversation
        Task { @MainActor in
            defer { self.compacting = false }
            guard let text = await Compaction.summarize(parts.old, previous: self.summary), current == self.conversation else { return }
            self.summary = text
            self.summarized = covered
        }
    }

    func resetConversation() {
        summary = nil
        summarized = 0
        conversation += 1
        history.removeAll()
    }

    private func showError(_ message: String) {
        spokenQuestion = false
        Log.write("message d'erreur dit : « \(message) »")
        overlay.model.caption = message
        overlay.model.isError = true
        overlay.model.phase = .speaking
        voice.speak(message, onStart: { [weak self] in self?.overlay.say(message) })
        voice.flush()
        streamFinished = true
        armSpeechWatchdog(for: message)
    }

    private static func humanMessage(for error: Error) -> String {
        if let brainError = error as? BrainError, case .http(let code, let body) = brainError {
            // 402 : OpenRouter sans crédits ; « credit balance » : Anthropic sans crédits.
            if code == 402 || body.contains("credit balance") { return "Plus de crédits sur le compte du cerveau." }
            switch code {
            case 401: return "Ta clé est refusée. Vérifie-la dans les réglages."
            case 429: return "Trop de demandes d'un coup, attends quelques secondes."
            case 529, 503, 502: return "Le cerveau est surchargé, réessaie dans un instant."
            default: return "Le cerveau a répondu une erreur \(code)."
            }
        }
        if let urlError = error as? URLError {
            return urlError.code == .timedOut ? "Le cerveau met trop de temps à répondre. Réessaie." : "Pas de connexion internet, je ne peux pas réfléchir."
        }
        if (error as NSError).domain.contains("SCStream") || "\(error)".contains("TCC") {
            return "Je n'ai pas accès à l'écran. Autorise Hey Zo dans Enregistrement de l'écran."
        }
        return "Oups, je n'ai pas réussi à répondre."
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Durée parlée estimée d'une phrase (environ 2,8 mots par seconde à notre débit).
    static func speechSeconds(_ sentence: String) -> Double {
        Double(sentence.split(separator: " ").count) / 2.8
    }

    private static func elapsed(since date: Date) -> String {
        String(format: "%.2f s", Date().timeIntervalSince(date))
    }
}
