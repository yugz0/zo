import Foundation

/// Un connecteur MCP ajouté par l'utilisateur (Réglages, Intégrations) : une adresse (HTTP « streamable ») ou une commande
/// (stdio, lancée par zsh pour avoir le PATH de npx), jeton facultatif au trousseau (Secrets.Key.mcp(id)).
struct MCPServer: Codable, Identifiable, Equatable {
    struct Tool: Codable, Equatable { let name, description, schema: String; let readOnly: Bool }
    var id = String(UUID().uuidString.prefix(6)).lowercased()
    var name: String
    /// https://… ou ligne de commande.
    var address: String
    /// Commande : variable d'environnement qui reçoit le jeton (ex. GITHUB_PERSONAL_ACCESS_TOKEN).
    var tokenVariable: String?
    var enabled = true
    var tools: [Tool] = []

    var isCommand: Bool { !address.lowercased().hasPrefix("http") }
    /// Nom court pour les outils et la config des tâches : lettres et chiffres, 12 au plus.
    var slug: String {
        let clean = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased().filter { $0.isLetter || $0.isNumber }
        return clean.isEmpty ? id : String(clean.prefix(12))
    }
}

/// Les connecteurs MCP perso : leurs outils sont listés une fois (Ajouter, Actualiser) et gardés dans mcp.json ;
/// le cerveau les voit sous le nom mcp_<serveur>_<outil>, les tâches de fond aussi (--mcp-config).
enum CustomMCP {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/mcp.json")

    static var servers: [MCPServer] {
        get { (try? JSONDecoder().decode([MCPServer].self, from: Data(contentsOf: url))) ?? [] }
        set {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(newValue).write(to: url, options: .atomic)
        }
    }

    static func token(_ server: MCPServer) -> String? { Secrets.read(.mcp(server.id)).flatMap { $0.isEmpty ? nil : $0 } }

