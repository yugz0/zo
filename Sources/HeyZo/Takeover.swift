import AppKit

/// Prise de main du Mac avec accord, le mécanisme de HeyClicky (offer, start et end_screen_takeover) :
/// Zo propose, une carte dans l'encoche (ou un oui à voix haute) donne l'accord, puis Zo conduit.
/// Échap, un appui sur le raccourci micro ou la fin du pas rendent la main. L'accord est vérifié par l'app,
/// pas par le modèle : l'exécuteur refuse toute action tant qu'aucune conduite n'est en cours.
@MainActor
final class Takeover {
    static let shared = Takeover()

    enum Origin: Equatable { case voice, job(id: String, label: String) }
    struct Offer: Equatable {
        let id: Int
        let goal: String
        let then: String?
        let origin: Origin
        let title: String
        let line: String
        let createdAt: Date
        let turn: Int
    }
    enum Consent: String { case card = "yes_card", spoken = "yes_spoken", model = "offer_spoken" }
    enum End: String {
        case finished, escape, voice, timedOut = "timed_out", failed, declined, noAnswer = "no_answer", disabled
    }
    struct Drive: Equatable {
        let offer: Offer
        let consent: Consent
        let startedAt: Date
        /// Tour de conversation qui conduit (nil tant que le tour de conduite n'a pas commencé).
        var turn: Int?
        var actions = 0
        var mousePauses = 0
    }
    enum State: Equatable { case idle, offered(Offer), driving(Drive) }

    private(set) var state = State.idle
    var isIdle: Bool { state == .idle }
    var isDriving: Bool { if case .driving = state { true } else { false } }
    var isOffered: Bool { if case .offered = state { true } else { false } }

    /// shortcut: 60 s de vie pour une carte, valeur à nous (celle de HeyClicky n'est pas dans le binaire).
    static let offerLifetime = 60.0
    /// Un oui entendu par le modèle compte 30 s après l'offre (constante lue chez HeyClicky).
    static let spokenYesFreshness = 30.0
    /// shortcut: plafond d'une conduite, valeur à nous (aucun plafond trouvé chez HeyClicky).
    static let maxDriveSeconds = 300.0
    nonisolated static let moveThreshold = 24.0
    static let restSeconds = 0.5
    static let readOnly: Set<String> = ["screenshot", "zoom", "cursor_position"]

    let model = TakeoverModel()
    /// Injectables pour le selftest.
    var now: () -> Date = Date.init
    var enabled: () -> Bool = { AppSettings.macControl }
    var resumeJob: (String, End, String) -> Void = { id, end, summary in Jobs.shared.resumeAfterPilot(id: id, outcome: end, summary: summary) }
    /// Branchés par Companion.
    var onAccepted: (Offer) -> Void = { _ in }
    var onDeclined: (Offer) -> Void = { _ in }
    var onEnded: (Drive, End, String) -> Void = { _, _, _ in }
    var onJobCard: (String) -> Void = { _ in }

    private var refused: Set<String> = []
    private var queue: [Offer] = []
    private var nextID = 0
    private(set) var turn = 0
    /// Le tour en cours vient-il de l'utilisateur (voix, texte) ? Une étape de guide ou une relance de l'app ne porte pas de oui.
    private var turnByUser = false
    /// La carte décrite à Haiku : son « oui » ne vaut que pour elle, pas pour une carte arrivée pendant qu'il réfléchissait.
    private var notedOfferID: Int?
    private(set) var lastEndedAt: Date?
    /// Où Zo a laissé le pointeur après sa dernière action : un écart de 24 pt veut dire que la main a bougé la souris.
    private var lastPointer: CGPoint?

    init() {
        model.onAnswer = { [weak self] yes in MainActor.assumeIsolated { _ = self?.answer(yes: yes, consent: .card) } }
    }

    // MARK: Tours de conversation

    /// À chaque question. Une question pendant une conduite liée à un tour rend la main ; le tour de conduite s'y lie.
    func turnBegan(byUser: Bool = true) -> Int {
        turn += 1
        turnByUser = byUser
        if case .driving(var drive) = state {
            if drive.turn == nil {
                drive.turn = turn
                state = .driving(drive)
            } else {
                finish(.voice)
            }
        }
        return turn
    }

