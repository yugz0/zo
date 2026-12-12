import AppKit
import AVFoundation
import SwiftUI

/// Fenêtre de réglages : compte Anthropic, cerveau et modèle, voix, permissions, connecteurs.
final class SettingsWindowController {
    private var window: NSWindow?
    var onBrainSettingsChanged: (() -> Void)?

    func show(section: SettingsSection = .account) {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(initialSection: section,
                                                                      onBrainSettingsChanged: { [weak self] in self?.onBrainSettingsChanged?() }))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Réglages de Hey Zo"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 680, height: 560))
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case account = "Compte Anthropic"
    case brain = "Cerveau et modèle"
    case voice = "Voix"
    case cursor = "Curseur"
    case permissions = "Permissions"
    case connectors = "Intégrations"
    case microphone = "Micro"
    case dictation = "Dictée"
    case shortcuts = "Raccourcis"
    case agents = "Agents"
    case routines = "Routines"
    case general = "Général"
    case developer = "Développeur"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .account: return "key.horizontal"
        case .brain: return "sparkles"
        case .voice: return "waveform"
        case .cursor: return "cursorarrow.motionlines"
        case .permissions: return "lock.shield"
        case .connectors: return "point.3.connected.trianglepath.dotted"
        case .microphone: return "mic"
        case .dictation: return "text.cursor"
        case .shortcuts: return "keyboard"
        case .agents: return "person.2.wave.2"
        case .routines: return "alarm"
        case .general: return "gearshape"
        case .developer: return "hammer"
        }
    }

    /// Contenu de la section, le même dans la fenêtre et dans l'encoche.
    @ViewBuilder func content(onChange: @escaping () -> Void) -> some View {
        switch self {
        case .account: AccountSettings(onChange: onChange)
        case .brain: BrainSettings(onChange: onChange)
        case .voice: VoiceSettings()
        case .cursor: CursorSettings()
        case .permissions: PermissionSettings()
        case .connectors: ConnectorSettings()
        case .microphone: MicrophoneSettings()
        case .dictation: DictationSettings()
        case .shortcuts: ShortcutSettings()
        case .agents: AgentSettings()
        case .routines: RoutineSettings()
        case .general: GeneralSettings()
        case .developer: DeveloperSettings()
        }
    }
}

