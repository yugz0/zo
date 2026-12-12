import AppKit
import CoreAudio

/// Une routine : une tâche de fond lancée chaque jour à partir d'une heure, par la minuterie de l'app.
/// Brief vide = les suggestions du matin (la consigne se bâtit au moment, avec le contexte du jour).
struct Routine: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var brief: String
    var hour: Int
    var weekdaysOnly = false
    var enabled = true
    var lastRun: Date?
    var isMorning: Bool { brief.isEmpty }
}

/// Routines de HeyClicky, sans launchd ni cron : une minuterie dans Hey Zo regarde toutes les 5 minutes (et au réveil
/// du Mac) si une routine est due. Elle ne part que si l'utilisateur est devant le Mac, ni en appel ni en partage d'écran.
enum Routines {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/routines.json")
    static let morningTitle = "Suggestions du matin"
    /// Coupées par défaut : chaque routine lance un Claude Code, l'utilisateur l'allume lui-même dans Réglages, Routines.
    static let defaults = [Routine(title: morningTitle, brief: "", hour: 7, enabled: false)]

    static var all: [Routine] {
        get { (try? JSONDecoder().decode([Routine].self, from: Data(contentsOf: url))) ?? defaults }
        set {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(newValue).write(to: url, options: .atomic)
        }
    }

