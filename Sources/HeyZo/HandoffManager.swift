import AppKit

/// Chef d'orchestre de l'envoi de zone : gestes, attache, sélection, file, commentaire écrit ou dit, livraison.
/// Une seule chose à la fois (state) ; Échap annule la sélection ou le commentaire, jamais une livraison en cours.
@MainActor
final class HandoffManager {
    static let shared = HandoffManager()
    /// shortcut: 8 zones au plus en attente (la limite de HeyClicky n'a pas été trouvée dans son binaire).
    nonisolated static let maximumQueue = 8

    enum State { case idle, selecting, voice, delivering }
    private(set) var state = State.idle
    var isActive: Bool { state != .idle }
    /// Fait taire Zo avant d'écouter un commentaire (branché par Companion).
    var silenceZo: () -> Void = {}

    private var attached: HandoffTarget?
    private var queue: [Data] = []
    private var machine = HandoffGestureMachine()
    private var monitors: [Any] = []
    private var flagMonitors: [Any] = []
    /// Arrêt de l'écoute en cours (1,2 s au plus) : un second clic ou le délai de 30 s n'en relancent pas un autre.
    private var stopping = false
    private let pill = HandoffPill()
    private var selection: HandoffSelection?
    private var capture: Task<Data, Error>?
    private let listener = SpeechListener()
    /// Change à chaque ouverture et annulation : une écoute ou une capture d'avant ne déclenche rien.
    private var session = 0

