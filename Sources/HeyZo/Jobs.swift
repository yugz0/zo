import AppKit

/// Tâches de fond, le mécanisme des agents de HeyClicky : chaque tâche est un Claude Code (`claude -p`, ton abonnement)
/// ou, si on le choisit (jobEngine = codex), un Codex sur OpenRouter (`codex exec`, voir CodexEngine, payant),
/// lancé à ta demande dans son propre dossier, deux à la fois au plus. Pas de démon ni de tâche récurrente.
/// À la fin, la tâche écrit des balises (protocole de HeyClicky) : SUMMARY dit à voix haute, DONE_TITLE, ARTIFACTS,
/// NEXT_ACTIONS, ANSWER (JSON pour la carte de résultat) ; WAIT_FOR si elle a besoin de toi.
struct JobState: Identifiable, Equatable {
    enum Status: String { case running = "en cours", waiting = "attend ta réponse", done = "terminée", failed = "en échec" }
    enum Engine: String { case codex = "Codex", claude = "Claude Code" }
    let id: String
    var label: String
    let task: String
    let folder: URL
    let engine: Engine
    var status: Status = .running
    /// Dollars dépensés par la tâche (Codex : calculé depuis les jetons de chaque tour ; Claude Code : abonnement, 0).
    var cost = 0.0
    var session: String?
    var summary: String?
    var title: String?
    var artifacts: [String] = []
    var next: [String] = []
    var answer: [String: Any]?
    var question: String?
    /// Pas sur l'écran demandé par la tâche (DEMANDE_PILOTAGE) : elle attend la carte d'accord, pas une réponse.
    var pilot: PilotRequest?
    let started = Date()
    var activity = "démarre"

    static func == (a: JobState, b: JobState) -> Bool {
        a.id == b.id && a.status == b.status && a.summary == b.summary && a.activity == b.activity && a.label == b.label
    }
}

@MainActor final class Jobs {
    static let shared = Jobs()
    static let maxRunning = 2
    /// Un tour qui dure plus que ça est arrêté : borne la dépense, le flux ne donne les jetons qu'en fin de tour.
    static let maxTurn: TimeInterval = 20 * 60
    /// Plafond en dollars par tâche, vérifié entre les tours (défaut 0,20 $, clé UserDefaults jobCostCap).
    /// shortcut: pas de coupure au milieu d'un tour (seulement maxTurn) ; lire les token_count du rollout
    /// dans CodexEngine.home/sessions si un tour dépasse un jour le plafond à lui seul.
    static var costCap: Double {
        let value = UserDefaults.standard.double(forKey: "jobCostCap")
        return value > 0 ? value : 0.20
    }
    static var prefersCodex: Bool { UserDefaults.standard.string(forKey: "jobEngine") == "codex" }
    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/jobs", isDirectory: true)

    /// Fin d'une tâche (ou question de sa part) : Companion la dit et montre la carte.
    var onUpdate: ((JobState) -> Void)?
    private var processes: [String: Process] = [:]
    private var timedOut: Set<String> = []

    private var jobs: [JobState] {
        get { AppState.shared.jobs }
        set { AppState.shared.jobs = newValue }
    }

    /// Note ajoutée à chaque tour du premier étage, comme le « [Your jobs] » de HeyClicky.
    var note: String? {
        let recent = jobs.filter { $0.status != .done || Date().timeIntervalSince($0.started) < 3600 }.prefix(5)
        guard !recent.isEmpty else { return nil }
        return "[Tes tâches] " + recent.map { job in
            var line = "« \(job.label) » : \(job.status.rawValue)"
            if job.status == .running { line += " (\(job.activity))" }
            if let question = job.question, job.status == .waiting { line += ", elle demande : \(question)" }
            if let pilot = job.pilot, job.status == .waiting { line += ", elle attend un geste sur ton Mac : \(pilot.label)" }
            if let summary = job.summary, job.status == .done { line += ", résultat : \(summary)" }
            return line
        }.joined(separator: " ; ")
    }