struct SettingsView: View {
    @State var initialSection: SettingsSection
    let onBrainSettingsChanged: () -> Void
    @ObservedObject private var state = AppState.shared

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 2) {
                ForEach(SettingsSection.allCases) { section in
                    let selected = section == initialSection
                    Button { initialSection = section } label: {
                        Label(section.rawValue, systemImage: section.symbol)
                            .foregroundStyle(selected ? Color.white : .primary)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? ZoStyle.ink : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(10)
            .navigationSplitViewColumnWidth(190)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(initialSection.rawValue).font(.title2.weight(.semibold))
                    initialSection.content(onChange: onBrainSettingsChanged)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .tint(ZoStyle.ink)
        .accentColor(ZoStyle.ink)
    }
}

// MARK: - Compte Anthropic

struct AccountSettings: View {
    let onChange: () -> Void
    @ObservedObject private var state = AppState.shared
    @State private var pastedKey = ""
    @State private var workspace = AppSettings.anthropicWorkspaceIdentifier ?? ""
    /// Tant que le trousseau n'a pas répondu, on ne le relit pas sur le fil principal (il attendrait la demande macOS).
    private var hasKey: Bool { state.secretsLoaded && Secrets.read(.anthropicAPIKey) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hey Zo appelle l'API officielle d'Anthropic avec une clé de ton compte. Les appels sont facturés sur ce compte (tes crédits de la Console d'abord). La clé reste dans le trousseau du Mac, elle n'est jamais affichée ni écrite dans le journal.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            statusRow

            if case .needsWorkspace = state.anthropic { workspaceField }

            if case .connected = state.anthropic {} else if case .needsWorkspace = state.anthropic {} else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. Ouvre la Console, crée une clé (nom conseillé : hey-zo).").font(.callout)
                    Button("Ouvrir la Console Anthropic") {
                        NSWorkspace.shared.open(URL(string: "https://console.anthropic.com/settings/keys")!)
                    }
                    Text("2. Colle-la ici, puis Enregistrer.").font(.callout).padding(.top, 4)
                    HStack {
                        SecureField("sk-ant-…", text: $pastedKey).textFieldStyle(.roundedBorder).frame(maxWidth: 340)
                        Button("Enregistrer") { saveKey() }.disabled(!pastedKey.hasPrefix("sk-ant-"))
                    }
                    if !pastedKey.isEmpty && !pastedKey.hasPrefix("sk-ant-") {
                        Text("Une clé Anthropic commence par sk-ant-.").font(.caption).foregroundStyle(.orange)
                    }
                }
            }

            HStack {
                Button("Tester la connexion") { state.verifyAnthropicKey() }
                    .disabled(!hasKey)
                Button("Retirer la clé", role: .destructive) {
                    Secrets.delete(.anthropicAPIKey)
                    state.anthropic = .notConfigured
                    onChange()
                }
                .disabled(!hasKey)
            }
            Text("Le test lit la liste des modèles : il ne consomme aucun crédit.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var statusRow: some View {
        switch state.anthropic {
        case .notConfigured:
            Label("Aucune clé : Hey Zo passe par Claude Code (ton abonnement).", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .checking:
            HStack { ProgressView().controlSize(.small); Text("Vérification…") }
        case .connected(let masked, let modelAvailable):
            VStack(alignment: .leading, spacing: 4) {
                Label("Connecté avec la clé \(masked)", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                if !modelAvailable {
                    Text("Le modèle \(AppSettings.modelIdentifier) n'apparaît pas pour ce compte. Choisis-en un autre dans Cerveau et modèle.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        case .needsWorkspace:
            Label("Clé valide mais liée à aucun espace de travail : indique lequel utiliser.", systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private var workspaceField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Dans la Console : Settings > Workspaces, ouvre l'espace (Default par exemple) et copie son identifiant (il commence par wrkspc_). Autre option : recréer la clé à l'intérieur d'un espace de travail.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Button("Ouvrir les espaces de travail") {
                NSWorkspace.shared.open(URL(string: "https://console.anthropic.com/settings/workspaces")!)
            }
            HStack {
                TextField("wrkspc_…", text: $workspace).textFieldStyle(.roundedBorder).frame(maxWidth: 340)
                Button("Utiliser cet espace") {
                    AppSettings.anthropicWorkspaceIdentifier = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
                    state.verifyAnthropicKey()
                    onChange()
                }
                .disabled(!workspace.hasPrefix("wrkspc_"))
            }
        }
    }

    private func saveKey() {
        let key = pastedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        pastedKey = ""
        guard Secrets.save(key, for: .anthropicAPIKey) else {
            state.anthropic = .failed("Impossible d'écrire dans le trousseau.")
            return
        }
        state.verifyAnthropicKey()
        onChange()
    }
}

// MARK: - Cerveau

struct BrainSettings: View {
    let onChange: () -> Void
    @State private var choice = AppSettings.brainChoice.id
    @State private var model = AppSettings.modelIdentifier
    @State private var preference = AppSettings.brainPreference
    @ObservedObject private var state = AppState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Actif : \(state.brainName)").font(.callout.weight(.medium))
            Picker("Cerveau", selection: $choice) {
                ForEach(AppSettings.brainChoices) { Text($0.name).tag($0.id) }
            }
            .frame(maxWidth: 420)
            .onChange(of: choice) { _, newValue in
                AppSettings.brainChoice = AppSettings.brainChoices.first { $0.id == newValue } ?? AppSettings.brainChoices[0]
                onChange()
            }
            Text("GPT et DeepSeek passent par OpenRouter (clé ci-dessous). Sans clé OpenRouter, Zo garde Claude.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Modèle Claude", selection: $model) {
                ForEach(AppSettings.availableModels, id: \.identifier) { Text($0.name).tag($0.identifier) }
            }
            .frame(maxWidth: 420)
            .onChange(of: model) { _, newValue in AppSettings.modelIdentifier = newValue; onChange() }
            Text("Claude vise les boutons, nettoie la dictée et pilote le Mac, quel que soit le cerveau.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Passer par", selection: $preference) {
                ForEach(AppSettings.BrainPreference.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .onChange(of: preference) { _, newValue in AppSettings.brainPreference = newValue; onChange() }
            Divider()
            OpenRouterSettings(onChange: onChange)
        }
    }
}

/// Clé OpenRouter collée dans le trousseau (jamais affichée), vérifiée sans dépense par GET /key.
struct OpenRouterSettings: View {
    let onChange: () -> Void
    @ObservedObject private var state = AppState.shared
    @State private var pastedKey = ""
    @State private var status = ""
    @State private var hasKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Clé OpenRouter").font(.headline)
            Text("Facturée sur ton compte OpenRouter, au prix du modèle (GPT-6.1 Sol : 2 $ le million de jetons lus, 10 $ écrits).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                SecureField(hasKey ? "Clé enregistrée dans le trousseau" : "sk-or-…", text: $pastedKey)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                Button("Enregistrer") {
                    let key = pastedKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    pastedKey = ""
                    guard Secrets.save(key, for: .openRouterAPIKey) else { status = "Impossible d'écrire dans le trousseau."; return }
                    refresh()
                    test()
                    onChange()
                }
                .disabled(!pastedKey.trimmingCharacters(in: .whitespaces).hasPrefix("sk-or-"))
                Button("Retirer", role: .destructive) {
                    Secrets.delete(.openRouterAPIKey)
                    status = "Clé retirée."
                    refresh()
                    onChange()
                }
                .disabled(!hasKey)
            }
            HStack {
                Button("Tester la connexion") { test() }.disabled(!hasKey)
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() { hasKey = state.secretsLoaded && Secrets.read(.openRouterAPIKey) != nil }

    private func test() {
        guard let key = Secrets.read(.openRouterAPIKey) else { return }
        status = "Vérification…"
        Task {
            let text = await Self.verify(key)
            await MainActor.run { status = text }
        }
    }

    /// GET /key : gratuit, dit si la clé vit et ce qui a déjà été dépensé.
    static func verify(_ key: String) async -> String {
        var request = URLRequest(url: URL(string: "\(AppSettings.openRouterBaseURL)/key")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return "OpenRouter injoignable." }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        Log.write("compte OpenRouter : test de la clé, HTTP \(status)")
        guard status == 200 else { return status == 401 ? "Clé refusée par OpenRouter (401)." : "OpenRouter répond \(status)." }
        let info = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]
        let used = (info?["usage"] as? Double).map { String(format: "%.2f $ dépensés", $0) } ?? "dépense inconnue"
        let left = (info?["limit_remaining"] as? Double).map { String(format: ", reste %.2f $", $0) } ?? ""
        return "Clé valide, \(used)\(left)."
    }
}

// MARK: - Voix

struct VoiceSettings: View {
    @State private var selected = AppSettings.voiceIdentifier ?? ""
    private let previewSynthesizer = AVSpeechSynthesizer()
    private var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("fr") }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Voix", selection: $selected) {
                Text("Automatique (meilleure installée)").tag("")
                ForEach(voices, id: \.identifier) { voice in
                    Text("\(voice.name) · \(voice.language) · \(Self.qualityName(voice.quality))").tag(voice.identifier)
                }
            }
            .frame(maxWidth: 440)
            .onChange(of: selected) { _, newValue in AppSettings.voiceIdentifier = newValue.isEmpty ? nil : newValue }
            Button("Écouter") {
                let utterance = AVSpeechUtterance(string: "Salut, c'est Zo. Je regarde ton écran quand tu me parles.")
                utterance.voice = selected.isEmpty ? Voice.bestFrenchVoice() : AVSpeechSynthesisVoice(identifier: selected)
                previewSynthesizer.speak(utterance)
            }
            Text("Pour une voix plus naturelle, gratuite et locale : Réglages Système > Accessibilité > Contenu énoncé > Voix du système > Gérer les voix, puis télécharger une voix française « Premium » ou « Améliorée ».")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Ouvrir Contenu énoncé") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent")!)
            }
            Divider()
            CloudVoiceSettings()
        }
    }

    static func qualityName(_ quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .premium: return "Premium"
        case .enhanced: return "Améliorée"
        default: return "Standard"
        }
    }
}

