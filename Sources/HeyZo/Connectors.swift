import AppKit
import EventKit

/// Un outil que Claude peut appeler (format « tools » de l'API Messages).
struct ToolSpec {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    /// Phrase affichée pendant l'appel (« Je regarde ton agenda… »).
    let activity: String

    var apiDefinition: [String: Any] {
        ["name": name, "description": description, "input_schema": inputSchema]
    }
}

enum ConnectorStatus: Equatable {
    case off            // pas activé par l'utilisateur
    case needsPermission
    case denied         // refusé dans Réglages Système
    case ready
}

enum ConnectorKind: String, CaseIterable, Identifiable {
    case calendar, reminders, launcher, notion, composio, memory, notes, places, markets, custom
    var id: String { rawValue }

    /// Masqués le 15/11 : tout passe par Composio (demande de l'utilisateur). Code gardé, statut forcé à « off ».
    static let retired: Set<ConnectorKind> = [.calendar, .notion]
    /// Ce que les Réglages et le panneau montrent : Composio d'abord, puis ce qui n'a pas d'équivalent chez lui.
    static let shown: [ConnectorKind] = [.composio, .memory, .notes, .places, .markets, .reminders, .launcher]
    /// Toujours prêts, sans interrupteur ni permission.
    static let builtIn: Set<ConnectorKind> = [.memory, .notes, .places, .markets]

    var name: String {
        switch self {
        case .calendar: return "Calendrier"
        case .reminders: return "Rappels"
        case .launcher: return "Apps et liens"
        case .notion: return "Notion"
        case .composio: return "Composio"
        case .memory: return "Mémoire"
        case .notes: return "Rayon de notes"
        case .places: return "Lieux"
        case .markets: return "Bourse"
        case .custom: return "MCP perso"
        }
    }

    var symbol: String {
        switch self {
        case .calendar: return "calendar"
        case .reminders: return "checklist"
        case .launcher: return "arrow.up.forward.app"
        case .notion: return "doc.text.magnifyingglass"
        case .composio: return "square.grid.3x3.fill"
        case .memory: return "brain"
        case .notes: return "note.text"
        case .places: return "mappin.and.ellipse"
        case .markets: return "chart.line.uptrend.xyaxis"
        case .custom: return "puzzlepiece.extension"
        }
    }

    var summary: String {
        switch self {
        case .calendar: return "Lit tes événements (tous les comptes de Calendrier) et en crée quand tu le demandes."
        case .reminders: return "Liste tes rappels et en crée de nouveaux dans ta liste par défaut."
        case .launcher: return "Ouvre une app installée ou un lien web. Aucune permission."
        case .notion: return "Cherche et lit tes pages Notion partagées avec ton intégration. Lecture seule."
        case .composio: return "Gmail, Google Agenda, Drive, Slack et les autres apps connectées chez Composio. Lit librement ; une action qui écrit (envoyer, publier, supprimer, payer) attend ton accord."
        case .memory: return "Retient ce que tu lui demandes de retenir sur toi, s'en souvient quand ça sert, oublie sur demande."
        case .notes: return "Note ce que tu lui dictes (« note ça ») dans le rayon au bord de l'écran, et te les relit."
        case .places: return "Trouve un commerce, un restaurant ou une adresse, avec téléphone, site et lien vers Plans."
        case .markets: return "Donne le cours d'une action, d'un indice, d'une crypto ou d'une devise, et sa variation sur la veille."
        case .custom: return "Les serveurs MCP que tu ajoutes toi-même, par adresse ou par commande."
        }
    }

    var method: String {
        switch self {
        case .calendar, .reminders: return "EventKit d'Apple, local, permission système"
        case .launcher: return "NSWorkspace, local"
        case .notion: return "API officielle de Notion, jeton d'intégration interne dans le trousseau"
        case .composio: return "MCP de Composio (gratuit jusqu'à 10 000 appels par mois), clé dans le trousseau, apps connectées chez Composio"
        case .memory: return "Fichier local memoire.json, rien ne part ailleurs qu'au cerveau avec la question"
        case .notes: return "Fichier local notes.json, le rayon s'ouvre au bord droit de l'écran ou depuis le menu"
        case .places: return "Recherche de Plans d'Apple (MapKit), gratuite, sans clé ni position du Mac"
        case .markets: return "Cours publics de Yahoo Finance, gratuits, sans clé ni compte"
        case .custom: return "MCP en HTTP ou en stdio, jeton dans le trousseau, liste des outils dans mcp.json"
        }
    }
}