    /// Lance une tâche. Renvoie la phrase à dire.
    func start(_ task: String, label: String) -> String {
        let engine: JobState.Engine
        // Claude Code d'abord (abonnement, rien de plus à payer : décision de l'utilisateur le 15/11). Codex sur OpenRouter
        // seulement si on le choisit (UserDefaults jobEngine = codex) ou si Claude Code manque.
        let codexReady = CodexEngine.findExecutable() != nil && Secrets.read(.openRouterAPIKey)?.isEmpty == false
        let claudeReady = ClaudeCLIBrain.findExecutable() != nil
        if claudeReady && !(Self.prefersCodex && codexReady) { engine = .claude }
        else if codexReady { engine = .codex }
        else { return "Je ne trouve ni Codex ni Claude Code sur ce Mac, je ne peux pas lancer de tâche." }
        guard jobs.filter({ $0.status == .running }).count < Self.maxRunning else {
            return "Deux tâches tournent déjà. Je lance celle-ci dès qu'une se termine ? Redemande-moi dans un moment."
        }
        let id = UUID().uuidString.prefix(8).lowercased()
        let folder = Self.root.appendingPathComponent(String(id), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let job = JobState(id: String(id), label: label, task: task, folder: folder, engine: engine)
        jobs.insert(job, at: 0)
        run(job.id, prompt: task + "\n\n" + Self.protocolRules(folder, engine: engine, composio: Composio.key != nil,
                                                                         accounts: Composio.accountsLine(Composio.accounts ?? []),
                                                                         learned: Learned.lines))
        Log.write("tâche \(id) « \(label) » lancée avec \(engine.rawValue) dans \(folder.path)")
        return "C'est lancé : « \(label) ». Je te préviens quand c'est prêt."
    }

    /// Réponse à une tâche qui attend (WAIT_FOR) : on reprend sa session.
    func answer(_ label: String, with text: String) -> String {
        guard let index = jobs.firstIndex(where: { $0.status == .waiting && $0.pilot == nil && $0.label.lowercased() == label.lowercased() })
                ?? jobs.firstIndex(where: { $0.status == .waiting && $0.pilot == nil }),
              let session = jobs[index].session else { return "Aucune tâche n'attend de réponse." }
        if let refusal = overCap(jobs[index]) { return refusal }
        jobs[index].status = .running
        jobs[index].question = nil
        jobs[index].activity = "reprend"
        run(jobs[index].id, prompt: text, resume: session)
        return "Je transmets à « \(jobs[index].label) »."
    }

    /// Après la carte ou la conduite : la tâche reprend sa session avec ce qui s'est passé (traduction des textes de HeyClicky).
    func resumeAfterPilot(id: String, outcome: Takeover.End, summary: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), let step = jobs[index].pilot?.step else { return }
        guard let session = jobs[index].session, overCap(jobs[index]) == nil else {
            let reason = overCap(jobs[index]) ?? "La tâche « \(jobs[index].label) » n'a pas pu reprendre."
            update(id) { $0.status = .failed; $0.pilot = nil; $0.summary = reason }
            if let job = jobs.first(where: { $0.id == id }) { onUpdate?(job) }
            return
        }
        jobs[index].status = .running
        jobs[index].pilot = nil
        jobs[index].activity = "reprend"
        Log.write("tâche \(id) reprend après la prise de main (\(outcome.rawValue))")
        run(id, prompt: Self.pilotResumeText(step: step, outcome: outcome, summary: summary), resume: session)
    }

    nonisolated static func pilotResumeText(step: String, outcome: Takeover.End, summary: String) -> String {
        switch outcome {
        case .finished:
            let paths = absolutePaths(in: summary)
            return "[Pilotage fait] Zo a conduit l'écran pour le pas demandé : \(step). Ce qu'il a fait : \(summary.isEmpty ? "(pas de résumé)" : summary)."
                + (paths.isEmpty ? "" : " Fichiers : \(paths.joined(separator: ", ")).")
                + " Continue la tâche : vérifie le résultat toi-même (ouvre le fichier) au lieu de supposer, ne refais pas un pas réussi, et s'il reste un pas sur le Mac, redemande de la même façon."
        case .declined:
            return "[Pilotage refusé] Il a dit pas maintenant. Termine sans ce pas et dis exactement ce qui reste à faire pour lui (les clics, en liste numérotée). Ne redemande pas ce pas sauf s'il te le dit."
        case .noAnswer:
            return "[Pilotage sans réponse] Il n'a pas répondu. Termine sans ce pas et dis ce qui reste à faire pour lui."
        case .disabled:
            return "[Pilotage désactivé] Le pilotage du Mac est coupé dans les réglages de Zo. Termine sans ce pas et dis ce qui reste à faire pour lui."
        case .escape, .voice:
            return "[Pilotage arrêté] Il a repris l'écran en cours de route, le pas n'est peut-être pas fini (\(step)). Vérifie ce qui est fait avant de continuer, sinon dis ce qui reste à faire pour lui."
        case .timedOut, .failed:
            return "[Pilotage arrêté] Zo s'est arrêté en route, le pas n'est peut-être pas fini (\(step)). Vérifie ce qui est fait, sinon termine sans ce pas et dis ce qui reste à faire pour lui."
        }
    }