// MARK: - Curseur

struct CursorSettings: View {
    @State private var color = AppSettings.cursorColor
    @State private var hideIdle = AppSettings.hideIdleCursor
    @State private var macControl = AppSettings.macControl

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Couleur de la flèche et des dessins", selection: $color) {
                ForEach(CursorColor.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)
            .onChange(of: color) { _, newValue in AppSettings.cursorColor = newValue }
            Toggle("Masquer la flèche quand Zo ne fait rien", isOn: $hideIdle)
                .onChange(of: hideIdle) { _, newValue in AppSettings.hideIdleCursor = newValue }
            Text("La flèche suit ta souris et vole vers ce que Zo te montre. Elle laisse toujours passer tes clics.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Zo peut proposer de piloter le Mac (toujours avec ton accord)", isOn: $macControl)
                .onChange(of: macControl) { _, newValue in AppSettings.macControl = newValue }
            Text("Il te demande avant de cliquer, écrire ou faire défiler. Échap l'arrête et te rend la main. Il ne tape jamais de mot de passe et te demande avant d'envoyer, payer ou supprimer.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Permissions

struct PermissionSettings: View {
    @ObservedObject private var state = AppState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            row("Micro", state.microphone, "Privacy_Microphone")
            row("Reconnaissance vocale", state.speech, "Privacy_SpeechRecognition")
            row("Enregistrement de l'écran", state.screen, "Privacy_ScreenCapture")
            row("Accessibilité (pilotage du Mac, Échap)", state.accessibility, "Privacy_Accessibility")
            Text("Le raccourci ⌃⌥Espace ne demande aucune permission. L'Accessibilité ne sert qu'au pilotage du Mac.").font(.caption).foregroundStyle(.secondary)
            Button("Actualiser") { state.refreshPermissions() }
        }
        .onAppear { state.refreshPermissions() }
    }

