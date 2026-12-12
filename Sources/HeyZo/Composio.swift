import Foundation

/// Composio (phase 5) : les apps de l'utilisateur (Gmail, Google Agenda, Drive, Slack…) derrière une seule clé.
/// Une session Composio (POST /api/v3.1/tool_router/session) donne une URL MCP. Les tâches de fond la passent à
/// Claude Code (--mcp-config, la clé par l'environnement), le cerveau l'appelle par le petit client MCP plus bas.
/// Les apps se connectent chez Composio (lien OAuth), jamais dans Zo. Gratuit jusqu'à 10 000 appels par mois.
enum Composio {
    static let api = "https://backend.composio.dev/api/v3.1"
    /// Identifiant de l'utilisateur chez Composio : toutes ses connexions y sont rangées.
    static let userID = "heyzo-user"
    static let keyVariable = "HEYZO_COMPOSIO_KEY"
    /// Nom du serveur MCP chez Claude Code : ses outils s'appellent mcp__composio__….
    static let serverName = "composio"
    private static let sessionDefaults = "composioSession2" // [id, url] : sans la clé, l'URL ne sert à rien (2 : multi-comptes)
    /// Apps proposées dans Réglages (nom affiché, identifiant Composio).
    static let commonApps: [(name: String, slug: String)] = [
        ("Gmail", "gmail"), ("Google Agenda", "googlecalendar"), ("Google Drive", "googledrive"), ("Google Docs", "googledocs"),
        ("Google Sheets", "googlesheets"), ("Notion", "notion"), ("Slack", "slack"), ("Outlook", "outlook"),
    ]

    static var key: String? { Secrets.read(.composioAPIKey).flatMap { $0.isEmpty ? nil : $0 } }

    // MARK: API REST

    private static func call(_ path: String, body: [String: Any]? = nil, method: String? = nil) async throws -> [String: Any] {
        guard let key else { throw ConnectorError.badInput("aucune clé Composio enregistrée") }
        var request = URLRequest(url: URL(string: api + path)!, timeoutInterval: 30)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        if let method { request.httpMethod = method }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (status == 404 || status == 410) && path.hasPrefix("/tool_router/session/") { throw ComposioMCPError.gone }
        guard (200..<300).contains(status) else {
            Log.write("composio : \(path.split(separator: "?").first ?? "") statut \(status)")
            throw ConnectorError.badInput(explain(status, json))
        }
        return json
    }

    nonisolated static func explain(_ status: Int, _ json: [String: Any]) -> String {
        switch status {
        case 401, 403: return "Composio refuse la clé : recolle-la dans Réglages, Intégrations."
        case 429: return "Composio limite les appels (10 000 par mois en gratuit), réessaie plus tard."
        default:
            let message = (json["error"] as? [String: Any])?["message"] as? String
            return "Composio a répondu \(status)" + (message.map { " : \($0)" } ?? ".")
        }
    }

    /// Session Composio, gardée d'un lancement à l'autre (une par clé) ; `fresh` en recrée une si l'ancienne est morte.
    static func session(fresh: Bool = false) async throws -> (id: String, url: URL) {
        if !fresh, let saved = UserDefaults.standard.stringArray(forKey: sessionDefaults), saved.count == 2,
           let url = URL(string: saved[1]) { return (saved[0], url) }
        // Plusieurs comptes par app (Gmail pro et perso…) ; avec deux comptes, l'appel doit dire lequel.
        let json = try await call("/tool_router/session", body: [
            "user_id": userID,
            "multi_account": ["enable": true, "max_accounts_per_toolkit": 5, "require_explicit_selection": true],
        ])
        guard let session = sessionFields(json) else { throw ConnectorError.badInput("Composio n'a pas rendu de session") }
        UserDefaults.standard.set([session.id, session.url.absoluteString], forKey: sessionDefaults)
        Log.write("composio : session \(session.id) créée")
        return session
    }

    static func forgetSession() { UserDefaults.standard.removeObject(forKey: sessionDefaults) }

    /// URL MCP déjà connue, sans réseau (pour Codex, dont la configuration s'écrit sans attendre).
    static var savedURL: String? {
        guard key != nil, let saved = UserDefaults.standard.stringArray(forKey: sessionDefaults), saved.count == 2 else { return nil }
        return saved[1]
    }

    nonisolated static func sessionFields(_ json: [String: Any]) -> (id: String, url: URL)? {
        guard let id = json["session_id"] as? String, !id.isEmpty,
              let text = (json["mcp"] as? [String: Any])?["url"] as? String, let url = URL(string: text) else { return nil }
        return (id, url)
    }

