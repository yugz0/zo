import Foundation

/// Notion en lecture seule, par l'API officielle et un jeton d'intégration interne créé par l'utilisateur.
/// L'intégration ne voit que les pages partagées avec elle (menu ••• de la page, Connexions).
enum Notion {
    private static let version = "2022-06-28"

    static func search(_ query: String) async throws -> String {
        let json = try await call("search", body: ["query": query, "page_size": 10])
        let found = titles(fromSearch: json)
        return found.isEmpty ? "Rien trouvé pour « \(query) » dans les pages partagées avec l'intégration Notion." : found
    }

    static func read(_ id: String) async throws -> String {
        let clean = id.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, clean.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { throw ConnectorError.badInput("identifiant de page invalide") }
        let json = try await call("blocks/\(clean)/children?page_size=100", body: nil)
        let text = Self.text(fromBlocks: json)
        return text.isEmpty ? "La page est vide (ou n'a que des éléments que je ne sais pas lire)." : String(text.prefix(8000))
    }

    private static func call(_ path: String, body: [String: Any]?) async throws -> [String: Any] {
        guard let token = Secrets.read(.notionToken) else { throw ConnectorError.badInput("aucun jeton Notion enregistré") }
        var request = URLRequest(url: URL(string: "https://api.notion.com/v1/\(path)")!, timeoutInterval: 10)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(version, forHTTPHeaderField: "Notion-Version")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            Log.write("notion : statut \(status)")
            throw ConnectorError.badInput(explain(status))
        }
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    static func explain(_ status: Int) -> String {
        switch status {
        case 401: return "Notion refuse le jeton : recolle-le dans Réglages, Intégrations."
        case 403, 404: return "Cette page n'est pas partagée avec l'intégration Notion (menu ••• de la page, Connexions)."
        case 429: return "Notion limite les appels, réessaie dans un instant."
        default: return "Notion a répondu \(status)."
        }
    }

    /// Une ligne par résultat : titre, identifiant (pour notion_lire), date de modification.
    static func titles(fromSearch json: [String: Any]) -> String {
        let results = json["results"] as? [[String: Any]] ?? []
        return results.compactMap { item -> String? in
            guard let id = item["id"] as? String else { return nil }
            var title = plain(item["title"])
            if title.isEmpty, let properties = item["properties"] as? [String: [String: Any]] {
                title = plain(properties.values.first { $0["type"] as? String == "title" }?["title"])
            }
            let kind = item["object"] as? String == "database" ? "base" : "page"
            let edited = (item["last_edited_time"] as? String)?.prefix(10) ?? ""
            return "- \(title.isEmpty ? "Sans titre" : title) (\(kind), id \(id), modifiée le \(edited))"
        }.joined(separator: "\n")
    }

    /// Texte des blocs d'une page, une ligne par bloc (titres, listes, cases à cocher, citations…).
    static func text(fromBlocks json: [String: Any]) -> String {
        let blocks = json["results"] as? [[String: Any]] ?? []
        return blocks.compactMap { block -> String? in
            guard let type = block["type"] as? String, let content = block[type] as? [String: Any] else { return nil }
            let line = plain(content["rich_text"])
            if type == "child_page" { return "[sous-page] \(content["title"] as? String ?? "") (id \(block["id"] as? String ?? ""))" }
            guard !line.isEmpty else { return nil }
            switch type {
            case "heading_1": return "# " + line
            case "heading_2": return "## " + line
            case "heading_3": return "### " + line
            case "bulleted_list_item", "numbered_list_item": return "- " + line
            case "to_do": return (content["checked"] as? Bool == true ? "[x] " : "[ ] ") + line
            default: return line
            }
        }.joined(separator: "\n")
    }

    private static func plain(_ richText: Any?) -> String {
        (richText as? [[String: Any]] ?? []).compactMap { $0["plain_text"] as? String }.joined()
    }
}