/// Connecteurs natifs. Un connecteur n'expose ses outils à Claude que s'il est activé ET autorisé.
final class ConnectorRegistry: ObservableObject {
    static let shared = ConnectorRegistry()

    @Published private(set) var statuses: [ConnectorKind: ConnectorStatus] = [:]
    @Published var lastTestResult: [ConnectorKind: String] = [:]
    private let store = EKEventStore()

    init() { refresh() }

    // MARK: État

    func isEnabled(_ kind: ConnectorKind) -> Bool {
        UserDefaults.standard.bool(forKey: "connector-\(kind.rawValue)")
    }

    func refresh() {
        var result: [ConnectorKind: ConnectorStatus] = [:]
        for kind in ConnectorKind.allCases {
            if ConnectorKind.builtIn.contains(kind) { result[kind] = .ready; continue }
            if kind == .custom { // pas d'interrupteur : un serveur allumé avec des outils suffit
                result[kind] = CustomMCP.servers.contains { $0.enabled && !$0.tools.isEmpty } ? .ready : .off
                continue
            }
            if kind == .composio { // pas d'interrupteur : la clé suffit
                result[kind] = AppState.shared.secretsLoaded && Composio.key != nil ? .ready : .needsPermission
                continue
            }
            guard isEnabled(kind), !ConnectorKind.retired.contains(kind) else { result[kind] = .off; continue }
            switch kind {
            case .calendar: result[kind] = Self.status(for: .event)
            case .reminders: result[kind] = Self.status(for: .reminder)
            case .launcher: result[kind] = .ready
            case .notion: result[kind] = AppState.shared.secretsLoaded && Secrets.read(.notionToken) != nil ? .ready : .needsPermission
            case .composio, .memory, .notes, .places, .markets, .custom: break
            }
        }
        statuses = result
    }

