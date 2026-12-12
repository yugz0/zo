import Foundation

/// Le grand cerveau par OpenRouter (GPT-6.1 Sol par défaut, comme HeyClicky) : Chat Completions en flux.
/// Mêmes consignes et mêmes outils de l'app que le cerveau Claude (carte, figure, connecteurs, proposition de prise de main) ;
/// la recherche web est l'outil serveur d'OpenRouter. Conduire le Mac reste à Claude : Companion lui passe les tours de conduite.
final class OpenRouterBrain: HeavyBrain {
    var effortOverride: String?
    let displayName: String
    var supportsConnectors: Bool { true }
    private let apiKey: String
    private let model: String
    /// L'effort du choix fait dans les réglages ; le premier étage peut seulement le baisser.
    private let effort: String

    init(apiKey: String, model: String, effort: String) {
        self.apiKey = apiKey
        self.model = model
        self.effort = effort
        displayName = "OpenRouter, ton compte (\(model), réflexion \(effort))"
    }

    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn],
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        try await respond(snapshots: snapshots, question: question, history: history, note: nil, document: nil, onText: onText, onTool: onTool)
    }

    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn], note: String?, document: String?,
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        let connectors = ConnectorRegistry.shared.availableTools
        let system = BrainPrompt.oneBrain(screenCount: snapshots.count, connectors: !connectors.isEmpty,
                                          drive: AppSettings.macControl ? .propose : .none, canFetch: false)
        var definitions = connectors.map(\.apiDefinition) + [BrainPrompt.figureTool, BrainPrompt.cardTool]
        if AppSettings.macControl { definitions += BrainPrompt.takeoverTools.filter { $0["name"] as? String == "proposer_pilotage" } }
        let tools = definitions.map(Self.function) + [Self.webTool]

        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for turn in history {
            messages.append(["role": "user", "content": turn.userText])
            messages.append(["role": "assistant", "content": turn.assistantText])
        }
        let extra = [document, note].compactMap { $0 }.map { ["type": "text", "text": $0] as [String: Any] }
        messages.append([
            "role": "user",
            "content": snapshots.flatMap { snapshot -> [[String: Any]] in
                [["type": "text", "text": BrainPrompt.caption(snapshot, count: snapshots.count)],
                 ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + snapshot.jpegData.base64EncodedString()]]]
            } + extra + [["type": "text", "text": BrainPrompt.userText(question: question)]],
        ])
        let turnEffort = Self.effort(base: effort, override: effortOverride)

        // Composio enchaîne chercher → exécuter (→ réessayer) → répondre : 4 tours ne suffisaient pas (15/11).
        let maxRounds = 8
        for round in 0..<maxRounds {
            var body = Self.requestBody(model: model, messages: messages, tools: tools, effort: turnEffort)
            // Dernier tour : plus d'outil, il répond avec ce qu'il a déjà au lieu de s'arrêter net.
            if round == maxRounds - 1 { body["tool_choice"] = "none" }
            let turn = try await streamOnce(body: body, snapshots: snapshots, onText: onText, onTool: onTool)
            if round == 0 {
                let usage = turn.tokenUsage
                Spend.shared.watchCache(read: usage["cache_read_input_tokens"] ?? 0, written: usage["cache_creation_input_tokens"] ?? 0)
            }
            let calls = turn.calls.keys.sorted().compactMap { turn.calls[$0] }
            guard !calls.isEmpty else { return }
            // Coupé au plafond de jetons : un programme de carte à moitié écrit ne doit pas partir.
            guard turn.finishReason != "length" else { Log.write("flux OpenRouter : appel d'outil coupé (length)"); return }
            guard round < maxRounds - 1 else {
                onText("[POINT:none]\nJ'ai atteint ma limite d'outils, je m'arrête là. Redemande-moi si besoin.")
                return
            }

            messages.append([
                "role": "assistant",
                "content": turn.text.isEmpty ? NSNull() : turn.text,
                "tool_calls": calls.map { ["id": $0.id, "type": "function",
                                           "function": ["name": $0.name, "arguments": $0.arguments.isEmpty ? "{}" : $0.arguments]] },
            ])
            var cardSpoke = false
            for call in calls {
                try Task.checkCancellation()
                let content: String
                if let input = (try? JSONSerialization.jsonObject(with: Data((call.arguments.isEmpty ? "{}" : call.arguments).utf8))) as? [String: Any] {
                    let outcome = await AppTools.run(name: call.name, id: call.id, input: input, snapshots: snapshots, onText: onText, onTool: onTool)
                    cardSpoke = cardSpoke || outcome.spoke
                    content = outcome.isError ? "Erreur : " + outcome.text : outcome.text
                } else {
                    Log.write("flux OpenRouter : arguments illisibles pour \(call.name)")
                    content = "Erreur : arguments JSON illisibles, renvoie l'appel avec un objet JSON valide."
                }
                messages.append(["role": "tool", "tool_call_id": call.id, "content": content])
            }
            try Task.checkCancellation()
            // La carte a parlé (c.say) : la réponse est déjà dite, un tour de plus ne ferait que répéter et faire attendre.
            if cardSpoke, calls.allSatisfy({ $0.name == "carte" }) { return }
        }
    }

    // MARK: Requête

    /// Recherche côté OpenRouter, facturée avec la réponse : 3 recherches par question au plus, comme côté Claude.
    static let webTool: [String: Any] = ["type": "openrouter:web_search", "parameters": ["max_uses": 3, "max_results": 5]]

    static func requestBody(model: String, messages: [[String: Any]], tools: [[String: Any]], effort: String) -> [String: Any] {
        [
            "model": model,
            "stream": true,
            "max_tokens": 16000, // plafond seulement : réflexion + programme d'une figure 3D dépassent vite 4096
            "reasoning": ["effort": effort],
            "messages": messages,
            "tools": tools,
            // Même clé à chaque question : OpenRouter garde le même fournisseur, donc le cache de la consigne et des outils.
            "prompt_cache_key": "heyzo-brain",
        ]
    }

    /// {name, description, input_schema} (format Anthropic) vers le format function. Le reste (eager_input_streaming) tombe.
    static func function(_ definition: [String: Any]) -> [String: Any] {
        ["type": "function", "function": [
            "name": definition["name"] ?? "",
            "description": definition["description"] ?? "",
            "parameters": definition["input_schema"] ?? ["type": "object", "properties": [String: Any]()],
        ] as [String: Any]]
    }

    static let effortRank = ["minimal", "low", "medium", "high"]
    /// Le premier étage peut baisser l'effort choisi (low pour montrer un bouton), jamais le monter.
    static func effort(base: String, override: String?) -> String {
        guard let override, let wanted = effortRank.firstIndex(of: override), let ceiling = effortRank.firstIndex(of: base) else { return base }
        return effortRank[min(wanted, ceiling)]
    }

    private func streamOnce(body: [String: Any], snapshots: [ScreenSnapshot], onText: @escaping (String) -> Void,
                            onTool: @escaping (String) -> Void) async throws -> OpenRouterStream {
        var request = URLRequest(url: URL(string: "\(AppSettings.openRouterBaseURL)/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Hey Zo", forHTTPHeaderField: "X-Title")
        request.httpBody = try AnthropicAPIBrain.encode(body) // clés triées : même préfixe, mêmes octets, le cache tient
        request.timeoutInterval = 30

        let started = Date()
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errorBody = ""
            for try await line in bytes.lines { errorBody += line }
            throw BrainError.http(http.statusCode, String(errorBody.prefix(300)))
        }

        var stream = OpenRouterStream()
        var lastPing = Date.distantPast
        var firstWord = false
        for try await line in bytes.lines {
            // Réflexion silencieuse : OpenRouter envoie « : OPENROUTER PROCESSING ». Toute ligne compte comme signe de vie,
            // sinon le chien de garde de 25 s coupe une réflexion longue.
            if Date().timeIntervalSince(lastPing) > 2 { lastPing = Date(); onTool("") }
            let (text, pieces) = try stream.consume(line)
            if !text.isEmpty {
                if !firstWord { firstWord = true; Log.write("OpenRouter : 1er mot en \(String(format: "%.2f", Date().timeIntervalSince(started))) s") }
                onText(text)
            }
            for (index, piece) in pieces {
                guard let call = stream.calls[index], call.name == "carte" || call.name == "figure_3d" else { continue }
                if piece.contains("\\n") { AppTools.feed(name: call.name, id: call.id, json: call.arguments, snapshots: snapshots, onText: onText) } // une ligne de plus
            }
        }
        if stream.finishReason == "error" { throw BrainError.http(502, "flux OpenRouter terminé en erreur") }
        let usage = stream.tokenUsage
        let searches = ((stream.usage["server_tool_use"] as? [String: Any])?["web_search_requests"] as? Int) ?? 0
        Log.write("OpenRouter : \(String(format: "%.2f", Date().timeIntervalSince(started))) s, fin \(stream.finishReason), entrée \(usage["input_tokens"] ?? 0), "
                  + "cache lu \(usage["cache_read_input_tokens"] ?? 0), cache écrit \(usage["cache_creation_input_tokens"] ?? 0), sortie \(usage["output_tokens"] ?? 0)"
                  + (searches > 0 ? ", recherches web \(searches)" : "")
                  + (stream.cost.map { String(format: ", coût %.4f $", $0) } ?? ""))
        Spend.shared.add(usage, model: model, cost: stream.cost)
        stream.citations.forEach(WebSources.shared.cited)
        return stream
    }
}

