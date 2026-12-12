import Foundation

/// Moteur Codex des tâches de fond (phase 4) : `codex exec` sur OpenRouter, avec le cerveau choisi dans Réglages.
/// CODEX_HOME est à Zo (Application Support/HeyZo/codex) : ton ~/.codex (serveurs MCP, hooks, AGENTS.md) ne fuit pas,
/// les skills de ~/.agents ne sont pas listés, et les fonctions qui parlent à OpenAI (apps, plugins, mémoires) sont coupées.
/// La clé OpenRouter passe par l'environnement du processus, jamais par un fichier.
enum CodexEngine {
    static let home = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/codex", isDirectory: true)
    static let keyVariable = "HEYZO_OPENROUTER_KEY"

    static func findExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// config.toml de Zo (fonction pure, testée dans SelfTest). Bac à sable : écriture dans le dossier de la tâche
    /// seulement, commandes sans réseau ; le web passe par la recherche de Codex.
    nonisolated static func config(model: String, effort: String, composioURL: String? = nil) -> String {
        // Composio : la clé passe par la variable d'environnement, comme celle d'OpenRouter.
        let composio = composioURL.map {
            "[mcp_servers.\(Composio.serverName)]\nurl = \"\($0)\"\nenv_http_headers = { \"x-api-key\" = \"\(Composio.keyVariable)\" }\n\n"
        } ?? ""
        return """
        model = "\(model)"
        model_provider = "openrouter"
        model_reasoning_effort = "\(effort)"
        sandbox_mode = "workspace-write"
        approval_policy = "never"
        web_search = "live"

        [model_providers.openrouter]
        name = "OpenRouter"
        base_url = "https://openrouter.ai/api/v1"
        env_key = "\(keyVariable)"
        wire_api = "responses"

        [skills]
        include_instructions = false

        [features]
        memories = false
        apps = false
        plugins = false
        remote_plugin = false
        computer_use = false
        browser_use = false
        browser_use_external = false
        in_app_browser = false
        hooks = false
        image_generation = false
        multi_agent = false
        goals = false
        tool_suggest = false
        skill_search = false
        skill_mcp_dependency_install = false
        personality = false

        """ + composio
    }

    /// Écrit la configuration et renvoie l'environnement du processus, ou nil sans clé OpenRouter.
    @MainActor static func prepare() -> [String: String]? {
        guard let key = Secrets.read(.openRouterAPIKey), !key.isEmpty else { return nil }
        let choice = AppSettings.brainChoice
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let composio = Composio.savedURL
        let written = (try? config(model: choice.model, effort: choice.effort ?? "medium", composioURL: composio)
            .write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)) != nil
        guard written else { return nil }
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = home.path
        environment[keyVariable] = key
        if composio != nil { environment[Composio.keyVariable] = Composio.key }
        return environment
    }

    /// Une ligne du flux `--json`, réduite à ce que Jobs en fait.
    struct Event: Equatable {
        var thread: String?
        var activity: String?
        var message: String?
        var usage: [String: Int]?
        var searched = false
        var failure: String?
    }

    /// Lit une ligne du flux (fonction pure, testée dans SelfTest). Les avertissements (`item.type = error`,
    /// « Reconnecting… ») ne comptent pas : seul `turn.failed` fait échouer la tâche.
    nonisolated static func event(_ line: String) -> Event? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        var event = Event()
        switch type {
        case "thread.started":
            event.thread = object["thread_id"] as? String
        case "turn.completed":
            let usage = object["usage"] as? [String: Any] ?? [:]
            event.usage = usage.compactMapValues { $0 as? Int }
        case "turn.failed":
            event.failure = ((object["error"] as? [String: Any])?["message"] as? String) ?? "échec"
        case "item.started", "item.updated", "item.completed":
            guard let item = object["item"] as? [String: Any] else { return nil }
            switch item["type"] as? String {
            case "agent_message":
                guard type == "item.completed" else { return nil }
                event.message = item["text"] as? String
            case "command_execution": event.activity = "lance une commande"
            case "file_change": event.activity = "écrit"
            case "web_search":
                event.activity = "cherche sur le web"
                event.searched = type == "item.completed"
            case "mcp_tool_call": event.activity = "utilise un outil"
            case "reasoning": event.activity = "réfléchit"
            case "todo_list":
                let steps = item["items"] as? [[String: Any]] ?? []
                let done = steps.filter { $0["completed"] as? Bool == true }.count
                event.activity = steps.isEmpty ? "planifie" : "étape \(min(done + 1, steps.count)) sur \(steps.count)"
            default: return nil
            }
        default: return nil
        }
        return event
    }

    /// Coût d'un tour en dollars. Chez Codex, input_tokens compte aussi les jetons relus du cache.
    nonisolated static func dollars(_ usage: [String: Int], searches: Int, model: String) -> Double? {
        let cached = usage["cached_input_tokens"] ?? 0
        return Spend.dollars(["input_tokens": max(0, (usage["input_tokens"] ?? 0) - cached),
                              "cache_read_input_tokens": cached,
                              "output_tokens": usage["output_tokens"] ?? 0,
                              "web_search_requests": searches], model: model)
    }
}
