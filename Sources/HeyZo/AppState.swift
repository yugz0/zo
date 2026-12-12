import AppKit
import AVFoundation
import Speech

/// Réglages persistants (UserDefaults). Les secrets sont dans `Secrets`, pas ici.
enum CursorColor: String, CaseIterable, Identifiable {
    case red = "rouge", chartreuse
    var id: String { rawValue }
    var title: String { self == .red ? "Rouge" : "Chartreuse" }
}

enum AppSettings {
    static let availableModels: [(identifier: String, name: String)] = [
        ("claude-sonnet-5-5", "Claude Sonnet 5.5 (précis, défaut)"),
        ("claude-haiku-5-5", "Claude Haiku 5.5 (rapide, moins cher)"),
    ]

    /// Le grand cerveau, la liste de HeyClicky moins ce qu'OpenRouter n'a pas. Les modèles Claude passent par l'API Anthropic
    /// directe (pilotage du Mac, recherche web et cache d'Anthropic) ; les autres par OpenRouter.
    struct BrainChoice: Identifiable {
        let id: String, name: String, model: String
        /// nil : modèle Claude, effort réglé par thinkingEffort et le premier étage.
        let effort: String?
        var viaOpenRouter: Bool { effort != nil }
    }
    static let brainChoices: [BrainChoice] = [
        BrainChoice(id: "sol-medium", name: "GPT-6.1 Sol, réflexion moyenne (défaut)", model: "openai/gpt-6.1-sol", effort: "medium"),
        BrainChoice(id: "sol-low", name: "GPT-6.1 Sol, réflexion courte", model: "openai/gpt-6.1-sol", effort: "low"),
        BrainChoice(id: "terra-medium", name: "GPT-6.1 Terra (moitié prix)", model: "openai/gpt-6.1-terra", effort: "medium"),
        BrainChoice(id: "deepseek-medium", name: "DeepSeek V4.1 Flash", model: "deepseek/deepseek-v4.1-flash-1017", effort: "medium"),
        BrainChoice(id: "deepseek-high", name: "DeepSeek V4.1 Flash, réflexion longue", model: "deepseek/deepseek-v4.1-flash-1017", effort: "high"),
        BrainChoice(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", model: "claude-sonnet-5-5", effort: nil),
        BrainChoice(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", model: "claude-haiku-5-5", effort: nil),
        BrainChoice(id: "claude-opus-5-5", name: "Claude Opus 5.5", model: "claude-opus-5-5", effort: nil),
    ]
    static var brainChoice: BrainChoice {
        get { brainChoices.first { $0.id == UserDefaults.standard.string(forKey: "brainChoice") } ?? brainChoices[0] }
        set { UserDefaults.standard.set(newValue.id, forKey: "brainChoice") }
    }

    /// Adresse d'OpenRouter, surchargeable comme celle d'Anthropic pour tester une panne.
    static var openRouterBaseURL: String {
        UserDefaults.standard.string(forKey: "openRouterBaseURL") ?? "https://openrouter.ai/api/v1"
    }

    enum BrainPreference: String, CaseIterable {
        case automatic, api, claudeCode
        var label: String {
            switch self {
            case .automatic: return "Automatique (API si clé, sinon Claude Code)"
            case .api: return "API uniquement (OpenRouter ou Anthropic)"
            case .claudeCode: return "Claude Code uniquement (abonnement)"
            }
        }
    }

    /// Le modèle Claude : visée, dictée, pilotage du Mac, Claude Code, et le cerveau quand OpenRouter n'est pas branché.
    static var modelIdentifier: String {
        get { UserDefaults.standard.string(forKey: "modelIdentifier") ?? "claude-sonnet-5-5" }
        set { UserDefaults.standard.set(newValue, forKey: "modelIdentifier") }
    }

    /// Deux étages : Haiku répond vite ou passe la main à Sonnet. Coupable par : defaults write <bundle> twoStage -bool NO.
    static var twoStage: Bool {
        get { UserDefaults.standard.object(forKey: "twoStage") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "twoStage") }
    }

    /// Dictée : nettoyage par Haiku (hésitations, ponctuation). defaults write <bundle> dictationCleanup -bool NO pour le couper.
    static var dictationCleanup: Bool {
        get { UserDefaults.standard.object(forKey: "dictationCleanup") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "dictationCleanup") }
    }

