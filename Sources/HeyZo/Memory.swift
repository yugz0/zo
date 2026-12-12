import Foundation

/// Mémoire de Zo (recall, save_memory, forget_memory de HeyClicky) : des faits courts sur l'utilisateur, gardés sur ce Mac
/// dans memoire.json, cherchés par mots communs. Rien ne part ailleurs qu'au cerveau, avec la question qui en a besoin.
enum Memory {
    struct Fact: Codable, Equatable { let id: String; let text: String; let date: Date }

    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/memoire.json")
    static let limit = 300

    static var facts: [Fact] { (try? JSONDecoder().decode([Fact].self, from: Data(contentsOf: url))) ?? [] }

    static func store(_ facts: [Fact]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(facts.prefix(limit))).write(to: url, options: .atomic)
    }

    /// Mots qui comptent (4 lettres ou plus, sans accents ni casse).
    static func words(_ text: String) -> Set<String> {
        Set(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 4 })
    }

    /// Les faits qui partagent le plus de mots avec la requête, 8 au plus ; requête vide = les plus récents (fonction pure, testée).
    static func recall(_ query: String, in facts: [Fact]) -> [Fact] {
        let wanted = words(query)
        guard !wanted.isEmpty else { return Array(facts.prefix(8)) }
        return facts.map { ($0, words($0.text).intersection(wanted).count) }.filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }.prefix(8).map(\.0)
    }

    /// Ajoute un fait (le plus récent d'abord) ; un fait déjà su n'est pas doublé (fonction pure, testée).
    static func saving(_ text: String, to facts: [Fact], now: Date = Date()) -> (facts: [Fact], new: Bool) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = words(clean)
        guard !clean.isEmpty else { return (facts, false) }
        if facts.contains(where: { words($0.text) == folded }) { return (facts, false) }
        return ([Fact(id: String(UUID().uuidString.prefix(6)).lowercased(), text: String(clean.prefix(300)), date: now)] + facts, true)
    }

    /// Retire le fait désigné par son identifiant, ou celui qui ressemble le plus à la phrase (fonction pure, testée).
    static func forgetting(_ target: String, in facts: [Fact]) -> (facts: [Fact], removed: Fact?) {
        let key = target.trimmingCharacters(in: .whitespaces).lowercased()
        let found = facts.first { $0.id == key } ?? recall(target, in: facts).first
        guard let found else { return (facts, nil) }
        return (facts.filter { $0.id != found.id }, found)
    }

    // MARK: Outils du cerveau

    static func recallTool(_ query: String) -> String {
        let found = recall(query, in: facts)
        guard !found.isEmpty else { return "Rien en mémoire sur ça." }
        return found.map { "- [\($0.id)] \($0.text)" }.joined(separator: "\n")
    }

    static func saveTool(_ text: String) -> String {
        let result = saving(text, to: facts)
        guard result.new else { return text.trimmingCharacters(in: .whitespaces).isEmpty ? "Rien à retenir." : "Je le savais déjà." }
        store(result.facts)
        Log.write("mémoire : retenu « \(text.prefix(80)) »")
        return "Retenu."
    }

    static func forgetTool(_ target: String) -> String {
        let result = forgetting(target, in: facts)
        guard let removed = result.removed else { return "Je n'ai rien de tel en mémoire." }
        store(result.facts)
        Log.write("mémoire : oublié « \(removed.text.prefix(80)) »")
        return "Oublié : \(removed.text)"
    }
}

/// Compaction locale de la conversation (HeyClicky la fait au-delà d'un seuil) : passé 12 échanges, Haiku résume
/// les plus anciens en quelques lignes ; le résumé part au cerveau avec les 3 derniers échanges.
enum Compaction {
    static let threshold = 12
    static let keep = 4

    /// Échanges à résumer et échanges gardés tels quels, ou nil sous le seuil (fonction pure, testée).
    static func split(_ turns: [ConversationTurn]) -> (old: [ConversationTurn], kept: [ConversationTurn])? {
        guard turns.count > threshold else { return nil }
        return (Array(turns.dropLast(keep)), Array(turns.suffix(keep)))
    }

    /// Échange de tête qui porte le résumé, pour n'importe quel cerveau.
    static func turn(_ summary: String) -> ConversationTurn {
        ConversationTurn(userText: "(résumé de notre conversation plus tôt)", assistantText: summary)
    }

    /// Résumé par Haiku (environ un dixième de centime). Sans clé Anthropic ou en échec : nil, rien n'est perdu
    /// (l'historique garde ses échanges, seuls les 3 derniers partent au cerveau comme avant).
    static func summarize(_ turns: [ConversationTurn], previous: String?) async -> String? {
        guard let key = Secrets.read(.anthropicAPIKey) else { return nil }
        let transcript = turns.map { "Utilisateur : \($0.userText)\nZo : \($0.assistantText)" }.joined(separator: "\n")
        let body: [String: Any] = [
            "model": FrontBrain.model, "max_tokens": 400,
            "system": "Résume cette conversation entre l'utilisateur et son assistant Zo en 5 lignes au plus, en français : les sujets, ce qui a été décidé ou trouvé, les chiffres et noms utiles pour la suite. Pas de phrase d'introduction.",
            "messages": [["role": "user", "content": (previous.map { "Résumé précédent : \($0)\n\n" } ?? "") + transcript]],
        ]
        var request = URLRequest(url: URL(string: "\(AppSettings.anthropicBaseURL)/v1/messages")!)
        request.httpMethod = "POST"
        for (name, value) in AppSettings.anthropicHeaders(apiKey: key) { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]] else {
            Log.write("compaction : échec, conversation gardée telle quelle")
            return nil
        }
        let summary = blocks.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        Log.write("compaction : \(turns.count) échanges résumés en \(summary.count) caractères")
        return summary.isEmpty ? nil : summary
    }
}

/// Captures gardées dans l'historique (réglage Général, coupé par défaut) : une image par question, dans HeyZo/captures.
enum Captures {
    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/captures", isDirectory: true)
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "keepCaptures") }
        set { UserDefaults.standard.set(newValue, forKey: "keepCaptures") }
    }

    static func save(_ jpeg: Data, for id: UUID) -> String? {
        let name = id.uuidString + ".jpg"
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try? jpeg.write(to: folder.appendingPathComponent(name))) != nil ? name : nil
    }

    /// Efface les images que l'historique ne cite plus (historique effacé ou au-delà de 200 questions).
    static func prune(keeping history: [InteractionRecord]) {
        let kept = Set(history.compactMap(\.capture))
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !kept.contains(file) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
    }
}

/// Préchauffe à l'appui : ouvre la connexion TLS vers l'API du cerveau pendant que l'utilisateur parle (gratuit, une requête HEAD),
/// pour que la vraie requête parte sur une connexion déjà ouverte. Une fois par minute au plus.
enum Prewarm {
    private static var last = Date.distantPast

    static func connections() {
        guard Date().timeIntervalSince(last) > 60 else { return }
        last = Date()
        var hosts: [String] = []
        if Secrets.read(.anthropicAPIKey) != nil { hosts.append(AppSettings.anthropicBaseURL) }
        if Secrets.read(.openRouterAPIKey) != nil { hosts.append(AppSettings.openRouterBaseURL) }
        for host in hosts {
            guard let url = URL(string: host) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            URLSession.shared.dataTask(with: request).resume()
        }
    }
}