    func install() {
        guard monitors.isEmpty else { return }
        HandoffFiles.purgeOld()
        pill.model.onDetach = { [weak self] in self?.detach() }
        listener.onPartialTranscript = { [weak self] text in self?.selection?.model.heard = text }
        installFlagMonitors()
        // Global seulement : un Option + clic sur une fenêtre de Zo n'attache rien. Le clic passe toujours à l'app.
        if let mouse = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] event in
            guard !Self.isOurs(event), Shortcuts.zone else { return }
            let point = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self, case .attach(let at)? = self.machine.leftMouseDown(event.modifierFlags, at: point) else { return }
                self.attach(at: at)
            }
        }) { monitors.append(mouse) }
        Log.write("envoi de zone : Option + clic pour attacher, Shift + Option pour capturer")
    }

    /// Guet des modificateurs. Reposé à chaque attache : un guet global posé avant l'accord Accessibilité reste sourd.
    private func installFlagMonitors() {
        flagMonitors.forEach(NSEvent.removeMonitor)
        flagMonitors = []
        let flags: (NSEvent) -> Void = { [weak self] event in
            guard !Self.isOurs(event), Shortcuts.zone else { return }
            let keys = CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
            let scrolls = CGEventSource.counterForEventType(.combinedSessionState, eventType: .scrollWheel)
            MainActor.assumeIsolated {
                guard let self, self.machine.flagsChanged(event.modifierFlags, now: event.timestamp, keys: keys, scrolls: scrolls) == .shiftOptionTap else { return }
                self.shiftOptionTap()
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { flagMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { flagMonitors.append(local) }
    }

    nonisolated static func isOurs(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == MacControl.eventTag
    }

    // MARK: Échap et micro

    /// Couche 1 d'Échap : vrai si l'envoi de zone a pris la touche.
    func escape() -> Bool {
        switch state {
        case .idle: return false
        case .delivering: return true // moins d'une seconde : on la laisse finir
        case .selecting, .voice: cancel(); return true
        }
    }

    /// L'utilisateur parle à Zo (raccourci maintenu) : deux écoutes ne tournent jamais en même temps.
    func microphoneTaken() { if state == .voice { cancel() } }

    func cancel() {
        guard state == .selecting || state == .voice else { return }
        session += 1
        if state == .voice { listener.cancel() }
        capture?.cancel()
        capture = nil
        selection?.close()
        selection = nil
        state = .idle
        Log.write("envoi de zone : sélection annulée")
    }

    // MARK: Attache

    private func attach(at point: CGPoint) {
        guard state == .idle, takeoverIdle() else { return }
        switch HandoffTarget.attach(at: point) {
        case .success(let target):
            attached = target
            installFlagMonitors()
            pill.show(target, queued: queue.count)
            Log.write("envoi de zone : attaché app=\(target.app) bundle=\(target.bundle) pid=\(target.pid) champ=\(target.element != nil)")
        case .failure(.notAttached):
            break // bureau, barre des menus : rien sous le clic
        case .failure(let failure):
            Log.write("envoi de zone : attache refusée (\(failure))")
            pill.flash(failure.message(app: ""))
        }
    }

    private func detach() {
        attached = nil
        pill.hide()
        Log.write("envoi de zone : détaché")
    }

    /// Pas de zone pendant une carte d'accord ou une conduite : l'overlay de sélection cacherait la carte, les clics iraient à Zo.
    private func takeoverIdle() -> Bool {
        guard Takeover.shared.isIdle else { Log.write("envoi de zone : pas pendant une prise de main"); return false }
        return true
    }

    // MARK: Sélection

    private func shiftOptionTap() {
        guard state == .idle, takeoverIdle() else { return }
        guard let target = attached else { pill.flash(HandoffFailure.notAttached.message(app: "")); return }
        guard target.isRunning else {
            detach()
            pill.flash(HandoffFailure.appGone.message(app: target.app))
            return
        }
        session += 1
        state = .selecting
        let selection = HandoffSelection()
        selection.onFrozen = { [weak self] screen, rect in
            self?.capture?.cancel()
            self?.capture = Task { try await ScreenGrabber.captureRegionPNG(screen: screen, localRect: rect) }
        }
        selection.onCancel = { [weak self] in self?.cancel() }
        selection.model.onCancel = { [weak self] in self?.cancel() }
        selection.model.onAction = { [weak self] action in self?.chose(action) }
        selection.model.onSubmit = { [weak self, weak selection] in
            self?.send(comment: selection?.model.comment ?? "", source: "texte")
        }
        selection.model.onStopVoice = { [weak self] in self?.stopVoice() }
        self.selection = selection
        selection.open()
        Log.write("envoi de zone : sélection ouverte (cible \(target.app))")
    }

    private func chose(_ action: HandoffAction) {
        guard state == .selecting, capture != nil else { return }
        switch action {
        case .writeComment: selection?.model.stage = .text
        case .speakComment: startVoice()
        case .queue: enqueue()
        }
    }

    private func enqueue() {
        guard queue.count < Self.maximumQueue else { pill.flash(HandoffFailure.queueFull.message(app: "")); return }
        guard let capture else { return }
        self.capture = nil
        selection?.close()
        selection = nil
        state = .idle
        Task {
            do {
                queue.append(try await capture.value)
                Log.write("envoi de zone : zone mise en file (\(queue.count))")
                if let attached { pill.show(attached, queued: queue.count) }
                pill.flash(HandoffText.queued(queue.count))
            } catch {
                pill.flash(HandoffFailure.capture(Self.describe(error)).message(app: ""))
            }
        }
    }

    // MARK: Commentaire dit

    private func startVoice() {
        silenceZo()
        do { try listener.start(terms: CorrectionLearner.terms) } catch {
            Log.write("envoi de zone : écoute impossible (\(error))")
            pill.flash(HandoffFailure.microphone.message(app: ""))
            return
        }
        state = .voice
        selection?.model.heard = ""
        selection?.model.stage = .voice
        let current = session
        DispatchQueue.main.asyncAfter(deadline: .now() + Companion.maxListeningSeconds) { [weak self] in
            guard let self, self.session == current, self.state == .voice else { return }
            self.stopVoice()
        }
    }

    private func stopVoice() {
        guard state == .voice, !stopping else { return }
        stopping = true
        let current = session
        Task {
            let text = await listener.stopAndGetTranscript()
            stopping = false
            guard session == current, state == .voice else { return } // annulée pendant l'attente
            send(comment: text, source: text.isEmpty ? "vide" : "voix")
        }
    }

    // MARK: Livraison

    private func send(comment: String, source: String) {
        guard state == .selecting || state == .voice, let target = attached, let capture else { return }
        state = .delivering
        selection?.close()
        selection = nil
        self.capture = nil
        let started = Date()
        Task {
            defer { state = .idle }
            var current: Data?
            do {
                current = try await capture.value
                let queued = queue.count
                let images = queue + [current!]
                let submitted = try await HandoffDelivery.deliver(target, pngs: images, comment: comment)
                queue.removeFirst(min(queued, queue.count)) // une zone mise en file pendant l'envoi reste
                Log.write("envoi de zone : livré à \(target.app) en \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(images.count) image(s), commentaire \(source), Retour \(submitted ? "envoyé" : "raté")")
                if let attached { pill.show(attached, queued: queue.count) }
                pill.flash("Collé dans \(target.app).")
            } catch {
                // La zone qu'on vient de tirer n'est pas perdue : elle rejoint la file pour le prochain envoi.
                if let current, queue.count < Self.maximumQueue { queue.append(current) }
                let failure = error as? HandoffFailure ?? .capture(Self.describe(error))
                Log.write("envoi de zone : échec (\(failure)), \(queue.count) zone(s) gardée(s) en file")
                if let attached { pill.show(attached, queued: queue.count) }
                pill.flash(failure.message(app: target.app))
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        if case ScreenGrabber.GrabError.noDisplay = error { return "aucun écran trouvé" }
        if "\(error)".contains("TCC") || (error as NSError).domain.contains("SCStream") { return "autorise Hey Zo dans Enregistrement de l'écran" }
        return (error as NSError).localizedDescription
    }
}