    static var brainPreference: BrainPreference {
        get { BrainPreference(rawValue: UserDefaults.standard.string(forKey: "brainPreference") ?? "") ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "brainPreference") }
    }

    /// Identifiant d'espace de travail Anthropic (wrkspc_…), requis quand la clé n'est liée à aucun espace.
    /// Ce n'est pas un secret.
    static var anthropicWorkspaceIdentifier: String? {
        get { UserDefaults.standard.string(forKey: "anthropicWorkspaceIdentifier").flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: "anthropicWorkspaceIdentifier") }
    }

    /// Adresse de l'API. Surchargeable (`defaults write com.enzo.heyzo anthropicBaseURL …`) pour tester une panne réseau.
    static var anthropicBaseURL: String {
        UserDefaults.standard.string(forKey: "anthropicBaseURL") ?? "https://api.anthropic.com"
    }

    /// En-têtes communs à tous les appels Anthropic.
    static func anthropicHeaders(apiKey: String) -> [String: String] {
        var headers = ["x-api-key": apiKey, "anthropic-version": "2023-06-01"]
        if let workspace = anthropicWorkspaceIdentifier { headers["anthropic-workspace-id"] = workspace }
        return headers
    }

    /// Couleur de la flèche, des traits et des pastilles.
    static var cursorColor: CursorColor {
        get { CursorColor(rawValue: UserDefaults.standard.string(forKey: "cursorColor") ?? "") ?? .red }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "cursorColor") }
    }

    /// Masque la flèche quand Zo ne fait rien (elle réapparaît dès qu'on lui parle).
    static var hideIdleCursor: Bool {
        get { UserDefaults.standard.bool(forKey: "hideIdleCursor") }
        set { UserDefaults.standard.set(newValue, forKey: "hideIdleCursor") }
    }

    /// Zo peut cliquer, taper et faire défiler pour toi (toolset computer use). Activé par défaut.
    /// Effort de réflexion de l'API (low, medium, high). Réglable sans recompiler : defaults write <bundle> thinkingEffort low.
    static var thinkingEffort: String {
        get { UserDefaults.standard.string(forKey: "thinkingEffort") ?? "medium" }
        set { UserDefaults.standard.set(newValue, forKey: "thinkingEffort") }
    }

    /// Zo peut proposer de piloter le Mac. Toujours avec ton accord (carte ou oui à voix haute, voir Takeover).
    static var macControl: Bool {
        get { UserDefaults.standard.object(forKey: "macControl") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "macControl") }
    }

    static var voiceIdentifier: String? {
        get { UserDefaults.standard.string(forKey: "voiceIdentifier") }
        set { UserDefaults.standard.set(newValue, forKey: "voiceIdentifier") }
    }

    /// Qui parle : voix du Mac, Azure ou Gemini (repli sur la voix du Mac si la clé manque).
    /// Baisse du son des autres apps pendant que Zo parle (voix en ligne seulement, pas en Bluetooth).
    /// Éteinte tant que l'essai réel n'est pas fait : defaults write com.enzo.heyzo voiceDucking -bool YES
    static var voiceDucking: Bool {
        get { UserDefaults.standard.bool(forKey: "voiceDucking") }
        set { UserDefaults.standard.set(newValue, forKey: "voiceDucking") }
    }
    /// min (HeyClicky), mid ou max. Réglage caché.
    static var voiceDuckingLevel: String { UserDefaults.standard.string(forKey: "voiceDuckingLevel") ?? "min" }

    static var voiceProvider: CloudVoice.Provider {
        get { UserDefaults.standard.string(forKey: "voiceProvider").flatMap(CloudVoice.Provider.init) ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "voiceProvider") }
    }
    static var geminiVoice: String {
        get { UserDefaults.standard.string(forKey: "geminiVoice") ?? "Aoede" }
        set { UserDefaults.standard.set(newValue, forKey: "geminiVoice") }
    }
    static var azureRegion: String {
        get { UserDefaults.standard.string(forKey: "azureRegion") ?? "francecentral" }
        set { UserDefaults.standard.set(newValue, forKey: "azureRegion") }
    }
    static var azureVoice: String {
        get { UserDefaults.standard.string(forKey: "azureVoice") ?? "fr-FR-DeniseNeural" }
        set { UserDefaults.standard.set(newValue, forKey: "azureVoice") }
    }
}

struct InteractionRecord: Identifiable, Codable {
    var id = UUID()
    let date: Date
    let question: String
    var answer: String
    var pointedLabel: String?
    var brainName: String
    var firstSpeechSeconds: Double?
    var totalSeconds: Double?
    var failed = false
    var toolsUsed: [String] = []
    /// Sites lus pendant une recherche web (hôtes), montrés sous la réponse dans le chat.
    var sources: [String]?
    /// Coupé par l'utilisateur (nouvel appui, Échap, Arrêter) : answer = ce qui a été entendu.
    var interrupted: Bool?
    /// Statistiques du tour (panneau Statistiques) : coût en dollars, jetons, cache, temps de chaque étape.
    var cost: Double?
    var tokensIn: Int?
    var tokensOut: Int?
    var cacheRead: Int?
    var cacheWrite: Int?
    var captureSeconds: Double?
    var markSeconds: Double?
    /// Image de l'écran gardée (réglage Général), nom de fichier dans Captures.folder.
    var capture: String?
}