    /// Nom d'outil accepté par les API (lettres, chiffres, _ et -, 64 au plus) (fonction pure, testée).
    static func toolName(_ server: MCPServer, _ tool: String) -> String {
        String(("mcp_\(server.slug)_" + tool.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }).prefix(64))
    }

    static var toolSpecs: [ToolSpec] { servers.filter(\.enabled).flatMap { server in server.tools.map { spec(server, $0) } } }

    /// Outil pour le cerveau ; un outil qui peut écrire reçoit le paramètre accord (fonction pure, testée).
    static func spec(_ server: MCPServer, _ tool: MCPServer.Tool) -> ToolSpec {
        var schema = (try? JSONSerialization.jsonObject(with: Data(tool.schema.utf8)) as? [String: Any]) ?? [:]
        if schema["type"] == nil { schema["type"] = "object" }
        var description = "[\(server.name)] \(tool.description)"
        if !tool.readOnly {
            var properties = schema["properties"] as? [String: Any] ?? [:]
            properties["accord"] = ["type": "boolean", "description": "true seulement si l'utilisateur a dit oui à cette action précise"]
            schema["properties"] = properties
            description += " Peut modifier quelque chose : dis d'abord à l'utilisateur ce que tu vas faire, demande son oui, puis appelle avec accord: true."
        }
        return ToolSpec(name: toolName(server, tool.name), description: String(description.prefix(1000)), inputSchema: schema,
                        activity: "Je passe par \(server.name)…")
    }

    /// Outils lus dans le résultat de tools/list ; readOnlyHint absent = peut écrire (fonction pure, testée).
    static func parseTools(_ result: [String: Any]) -> [MCPServer.Tool] {
        (result["tools"] as? [[String: Any]] ?? []).compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            let schema = (item["inputSchema"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let readOnly = (item["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true
            return MCPServer.Tool(name: name, description: String((item["description"] as? String ?? name).prefix(600)), schema: schema, readOnly: readOnly)
        }
    }

    static func find(_ name: String) -> (MCPServer, MCPServer.Tool)? {
        for server in servers where server.enabled {
            if let tool = server.tools.first(where: { toolName(server, $0.name) == name }) { return (server, tool) }
        }
        return nil
    }

    static func call(_ name: String, input: [String: Any]) async throws -> (text: String, isError: Bool) {
        guard let (server, tool) = find(name) else { return ("Outil MCP inconnu, actualise le connecteur dans Réglages, Intégrations.", true) }
        var arguments = input
        let approved = arguments.removeValue(forKey: "accord") as? Bool == true
        if !tool.readOnly && !approved {
            return ("Pas exécuté : \(tool.name) peut modifier quelque chose. Dis à l'utilisateur ce que tu vas faire, demande son oui, puis rappelle avec accord: true.", false)
        }
        Log.write("mcp \(server.slug) : \(tool.name)")
        let message = try await MCPPool.shared.connection(for: server).request("tools/call", ["name": tool.name, "arguments": arguments])
        return ComposioMCP.toolResult(message, source: server.name)
    }

    /// Liste les outils du serveur et les garde. Renvoie leur nombre.
    @discardableResult
    static func refresh(_ id: String) async throws -> Int {
        guard let server = servers.first(where: { $0.id == id }) else { return 0 }
        await MCPPool.shared.drop(id) // adresse ou jeton peut-être changés
        let message = try await MCPPool.shared.connection(for: server).request("tools/list", [:])
        if let error = message["error"] as? [String: Any] { throw ConnectorError.badInput(error["message"] as? String ?? "tools/list refusé") }
        let tools = parseTools(message["result"] as? [String: Any] ?? [:])
        var list = servers
        if let index = list.firstIndex(where: { $0.id == id }) { list[index].tools = tools; servers = list }
        Log.write("mcp \(server.slug) : \(tools.count) outil(s) listé(s)")
        return tools.count
    }

    static func remove(_ id: String) async {
        servers = servers.filter { $0.id != id }
        Secrets.delete(.mcp(id))
        await MCPPool.shared.drop(id)
    }

    // MARK: Tâches de fond

    /// Variable d'environnement du jeton pour Claude Code (jamais dans les arguments).
    static func jobVariable(_ server: MCPServer) -> String { "HEYZO_MCP_" + server.id.uppercased() }

    /// Serveurs pour --mcp-config des tâches, et l'environnement qui porte les jetons (fonction pure, testée).
    static func jobServers(_ servers: [MCPServer], tokens: [String: String]) -> (servers: [String: Any], environment: [String: String]) {
        var config: [String: Any] = [:], environment: [String: String] = [:]
        for server in servers where server.enabled {
            let token = tokens[server.id]
            if let token { environment[jobVariable(server)] = token }
            let reference = "${\(jobVariable(server))}"
            if server.isCommand {
                var entry: [String: Any] = ["command": "/bin/zsh", "args": ["-lc", server.address]]
                if token != nil, let variable = server.tokenVariable, !variable.isEmpty { entry["env"] = [variable: reference] }
                config["mcp_" + server.slug] = entry
            } else {
                var entry: [String: Any] = ["type": "http", "url": server.address]
                if token != nil { entry["headers"] = ["Authorization": "Bearer " + reference] }
                config["mcp_" + server.slug] = entry
            }
        }
        return (config, environment)
    }
}

/// Une connexion par serveur, gardée tant que l'app tourne.
actor MCPPool {
    static let shared = MCPPool()
    private var connections: [String: MCPConnection] = [:]

    func connection(for server: MCPServer) -> MCPConnection {
        if let existing = connections[server.id] { return existing }
        let connection = MCPConnection(server: server, token: CustomMCP.token(server))
        connections[server.id] = connection
        return connection
    }

    func drop(_ id: String) async {
        await connections.removeValue(forKey: id)?.close()
    }
}

/// Client MCP d'un serveur : initialize une fois, puis des requêtes JSON-RPC, en HTTP ou sur l'entrée et la sortie
/// d'un processus (une ligne JSON par message).
actor MCPConnection {
    private static let protocolVersion = "2025-06-18"
    let server: MCPServer
    private let token: String?
    private var initialized = false
    private var nextID = 0
    private var session: String?
    private var process: Process?
    private var input: FileHandle?
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]

    init(server: MCPServer, token: String?) { self.server = server; self.token = token }

    func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        if !initialized {
            _ = try await send("initialize", ["protocolVersion": Self.protocolVersion, "capabilities": [:] as [String: Any],
                                              "clientInfo": ["name": "HeyZo", "version": "1"]])
            _ = try await send("notifications/initialized", nil)
            initialized = true
        }
        return try await send(method, params) ?? [:]
    }

    func close() {
        process?.terminate()
        process = nil
        failAll("connexion fermée")
    }

    private func send(_ method: String, _ params: [String: Any]?) async throws -> [String: Any]? {
        let notification = method.hasPrefix("notifications/")
        nextID += 1
        let id = nextID
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { message["params"] = params }
        if !notification { message["id"] = id }
        return server.isCommand ? try await sendLine(message, id: notification ? nil : id) : try await post(message, id: notification ? nil : id)
    }

    // MARK: HTTP

    private func post(_ message: [String: Any], id: Int?) async throws -> [String: Any]? {
        guard let url = URL(string: server.address) else { throw ConnectorError.badInput("adresse MCP invalide") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if message["method"] as? String != "initialize" { request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        if let value = http?.value(forHTTPHeaderField: "Mcp-Session-Id") { session = value }
        let status = http?.statusCode ?? 0
        if status == 404 && session != nil { session = nil; initialized = false } // session expirée : la prochaine requête repart
        guard (200..<300).contains(status) else {
            throw ConnectorError.badInput(status == 401 || status == 403 ? "jeton refusé par \(server.name) (\(status))" : "\(server.name) répond \(status)")
        }
        guard let id else { return nil }
        guard let reply = ComposioMCP.rpcResponse(data, contentType: http?.value(forHTTPHeaderField: "Content-Type") ?? "", id: id) else {
            throw ConnectorError.badInput("réponse MCP illisible")
        }
        return reply
    }

    // MARK: Commande (stdio)

    private func sendLine(_ message: [String: Any], id: Int?) async throws -> [String: Any]? {
        try startIfNeeded()
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        guard let id else { input?.write(data); return nil }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            input?.write(data)
            Task { try? await Task.sleep(nanoseconds: 30_000_000_000); self.fail(id, "\(server.name) ne répond pas en 30 s") }
        }
    }

    private func startIfNeeded() throws {
        guard process == nil else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", server.address]
        var environment = ProcessInfo.processInfo.environment
        if let token, let variable = server.tokenVariable, !variable.isEmpty { environment[variable] = token }
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let reader = LineReader()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            for line in reader.lines(adding: handle.availableData) { Task { await self.deliver(line) } }
        }
        process.terminationHandler = { _ in Task { await self.ended() } }
        try process.run()
        self.process = process
        input = stdin.fileHandleForWriting
        Log.write("mcp \(server.slug) : commande lancée")
    }

    private func deliver(_ line: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let id = (object["id"] as? Int) ?? (object["id"] as? String).flatMap(Int.init)
        if let id, let continuation = pending.removeValue(forKey: id) { continuation.resume(returning: object) }
    }

    private func fail(_ id: Int, _ reason: String) {
        pending.removeValue(forKey: id)?.resume(throwing: ConnectorError.badInput(reason))
    }

    private func failAll(_ reason: String) {
        for id in Array(pending.keys) { fail(id, reason) }
    }

    private func ended() {
        process = nil
        input = nil
        initialized = false
        failAll("la commande de \(server.name) s'est arrêtée")
    }
}

/// Découpe la sortie d'un processus en lignes complètes (appelé hors de l'acteur, d'où le verrou).
final class LineReader: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()

    func lines(adding data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeSubrange(buffer.startIndex...newline)
            if !line.isEmpty { lines.append(line) }
        }
        return lines
    }
}