    /// Fin d'un tour (normale, coupée ou en erreur) : la conduite liée à ce tour s'arrête, sans terminer_pilotage aussi.
    func turnEnded(_ ended: Int, ok: Bool = true) {
        guard case .driving(let drive) = state, drive.turn == ended else { return }
        finish(ok ? .finished : .failed)
    }

    /// Vrai tant que le oui tient et que son tour de conduite n'a pas encore commencé.
    func awaitsDriveTurn(_ offer: Offer) -> Bool {
        guard case .driving(let drive) = state else { return false }
        return drive.offer.id == offer.id && drive.turn == nil
    }

    // MARK: Outils du modèle

    struct Reply: Equatable { let text: String; let isError: Bool }

    func handle(tool name: String, input: [String: Any]) -> Reply {
        switch name {
        case "proposer_pilotage":
            return offer(goal: input["but"] as? String ?? "", then: input["suite"] as? String, say: input["phrase"] as? String)
        case "demarrer_pilotage": return start(goal: input["but"] as? String)
        default: return end(summary: input["resume"] as? String ?? "")
        }
    }

    /// proposer_pilotage : une carte demande l'accord ; le modèle s'arrête là.
    func offer(goal: String, then: String?, say: String?) -> Reply {
        guard enabled() else { return Self.reply("error", "Le pilotage est désactivé dans les réglages : guide-le pour qu'il le fasse lui-même.") }
        if isDriving { return Self.reply("error", "Tu conduis déjà.") }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "faire ces pas à ta place" : goal
        if refused.contains(Self.goalKey(goal)) {
            return Self.reply("error", "Il a déjà dit pas maintenant pour ça : continue sans, et dis-lui ce qu'il peut faire lui-même.")
        }
        let then = then?.trimmingCharacters(in: .whitespacesAndNewlines)
        show(goal: goal, then: then?.isEmpty == false ? then : nil, origin: .voice,
             title: "Zo te propose de le faire à ta place : \(goal)", line: say?.isEmpty == false ? say! : "Je le fais ? Je conduis, tu regardes.")
        return Self.reply("offered", "Une carte lui demande son accord. Arrête-toi là ; ne fais aucun pas tant qu'il n'a pas dit oui.")
    }

    /// demarrer_pilotage : seulement après un oui. Un oui entendu par le modèle compte s'il vient d'un tour suivant l'offre, sous 30 s.
    func start(goal: String?) -> Reply {
        guard enabled() else { return Self.reply("error", "Le pilotage est désactivé dans les réglages.") }
        let noYes = "Il n'y a pas encore de oui : une carte le lui demande. Arrête-toi là ; ne fais aucun pas tant qu'il n'a pas dit oui."
        switch state {
        case .driving(let drive):
            return drive.actions == 0 ? Self.reply("started", nil) : Self.reply("error", "Tu conduis déjà.")
        case .offered(let offer):
            guard offer.origin == .voice, turn > offer.turn, turnByUser,
                  now().timeIntervalSince(offer.createdAt) <= Self.spokenYesFreshness else { return Self.reply("error", noYes) }
            begin(offer, consent: .model, turn: turn)
            return Self.reply("started", nil)
        case .idle:
            Log.write("prise de main : démarrage sans offre, la carte le demande (start_without_offer)")
            return offer(goal: goal ?? "", then: nil, say: nil).text.contains("déjà") ? Self.reply("error", "Il a déjà dit pas maintenant pour ça.") : Self.reply("error", noYes)
        }
    }

    /// terminer_pilotage : rend la main ; le résumé (avec les chemins complets) part à la tâche qui avait demandé le pas.
    func end(summary: String) -> Reply {
        finish(.finished, summary: summary)
        return Self.reply("ended", nil)
    }

    // MARK: Réponses humaines