    private static func status(for type: EKEntityType) -> ConnectorStatus {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return .ready
        case .notDetermined: return .needsPermission
        default: return .denied
        }
    }

    /// Active le connecteur et demande la permission système si besoin.
    func enable(_ kind: ConnectorKind) {
        UserDefaults.standard.set(true, forKey: "connector-\(kind.rawValue)")
        Task { @MainActor in
            do {
                switch kind {
                case .calendar: _ = try await store.requestFullAccessToEvents()
                case .reminders: _ = try await store.requestFullAccessToReminders()
                case .launcher, .notion, .composio, .memory, .notes, .places, .markets, .custom: break
                }
            } catch {
                Log.write("connecteur \(kind.rawValue) : permission en erreur \(error)")
            }
            refresh()
            Log.write("connecteur \(kind.rawValue) activé, statut \(statuses[kind].map { "\($0)" } ?? "?")")
        }
    }

    func disable(_ kind: ConnectorKind) {
        UserDefaults.standard.set(false, forKey: "connector-\(kind.rawValue)")
        refresh()
    }

    // MARK: Outils exposés à Claude

    var availableTools: [ToolSpec] {
        ConnectorKind.allCases.filter { statuses[$0] == .ready }.flatMap { Self.tools(for: $0) }
    }

    static func tools(for kind: ConnectorKind) -> [ToolSpec] {
        switch kind {
        case .calendar:
            return [ToolSpec(
                name: "calendrier_evenements",
                description: "Liste les événements du calendrier de l'utilisateur sur une période. À utiliser pour toute question sur son agenda, ses rendez-vous, ses disponibilités.",
                inputSchema: ["type": "object", "properties": [
                    "debut": ["type": "string", "description": "Premier jour, format AAAA-MM-JJ"],
                    "jours": ["type": "integer", "description": "Nombre de jours à couvrir, de 1 à 14", "minimum": 1, "maximum": 14],
                ], "required": ["debut"]],
                activity: "Je regarde ton agenda…"),
                ToolSpec(
                    name: "calendrier_creer",
                    description: "Crée un événement dans le calendrier de l'utilisateur. Seulement quand il le demande explicitement. Sans calendrier précisé, prends celui par défaut.",
                    inputSchema: ["type": "object", "properties": [
                        "titre": ["type": "string"],
                        "debut": ["type": "string", "description": "Début, format AAAA-MM-JJTHH:mm, heure locale"],
                        "duree_minutes": ["type": "integer", "description": "Durée, 60 par défaut", "minimum": 5, "maximum": 1440],
                        "calendrier": ["type": "string", "description": "Optionnel : nom exact d'un calendrier (voir calendrier_liste)"],
                        "compte": ["type": "string", "description": "Optionnel : compte du calendrier (voir calendrier_liste), obligatoire si deux calendriers ont le même nom"],
                    ], "required": ["titre", "debut"]],
                    activity: "J'ajoute ça à ton agenda…"),
                ToolSpec(
                    name: "calendrier_liste",
                    description: "Liste les calendriers modifiables (nom et compte), pour choisir où créer un événement.",
                    inputSchema: ["type": "object", "properties": [:]],
                    activity: "Je regarde tes calendriers…"),
            ]
        case .reminders:
            return [
                ToolSpec(
                    name: "rappels_lister",
                    description: "Liste les rappels non terminés de l'utilisateur (titre, liste, échéance).",
                    inputSchema: ["type": "object", "properties": [:]],
                    activity: "Je regarde tes rappels…"),
                ToolSpec(
                    name: "rappels_creer",
                    description: "Crée un rappel dans la liste par défaut. À utiliser seulement quand l'utilisateur le demande explicitement.",
                    inputSchema: ["type": "object", "properties": [
                        "titre": ["type": "string"],
                        "echeance": ["type": "string", "description": "Optionnel, format AAAA-MM-JJTHH:mm, heure locale"],
                    ], "required": ["titre"]],
                    activity: "J'ajoute le rappel…"),
            ]
        case .launcher:
            return [ToolSpec(
                name: "ouvrir",
                description: "Ouvre une application installée sur le Mac (par son nom, par exemple Notes ou Spotify) ou un lien web en https.",
                inputSchema: ["type": "object", "properties": [
                    "cible": ["type": "string", "description": "Nom d'application ou URL https"],
                ], "required": ["cible"]],
                activity: "J'ouvre ça…")]
        case .notion:
            return [
                ToolSpec(
                    name: "notion_chercher",
                    description: "Cherche des pages ou bases Notion de l'utilisateur par mots du titre. Renvoie titres et identifiants.",
                    inputSchema: ["type": "object", "properties": [
                        "requete": ["type": "string", "description": "Mots à chercher dans les titres"],
                    ], "required": ["requete"]],
                    activity: "Je cherche dans ton Notion…"),
                ToolSpec(
                    name: "notion_lire",
                    description: "Lit le texte d'une page Notion par son identifiant (obtenu avec notion_chercher).",
                    inputSchema: ["type": "object", "properties": [
                        "id": ["type": "string", "description": "Identifiant de la page"],
                    ], "required": ["id"]],
                    activity: "Je lis la page Notion…"),
            ]
        case .composio:
            return [
                ToolSpec(
                    name: "composio_chercher",
                    description: "Cherche, dans les apps de l'utilisateur connectées par Composio (Gmail, Google Agenda, Drive, Slack…), l'outil qui fait un besoin. Renvoie les identifiants d'outils, leurs paramètres et si l'app est connectée. À appeler avant composio_executer.",
                    inputSchema: ["type": "object", "properties": [
                        "besoin": ["type": "string", "description": "Le besoin complet, en anglais, par exemple « fetch my 5 latest unread emails in Gmail »"],
                    ], "required": ["besoin"]],
                    activity: "Je cherche dans tes apps…"),
                ToolSpec(
                    name: "composio_executer",
                    description: "Exécute un outil trouvé par composio_chercher. Lire est libre. Une action qui écrit chez quelqu'un ou en son nom (envoyer un mail, répondre, publier, supprimer, payer, inviter) : d'abord dis à l'utilisateur exactement ce que tu vas faire et demande son accord ; appelle-la avec accord: true seulement après son oui, dans un tour suivant.",
                    inputSchema: ["type": "object", "properties": [
                        "outil": ["type": "string", "description": "Identifiant exact de l'outil, par exemple GMAIL_FETCH_EMAILS"],
                        "arguments": ["type": "object", "description": "Arguments de l'outil, noms et types exacts de son schéma"],
                        "compte": ["type": "string", "description": "Quand l'app a plusieurs comptes (voir composio_chercher) : l'alias du compte, par exemple pro ou perso"],
                        "accord": ["type": "boolean", "description": "true seulement si l'utilisateur a dit oui à cette action précise"],
                    ], "required": ["outil", "arguments"]],
                    activity: "Je passe par tes apps…"),
            ]
        case .memory:
            return [
                ToolSpec(
                    name: "memoire_chercher",
                    description: "Cherche dans ce que Zo a retenu sur l'utilisateur (préférences, proches, projets, habitudes). À appeler quand la réponse dépend de lui et que tu ne le sais pas, ou quand il demande « tu te souviens… », « qu'est-ce que tu sais de moi ».",
                    inputSchema: ["type": "object", "properties": [
                        "requete": ["type": "string", "description": "Mots du sujet, vide pour les faits les plus récents"],
                    ], "required": ["requete"]],
                    activity: "Je me souviens…"),
                ToolSpec(
                    name: "memoire_retenir",
                    description: "Retient un fait durable sur l'utilisateur, seulement quand il le demande (« retiens que… », « souviens-toi que… ») ou quand il corrige une chose que tu aurais dû savoir. Une phrase autonome, à la troisième personne.",
                    inputSchema: ["type": "object", "properties": [
                        "fait": ["type": "string", "description": "Le fait, par exemple « Alex prend son café sans sucre »"],
                    ], "required": ["fait"]],
                    activity: "Je retiens…"),
                ToolSpec(
                    name: "memoire_oublier",
                    description: "Oublie un fait retenu, quand l'utilisateur le demande. Donne l'identifiant vu dans memoire_chercher, ou la phrase.",
                    inputSchema: ["type": "object", "properties": [
                        "fait": ["type": "string", "description": "Identifiant entre crochets ou phrase du fait"],
                    ], "required": ["fait"]],
                    activity: "J'oublie ça…"),
            ]
        case .notes:
            return [
                ToolSpec(
                    name: "note_ajouter",
                    description: "Ajoute une note au rayon de notes de l'utilisateur, quand il dit « note ça », « mets ça de côté », « garde-moi ce texte ». Le texte exact, complet.",
                    inputSchema: ["type": "object", "properties": [
                        "texte": ["type": "string", "description": "La note, telle que l'utilisateur veut la relire"],
                    ], "required": ["texte"]],
                    activity: "Je le note…"),
                ToolSpec(
                    name: "notes_lister",
                    description: "Relit les 15 dernières notes du rayon, quand l'utilisateur demande ce qu'il a noté.",
                    inputSchema: ["type": "object", "properties": [:] as [String: Any]],
                    activity: "Je relis tes notes…"),
            ]
        case .places:
            return [ToolSpec(
                name: "lieux_chercher",
                description: "Cherche des lieux dans Plans d'Apple : commerce, restaurant, service, adresse. Renvoie 5 lieux au plus avec adresse, téléphone, site et lien Plans. Mets la ville dans pres_de quand elle est connue.",
                inputSchema: ["type": "object", "properties": [
                    "requete": ["type": "string", "description": "Ce qu'on cherche, par exemple « boulangerie ouverte » ou « 12 rue Nationale »"],
                    "pres_de": ["type": "string", "description": "Ville ou adresse autour de laquelle chercher, par exemple « Tours »"],
                ], "required": ["requete"]],
                activity: "Je cherche sur le plan…")]
        case .markets:
            return [ToolSpec(
                name: "bourse_cours",
                description: "Cours actuel d'une action, d'un indice, d'un fonds, d'une crypto ou d'une devise, et sa variation sur la veille. Donne le nom ou le symbole.",
                inputSchema: ["type": "object", "properties": [
                    "valeur": ["type": "string", "description": "Nom ou symbole, par exemple « LVMH », « AAPL », « CAC 40 », « bitcoin », « EURUSD »"],
                ], "required": ["valeur"]],
                activity: "Je regarde le cours…")]
        case .custom:
            return CustomMCP.toolSpecs
        }
    }

    func activity(forTool name: String) -> String {
        ConnectorKind.allCases.flatMap { Self.tools(for: $0) }.first { $0.name == name }?.activity ?? "Je m'en occupe…"
    }

    /// Exécute un outil et renvoie un texte pour Claude. Les erreurs sont renvoyées en texte, pas levées :
    /// Claude peut alors expliquer le problème à voix haute.
    func execute(tool name: String, input: [String: Any]) async -> (text: String, isError: Bool) {
        let kind = ConnectorKind.allCases.first { Self.tools(for: $0).contains { $0.name == name } }
        guard let kind, statuses[kind] == .ready else {
            return ("Ce connecteur n'est pas activé ou pas autorisé.", true)
        }
        do {
            switch name {
            case "calendrier_evenements": return (try events(input), false)
            case "calendrier_creer": return (try createEvent(input), false)
            case "calendrier_liste": return (writableCalendars(), false)
            case "rappels_lister": return (try await incompleteReminders(), false)
            case "rappels_creer": return (try createReminder(input), false)
            case "ouvrir": return (try await open(input), false)
            case "notion_chercher": return (try await Notion.search(input["requete"] as? String ?? ""), false)
            case "notion_lire": return (try await Notion.read(input["id"] as? String ?? ""), false)
            case "composio_chercher": return try await Composio.search(input["besoin"] as? String ?? "")
            case "composio_executer":
                return try await Composio.execute(input["outil"] as? String ?? "", arguments: input["arguments"] as? [String: Any] ?? [:],
                                                  account: input["compte"] as? String, approved: input["accord"] as? Bool == true)
            case "memoire_chercher": return (Memory.recallTool(input["requete"] as? String ?? ""), false)
            case "memoire_retenir": return (Memory.saveTool(input["fait"] as? String ?? ""), false)
            case "memoire_oublier": return (Memory.forgetTool(input["fait"] as? String ?? ""), false)
            case "note_ajouter": return (Notes.addTool(input["texte"] as? String ?? ""), false)
            case "notes_lister": return (Notes.listTool(), false)
            case "lieux_chercher": return (try await Places.search(input["requete"] as? String ?? "", near: input["pres_de"] as? String), false)
            case "bourse_cours": return (try await Markets.quote(input["valeur"] as? String ?? ""), false)
            default:
                if name.hasPrefix("mcp_") { return try await CustomMCP.call(name, input: input) }
                return ("Outil inconnu.", true)
            }
        } catch {
            Log.write("outil \(name) en erreur : \(error)")
            return ("Échec : \(error.localizedDescription)", true)
        }
    }

    // MARK: Calendrier

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let minuteFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return formatter
    }()

    private static let spokenFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateFormat = "EEEE d MMMM HH:mm"
        return formatter
    }()

    private func events(_ input: [String: Any]) throws -> String {
        guard let startText = input["debut"] as? String, let start = Self.dayFormatter.date(from: startText) else {
            throw ConnectorError.badInput("date de début illisible")
        }
        let days = min(max((input["jours"] as? Int) ?? 1, 1), 14)
        let end = Calendar.current.date(byAdding: .day, value: days, to: start)!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        guard !events.isEmpty else { return "Aucun événement entre le \(startText) et les \(days) jours suivants." }
        return events.prefix(40).map { event in
            let when = event.isAllDay ? "toute la journée du \(Self.dayFormatter.string(from: event.startDate))"
                : "\(Self.spokenFormatter.string(from: event.startDate)) à \(Self.minuteFormatter.string(from: event.endDate).suffix(5))"
            return "- \(event.title ?? "Sans titre") : \(when) (calendrier \(event.calendar.title), compte \(event.calendar.source.title))"
        }.joined(separator: "\n")
    }

    private func writableCalendars() -> String {
        store.calendars(for: .event).filter(\.allowsContentModifications)
            .map { "- \($0.title) (compte \($0.source.title))" }.joined(separator: "\n")
    }

    /// Calendriers qui correspondent au nom (et au compte s'il est donné). Accepte aussi « Perso (compte X) », la forme de calendrier_liste.
    static func calendarMatches(_ list: [(title: String, account: String)], title: String, account: String?) -> [Int] {
        var title = title.trimmingCharacters(in: .whitespaces), account = account?.trimmingCharacters(in: .whitespaces)
        if title.hasSuffix(")"), let open = title.range(of: " (compte ") {
            if account?.isEmpty ?? true { account = String(title[open.upperBound...].dropLast()) }
            title = String(title[..<open.lowerBound])
        }
        return list.indices.filter { i in
            list[i].title.caseInsensitiveCompare(title) == .orderedSame
                && (account.map { $0.isEmpty || list[i].account.localizedCaseInsensitiveContains($0) } ?? true)
        }
    }

    private func createEvent(_ input: [String: Any]) throws -> String {
        guard let title = (input["titre"] as? String)?.trimmingCharacters(in: .whitespaces), !title.isEmpty else {
            throw ConnectorError.badInput("titre vide")
        }
        guard let startText = input["debut"] as? String, let start = Self.minuteFormatter.date(from: startText) else {
            throw ConnectorError.badInput("début illisible, format attendu AAAA-MM-JJTHH:mm")
        }
        let writable = store.calendars(for: .event).filter(\.allowsContentModifications)
        var calendar = store.defaultCalendarForNewEvents
        if let wanted = input["calendrier"] as? String, !wanted.isEmpty {
            let found = Self.calendarMatches(writable.map { ($0.title, $0.source.title) }, title: wanted, account: input["compte"] as? String)
            guard found.count == 1 else {
                let problem = found.isEmpty ? "Aucun calendrier modifiable nommé \(wanted)." : "Plusieurs calendriers s'appellent \(wanted) : précise le compte."
                return problem + " Calendriers possibles :\n" + writableCalendars()
            }
            calendar = writable[found[0]]
        }
        guard let calendar else { throw ConnectorError.badInput("aucun calendrier par défaut") }
        let minutes = min(max((input["duree_minutes"] as? Int) ?? 60, 5), 1440)
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = start.addingTimeInterval(TimeInterval(minutes * 60))
        event.calendar = calendar
        try store.save(event, span: .thisEvent, commit: true)
        Log.write("événement créé dans « \(calendar.title) »")
        return "Événement « \(title) » créé le \(Self.spokenFormatter.string(from: start)), \(minutes) minutes, calendrier \(calendar.title) (compte \(calendar.source.title))."
    }

    // MARK: Rappels

    private func incompleteReminders() async throws -> String {
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let reminders: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
        }
        guard !reminders.isEmpty else { return "Aucun rappel en cours." }
        return reminders.prefix(30).map { reminder in
            let due = reminder.dueDateComponents?.date.map { ", échéance \(Self.spokenFormatter.string(from: $0))" } ?? ""
            return "- \(reminder.title ?? "Sans titre") (liste \(reminder.calendar.title)\(due))"
        }.joined(separator: "\n")
    }

    private func createReminder(_ input: [String: Any]) throws -> String {
        guard let title = (input["titre"] as? String)?.trimmingCharacters(in: .whitespaces), !title.isEmpty else {
            throw ConnectorError.badInput("titre vide")
        }
        guard let list = store.defaultCalendarForNewReminders() else { throw ConnectorError.badInput("aucune liste de rappels") }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = list
        if let dueText = input["echeance"] as? String, let due = Self.minuteFormatter.date(from: dueText) {
            reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            reminder.addAlarm(EKAlarm(absoluteDate: due))
        }
        try store.save(reminder, commit: true)
        Log.write("rappel créé dans « \(list.title) »")
        return "Rappel « \(title) » créé dans la liste \(list.title)."
    }

    // MARK: Apps et liens

    @MainActor
    private func open(_ input: [String: Any]) async throws -> String {
        guard let target = (input["cible"] as? String)?.trimmingCharacters(in: .whitespaces), !target.isEmpty else {
            throw ConnectorError.badInput("cible vide")
        }
        if let url = URL(string: target), url.scheme == "https" {
            NSWorkspace.shared.open(url)
            return "Lien ouvert dans le navigateur."
        }
        guard let appURL = Self.findApplication(named: target) else {
            return "Je ne trouve pas d'application nommée \(target) sur ce Mac."
        }
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        return "\(appURL.deletingPathExtension().lastPathComponent) est ouverte."
    }

    /// Cherche par nom de fichier ET par nom affiché localisé (Calculator.app s'affiche « Calculette »).
    private static func findApplication(named name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        var candidates: [(url: URL, names: [String])] = []
        for folder in folders {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for item in items where item.hasSuffix(".app") {
                let path = (folder as NSString).appendingPathComponent(item)
                let fileName = String(item.dropLast(4)).lowercased()
                let displayName = FileManager.default.displayName(atPath: path).lowercased()
                    .replacingOccurrences(of: ".app", with: "")
                candidates.append((URL(fileURLWithPath: path), [fileName, displayName]))
            }
        }
        return candidates.first { $0.names.contains(wanted) }?.url
            ?? candidates.first { $0.names.contains { $0.hasPrefix(wanted) } }?.url
    }
}

enum ConnectorError: LocalizedError {
    case badInput(String)
    var errorDescription: String? {
        switch self { case .badInput(let detail): return detail }
    }
}