enum PermissionState { case granted, denied, unknown }

enum AnthropicConnection: Equatable {
    case notConfigured
    case checking
    case connected(maskedKey: String, modelAvailable: Bool)
    case needsWorkspace
    case failed(String)
}

/// État partagé lu par le panneau et les réglages.
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var brainName = "—"
    @Published var anthropic: AnthropicConnection = .notConfigured
    /// Gardé sur le disque (Application Support/HeyZo/history.json), 200 dernières questions.
    @Published var history: [InteractionRecord] = AppState.loadHistory() {
        didSet { AppState.saveHistory(history) }
    }
    @Published var isBusy = false
    /// Tâches de fond (Jobs), affichées dans l'encoche.
    @Published var jobs: [JobState] = []
    /// Ce que fait Zo en ce moment avec un connecteur (« Je regarde ton agenda… »).
    @Published var activity: String?
    /// La question vient du chat de l'encoche : les sources vont sous la réponse, pas sur une plaque à l'écran.
    var askedFromChat = false
    /// Vrai une fois la clé lue dans le trousseau (lecture hors du fil principal au démarrage).
    @Published var secretsLoaded = false
    @Published var microphone: PermissionState = .unknown
    @Published var speech: PermissionState = .unknown
    @Published var screen: PermissionState = .unknown
    @Published var accessibility: PermissionState = .unknown

    static let historyURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/history.json")

    static func loadHistory(from url: URL = historyURL) -> [InteractionRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([InteractionRecord].self, from: data)) ?? []
    }

    static func saveHistory(_ history: [InteractionRecord], to url: URL = historyURL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(history.prefix(200))).write(to: url, options: .atomic)
        } catch {
            Log.write("historique non enregistré : \(error)")
        }
    }

    func refreshPermissions() {
        microphone = Self.map(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                              denied: AVCaptureDevice.authorizationStatus(for: .audio) == .denied)
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        speech = Self.map(speechStatus == .authorized, denied: speechStatus == .denied)
        screen = CGPreflightScreenCaptureAccess() ? .granted : .denied
        accessibility = AXIsProcessTrusted() ? .granted : .denied
    }

    private static func map(_ granted: Bool, denied: Bool) -> PermissionState {
        granted ? .granted : (denied ? .denied : .unknown)
    }

    /// Vérifie la clé sans rien dépenser : la liste des modèles est gratuite.
    func verifyAnthropicKey() {
        guard let key = Secrets.read(.anthropicAPIKey) else {
            anthropic = .notConfigured
            return
        }
        anthropic = .checking
        Task {
            var request = URLRequest(url: URL(string: "\(AppSettings.anthropicBaseURL)/v1/models?limit=50")!)
            for (name, value) in AppSettings.anthropicHeaders(apiKey: key) { request.setValue(value, forHTTPHeaderField: name) }
            request.timeoutInterval = 10
            let newState: AnthropicConnection
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 {
                    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    let identifiers = (object?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
                    newState = .connected(maskedKey: Secrets.masked(key),
                                          modelAvailable: identifiers.contains(AppSettings.modelIdentifier))
                    Log.write("compte Anthropic : clé valide, \(identifiers.count) modèles, \(AppSettings.modelIdentifier) dispo=\(identifiers.contains(AppSettings.modelIdentifier))")
                } else if status == 401 {
                    newState = .failed("Clé refusée par Anthropic (401). Recrée-la dans la Console.")
                } else if status == 403 {
                    newState = .failed("Clé sans droit d'accès (403). Vérifie l'espace de travail de la clé.")
                } else {
                    // Le corps d'erreur d'Anthropic ne contient pas la clé : on peut l'afficher et le journaliser.
                    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    let message = ((object?["error"] as? [String: Any])?["message"] as? String) ?? String(data: data, encoding: .utf8) ?? ""
                    Log.write("compte Anthropic : HTTP \(status) \(message.prefix(300))")
                    if message.contains("anthropic-workspace-id") {
                        newState = .needsWorkspace
                    } else {
                        newState = .failed("Anthropic répond \(status) : \(message.prefix(160))")
                    }
                }
            } catch {
                newState = .failed("Pas de réseau ou Anthropic injoignable.")
            }
            await MainActor.run { self.anthropic = newState }
        }
    }
}