    /// Approuver ou Pas maintenant (carte), oui ou non à voix haute, Échap. Faux s'il n'y avait pas de carte.
    @discardableResult
    func answer(yes: Bool, consent: Consent = .card, followUp: Bool = true) -> Bool {
        guard case .offered(let offer) = state else { return false }
        if consent == .spoken, notedOfferID != offer.id {
            Log.write("prise de main : oui entendu pour une autre carte, ignoré")
            return false
        }
        if yes, !enabled() {
            Log.write("prise de main : pilotage coupé dans les réglages, carte fermée")
            close(offer, end: .disabled)
            return true
        }
        if yes {
            begin(offer, consent: consent, turn: nil)
            onAccepted(offer)
            // Filet : un tour de conduite qui ne démarre jamais ne garde pas la main.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, case .driving(let drive) = self.state, drive.offer.id == offer.id, drive.turn == nil else { return }
                Log.write("prise de main : le tour de conduite n'a pas démarré, abandon")
                self.finish(.failed)
            }
            return true
        }
        state = .idle
        model.phase = .none
        Log.write("prise de main refusée (\(consent == .card ? "carte" : "voix")) : « \(offer.goal) »")
        switch offer.origin {
        case .voice:
            refused.insert(Self.goalKey(offer.goal))
            if followUp { onDeclined(offer) }
        case .job(let id, _):
            resumeJob(id, .declined, "")
        }
        showNext()
        return true
    }

    /// Une autre demande à voix haute écarte la carte (dismissed_by_voice) ; ce n'est pas un refus.
    func dismissByVoice() {
        guard case .offered(let offer) = state, offer.origin == .voice else { return }
        Log.write("prise de main écartée par la voix : « \(offer.goal) »")
        state = .idle
        model.phase = .none
        showNext()
    }

    /// Carte restée sans réponse : elle se ferme, sans compter comme un refus.
    func expireIfStale() {
        guard case .offered(let offer) = state, now().timeIntervalSince(offer.createdAt) >= Self.offerLifetime else { return }
        Log.write("prise de main : carte expirée (timed_out) « \(offer.goal) »")
        state = .idle
        model.phase = .none
        if case .job(let id, _) = offer.origin { resumeJob(id, .noAnswer, "") }
        showNext()
    }

    /// Le raccourci micro pendant une conduite rend la main ; pendant une carte, il sert justement à répondre.
    func userSpoke() { if isDriving { finish(.voice) } }

    /// Bouton Arrêter : tout part, carte comprise.
    func abandon() {
        if isDriving { finish(.escape) } else { answer(yes: false, followUp: false) }
    }

    // MARK: Tâches de fond

    /// Une tâche demande un pas sur l'écran (DEMANDE_PILOTAGE) : carte tout de suite, ou en file derrière la carte ou la conduite en cours.
    func jobRequest(id: String, label: String, pilot: PilotRequest) {
        guard enabled() else { resumeJob(id, .disabled, ""); return }
        let line = "Je le fais ?" + (pilot.why.map { " (\($0))" } ?? "")
        let offer = Offer(id: 0, goal: pilot.step, then: nil, origin: .job(id: id, label: label),
                          title: Self.cardTitle(name: label, step: pilot.label), line: line, createdAt: now(), turn: turn)
        if isIdle { show(offer) } else {
            queue.append(offer)
            Log.write("prise de main : demande de « \(label) » en file (\(queue.count))")
        }
    }

    func noteForFrontBrain() -> String? {
        guard case .offered(let offer) = state else { notedOfferID = nil; return nil }
        notedOfferID = offer.id
        switch offer.origin {
        case .voice: return "[Prise de main en attente] Zo propose : « \(offer.goal) ». Un oui ou un non de l'utilisateur y répond (repondre_pilotage)."
        case .job(_, let label): return "[Prise de main en attente] La tâche « \(label) » demande un geste sur son Mac : « \(offer.goal) ». Un oui ou un non y répond (repondre_pilotage)."
        }
    }

    // MARK: Garde de l'exécuteur

    /// Captures et position du pointeur : toujours. Le reste (clic, saisie, touches, défilement) : pendant une conduite seulement.
    func allows(member: String) -> Bool { Self.readOnly.contains(member) || isDriving }

    /// Avant chaque action : plafond de durée, puis pause si la main a bougé la souris. Nil = l'action peut partir.
    func beforeAction(_ member: String) async -> String? {
        guard case .driving(let drive) = state else {
            return Self.readOnly.contains(member) ? nil : "Pas d'accord de prise de main : appelle proposer_pilotage, attends son oui, puis conduis."
        }
        if now().timeIntervalSince(drive.startedAt) > Self.maxDriveSeconds {
            finish(.timedOut)
            return "Temps de conduite dépassé : arrête-toi et dis-le-lui en une ligne."
        }
        if let last = lastPointer, Self.moved(from: last, to: Desktop.mouse) {
            update { $0.mousePauses += 1 }
            model.hint("Tu as bougé la souris. Je continue.")
            Log.write("prise de main : la souris a bougé, attente du repos")
            var still = Desktop.mouse, since = Date()
            let limit = Date().addingTimeInterval(10)
            while Date() < limit {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return "Arrêté par l'utilisateur." }
                let point = Desktop.mouse
                if hypot(point.x - still.x, point.y - still.y) > 1 { still = point; since = Date() }
                else if Date().timeIntervalSince(since) >= Self.restSeconds { break }
            }
            guard isDriving else { return "Arrêté par l'utilisateur." }
            lastPointer = Desktop.mouse // la main s'est posée ici : nouveau repère, sinon chaque action suivante repartait en pause
        }
        update { $0.actions += 1 }
        return nil
    }

    /// Après une action qui bouge le pointeur, sa position sert de repère pour la suivante. Après une attente, une frappe ou
    /// une capture, le repère ne bouge pas : sinon la souris bougée par la main pendant un « wait » devenait le repère (vu le 14/11).
    func actionDone(_ member: String) {
        guard isDriving, lastPointer == nil || Self.movesPointer(member) else { return }
        lastPointer = Desktop.mouse
    }

    nonisolated static func movesPointer(_ member: String) -> Bool {
        ["left_click", "right_click", "middle_click", "double_click", "triple_click", "left_click_drag",
         "mouse_move", "left_mouse_down", "left_mouse_up", "scroll"].contains(member)
    }

    // MARK: Fin

    /// La seule porte de sortie d'une conduite.
    func finish(_ end: End, summary: String = "") {
        guard case .driving(let drive) = state else { return }
        state = .idle
        lastPointer = nil
        lastEndedAt = now()
        model.ended(spoken: end == .escape)
        Log.write("prise de main finie (\(end.rawValue)) après \(drive.actions) action(s), \(drive.mousePauses) pause(s) souris, \(Int(now().timeIntervalSince(drive.startedAt))) s")
        onEnded(drive, end, summary)
        if case .job(let id, _) = drive.offer.origin { resumeJob(id, end, summary) }
        if end == .escape {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in self?.showNext() }
        } else { showNext() }
    }

    // MARK: Interne

    private func show(goal: String, then: String?, origin: Origin, title: String, line: String) {
        show(Offer(id: 0, goal: goal, then: then, origin: origin, title: title, line: line, createdAt: now(), turn: turn))
    }

    private func show(_ draft: Offer) {
        if case .offered(let old) = state {
            Log.write("prise de main : carte remplacée (replaced) « \(old.goal) »")
            if case .job = old.origin { queue.insert(old, at: 0) } // une demande de tâche ne se perd pas
        }
        nextID += 1
        let offer = Offer(id: nextID, goal: draft.goal, then: draft.then, origin: draft.origin, title: draft.title,
                          line: draft.line, createdAt: now(), turn: turn)
        state = .offered(offer)
        model.showCard(title: offer.title, line: offer.line)
        Log.write("prise de main proposée : « \(offer.goal) »")
        if case .job = offer.origin { onJobCard(offer.title) }
        let id = offer.id
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.offerLifetime) { [weak self] in
            guard let self, case .offered(let current) = self.state, current.id == id else { return }
            self.expireIfStale()
        }
    }

    private func showNext() {
        guard isIdle, !queue.isEmpty else { return }
        guard enabled() else {
            for offer in queue { if case .job(let id, _) = offer.origin { resumeJob(id, .disabled, "") } }
            queue = []
            return
        }
        show(queue.removeFirst())
    }

    /// Ferme la carte sans refus ; une tâche reprend avec la raison.
    private func close(_ offer: Offer, end: End) {
        state = .idle
        model.phase = .none
        if case .job(let id, _) = offer.origin { resumeJob(id, end, "") }
        showNext()
    }

    private func begin(_ offer: Offer, consent: Consent, turn: Int?) {
        state = .driving(Drive(offer: offer, consent: consent, startedAt: now(), turn: turn))
        lastPointer = nil
        model.drive()
        Log.write("prise de main acceptée (\(consent.rawValue)) : « \(offer.goal) »")
    }

    private func update(_ change: (inout Drive) -> Void) {
        guard case .driving(var drive) = state else { return }
        change(&drive)
        state = .driving(drive)
    }

    // MARK: Fonctions pures (selftest)

    nonisolated static func reply(_ status: String, _ message: String?) -> Reply {
        var object = ["status": status]
        if let message { object["message"] = message }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Reply(text: String(data: data, encoding: .utf8) ?? "", isError: status == "error")
    }

    nonisolated static func cardTitle(name: String, step: String) -> String {
        "\(name) a besoin d'un geste sur ton Mac : \(step)"
    }

    /// Clé d'un but : minuscules, sans accents ni ponctuation. Un refus noté vaut pour la même demande, autrement tournée à la casse près.
    nonisolated static func goalKey(_ goal: String) -> String {
        goal.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "fr_FR"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    nonisolated static func moved(from a: CGPoint, to b: CGPoint) -> Bool { hypot(b.x - a.x, b.y - a.y) >= moveThreshold }

    /// Note du tour de conduite (traduction de la consigne de HeyClicky), dans le message et pas dans la consigne : le cache ne bouge pas.
    nonisolated static func yesMessage(goal: String, job: String?) -> String {
        var text = "[Prise de main] Il a dit oui : tu conduis son écran maintenant, vers : \(goal). Utilise l'outil computer, avec une courte phrase parlée avant chaque groupe d'actions ; la première lui demande aussi de ne pas toucher la souris pendant que tu travailles (la touche Échap t'arrête : dis « la touche Échap », jamais « esc »). Jamais de mot de passe, et arrête-toi avant le geste final qu'on ne peut pas défaire (envoyer, publier, payer, supprimer) pour le lui demander. Quand c'est fait, appelle terminer_pilotage, dis-le en une ligne et arrête d'agir."
        if let job {
            text += " « \(job) », une tâche en arrière-plan, a demandé ce seul pas sur son Mac ; fais seulement ce pas, puis termine la prise de main pour qu'elle reprenne. Dans le résumé de terminer_pilotage, dis ce que tu as fait et où c'est (le chemin complet de tout fichier enregistré), pour que la tâche puisse le récupérer."
        }
        return text
    }

    nonisolated static let declineNote = "[App] Il a choisi de le faire lui-même (il a refusé la prise de main). Continue à le guider."

    /// Nom court d'une tâche lancée après la conduite (les quatre premiers mots de la suite).
    nonisolated static func label(for then: String) -> String {
        then.split(separator: " ").prefix(4).joined(separator: " ")
    }
}

