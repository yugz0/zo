import AppKit

/// Mode guidé, le mécanisme de HeyClicky : une seule cible par étape (screen.target, recalée sur le vrai contrôle),
/// Zo attend ton clic dessus, laisse l'écran se poser, refait une capture et donne l'étape suivante.
/// Un clic à côté arrête le guide sans insister (noté dans l'historique). Échap, 60 s sans rien ou 8 étapes : fin.
@MainActor final class Guide {
    struct Target { let rect: CGRect; let label: String; let hover: Bool } // bureau, points, haut gauche

    static let shared = Guide()
    /// Cible posée par la dernière étape (ScreenInk, pièce s.target).
    static var target: Target?

    static let maxRounds = 8
    nonisolated static let tolerance: CGFloat = 12
    static let grace = 0.4
    static let idleLimit = 60.0

    /// Étape suivante à demander au modèle lourd (Companion.ask avec la note du guide).
    var onStep: ((String) -> Void)?
    /// Fin du guide, avec la raison à garder dans l'historique (nil = fin normale).
    var onEnd: ((String?) -> Void)?

    private(set) var goal: String?
    private var done: [String] = []
    private var lastLine = ""
    private var round = 0
    private var clickMonitor: Any?
    private var moveMonitor: Any?
    private var hoverSince: Date?
    private var idle: DispatchWorkItem?
    private var session = 0

    var isActive: Bool { goal != nil }
    /// Le guide attend ton clic (et pas un mot comme « continue »).
    var isWatching: Bool { clickMonitor != nil }

    /// Démarre un guide ; renvoie la note de la première étape.
    func begin(_ goal: String) -> String {
        end(nil, quiet: true)
        self.goal = goal
        session += 1
        round = 1
        Self.target = nil
        Log.write("guide : début, « \(goal) »")
        return note()
    }

