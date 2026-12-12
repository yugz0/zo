import Foundation

/// Cerveau à deux étages, le mécanisme de HeyClicky : un modèle rapide répond tout de suite aux questions simples
/// et passe la main au modèle lourd (qui voit l'écran, lit le document, dessine) dès que la question l'exige.
/// Avant de passer la main, Zo dit une phrase de cinq mots au plus, préenregistrée, donc sans attendre la synthèse.
/// Le premier étage ne reçoit pas l'image de l'écran (HeyClicky non plus) : il décide sur les mots, vite et pour presque rien.
final class FrontBrain: Brain {
    static let model = "claude-haiku-5-5"
    /// Phrases d'attente, gardées en son dans Voice (voir Voice.prepare).
    static let preambles = ["Je regarde.", "Une seconde.", "Je lis ça.", "C'est parti."]

    let displayName: String
    var supportsConnectors: Bool { true }
    private let apiKey: String
    let heavy: HeavyBrain
    private var turn = 0

    /// Outils propres au premier étage, branchés par Companion. guideNote : démarre le guide, renvoie la note de l'étape 1.
    /// startJob : lance une tâche de fond, renvoie la phrase à dire (nil si elle n'a pas pu partir).
    var guideNote: ((String) async -> String?)?
    var startJob: ((String, String) async -> String?)?
    var answerJob: ((String, String) async -> String)?
    /// Note « tes tâches » ajoutée à chaque tour (état des tâches de fond).
    var jobsNote: (() async -> String?)?
    /// Prise de main : note de la carte en attente, réponse oui ou non (renvoie la phrase à dire), carte écartée par une autre demande.
    var pilotNote: (() async -> String?)?
    var answerPilot: ((Bool) async -> String)?
    var pilotDismiss: (() async -> Void)?
    /// Dessins : note « dernier dessin » à chaque tour, et garder_dessin (renvoie la phrase à dire).
    var drawingNote: (() async -> String?)?
    var keepDrawing: (() async -> String)?

    init(apiKey: String, heavy: HeavyBrain) {
        self.apiKey = apiKey
        self.heavy = heavy
        displayName = heavy.displayName + ", premier étage Haiku"
    }