/// Lecture d'un flux Chat Completions, ligne SSE par ligne SSE. À part pour que le selftest la vérifie sans réseau.
struct OpenRouterStream {
    struct Call { var id = "", name = "", arguments = "" }
    private(set) var text = ""
    /// Rangés par index : les morceaux d'arguments d'un appel arrivent avec son index, pas son id.
    private(set) var calls: [Int: Call] = [:]
    private(set) var finishReason = ""
    private(set) var usage: [String: Any] = [:]
    private(set) var citations: [String] = []

    /// Renvoie le texte nouveau et les morceaux d'arguments reçus (index de l'appel, morceau).
    /// Commentaires, lignes vides et [DONE] ne donnent rien. Une erreur en plein flux (HTTP 200) est levée.
    mutating func consume(_ line: String) throws -> (text: String, pieces: [(Int, String)]) {
        guard line.hasPrefix("data: "), let data = line.dropFirst(6).data(using: .utf8),
              let chunk = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ("", []) }
        if let error = chunk["error"] as? [String: Any] {
            throw BrainError.http(error["code"] as? Int ?? 502, error["message"] as? String ?? "erreur de flux")
        }
        if let usage = chunk["usage"] as? [String: Any] { self.usage = usage }
        guard let choice = (chunk["choices"] as? [[String: Any]])?.first else { return ("", []) }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        let delta = choice["delta"] as? [String: Any] ?? [:]
        for annotation in delta["annotations"] as? [[String: Any]] ?? [] {
            if let url = ((annotation["url_citation"] as? [String: Any])?["url"] ?? annotation["url"]) as? String { citations.append(url) }
        }
        var pieces: [(Int, String)] = []
        for part in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let index = part["index"] as? Int ?? 0
            var call = calls[index] ?? Call()
            if let id = part["id"] as? String, !id.isEmpty { call.id = id }
            let function = part["function"] as? [String: Any] ?? [:]
            if let name = function["name"] as? String, !name.isEmpty { call.name = name }
            let piece = function["arguments"] as? String ?? ""
            call.arguments += piece
            calls[index] = call
            pieces.append((index, piece))
        }
        let piece = delta["content"] as? String ?? ""
        text += piece
        return (piece, pieces)
    }

    /// Les jetons aux noms d'Anthropic, pour Spend et le journal. Les jetons relus ou écrits en cache sont comptés dans prompt_tokens.
    var tokenUsage: [String: Int] {
        let details = usage["prompt_tokens_details"] as? [String: Any]
        let cached = details?["cached_tokens"] as? Int ?? 0
        let written = details?["cache_write_tokens"] as? Int ?? 0
        return ["input_tokens": max(0, (usage["prompt_tokens"] as? Int ?? 0) - cached - written),
                "cache_read_input_tokens": cached, "cache_creation_input_tokens": written,
                "output_tokens": usage["completion_tokens"] as? Int ?? 0]
    }

    /// Le prix exact facturé par OpenRouter (recherche web comprise), quand il est dans la réponse.
    var cost: Double? { (usage["cost"] as? NSNumber)?.doubleValue }
}