    /// Note donnée au modèle lourd pour l'étape en cours.
    func note() -> String {
        let steps = done.isEmpty ? "aucune" : done.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: " ; ")
        return """
            MODE GUIDÉ. L'utilisateur veut : « \(goal ?? "") ». Étapes déjà faites : \(steps).\(lastLine.isEmpty ? "" : " Consigne précédente : « \(lastLine) ».") \
            Étapes restantes au plus : \(Self.maxRounds - round + 1).
            Regarde la capture ACTUELLE et donne UNE seule action, la suivante : une phrase courte qui dit quoi faire \
            (« Clique sur Réglages en haut à droite. »), et avec l'outil carte UNE seule cible, rien d'autre : \
            screen.target(x, y, w, h, 'nom', {find: 'texte tel qu'à l'écran'}), ou {aim: 'description'} pour une icône sans texte, \
            et hover: true si l'utilisateur doit seulement survoler. Pas de carte (ni w ni h dans l'en-tête), pas d'autres marques. \
            Zo attend son clic sur la cible et te redonne la main avec la nouvelle capture. \
            Pour un geste qu'on ne voit pas (taper du texte, glisser un curseur, raccourci clavier) : pas de cible, dis quoi faire \
            et finis par « dis-moi continue quand c'est fait ». \
            Si le but est atteint, ou si tu ne peux pas aller plus loin, dis-le en une phrase, sans cible : le guide s'arrête.
            """
    }

    /// Avant chaque étape : l'ancienne cible ne compte plus.
    func stepStarting() { Self.target = nil; disarm() }

    /// La cible de l'étape vient d'être dessinée : on guette le clic tout de suite (après 0,4 s de grâce),
    /// sans attendre la fin de la phrase. On clique souvent avant que Zo ait fini de parler.
    func show(_ target: Target) {
        Self.target = target
        guard isActive else { return }
        let current = session
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.grace) { [weak self] in
            guard let self, self.session == current, self.isActive, Self.target?.rect == target.rect else { return }
            self.arm(target)
        }
    }

    /// La voix a fini l'étape. Sans cible : on attend « continue » (geste invisible), ou c'est fini.
    func stepSpoken(_ line: String) {
        guard isActive else { return }
        lastLine = line
        guard Self.target == nil else { return }
        if line.lowercased().contains("continue") {
            Log.write("guide : attend « continue »")
            armIdle()
        } else {
            end(nil)
        }
    }

    private func arm(_ target: Target) {
        disarm()
        Log.write("guide : étape \(round), guette « \(target.label) »\(target.hover ? " (survol)" : "")")
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let point = Desktop.mouse
            MainActor.assumeIsolated { self?.clicked(at: point, target) }
        }
        if target.hover {
            moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                let point = Desktop.mouse
                MainActor.assumeIsolated { self?.moved(to: point, target) }
            }
        }
        armIdle()
    }

    private func armIdle() {
        idle?.cancel()
        let current = session
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.session == current, self.isActive else { return }
            Log.write("guide : rien depuis \(Int(Self.idleLimit)) s, fin")
            self.end("Guide arrêté : rien fait depuis une minute.")
        }
        idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleLimit, execute: work)
    }

    nonisolated static func hit(_ point: CGPoint, _ target: Target) -> Bool {
        target.rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
    }

    private func clicked(at point: CGPoint, _ target: Target) {
        guard isWatching else { return }
        if Self.hit(point, target) {
            succeeded(target)
        } else {
            Log.write("guide : clic à côté (\(Int(point.x)), \(Int(point.y))), cible \(target.rect.integral), fin sans insister")
            end("Guide arrêté : l'utilisateur a cliqué ailleurs que sur « \(target.label) » à l'étape \(round).")
        }
    }

    private func moved(to point: CGPoint, _ target: Target) {
        guard Self.hit(point, target) else { hoverSince = nil; return }
        if let since = hoverSince {
            if Date().timeIntervalSince(since) >= 0.6 { hoverSince = nil; succeeded(target) }
        } else {
            hoverSince = Date()
            let current = session
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in // souris immobile : pas d'événement, on revérifie
                guard let self, self.session == current, self.isWatching else { return }
                self.moved(to: Desktop.mouse, target)
            }
        }
    }

    /// « continue » dit pendant un geste invisible : étape suivante.
    func continued() {
        guard isActive, !isWatching else { return }
        done.append(lastLine)
        next()
    }

    private func succeeded(_ target: Target) {
        Log.write("guide : « \(target.label) » fait")
        disarm()
        done.append(target.label)
        Card.shared.close() // la cible a servi
        next()
    }

    private func next() {
        round += 1
        guard round <= Self.maxRounds else {
            end("Guide arrêté : \(Self.maxRounds) étapes atteintes.")
            return
        }
        let current = session
        Task { @MainActor in
            await Self.settle()
            guard self.session == current, self.isActive else { return }
            self.onStep?(self.note())
        }
    }

    /// Attend que l'écran se pose après le clic (menu qui s'ouvre, page qui charge) : deux petites captures
    /// de taille presque égale à 150 ms d'écart, 1,5 s au plus.
    static func settle() async {
        let started = Date()
        try? await Task.sleep(nanoseconds: 300_000_000)
        var previous = -1
        while Date().timeIntervalSince(started) < 1.5 {
            let size = (try? await ScreenGrabber.captureAll(primary: ScreenGrabber.screenUnderCursor()).first?.jpegData.count) ?? -1
            if previous > 0, size > 0, abs(size - previous) < max(previous / 200, 400) { break }
            previous = size
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        Log.write("guide : écran posé en \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
    }

    private func disarm() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
        clickMonitor = nil
        moveMonitor = nil
        hoverSince = nil
        idle?.cancel()
        idle = nil
    }

    /// Fin du guide. reason va dans l'historique ; quiet = pas de rappel (nouveau guide, arrêt demandé).
    func end(_ reason: String?, quiet: Bool = false) {
        guard isActive else { return }
        disarm()
        Log.write("guide : fin\(reason.map { " (\($0))" } ?? "")")
        goal = nil
        done = []
        lastLine = ""
        round = 0
        Self.target = nil
        session += 1
        if !quiet { onEnd?(reason) }
    }
}