    /// Proposer de connecter l'app qui passe devant quand Composio ne la connaît pas (réglage Routines).
    static var connectorHints: Bool {
        get { UserDefaults.standard.object(forKey: "connectorHints") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "connectorHints") }
    }

    /// Due si allumée, l'heure passée, pas encore lancée aujourd'hui, et pas le week-end si demandé (fonction pure, testée).
    static func due(_ routine: Routine, now: Date, calendar: Calendar = .current) -> Bool {
        guard routine.enabled, calendar.component(.hour, from: now) >= routine.hour else { return false }
        if routine.weekdaysOnly && calendar.isDateInWeekend(now) { return false }
        if let last = routine.lastRun, calendar.isDate(last, inSameDayAs: now) { return false }
        return true
    }

    /// Pourquoi attendre, ou nil si la voie est libre (fonction pure, testée).
    static func blocker(idle: TimeInterval, micBusy: Bool, sharing: Bool, zoBusy: Bool, jobsFull: Bool) -> String? {
        if idle > 600 { return "personne devant le Mac" }
        if micBusy { return "micro pris, sans doute un appel" }
        if sharing { return "écran partagé" }
        if zoBusy { return "Zo est en pleine réponse" }
        if jobsFull { return "deux tâches tournent déjà" }
        return nil
    }

    // MARK: Signaux du Mac

    /// Secondes depuis le dernier geste (clavier, souris, défilement).
    static func idleSeconds() -> TimeInterval {
        [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }

    /// Micro d'entrée utilisé par une app (appel, enregistrement).
    static func micBusy() -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return false }
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        var running = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    /// Écran partagé (clé de session de WindowServer).
    /// shortcut: le mode Concentration n'est pas lu (INFocusStatusCenter demande un droit signé), à ajouter si l'app le reçoit.
    static func screenShared() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsShared"] as? Bool ?? false
    }

    // MARK: Suggestions du matin

    /// Consigne de la tâche du matin (fonction pure, testée).
    static func morningBrief(date: Date, jobs: [String], refusals: [String], memory: [String]) -> String {
        let day = date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(Locale(identifier: "fr_FR")))
        var parts = ["""
        Nous sommes le \(day), c'est le matin. Trouve au plus 3 choses utiles que tu pourrais faire pour l'utilisateur aujourd'hui, \
        en tâche de fond, à partir de ses mails, de son agenda et de ses apps connectées. Lis seulement : n'envoie, ne crée \
        et ne modifie rien. Chaque idée doit être concrète (un mail précis à préparer, un rendez-vous à préparer, un suivi oublié), \
        pas un conseil général.
        """]
        if !jobs.isEmpty { parts.append("Ses dernières tâches : " + jobs.joined(separator: " ; ") + ".") }
        if !refusals.isEmpty { parts.append("Ce qu'il a déjà refusé, à ne pas reproposer : " + refusals.joined(separator: " ; ") + ".") }
        if !memory.isEmpty { parts.append("Ce que tu sais de lui : " + memory.joined(separator: " ; ") + ".") }
        parts.append("""
        Termine par un bloc <SUGGESTIONS> qui contient un tableau JSON, puis </SUGGESTIONS>. Chaque élément : \
        {"titre": "5 mots au plus", "brief": "la consigne complète qu'une autre tâche suivra si l'utilisateur dit oui", \
        "pourquoi": "pourquoi aujourd'hui, en une phrase"}. Rien trouvé d'utile : un tableau vide. \
        SUMMARY : une phrase à dire à voix haute, du genre « Je peux faire 2 choses pour toi aujourd'hui : … ».
        """)
        return parts.joined(separator: "\n\n")
    }

    /// Lit le bloc <SUGGESTIONS> d'une tâche du matin, 3 au plus (fonction pure, testée).
    static func parseSuggestions(_ text: String, now: Date = Date()) -> [Suggestion] {
        guard let regex = try? NSRegularExpression(pattern: #"<\s*SUGGESTIONS\s*>(.*?)<\s*/\s*SUGGESTIONS\s*>"#,
                                                   options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text),
              let data = text[range].data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let title = (item["titre"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty,
                  let brief = (item["brief"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty else { return nil }
            return Suggestion(date: now, title: String(title.prefix(60)), brief: brief, why: item["pourquoi"] as? String ?? "")
        }.prefix(3).map { $0 }
    }

    // MARK: Suggestion de connecteur

    /// Apps du Mac et leur app Composio.
    static let toolkits = [
        "notion.id": "notion", "com.tinyspeck.slackmacgap": "slack", "com.linear": "linear", "com.hnc.Discord": "discord",
        "com.figma.Desktop": "figma", "com.spotify.client": "spotify", "com.microsoft.Outlook": "outlook",
        "com.github.GitHubClient": "github", "com.clickup.desktop-app": "clickup", "com.apple.iCal": "googlecalendar",
    ]

    /// App Composio à proposer pour l'app devant : connue, pas connectée, jamais proposée (fonction pure, testée).
    static func connectorHint(bundle: String?, connected: Set<String>, hinted: Set<String>) -> String? {
        guard let bundle, let toolkit = toolkits[bundle], !connected.contains(toolkit), !hinted.contains(toolkit) else { return nil }
        return toolkit
    }
}

/// La minuterie des routines et l'écoute de l'app devant. Démarrée une fois au lancement.
@MainActor final class RoutineClock {
    static let shared = RoutineClock()
    /// Zo est-il en train d'écouter ou de répondre (branché par main).
    var isZoBusy: () -> Bool = { false }
    private var timer: Timer?
    private var lastBlocker: String?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in MainActor.assumeIsolated { RoutineClock.shared.tick() } }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            // Laisse à l'utilisateur le temps de s'installer : le premier geste après le réveil compte.
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { MainActor.assumeIsolated { RoutineClock.shared.tick() } }
        }
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { RoutineClock.shared.frontApp(app) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { MainActor.assumeIsolated { RoutineClock.shared.tick() } }
    }

    func tick() {
        Suggestions.shared.expireOld()
        var list = Routines.all
        guard let index = list.firstIndex(where: { Routines.due($0, now: Date()) }) else { return }
        let running = AppState.shared.jobs.filter { $0.status == .running }.count
        if let reason = Routines.blocker(idle: Routines.idleSeconds(), micBusy: Routines.micBusy(), sharing: Routines.screenShared(),
                                         zoBusy: isZoBusy(), jobsFull: running >= Jobs.maxRunning) {
            if reason != lastBlocker { Log.write("routine « \(list[index].title) » remise : \(reason)") }
            lastBlocker = reason
            return
        }
        lastBlocker = nil
        list[index].lastRun = Date()
        Routines.all = list
        Log.write("routine « \(list[index].title) » : \(run(list[index]))")
    }

    /// Lance la routine maintenant (minuterie ou bouton Lancer maintenant). Renvoie la phrase de Jobs.
    @discardableResult func run(_ routine: Routine) -> String {
        guard routine.isMorning else { return Jobs.shared.start(routine.brief, label: routine.title) }
        let jobs = AppState.shared.jobs.prefix(5).map { "« \($0.label) »" + ($0.summary.map { " (\($0))" } ?? "") }
        let brief = Routines.morningBrief(date: Date(), jobs: jobs, refusals: Suggestions.shared.recentRefusals,
                                          memory: Array(Memory.facts.prefix(10).map(\.text)))
        return Jobs.shared.start(brief, label: routine.title)
    }

    /// Fin d'une tâche : les suggestions du matin rejoignent la liste.
    func collect(label: String, result: String) {
        guard label == Routines.morningTitle else { return }
        let found = Routines.parseSuggestions(result)
        Suggestions.shared.add(found)
        Log.write("suggestions du matin : \(found.count) ajoutée(s)")
    }

    private func frontApp(_ app: NSRunningApplication?) {
        guard Routines.connectorHints, Composio.key != nil, let accounts = Composio.accounts else { return }
        var hinted = Set(UserDefaults.standard.stringArray(forKey: "connectorHinted") ?? [])
        guard let toolkit = Routines.connectorHint(bundle: app?.bundleIdentifier, connected: Set(accounts.map(\.toolkit)), hinted: hinted)
        else { return }
        hinted.insert(toolkit)
        UserDefaults.standard.set(Array(hinted), forKey: "connectorHinted")
        let name = app?.localizedName ?? toolkit
        Suggestions.shared.add([Suggestion(date: Date(), title: "Connecter \(name)", brief: "",
                                           why: "Tu es sur \(name) et Zo n'y a pas accès : un clic pour le connecter.",
                                           link: "heyzo://settings?section=Intégrations")])
        Log.write("suggestion de connecteur : \(toolkit)")
    }
}