    /// Chemins absolus d'un résumé (le modèle de conduite doit donner le chemin complet de chaque fichier enregistré).
    nonisolated static func absolutePaths(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w/])/(?:Users|Volumes|private|tmp|Applications)/[^\s,;«»"'()]+"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]).trimmingCharacters(in: CharacterSet(charactersIn: ".")) } }
    }

    /// Phrase de refus quand la tâche a atteint son plafond, sinon nil.
    private func overCap(_ job: JobState) -> String? {
        guard job.cost >= Self.costCap else { return nil }
        return "« \(job.label) » a déjà coûté \(Self.dollarText(job.cost)), son plafond est de \(Self.dollarText(Self.costCap)) : je ne la relance pas."
    }

    nonisolated static func dollarText(_ dollars: Double) -> String {
        String(format: "%.2f $", dollars).replacingOccurrences(of: ".", with: ",")
    }

    /// Lance un tour de la tâche ; `resume` reprend sa session (Codex : thread_id, Claude Code : session_id).
    /// Avec une clé Composio, l'URL MCP de la session se demande d'abord au réseau (une fois, gardée ensuite).
    private func run(_ id: String, prompt: String, resume: String? = nil) {
        Task { @MainActor in
            var composio: String?
            if Composio.key != nil {
                do { composio = try await Composio.session().url.absoluteString }
                catch { Log.write("tâche \(id) : Composio indisponible, la tâche part sans (\(error.localizedDescription))") }
            }
            self.launch(id, prompt: prompt, resume: resume, composio: composio)
        }
    }

    private func launch(_ id: String, prompt: String, resume: String?, composio: String?) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let process = Process()
        process.currentDirectoryURL = job.folder
        process.standardInput = FileHandle.nullDevice // codex exec lit stdin sinon
        var model: String?
        switch job.engine {
        case .codex:
            guard let codex = CodexEngine.findExecutable(), let environment = CodexEngine.prepare() else {
                update(id) { $0.status = .failed; $0.summary = "Codex n'a pas pu démarrer (clé OpenRouter absente ?)." }
                return
            }
            model = AppSettings.brainChoice.model
            process.executableURL = URL(fileURLWithPath: codex)
            process.environment = environment
            process.arguments = ["exec"] + (resume == nil ? [] : ["resume"]) + ["--json", "--skip-git-repo-check", "--"]
                + (resume.map { [$0] } ?? []) + [prompt]
        case .claude:
            guard let claude = ClaudeCLIBrain.findExecutable() else {
                update(id) { $0.status = .failed; $0.summary = "Claude Code n'a pas pu démarrer." }
                return
            }
            process.executableURL = URL(fileURLWithPath: claude)
            // Fichiers du dossier de la tâche et web ; pas de terminal (rien ne s'exécute sur ton Mac sans toi).
            var tools = "Read,Write,Edit,Glob,Grep,WebSearch,WebFetch"
            var mcp: [String] = []
            // Connecteurs MCP perso de l'utilisateur : leurs jetons passent aussi par l'environnement.
            let servers = CustomMCP.servers.filter(\.enabled)
            let custom = CustomMCP.jobServers(servers, tokens: Dictionary(uniqueKeysWithValues: servers.compactMap { s in CustomMCP.token(s).map { (s.id, $0) } }))
            var environment = ProcessInfo.processInfo.environment.merging(custom.environment) { $1 }
            for name in custom.servers.keys.sorted() { tools += ",mcp__\(name)" }
            if let composio, let key = Composio.key {
                tools += ",mcp__\(Composio.serverName)" // tous les outils du serveur Composio
                mcp = ["--mcp-config", Composio.jobConfig(url: composio, extra: custom.servers)]
                environment[Composio.keyVariable] = key // la clé passe par l'environnement, jamais par les arguments
            } else if !custom.servers.isEmpty {
                mcp = ["--mcp-config", Composio.mcpConfig(custom.servers)]
            }
            if !mcp.isEmpty { process.environment = environment }
            process.arguments = ["-p", prompt] + (resume.map { ["--resume", $0] } ?? []) + mcp + [
                "--allowedTools", tools,
                "--disallowedTools", "Bash",
                "--output-format", "stream-json", "--verbose",
            ]
        }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            update(id) { $0.status = .failed; $0.summary = "\(job.engine.rawValue) n'a pas pu démarrer." }
            return
        }
        processes[id] = process
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.maxTurn * 1_000_000_000))
            guard let self, self.processes[id] === process, process.isRunning else { return }
            Log.write("tâche \(id) arrêtée : tour de plus de \(Int(Self.maxTurn / 60)) min")
            self.timedOut.insert(id)
            process.terminate()
        }
        let engine = job.engine
        Task.detached { [weak self] in
            var final: String?
            var session: String?
            var failed = false
            var usage: [String: Int]?
            var searches = 0
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    if engine == .codex {
                        guard let event = CodexEngine.event(line) else { continue }
                        if let thread = event.thread { session = thread }
                        if let message = event.message { final = message }
                        if let value = event.usage { usage = value }
                        if event.searched { searches += 1 }
                        if event.failure != nil { failed = true }
                        if let activity = event.activity { await MainActor.run { self?.update(id) { $0.activity = activity } } }
                        continue
                    }
                    guard let data = line.data(using: .utf8),
                          let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    if let value = message["session_id"] as? String { session = value }
                    switch message["type"] as? String {
                    case "assistant":
                        let blocks = ((message["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                        if let tool = blocks.first(where: { $0["type"] as? String == "tool_use" })?["name"] as? String {
                            let activity = Self.activity(tool)
                            await MainActor.run { self?.update(id) { $0.activity = activity } }
                        }
                    case "result":
                        final = message["result"] as? String
                        failed = message["is_error"] as? Bool == true
                    default: break
                    }
                }
            } catch { failed = true }
            process.waitUntilExit()
            let cost = usage.flatMap { usage in model.flatMap { CodexEngine.dollars(usage, searches: searches, model: $0) } }
            let result = final, sessionID = session, didFail = failed || process.terminationStatus != 0 && final == nil
            await MainActor.run { self?.finished(id, result: result, session: sessionID, failed: didFail, cost: cost) }
        }
    }

    private func finished(_ id: String, result: String?, session: String?, failed: Bool, cost: Double?) {
        processes[id] = nil
        let stoppedLong = timedOut.remove(id) != nil
        guard jobs.contains(where: { $0.id == id }) else { return }
        let tags = Self.parse(result ?? "")
        if !failed { Learned.add(tags.learned) }
        if !failed, let label = jobs.first(where: { $0.id == id })?.label { RoutineClock.shared.collect(label: label, result: result ?? "") }
        if let cost { Log.write("tâche \(id) : tour à \(Self.dollarText(cost))") }
        update(id) { job in
            job.session = session ?? job.session
            job.cost += cost ?? 0
            if let pilot = tags.pilot, !failed {
                job.status = .waiting
                job.pilot = pilot
                job.activity = "attend un geste sur ton Mac"
            } else if let wait = tags.wait {
                job.status = .waiting
                job.question = wait
            } else if failed || result == nil || stoppedLong {
                job.status = .failed
                job.summary = stoppedLong ? "La tâche « \(job.label) » s'est arrêtée au bout de \(Int(Self.maxTurn / 60)) minutes."
                    : "La tâche « \(job.label) » n'a pas abouti."
            } else {
                job.status = .done
                job.summary = tags.summary ?? String((result ?? "").prefix(180))
                job.title = tags.title
                job.artifacts = tags.artifacts
                job.next = tags.next
                job.answer = tags.answer
            }
        }
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        if let pilot = job.pilot {
            Log.write("tâche \(id) demande un pas sur l'écran : « \(pilot.label) »")
            Takeover.shared.jobRequest(id: id, label: job.label, pilot: pilot) // la carte et sa phrase remplacent l'annonce
            return
        }
        Log.write("tâche \(id) \(job.status.rawValue)\(job.summary.map { " : « \($0) »" } ?? "")\(job.artifacts.isEmpty ? "" : ", \(job.artifacts.count) fichier(s)")")
        NSSound(named: job.status == .done ? "Glass" : "Funk")?.play()
        onUpdate?(job)
    }

    func stopAll() {
        processes.values.forEach { $0.terminate() }
    }

    private func update(_ id: String, _ change: (inout JobState) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        var job = jobs[index]
        change(&job)
        jobs[index] = job
    }

    nonisolated static func activity(_ tool: String) -> String {
        switch tool {
        case "WebSearch": return "cherche sur le web"
        case "WebFetch": return "lit une page"
        case "Write", "Edit": return "écrit"
        case "Read", "Glob", "Grep": return "lit des fichiers"
        case _ where tool.hasPrefix("mcp__\(Composio.serverName)__"): return "passe par tes apps"
        default: return "travaille"
        }
    }

    // MARK: Protocole de fin (balises de HeyClicky)

    nonisolated static func protocolRules(_ folder: URL, engine: JobState.Engine = .claude, composio: Bool = false,
                                         accounts: String = "", learned: [String] = []) -> String {
        var tools = engine == .codex
            ? "Ton terminal est dans un bac à sable : tu n'écris que dans ce dossier et tes commandes n'ont pas le réseau ; pour le web, utilise ta recherche web."
            : "Pas de terminal."
        if composio {
            tools += """
             Tu as les apps de l'utilisateur (Gmail, Google Agenda, Drive, Slack…) par les outils composio : COMPOSIO_SEARCH_TOOLS \
            pour trouver l'outil, COMPOSIO_MULTI_EXECUTE_TOOL pour l'exécuter. Lis librement. Une action qui écrit chez \
            quelqu'un ou en son nom (envoyer un mail, répondre, publier, supprimer, payer, inviter) passe d'abord par WAIT_FOR : \
            termine par WAIT_FOR avec l'action exacte (destinataire, texte, date) et n'exécute qu'après son oui. \
            Un brouillon que personne ne reçoit n'a pas besoin d'accord. Une app pas connectée : dis-le dans SUMMARY \
            (il la connecte dans Réglages de Zo, Intégrations). Une app qui a plusieurs comptes : utilise celui que l'utilisateur nomme \
            (paramètre account, l'alias) ; s'il n'en nomme pas, demande par WAIT_FOR.
            """
            if !accounts.isEmpty { tools += " Comptes connectés : \(accounts)." }
        }
        return """
        Tu travailles en arrière-plan pour l'utilisateur pendant qu'il fait autre chose ; il ne voit pas cette conversation. \
        Écris tes fichiers dans le dossier courant (\(folder.path)). \(tools) Va au bout sans demander, \
        sauf si une information indispensable te manque.
        Termine TOUJOURS ta dernière réponse par ces lignes, chacune sur sa propre ligne :
        SUMMARY: le résultat en une phrase de moins de 200 caractères, dite à voix haute (pas « j'ai fini », le résultat lui-même)
        DONE_TITLE: 2 à 5 mots
        ARTIFACTS: chemins absolus des fichiers créés, séparés par des virgules (8 au plus), ou rien
        NEXT_ACTIONS: 2 ou 3 suites possibles de moins de 45 caractères, séparées par |
        ANSWER: {"outcome": "une phrase", "numbers": [{"label": "…", "value": "…"}], "list": ["…"], "next": "…"} sur une seule ligne
        Si tu as appris quelque chose qui servira aux prochaines tâches (un chemin, une méthode qui a marché, un piège), \
        ajoute avant ces lignes un bloc <LEARNED> de 3 lignes au plus, chacune « Sujet : ce qui a marché », fermé par </LEARNED>. Sinon, pas de bloc.
        Si une information indispensable te manque, termine seulement par :
        WAIT_FOR: ta question en une phrase
        Pour le Mac de l'utilisateur hors navigateur : d'abord tes fichiers. Pour un pas que seule la fenêtre \
        d'une app ou une boîte de dialogue système peut faire, termine seulement par UNE ligne :
        DEMANDE_PILOTAGE: le pas en 3 à 8 mots | la consigne en une ou deux phrases (quelle app, quoi faire) | à quoi ça sert, en quelques mots
        Un pas par demande, écrit comme un résultat (« Dans Keynote, exporte Deck.key en PDF sur le Bureau »). \
        Un fichier produit par une app Mac va sur le Bureau ou dans Téléchargements, jamais dans un dossier caché : \
        demande aussi son chemin complet. Jamais pour un site web. N'écris rien d'autre sur ce pas : Zo te reprend avec le résultat.
        """ + Learned.rules(learned)
    }

    struct Tags {
        var summary, title, wait: String?
        var artifacts: [String] = []
        var next: [String] = []
        var answer: [String: Any]?
        var pilot: PilotRequest?
        var learned: [String] = []
    }

    /// Lit les balises de fin (fonction pure, testée dans SelfTest).
    nonisolated static func parse(_ text: String) -> Tags {
        var tags = Tags()
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            func value(_ key: String) -> String? {
                guard line.hasPrefix(key + ":") else { return nil }
                let rest = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? nil : rest
            }
            if let v = value("SUMMARY") { tags.summary = String(v.prefix(220)) }
            if let v = value("DONE_TITLE") { tags.title = v }
            if let v = value("WAIT_FOR") { tags.wait = v }
            if let v = value("ARTIFACTS") {
                tags.artifacts = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("/") || $0.hasPrefix("http") }.prefix(8).map { $0 }
            }
            if let v = value("NEXT_ACTIONS") {
                tags.next = v.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(3).map { $0 }
            }
            if let v = value("ANSWER"), let data = v.data(using: .utf8) {
                tags.answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            if let v = value("DEMANDE_PILOTAGE") {
                let parts = v.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 1 { tags.pilot = PilotRequest(step: parts[0], label: parts[0], why: nil) }
                else if !parts[1].isEmpty || !parts[0].isEmpty {
                    let step = parts[1].isEmpty ? parts[0] : parts[1]
                    tags.pilot = PilotRequest(step: step, label: parts[0].isEmpty ? step : parts[0],
                                              why: parts.count > 2 && !parts[2].isEmpty ? parts[2] : nil)
                }
            }
        }
        tags.learned = Learned.parse(text)
        // Bloc des agents de HeyClicky : le texte entre les balises est le pas (casse et espaces tolérés).
        if tags.pilot == nil,
           let regex = try? NSRegularExpression(pattern: #"<\s*COMPUTER_USE_REQUEST\s*>(.*?)<\s*/\s*COMPUTER_USE_REQUEST\s*>"#,
                                                options: [.caseInsensitive, .dotMatchesLineSeparators]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text) {
            let step = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !step.isEmpty { tags.pilot = PilotRequest(step: step, label: String(step.prefix(60)), why: nil) }
        }
        return tags
    }

    /// Programme de la carte de résultat (outil carte), bâti depuis ANSWER : titre, résultat, chiffres, liste, suites.
    nonisolated static func cardProgram(_ job: JobState) -> (code: String, height: Double) {
        func js(_ s: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
            return String(String(data: data, encoding: .utf8)!.dropFirst().dropLast())
        }
        var lines: [String] = []
        var y = 20.0
        lines.append("c.text(20, \(y), \(js(job.title ?? job.label)), {size: 20, bold: true, w: 400})")
        y += 40
        let outcome = (job.answer?["outcome"] as? String) ?? job.summary ?? ""
        if !outcome.isEmpty { lines.append("c.text(20, \(y), \(js(outcome)), {size: 14, w: 400})"); y += 22 * Double(1 + outcome.count / 55) + 10 }
        for number in ((job.answer?["numbers"] as? [[String: Any]]) ?? []).prefix(4) {
            let label = "\(number["label"] ?? "")", value = "\(number["value"] ?? "")"
            lines.append("c.text(20, \(y), \(js(value)), {size: 18, bold: true, w: 130})")
            lines.append("c.text(160, \(y + 3), \(js(label)), {size: 13, w: 260})")
            y += 30
        }
        for item in ((job.answer?["list"] as? [String]) ?? []).prefix(5) {
            lines.append("c.text(20, \(y), \(js("• " + item)), {size: 13, w: 400})")
            y += 22 * Double(1 + item.count / 60)
        }
        y += 8
        var x = 20.0
        if let first = job.artifacts.first {
            lines.append("c.button(\(x), \(y), 'Ouvrir', \(js("Ouvre le fichier \(first)")))")
            x += 90
        }
        for next in job.next.prefix(2) {
            lines.append("c.button(\(x), \(y), \(js(next)), \(js(next)))")
            x += min(200, 30 + Double(next.count) * 7.5)
        }
        return (lines.joined(separator: "\n"), y + 48)
    }
}
