import AppKit
import CoreGraphics

/// Application de barre des menus (pas d'icône dans le Dock, voir LSUIElement dans Info.plist).
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let hotkey = PushToTalkHotkey()
    private var companion: Companion!
    private let settings = SettingsWindowController()
    private let main = MainWindowController()
    private let onboarding = OnboardingController()
    private var notch: NotchController?
    private var brainMenuItem: NSMenuItem?
    private var hintMenuItem: NSMenuItem?
    private var drawingsMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Avant tout fichier écrit : un Mac sans dossier HeyZo est un vrai premier lancement.
        let firstLaunch = Onboarding.isFirstLaunch(done: Onboarding.done, supportFolderExists: Onboarding.supportFolderExists)
        if !firstLaunch { Onboarding.done = true }
        Log.write("— Hey Zo démarre —")
        companion = Companion()
        settings.onBrainSettingsChanged = { [weak self] in self?.companion.reloadBrain() }
        NotificationCenter.default.addObserver(forName: Shortcuts.brainChanged, object: nil, queue: .main) { [weak self] _ in self?.companion.reloadBrain() }
        main.actions = MainActions(ask: { [weak self] in self?.companion.ask($0) },
                                   replay: { [weak self] in self?.companion.replay($0) },
                                   openSettings: { [weak self] in self?.settings.show() })
        Card.shared.onAsk = { [weak self] question in self?.companion.ask(question) }
        AppState.shared.refreshPermissions()
        Captures.prune(keeping: AppState.shared.history)
        RoutineClock.shared.isZoBusy = { [weak self] in (self?.companion.isBusy ?? false) || AppState.shared.isBusy }
        RoutineClock.shared.start()
        Meetings.start()
        ShelfController.shared.start()
        buildMenuBar()
        installEditMenu()
        onboarding.onBrainChanged = { [weak self] in self?.companion.reloadBrain() }
        if firstLaunch { onboarding.show() }

        hotkey.onPress = { [weak self] in self?.companion.pressBegan() }
        hotkey.onRelease = { [weak self] in self?.companion.pressEnded() }
        hotkey.onOpen = { [weak self] in self?.main.show() }
        hotkey.register()

        let notch = NotchController(overlayModel: companion.overlay.model, actions: NotchActions(
            ask: { [weak self] in self?.companion.ask($0) },
            stop: { [weak self] in self?.companion.stop() },
            forget: { [weak self] in self?.resetConversation() },
            openSettings: { [weak self] in self?.settings.show(section: $0) },
            openLog: { [weak self] in self?.openLog() },
            brainChanged: { [weak self] in self?.companion.reloadBrain() },
            quit: { [weak self] in self?.quit() },
            pressBegan: { [weak self] in self?.companion.pressBegan() },
            pressEnded: { [weak self] in self?.companion.pressEnded() },
            escape: { [weak self] in self?.companion.escape() ?? false }))
        notch.install()
        self.notch = notch
        HandoffManager.shared.install()

        // Le trousseau peut afficher une demande macOS : on le lit hors du fil principal.
        AppState.shared.brainName = "Lecture du trousseau…"
        Secrets.preload { [weak self] in
            AppState.shared.secretsLoaded = true
            ConnectorRegistry.shared.refresh()
            if Composio.key != nil { Task { try? await Composio.connectedAccounts() } } // comptes connus pour les tâches
            self?.companion.reloadBrain()
            AppState.shared.verifyAnthropicKey()
            Voice.prepare(FrontBrain.preambles)
        }

        Task { @MainActor in
            _ = await SpeechListener.requestPermissions()
            if !CGPreflightScreenCaptureAccess() {
                Log.write("enregistrement de l'écran non autorisé, demande envoyée")
                CGRequestScreenCaptureAccess()
            }
            // Mode test : `open "Hey Zo.app" --args --ask "ma question"` lance une boucle sans la voix.
            let arguments = CommandLine.arguments
            if arguments.contains("--settings") { self.settings.show() }
            if let index = arguments.firstIndex(of: "--ask"), index + 1 < arguments.count {
                try? await Task.sleep(nanoseconds: 600_000_000)
                self.companion.ask(arguments[index + 1])
            }
        }
    }

    /// `heyzo://ask?q=…` pose une question écrite (Raccourcis, Raycast, tests). `heyzo://stop` coupe Zo.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "heyzo" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
            Log.write("lien reçu : \(url.host ?? "")")
            switch url.host {
            case "ask":
                // Un lien (test, Raccourcis) ne coupe jamais une réponse en cours ni une écoute.
                if AppState.shared.isBusy || companion.isBusy { Log.write("lien ask ignoré : Zo est occupé"); break }
                if let query, !query.isEmpty { companion.ask(query) }
            case "stop": companion.stop()
            case "dictate": // essai de la dictée sans micro : le texte va dans le champ actif
                if let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "text" })?.value {
                    companion.dictation.simulate(text)
                }
            case "demo":
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                if let file = items.first(where: { $0.name == "file" })?.value {
                    companion.demo(file: URL(fileURLWithPath: file), out: items.first { $0.name == "out" }?.value.map { URL(fileURLWithPath: $0) })
                }
            case "garder": // comme le bouton Garder (tests)
                MainActor.assumeIsolated { Log.write("lien garder : \(Lessons.sentence(Lessons.keepLast()))"); InkBoard.shared.changed() }
            case "rejouer": // heyzo://rejouer?dossier=<chemin d'un dessin gardé>
                if let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "dossier" })?.value {
                    companion.replay(URL(fileURLWithPath: path, isDirectory: true))
                }
            case "settings": // heyzo://settings?section=Intégrations
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "section" }?.value
                settings.show(section: SettingsSection.allCases.first { $0.rawValue == name } ?? .account)
            case "fenetre": // heyzo://fenetre?section=Historique
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "section" }?.value
                main.show(MainSection.allCases.first { $0.rawValue == name } ?? .home)
            case "panel": notch?.setMode(.expanded)
            case "notes": ShelfController.shared.toggle()
            case "accueil": onboarding.show()
            default: break
            }
        }
    }

    /// Une app sans Dock n'a pas de menu Édition : sans lui, ⌘V/⌘C/⌘A ne marchent pas dans nos champs.
    private func installEditMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Édition")
        editMenu.addItem(withTitle: "Annuler", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Coller", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Tout sélectionner", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(withTitle: "Fermer la fenêtre", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    private func buildMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "scribble.variable", accessibilityDescription: "Hey Zo")
        }
        let menu = NSMenu()
        let hint = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        menu.addItem(hint)
        hintMenuItem = hint
        let brainItem = NSMenuItem(title: "Cerveau : …", action: nil, keyEquivalent: "")
        menu.addItem(brainItem)
        brainMenuItem = brainItem
        menu.addItem(.separator())
        menu.addItem(makeItem("Ouvrir Hey Zo", #selector(openMain), key: "0"))
        menu.addItem(makeItem("Ouvrir le panneau", #selector(openPanel)))
        menu.addItem(makeItem("Rayon de notes", #selector(toggleShelf)))
        menu.addItem(makeItem("Arrêter Zo", #selector(stopZo), key: "."))
        menu.addItem(makeItem("Réglages…", #selector(openSettings), key: ","))
        menu.addItem(makeItem("Accueil guidé…", #selector(openOnboarding)))
        menu.addItem(makeItem("Poser une question écrite…", #selector(askTypedQuestion)))
        let drawings = NSMenuItem(title: "Dessins gardés", action: nil, keyEquivalent: "")
        drawings.submenu = NSMenu(title: "Dessins gardés")
        menu.addItem(drawings)
        drawingsMenuItem = drawings
        menu.addItem(makeItem("Oublier la conversation", #selector(resetConversation)))
        menu.addItem(makeItem("Ouvrir le journal", #selector(openLog)))
        menu.addItem(makeItem("Réglages Enregistrement de l'écran…", #selector(openScreenSettings)))
        menu.addItem(.separator())
        menu.addItem(makeItem("Quitter Hey Zo", #selector(quit), key: "q"))
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func askTypedQuestion() {
        let alert = NSAlert()
        alert.messageText = "Demande à Zo"
        alert.informativeText = "Zo regardera l'écran sous ton curseur."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Demander")
        alert.addButton(withTitle: "Annuler")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        let question = field.stringValue
        // Laisse l'alerte disparaître avant la capture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.companion.ask(question) }
    }

    @objc private func openSettings() { settings.show() }

    @objc private func openPanel() { notch?.setMode(.expanded) }

    @objc private func openMain() { main.show() }
    @objc private func toggleShelf() { ShelfController.shared.toggle() }
    @objc private func openOnboarding() { onboarding.show() }

    @objc private func stopZo() { companion.stop() }

    func menuWillOpen(_ menu: NSMenu) {
        brainMenuItem?.title = "Cerveau : \(AppState.shared.brainName)"
        hintMenuItem?.title = "Hey Zo : maintiens \(Shortcuts.talk.label) et parle"
        // Les 12 derniers dessins gardés, du plus récent au plus ancien ; un clic le rejoue.
        guard let submenu = drawingsMenuItem?.submenu else { return }
        submenu.removeAllItems()
        let folders = Lessons.all()
        for folder in folders.prefix(12) {
            let item = makeItem(folder.lastPathComponent, #selector(replayDrawing(_:)))
            item.representedObject = folder
            submenu.addItem(item)
        }
        if folders.isEmpty { submenu.addItem(withTitle: "Aucun : bouton Garder sous un dessin", action: nil, keyEquivalent: "") }
        submenu.addItem(.separator())
        submenu.addItem(makeItem("Ouvrir le dossier", #selector(openDrawingsFolder)))
    }

    @objc private func replayDrawing(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? URL else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.companion.replay(folder) } // le menu se ferme d'abord
    }

    @objc private func openDrawingsFolder() {
        try? FileManager.default.createDirectory(at: Lessons.root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Lessons.root)
    }

    @objc private func resetConversation() {
        companion.resetConversation()
        AppState.shared.history.removeAll()
    }

    @objc func openLog() {
        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/HeyZo.log"))
    }

    @objc private func openScreenSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--selftest") { SelfTest.run() }
if CommandLine.arguments.contains("--models") { SelfTest.listGeminiModels() }
if let index = CommandLine.arguments.firstIndex(of: "--voice"), index + 1 < CommandLine.arguments.count { SelfTest.voice(CommandLine.arguments[index + 1]) }
if let index = CommandLine.arguments.firstIndex(of: "--ears"), index + 1 < CommandLine.arguments.count { SelfTest.ears(CommandLine.arguments[index + 1]) }

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