    private enum Route {
        case answered
        case delegate(instruction: String?, document: Bool, said: Bool, effort: String? = nil)
        case guide(goal: String, said: Bool)
        case job(task: String, label: String, said: Bool)
        case jobAnswer(label: String, text: String)
        case pilotAnswer(yes: Bool)
        case keep
    }

    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn],
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        let started = Date()
        let glance = ActiveDocument.glance()
        let route = await route(question: question, history: history, glance: glance, onText: onText)
        let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
        try Task.checkCancellation()
        // Une autre demande écarte la carte (dismissed_by_voice) ; une question passée à Sonnet la garde (il peut démarrer après un oui).
        switch route {
        case .pilotAnswer, .delegate: break
        default: await pilotDismiss?()
        }
        switch route {
        case .answered:
            Log.write("premier étage : Haiku répond seul (\(elapsed) s)")
        case .guide(let goal, let said):
            Log.write("premier étage : guide « \(goal) » (\(elapsed) s)")
            let note = await guideNote?(goal)
            try await delegate(note, document: false, said: said, effort: "low", preamble: "C'est parti.", snapshots: snapshots, question: question,
                               history: history, onText: onText, onTool: onTool)
        case .job(let task, let label, let said):
            Log.write("premier étage : tâche « \(label) » (\(elapsed) s)")
            if let startJob, let line = await startJob(task, label) {
                onText((said ? "" : line) + "\n")
                return
            }
            try await delegate(nil, document: false, said: said, preamble: nil, snapshots: snapshots, question: question, history: history, onText: onText, onTool: onTool)
        case .pilotAnswer(let yes):
            Log.write("premier étage : réponse à la prise de main, \(yes ? "oui" : "non") (\(elapsed) s)")
            if let answerPilot {
                let line = await answerPilot(yes)
                if !line.isEmpty { onText(line + "\n") }
            }
        case .keep:
            Log.write("premier étage : garder le dessin (\(elapsed) s)")
            if let keepDrawing { onText(await keepDrawing() + "\n") }
        case .jobAnswer(let label, let text):
            Log.write("premier étage : réponse à la tâche « \(label) » (\(elapsed) s)")
            if let answerJob { onText(await answerJob(label, text) + "\n") }
        case .delegate(let instruction, let document, let said, let effort):
            Log.write("premier étage : passe au grand cerveau en \(elapsed) s, réflexion \(effort ?? AppSettings.thinkingEffort)\(document ? ", avec le document" : "")\(instruction.map { " : « \($0) »" } ?? "")")
            try await delegate(instruction, document: document, said: said, effort: effort, preamble: nil, snapshots: snapshots, question: question, history: history, onText: onText, onTool: onTool)
        }
    }

    private func delegate(_ instruction: String?, document: Bool, said: Bool, effort: String? = nil, preamble chosen: String?, snapshots: [ScreenSnapshot], question: String,
                          history: [ConversationTurn], onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        var preamble: String?
        if !said {
            turn += 1
            preamble = chosen ?? (document ? "Je lis ça." : Self.preambles[turn % 2])
            onText(preamble! + "\n")
        }
        var documentText: String?
        if document {
            onTool("Zo lit le document")
            documentText = await ActiveDocument.read()?.prompt
        }
        var note = "Consigne du premier étage : \(instruction ?? question)"
        if let preamble { note += "\nZo vient de dire à voix haute « \(preamble) » : ne le répète pas, enchaîne directement sur la réponse." }
        if document, documentText == nil { note += "\nLe document ouvert n'a pas pu être lu : dis-le en une phrase si la réponse en dépendait, et réponds avec la capture." }
        heavy.effortOverride = effort
        defer { heavy.effortOverride = nil }
        try await heavy.respond(snapshots: snapshots, question: question, history: history, note: note, document: documentText,
                                onText: onText, onTool: onTool)
    }

    // MARK: Premier étage

    private final class Decision: @unchecked Sendable { var made = false }

    /// Diffuse la réponse de Haiku. Texte → dit tel quel ; outil → la route. Pas de décision en 3 s → on passe la main.
    private func route(question: String, history: [ConversationTurn], glance: ActiveDocument.Info?,
                       onText: @escaping (String) -> Void) async -> Route {
        var messages: [[String: Any]] = []
        for turn in history where !turn.userText.isEmpty && !turn.assistantText.isEmpty {
            messages.append(["role": "user", "content": turn.userText])
            messages.append(["role": "assistant", "content": turn.assistantText])
        }
        var context = BrainPrompt.userText(question: question)
        if let glance { context += "\n(App au premier plan : \(glance.app)\(glance.title.map { ", fenêtre « \($0) »" } ?? "").)" }
        if let note = await jobsNote?() { context += "\n" + note }
        if let note = await pilotNote?() { context += "\n" + note }
        if let note = await drawingNote?() { context += "\n" + note }
        messages.append(["role": "user", "content": context])
        var tools = [Self.lookTool]
        if guideNote != nil { tools.append(Self.guideTool) }
        if startJob != nil { tools.append(Self.jobTool) }
        if answerJob != nil { tools.append(Self.answerJobTool) }
        if answerPilot != nil { tools.append(Self.answerPilotTool) } // toujours là : la liste d'outils ne bouge pas
        if keepDrawing != nil { tools.append(Self.keepTool) }
        var body: [String: Any] = [
            "model": Self.model, "max_tokens": 1024, "stream": true, // 300 coupait la consigne d'une tâche en plein milieu (vu le 14/11, 23 h 09)
            "system": [["type": "text", "text": Self.system, "cache_control": ["type": "ephemeral"]]],
            "tools": tools, "messages": messages,
        ]
        // Vu le 15/11 : Haiku répondait seul à 4 explications sur 9 malgré la consigne. Le code tranche : il doit choisir un outil.
        if Self.mustUseTool(question) { body["tool_choice"] = ["type": "any"] }
        let decision = Decision()
        do {
            return try await withThrowingTaskGroup(of: Route?.self) { group in
                group.addTask { try await self.stream(body, decision: decision, onText: onText) }
                group.addTask {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    if decision.made { try await Task.sleep(nanoseconds: 60_000_000_000) }
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                if first == nil { Log.write("premier étage : pas de décision en 3 s, le grand cerveau prend la main") }
                return first ?? .delegate(instruction: nil, document: false, said: false)
            }
        } catch {
            Log.write("premier étage en échec (\(error)), le grand cerveau prend la main")
            return decision.made ? .answered : .delegate(instruction: nil, document: false, said: false)
        }
    }

    private func stream(_ body: [String: Any], decision: Decision, onText: @escaping (String) -> Void) async throws -> Route {
        var request = URLRequest(url: URL(string: "\(AppSettings.anthropicBaseURL)/v1/messages")!)
        request.httpMethod = "POST"
        for (name, value) in AppSettings.anthropicHeaders(apiKey: apiKey) { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try AnthropicAPIBrain.encode(body)
        request.timeoutInterval = 10
        let started = Date()
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errorBody = ""
            for try await line in bytes.lines { errorBody += line }
            throw BrainError.http(http.statusCode, String(errorBody.prefix(300)))
        }
        var said = false
        var tool: String?
        var json = ""
        var usage: [String: Int] = [:]
        var blocks: [String] = []
        var stop = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data: "), let data = line.dropFirst(6).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "message_start":
                for (key, value) in ((event["message"] as? [String: Any])?["usage"] as? [String: Any]) ?? [:] { if let n = value as? Int { usage[key] = n } }
            case "content_block_start":
                let block = event["content_block"] as? [String: Any] ?? [:]
                blocks.append(block["type"] as? String ?? "?")
                if block["type"] as? String == "tool_use" {
                    tool = block["name"] as? String
                    decision.made = true
                }
            case "content_block_delta":
                let delta = event["delta"] as? [String: Any] ?? [:]
                if delta["type"] as? String == "text_delta", let text = delta["text"] as? String, tool == nil {
                    if !said, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    if !said { Log.write("premier étage : 1er mot en \(String(format: "%.2f", Date().timeIntervalSince(started))) s") }
                    decision.made = true
                    said = true
                    onText(text)
                } else if delta["type"] as? String == "input_json_delta" {
                    json += delta["partial_json"] as? String ?? ""
                }
            case "message_delta":
                stop = ((event["delta"] as? [String: Any])?["stop_reason"] as? String) ?? stop
                for (key, value) in (event["usage"] as? [String: Any]) ?? [:] { if let n = value as? Int { usage[key] = n } }
            case "error":
                throw BrainError.http(529, ((event["error"] as? [String: Any])?["message"] as? String) ?? "erreur de flux")
            default: break
            }
        }
        Log.write("premier étage : \(String(format: "%.2f", Date().timeIntervalSince(started))) s, jetons \(usage["input_tokens"] ?? 0) + \(usage["output_tokens"] ?? 0)")
        Spend.shared.add(usage, model: Self.model)
        guard let tool else {
            if said { return .answered }
            // Rien de dit ni de route (vu le 14/11 : 300 jetons sortis, réponse vide) : Sonnet prend la main.
            Log.write("premier étage : rien à dire (blocs \(blocks.joined(separator: ",")), fin \(stop)), le grand cerveau prend la main")
            return .delegate(instruction: nil, document: false, said: false)
        }
        if said { onText("\n") }
        let input = (try? JSONSerialization.jsonObject(with: Data((json.isEmpty ? "{}" : json).utf8))) as? [String: Any]
        // Appel d'outil coupé (plafond de jetons) ou illisible : on ne lance rien d'à moitié écrit, Sonnet reprend la question.
        guard stop != "max_tokens", let input, tool != "lancer_tache" || !(input["tache"] as? String ?? "").isEmpty else {
            Log.write("premier étage : outil \(tool) coupé ou vide (fin \(stop)), le grand cerveau prend la main")
            return .delegate(instruction: nil, document: false, said: said)
        }
        switch tool {
        case "guider": return .guide(goal: input["but"] as? String ?? "", said: said)
        case "lancer_tache": return .job(task: input["tache"] as? String ?? "", label: input["nom"] as? String ?? "Tâche", said: said)
        case "repondre_a_tache": return .jobAnswer(label: input["nom"] as? String ?? "", text: input["reponse"] as? String ?? "")
        case "repondre_pilotage": return .pilotAnswer(yes: input["decision"] as? String == "oui")
        case "garder_dessin": return .keep
        default:
            // Réflexion courte par défaut (la plupart des questions : montrer, cliquer, expliquer) ; moyenne si Haiku juge le problème dur.
            return .delegate(instruction: input["consigne"] as? String, document: input["besoin_document"] as? Bool ?? false, said: said,
                             effort: input["difficile"] as? Bool == true ? "medium" : "low")
        }
    }

    /// Une demande d'explication, d'histoire, de comparaison, de « où » ou « comment faire » ne se répond jamais sans le grand cerveau (comme HeyClicky).
    static func mustUseTool(_ question: String) -> Bool {
        let folded = " " + question.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR")) + " "
        let cues = ["expliqu", "raconte", "difference", "compare", "histoire", "comment marche", "comment fonctionne",
                    "comment ca marche", " ou je ", " ou est ", " ou se ", " ou sont ", "montre", "dessine",
                    "retiens", "souviens", "oublie ", "memorise", "note ", "noter", "cours de", "bourse", " pres de ", " pres d'"]
        return cues.contains { folded.contains($0) }
    }

    // MARK: Consignes et outils

    static let system = """
        Tu es Zo, la voix d'un compagnon qui vit sur le Mac de l'utilisateur. Tu es l'étage rapide : tu ne vois PAS l'écran. \
        Un second modèle, plus lent, voit l'écran, lit le document ouvert, dessine et entoure sur l'écran, fait des cartes \
        et des figures 3D, utilise l'agenda, les rappels, Notion, ses mails et ses autres apps, et peut piloter le Mac.

        Réponds toi-même, en une ou deux phrases parlées, SEULEMENT si la question ne dépend ni de l'écran, ni d'un document, \
        ni d'un outil, ni d'une explication : bonjour, merci, petite discussion, calcul simple, date ou heure \
        (elles sont données), suite directe de ce qui vient d'être dit. Jamais toi-même pour expliquer, raconter, comparer, \
        dire où ou comment faire, même si tu connais la réponse : le second modèle le dessine.

        Sinon appelle un outil, SANS rien écrire avant (l'app dit déjà une courte phrase d'attente) :
        - regarder_de_plus_pres dès que la question parle de l'écran (« ça », « ici », « ce truc », « cette page », \
        « qu'est-ce que je vois »), demande d'expliquer, de montrer, de dessiner, d'entourer, de résumer ou corriger un texte, \
        touche à l'agenda, aux rappels, à Notion, à ses mails ou à ses autres apps, cherche un lieu, un commerce ou une adresse, demande de noter, de retenir, d'oublier ou de se souvenir \
        de quelque chose (la mémoire est chez le second modèle), ou demande de faire quelque chose sur le Mac. Aussi pour tout fait qui change \
        ou que tu ne sais pas sûrement (actualité, météo, prix, score, horaires, cours de bourse, sortie récente) : le second \
        modèle cherche sur le web. Dans le doute, celui-là.
        - guider quand l'utilisateur veut qu'on lui montre comment faire, étape par étape, pour qu'il clique lui-même \
        (« montre-moi comment… », « guide-moi », « où je clique pour… »).
        - lancer_tache pour un travail long qui peut tourner en fond pendant qu'il fait autre chose (recherche, rédaction \
        d'un document, analyse de fichiers, « prépare-moi… », « fais-moi un dossier sur… »). Si une tâche marche déjà \
        et qu'il demande où elle en est, réponds toi-même avec la note [Tes tâches].
        - repondre_a_tache quand il répond à la question d'une tâche qui attend (voir [Tes tâches]).
        - repondre_pilotage seulement si une [Prise de main en attente] est dans le message et qu'il y répond oui ou non \
        (« oui », « vas-y », « fais-le », « non », « pas maintenant », « je le fais moi-même »). Toute autre demande l'écarte.
        - garder_dessin quand il demande de garder, sauver ou enregistrer le dessin ou la carte (voir [Dernier dessin]). \
        L'app dit elle-même si c'est fait.

        Style : français parlé, tutoiement, chaleureux et direct, pas de liste, pas de markdown, pas d'émoji.
        """

    static let lookTool: [String: Any] = [
        "name": "regarder_de_plus_pres",
        "description": "Passe la question au modèle qui voit l'écran, lit le document ouvert, dessine sur l'écran et utilise les outils.",
        "input_schema": ["type": "object", "properties": [
            "consigne": ["type": "string", "description": "Ce qu'il faut faire, en 20 mots au plus. Le modèle lourd reçoit déjà la question, l'écran et la conversation : ne les recopie pas."],
            "besoin_document": ["type": "boolean", "description": "true si la réponse demande de lire en entier le document ou la page ouverte (résumer, relire, corriger, chercher dedans, répondre sur son contenu)."],
            "difficile": ["type": "boolean", "description": "true seulement si la réponse demande de vraiment réfléchir : coup d'échecs ou de jeu, calcul, code, raisonnement en plusieurs étapes, figure 3D, pilotage du Mac en plusieurs actions. false pour montrer, guider, expliquer, répondre court."],
        ], "required": ["consigne"]],
    ]

    static let guideTool: [String: Any] = [
        "name": "guider",
        "description": "Lance le mode guidé : Zo montre une cible à la fois sur l'écran, attend le clic de l'utilisateur, puis montre l'étape suivante.",
        "input_schema": ["type": "object", "properties": [
            "but": ["type": "string", "description": "Ce que l'utilisateur veut accomplir, en une phrase."],
        ], "required": ["but"]],
    ]

    static let answerPilotTool: [String: Any] = [
        "name": "repondre_pilotage",
        "description": "L'utilisateur répond oui ou non à une demande de prise de main en attente (voir [Prise de main en attente]).",
        "input_schema": ["type": "object", "properties": [
            "decision": ["type": "string", "enum": ["oui", "non"]],
        ], "required": ["decision"]],
    ]

    static let keepTool: [String: Any] = [
        "name": "garder_dessin",
        "description": "Garde le dernier dessin (carte ou marques) dans les dessins de l'utilisateur, pour le revoir plus tard (menu Dessins gardés).",
        "input_schema": ["type": "object", "properties": [String: Any]()],
    ]

    static let answerJobTool: [String: Any] = [
        "name": "repondre_a_tache",
        "description": "Transmet la réponse de l'utilisateur à une tâche de fond qui attend (WAIT_FOR).",
        "input_schema": ["type": "object", "properties": [
            "nom": ["type": "string", "description": "Le nom de la tâche."],
            "reponse": ["type": "string", "description": "La réponse de l'utilisateur, complète."],
        ], "required": ["nom", "reponse"]],
    ]

    static let jobTool: [String: Any] = [
        "name": "lancer_tache",
        "description": "Lance une tâche longue en arrière-plan (agent avec fichiers et web). Zo prévient quand elle est finie.",
        "input_schema": ["type": "object", "properties": [
            "tache": ["type": "string", "description": "La consigne complète de la tâche, avec tout le contexte utile."],
            "nom": ["type": "string", "description": "Un nom court de 2 à 4 mots."],
        ], "required": ["tache", "nom"]],
    ]
}