/// Ce que l'encoche montre : la carte d'accord, le bandeau de conduite, puis « À toi. ».
final class TakeoverModel: ObservableObject {
    enum Phase: Equatable { case none, consent, driving, ended }
    static let banner = "Zo conduit, ne touche pas la souris"

    @Published var phase = Phase.none
    @Published var title = ""
    @Published var line = ""
    @Published var banner = TakeoverModel.banner
    var onAnswer: (Bool) -> Void = { _ in }
    private var generation = 0

    func showCard(title: String, line: String) {
        generation += 1
        self.title = title
        self.line = line
        phase = .consent
    }

    func drive() {
        generation += 1
        banner = Self.banner
        phase = .driving
    }

    /// Phrase de 2 s dans le bandeau, puis retour au texte de conduite.
    func hint(_ text: String) {
        banner = text
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.generation == current, self.phase == .driving else { return }
            self.banner = Self.banner
        }
    }

    /// « À toi. » 1,5 s quand la main revient par Échap ; sinon le bandeau se ferme tout de suite.
    func ended(spoken: Bool) {
        generation += 1
        guard spoken else { phase = .none; return }
        banner = "À toi."
        phase = .ended
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.generation == current else { return }
            self.phase = .none
        }
    }
}

struct PilotRequest: Equatable {
    let step: String
    let label: String
    let why: String?
}