    private func row(_ title: String, _ permission: PermissionState, _ pane: String) -> some View {
        HStack {
            Image(systemName: permission == .granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(permission == .granted ? .green : .red)
            Text(title).frame(width: 200, alignment: .leading)
            if permission != .granted {
                Button("Ouvrir les réglages") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                }
            }
        }
    }
}

/// Voix en ligne : fournisseur, clé collée dans le trousseau (jamais affichée), réglages en clair.
struct CloudVoiceSettings: View {
    @ObservedObject private var state = AppState.shared
    @State private var provider = AppSettings.voiceProvider
    @State private var region = AppSettings.azureRegion
    @State private var azureVoice = AppSettings.azureVoice
    @State private var geminiVoice = AppSettings.geminiVoice
    @State private var pastedKey = ""
    @State private var status = ""
    @State private var preview: Voice = { let voice = Voice(); voice.allowsDucking = false; return voice }()
    @State private var hasKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Qui parle", selection: $provider) {
                ForEach(CloudVoice.Provider.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .onChange(of: provider) { _, p in AppSettings.voiceProvider = p; pastedKey = ""; status = ""; refresh() }
            if let secret = provider.key {
                Text(provider == .gemini
                     ? "Le texte des réponses part chez Google. Facturé sur ton projet Google Cloud (environ 5 $ par mois à 50 questions par jour)."
                     : "Le texte des réponses part chez Microsoft. Palier F0 : au-delà de 500 000 caractères par mois, Azure refuse, sans frais.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    SecureField(hasKey ? "Clé enregistrée dans le trousseau" : (provider == .gemini ? "Clé API Gemini (AIza…)" : "Clé 1 de la ressource Speech"), text: $pastedKey)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                    Button("Enregistrer") {
                        let key = pastedKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        pastedKey = ""
                        status = Secrets.save(key, for: secret) ? "Clé enregistrée." : "Impossible d'écrire dans le trousseau."
                        refresh()
                    }
                    .disabled(pastedKey.trimmingCharacters(in: .whitespaces).count < 20)
                    Button("Retirer", role: .destructive) { Secrets.delete(secret); status = "Clé retirée."; refresh() }
                        .disabled(!hasKey)
                }
                if provider == .azure {
                    HStack {
                        TextField("Région (francecentral)", text: $region).textFieldStyle(.roundedBorder).frame(maxWidth: 180)
                            .onChange(of: region) { _, v in AppSettings.azureRegion = v.trimmingCharacters(in: .whitespaces).lowercased() }
                        TextField("Voix (fr-FR-DeniseNeural)", text: $azureVoice).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                            .onChange(of: azureVoice) { _, v in AppSettings.azureVoice = v.trimmingCharacters(in: .whitespaces) }
                    }
                } else {
                    TextField("Voix (Aoede)", text: $geminiVoice).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                        .onChange(of: geminiVoice) { _, v in AppSettings.geminiVoice = v.trimmingCharacters(in: .whitespaces) }
                    Text("Autres voix : Kore, Puck, Charon, Leda, Orus, Zephyr, Achird, Sulafat… (30 au total, toutes parlent français).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Écouter") {
                        status = "Demande en cours…"
                        var failed = false
                        preview.stop()
                        preview.onCloudFailure = { status = $0; failed = true }
                        preview.speak("Salut, c'est Zo. Je regarde ton écran quand tu me parles.") { if !failed { status = "Ça marche." } }
                        preview.flush()
                    }
                    .disabled(!hasKey)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() { hasKey = state.secretsLoaded && provider.key.flatMap(Secrets.read) != nil }
}