    /// Un compte connecté chez Composio (une app peut en avoir plusieurs : Gmail pro et perso…).
    struct Account: Equatable {
        let id, toolkit: String
        var alias: String?
        var label: String?
        /// Ce qu'on dit à l'utilisateur et au modèle : l'alias, sinon le nom du compte, sinon l'identifiant court.
        var name: String { alias ?? label ?? id }
    }

    private static let lock = NSLock()
    private static var cachedAccounts: [Account]?
    /// Derniers comptes lus (Réglages, démarrage, appels du cerveau) ; nil si jamais lus.
    static var accounts: [Account]? { lock.lock(); defer { lock.unlock() }; return cachedAccounts }
    private static func store(_ change: (inout [Account]?) -> Void) { lock.lock(); change(&cachedAccounts); lock.unlock() }

    /// Comptes du cache, sinon lus chez Composio.
    static func knownAccounts() async -> [Account] {
        if let cached = accounts { return cached }
        return (try? await connectedAccounts()) ?? []
    }

    /// Comptes actifs chez Composio, tous apps confondus.
    @discardableResult
    static func connectedAccounts() async throws -> [Account] {
        let found = activeAccounts(try await call("/connected_accounts?user_ids=\(userID)&statuses=ACTIVE&limit=100"))
        store { $0 = found }
        return found
    }

    nonisolated static func activeAccounts(_ json: [String: Any]) -> [Account] {
        (json["items"] as? [[String: Any]] ?? []).compactMap { item in
            guard (item["status"] as? String ?? "ACTIVE") == "ACTIVE", item["is_disabled"] as? Bool != true,
                  let id = item["id"] as? String, let toolkit = (item["toolkit"] as? [String: Any])?["slug"] as? String else { return nil }
            let value = (item["state"] as? [String: Any])?["val"] as? [String: Any]
            let label = [value?["displayName"], value?["account_id"], item["word_id"]].compactMap { $0 as? String }.first { !$0.isEmpty }
            let alias = (item["alias"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Account(id: id, toolkit: toolkit, alias: alias, label: label)
        }.sorted { ($0.toolkit, $0.name) < ($1.toolkit, $1.name) }
    }

    /// « gmail : pro, perso ; notion : Glint » pour les consignes et les résultats (fonction pure, testée).
    nonisolated static func accountsLine(_ accounts: [Account], toolkits: Set<String>? = nil) -> String {
        let groups = Dictionary(grouping: accounts.filter { toolkits?.contains($0.toolkit) ?? true }, by: \.toolkit)
        return groups.keys.sorted().map { "\($0) : " + groups[$0]!.map(\.name).joined(separator: ", ") }.joined(separator: " ; ")
    }

    /// Lien OAuth de Composio pour connecter un compte d'une app (s'ouvre dans le navigateur), et l'id du compte
    /// en attente, pour suivre la connexion. `alias` (pro, perso…) départage plusieurs comptes de la même app.
    static func connectLink(_ toolkit: String, alias: String = "") async throws -> (url: URL, accountID: String?) {
        let slug = toolkit.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
        guard !slug.isEmpty else { throw ConnectorError.badInput("nom d'app vide") }
        var body: [String: Any] = ["toolkit": slug]
        let alias = alias.trimmingCharacters(in: .whitespaces)
        if !alias.isEmpty { body["alias"] = alias }
        let json = try await withSession { try await call("/tool_router/session/\($0)/link", body: body) }
        guard let text = json["redirect_url"] as? String, let url = URL(string: text) else {
            throw ConnectorError.badInput("Composio n'a pas rendu de lien")
        }
        return (url, (json["connected_account_id"] as? String)?.nilIfEmpty)
    }

    /// true actif, false raté ou expiré, nil encore en attente (fonction pure, testée).
    nonisolated static func linkOutcome(_ status: String?) -> Bool? {
        switch status?.uppercased() {
        case "ACTIVE": return true
        case "FAILED", "EXPIRED", "INACTIVE", "DELETED": return false
        default: return nil
        }
    }

    /// Suit la connexion lancée dans le navigateur : toutes les 3 s, 5 minutes au plus.
    /// Sans id rendu par Composio, attend qu'un nouveau compte de l'app apparaisse.
    static func waitForConnection(_ accountID: String?, toolkit: String) async throws -> Bool {
        let before = Set(await knownAccounts().map(\.id))
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            if let accountID {
                if let done = linkOutcome((try? await call("/connected_accounts/\(accountID)"))?["status"] as? String) { return done }
            } else if (try? await connectedAccounts())?.contains(where: { $0.toolkit == toolkit && !before.contains($0.id) }) == true {
                return true
            }
        }
        return false
    }

    /// Déconnecte un compte chez Composio (ses accès restent révocables depuis Google, Notion…).
    static func remove(_ account: Account) async throws {
        _ = try await call("/connected_accounts/\(account.id)", method: "DELETE")
        store { $0?.removeAll { $0.id == account.id } }
        Log.write("composio : compte \(account.toolkit) retiré")
    }

    /// Appel lié à la session ; si elle a expiré, une session neuve, une fois.
    private static func withSession(_ body: (String) async throws -> [String: Any]) async throws -> [String: Any] {
        do { return try await body(try await session().id) }
        catch ComposioMCPError.gone { return try await body(try await session(fresh: true).id) }
    }

    // MARK: Tâches de fond (Claude Code)

    /// --mcp-config de Claude Code (fonction pure, testée). La clé n'y est pas : Claude Code remplace
    /// ${HEYZO_COMPOSIO_KEY} par la variable d'environnement du processus (vérifié le 15/11 contre un faux serveur).
    nonisolated static func jobConfig(url: String, extra: [String: Any] = [:]) -> String {
        var servers = extra
        servers[serverName] = ["type": "http", "url": url, "headers": ["x-api-key": "${\(keyVariable)}"]]
        return mcpConfig(servers)
    }

    /// {"mcpServers": …} en JSON pour --mcp-config (fonction pure).
    nonisolated static func mcpConfig(_ servers: [String: Any]) -> String {
        let config: [String: Any] = ["mcpServers": servers]
        let data = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: Outils du cerveau

    /// Lecture ou écriture : un outil est en lecture seule si son nom dit lire (GET, LIST, FETCH…) et rien qui écrive.
    /// shortcut: devine au nom de l'outil, à remplacer par les indices readOnlyHint de tools/list si un outil est mal rangé.
    nonisolated static func isReadOnly(_ slug: String) -> Bool {
        let words = Set(slug.uppercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        let reads: Set<String> = ["GET", "LIST", "FETCH", "SEARCH", "FIND", "READ", "RETRIEVE", "QUERY", "VIEW", "LOOKUP", "COUNT"]
        let writes: Set<String> = ["SEND", "CREATE", "DELETE", "REMOVE", "UPDATE", "POST", "REPLY", "FORWARD", "PUBLISH", "PAY",
                                   "TRASH", "MOVE", "ADD", "PATCH", "PUT", "INVITE", "SHARE", "MODIFY", "ARCHIVE", "UPLOAD", "SET",
                                   "INSERT", "EDIT", "WRITE", "SUBMIT", "CANCEL", "ACCEPT", "DECLINE", "MARK", "STAR", "BATCH"]
        return !words.isDisjoint(with: reads) && words.isDisjoint(with: writes)
    }

    static func search(_ need: String) async throws -> (text: String, isError: Bool) {
        let need = need.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !need.isEmpty else { throw ConnectorError.badInput("besoin vide") }
        let result = try await ComposioMCP.shared.call("COMPOSIO_SEARCH_TOOLS",
                                                        ["queries": [["use_case": need]], "session": ["generate_id": true]])
        let known = await knownAccounts()
        return result.isError ? result : (searchSummary(result.text, accounts: known), false)
    }

    /// L'app d'un outil : GMAIL_SEND_EMAIL → gmail, GOOGLECALENDAR_EVENTS_LIST → googlecalendar.
    nonisolated static func toolkit(of slug: String) -> String {
        String(slug.split(separator: "_").first ?? "").lowercased()
    }

    /// Exécute un outil par l'API de la session, qui accepte le compte à utiliser (`account` : alias ou identifiant).
    static func execute(_ slug: String, arguments: [String: Any], account: String?, approved: Bool) async throws -> (text: String, isError: Bool) {
        let slug = slug.trimmingCharacters(in: .whitespaces).uppercased()
        guard !slug.isEmpty, !slug.hasPrefix("COMPOSIO_") else { throw ConnectorError.badInput("donne l'outil d'une app trouvé par composio_chercher") }
        // La garde est dans l'app : sans accord, aucune action qui écrit ne part, quoi que le modèle décide.
        guard isReadOnly(slug) || approved else {
            return ("Pas exécuté : \(slug) écrit chez quelqu'un ou en son nom. Dis à l'utilisateur exactement ce que tu vas faire "
                    + "(compte, destinataire, texte, date) et demande son accord. Rappelle cet outil avec accord: true seulement après son oui.", true)
        }
        let account = account?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        let mine = await knownAccounts().filter { $0.toolkit == toolkit(of: slug) }
        if account == nil, mine.count > 1 {
            return ("Pas exécuté : \(toolkit(of: slug)) a \(mine.count) comptes (\(mine.map(\.name).joined(separator: ", "))). "
                    + "Demande à l'utilisateur lequel s'il ne l'a pas dit, puis rappelle avec compte.", true)
        }
        var body: [String: Any] = ["tool_slug": slug, "arguments": arguments]
        if let account { body["account"] = mine.first { $0.name.caseInsensitiveCompare(account) == .orderedSame }?.id ?? account }
        Log.write("composio : \(slug)\(approved ? " (accord donné)" : "")")
        let json = try await withSession { try await call("/tool_router/session/\($0)/execute", body: body) }
        return executeResult(json)
    }

    /// Résultat de COMPOSIO_SEARCH_TOOLS réduit à ce qui sert au cerveau (fonction pure, testée) :
    /// outils proposés avec leurs paramètres, et apps connectées ou non. Texte brut tronqué si le JSON ne se lit pas.
    nonisolated static func searchSummary(_ text: String, accounts: [Account] = []) -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let data = json["data"] as? [String: Any] else { return String(text.prefix(6000)) }
        var lines: [String] = []
        let results = data["results"] as? [[String: Any]] ?? []
        let schemas = data["tool_schemas"] as? [String: Any] ?? [:]
        let slugs = results.flatMap { ($0["primary_tool_slugs"] as? [String] ?? []) + ($0["related_tool_slugs"] as? [String] ?? []) }
        for slug in NSOrderedSet(array: slugs).array.compactMap({ $0 as? String }).prefix(6) {
            let schema = schemas[slug] as? [String: Any] ?? [:]
            let description = (schema["description"] as? String).map { " : " + String($0.prefix(160)) } ?? ""
            let input = (schema["input_schema"] ?? schema["input_parameters"] ?? schema["parameters"]) as? [String: Any] ?? [:]
            let required = Set(input["required"] as? [String] ?? [])
            let keys = ((input["properties"] as? [String: Any]) ?? [:]).keys
            let names = keys.filter(required.contains).sorted() + keys.filter { !required.contains($0) }.sorted()
            let params = names.prefix(10).map { required.contains($0) ? "\($0) (obligatoire)" : $0 }.joined(separator: ", ")
            lines.append("- \(slug)\(description)\(params.isEmpty ? "" : ". Paramètres : \(params)")")
        }
        for status in data["toolkit_connection_statuses"] as? [[String: Any]] ?? [] {
            guard let toolkit = status["toolkit"] as? String else { continue }
            lines.append(status["has_active_connection"] as? Bool == true ? "\(toolkit) : connecté."
                : "\(toolkit) : PAS connecté. Dis à l'utilisateur de le connecter dans Réglages, Intégrations, bouton Connecter.")
        }
        let toolkits = Set(slugs.map(toolkit(of:)))
        for (app, group) in Dictionary(grouping: accounts.filter { toolkits.contains($0.toolkit) }, by: \.toolkit).sorted(by: { $0.key < $1.key }) where group.count > 1 {
            lines.append("\(app) a plusieurs comptes : \(group.map(\.name).joined(separator: ", ")). Passe compte à composio_executer (celui que l'utilisateur nomme, sinon demande-lui).")
        }
        for step in (results.first?["recommended_plan_steps"] as? [String] ?? []).prefix(4) { lines.append("Étape : \(step)") }
        return lines.isEmpty ? String(text.prefix(6000)) : "Outils trouvés :\n" + lines.joined(separator: "\n")
    }

    /// Réponse de POST /tool_router/session/{id}/execute (fonction pure, testée) : completed, failed ou blocked.
    nonisolated static func executeResult(_ json: [String: Any]) -> (text: String, isError: Bool) {
        switch json["result_type"] as? String {
        case "failed", "blocked":
            let reason = [json["error"], json["message"], json["reason"]].compactMap { $0 as? String }.first { !$0.isEmpty }
            return ("Échec : \(reason ?? "refusé par Composio")", true)
        default:
            if let error = json["error"] as? String, !error.isEmpty { return ("Échec : \(error)", true) }
            let data = (try? JSONSerialization.data(withJSONObject: json["data"] ?? [:], options: [.withoutEscapingSlashes])) ?? Data()
            return (String((String(data: data, encoding: .utf8) ?? "").prefix(8000)), false)
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Client MCP minimal, transport HTTP « streamable » : initialize, puis tools/call. La réponse arrive en JSON
/// ou en flux SSE (lignes data:) ; l'identifiant Mcp-Session-Id du serveur est renvoyé à chaque requête.
actor ComposioMCP {
    static let shared = ComposioMCP()
    private static let protocolVersion = "2025-06-18"
    private var mcpSession: String?
    private var initialized = false
    private var nextID = 0

    func call(_ tool: String, _ arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        do { return try await attempt(tool, arguments, fresh: false) }
        catch ComposioMCPError.gone {
            // Session MCP ou Composio expirée : on repart d'une session neuve, une fois.
            Log.write("composio : session expirée, nouvelle session")
            return try await attempt(tool, arguments, fresh: true)
        }
    }

    private func attempt(_ tool: String, _ arguments: [String: Any], fresh: Bool) async throws -> (text: String, isError: Bool) {
        if fresh { mcpSession = nil; initialized = false }
        let url = try await Composio.session(fresh: fresh).url
        if !initialized {
            _ = try await post(url, method: "initialize", params: [
                "protocolVersion": Self.protocolVersion, "capabilities": [:] as [String: Any],
                "clientInfo": ["name": "HeyZo", "version": "1"],
            ])
            _ = try await post(url, method: "notifications/initialized", params: nil)
            initialized = true
        }
        let message = try await post(url, method: "tools/call", params: ["name": tool, "arguments": arguments])
        return Self.toolResult(message ?? [:])
    }

    /// Envoie un message JSON-RPC ; sans params ni id, c'est une notification (le serveur répond 202, sans corps).
    private func post(_ url: URL, method: String, params: [String: Any]?) async throws -> [String: Any]? {
        guard let key = Composio.key else { throw ConnectorError.badInput("aucune clé Composio enregistrée") }
        let notification = method.hasPrefix("notifications/")
        nextID += 1
        let id = nextID
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { message["params"] = params }
        if !notification { message["id"] = id }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if method != "initialize" { request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let mcpSession { request.setValue(mcpSession, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if let session = http?.value(forHTTPHeaderField: "Mcp-Session-Id") { mcpSession = session }
        if status == 404 || status == 410 { throw ComposioMCPError.gone }
        guard (200..<300).contains(status) else {
            Log.write("composio : MCP \(method) statut \(status)")
            throw ConnectorError.badInput(Composio.explain(status, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]))
        }
        if notification { return nil }
        guard let reply = Self.rpcResponse(data, contentType: http?.value(forHTTPHeaderField: "Content-Type") ?? "", id: id) else {
            throw ConnectorError.badInput("réponse MCP illisible")
        }
        return reply
    }

    /// Trouve la réponse JSON-RPC d'identifiant `id`, en JSON simple, en lot ou dans un flux SSE (fonction pure, testée).
    nonisolated static func rpcResponse(_ body: Data, contentType: String, id: Int) -> [String: Any]? {
        func matches(_ object: Any) -> [String: Any]? {
            let candidates = (object as? [[String: Any]]) ?? [(object as? [String: Any]) ?? [:]]
            return candidates.first { ($0["id"] as? Int) == id || ($0["id"] as? String) == String(id) }
        }
        if contentType.contains("text/event-stream") {
            let text = String(decoding: body, as: UTF8.self)
            var event: [String] = []
            for line in (text + "\n\n").components(separatedBy: "\n").map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }) {
                if line.hasPrefix("data:") { event.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)); continue }
                guard line.isEmpty, !event.isEmpty else { continue }
                if let object = try? JSONSerialization.jsonObject(with: Data(event.joined(separator: "\n").utf8)), let found = matches(object) { return found }
                event = []
            }
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: body)).flatMap(matches)
    }

    /// Texte d'un résultat tools/call, ou l'erreur JSON-RPC (fonction pure, testée).
    nonisolated static func toolResult(_ message: [String: Any], source: String = "Composio") -> (text: String, isError: Bool) {
        if let error = message["error"] as? [String: Any] {
            return ("Échec \(source) : \(error["message"] as? String ?? "erreur \(error["code"] ?? "")")", true)
        }
        let result = message["result"] as? [String: Any] ?? [:]
        let texts = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return (texts.joined(separator: "\n"), result["isError"] as? Bool == true)
    }
}

enum ComposioMCPError: Error { case gone }
