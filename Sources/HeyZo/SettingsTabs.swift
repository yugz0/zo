import AppKit
import AVFoundation
import SwiftUI

/// Onglets de réglages ajoutés en phase 6 : Micro, Dictée, Raccourcis, Agents, Général, Développeur.

// MARK: - Micro

struct MicrophoneSettings: View {
    @State private var devices = Microphones.inputs()
    @State private var chosen = Microphones.chosenUID ?? ""
    @StateObject private var meter = MicMeter()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Micro", selection: $chosen) {
                Text("Celui du système").tag("")
                ForEach(devices) { Text($0.name).tag($0.uid) }
            }
            .frame(maxWidth: 420)
            .onChange(of: chosen) { _, uid in Microphones.chosenUID = uid.isEmpty ? nil : uid }
            Text("Zo écoute avec ce micro quand tu maintiens le raccourci. Un micro débranché laisse la place à celui du système.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(meter.running ? "J'écoute…" : "Tester 4 secondes") { meter.run() }.disabled(meter.running)
                ProgressView(value: Double(meter.level)).frame(width: 200)
                Text(meter.verdict).font(.caption).foregroundStyle(.secondary)
            }
            Button("Actualiser la liste") { devices = Microphones.inputs() }.buttonStyle(.link).font(.caption)
        }
    }
}

/// Niveau du micro choisi pendant 4 s, sans transcription ni envoi.
final class MicMeter: ObservableObject {
    @Published var level: Float = 0
    @Published var running = false
    @Published var verdict = ""
    private var engine: AVAudioEngine?
    private var peak: Float = 0

    func run() {
        let engine = AVAudioEngine()
        Microphones.apply(to: engine)
        let input = engine.inputNode
        peak = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak self] buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<count { sum += samples[i] * samples[i] }
            let value = min(1, sqrt(sum / Float(max(count, 1))) * 8)
            DispatchQueue.main.async { self?.level = value; self?.peak = max(self?.peak ?? 0, value) }
        }
        do { try engine.start() } catch { verdict = "Micro indisponible."; return }
        self.engine = engine
        running = true
        verdict = "Parle un peu…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
            self.running = false
            self.level = 0
            self.verdict = self.peak > 0.15 ? "Je t'entends bien." : self.peak > 0.03 ? "Je t'entends, mais faiblement." : "Rien entendu : vérifie le micro ou sa permission."
        }
    }
}

// MARK: - Dictée

struct DictationSettings: View {
    @State private var cleanup = AppSettings.dictationCleanup
    @State private var learned = CorrectionLearner.store.replacements.sorted { $0.key < $1.key }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Maintiens \(Shortcuts.dictation.label) dans n'importe quel champ, parle, relâche : le texte s'écrit à ton curseur. Double appui rapide : mains libres jusqu'au prochain appui. Le raccourci se change dans Raccourcis.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Nettoyer la dictée avec Haiku (hésitations, ponctuation, 1,5 s au plus)", isOn: $cleanup)
                .onChange(of: cleanup) { _, value in AppSettings.dictationCleanup = value }
            Text("Demande la clé Anthropic ; sans elle, le texte part tel que reconnu.").font(.caption).foregroundStyle(.secondary)
            Text("Mots appris").font(.headline).padding(.top, 6)
            Text("Quand tu corriges un mot juste après une dictée, Zo le retient. Toujours connus : \(CorrectionLearner.seedTerms.joined(separator: ", ")).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if learned.isEmpty { Text("Aucune correction apprise pour l'instant.").font(.callout).foregroundStyle(.secondary) }
            ForEach(learned, id: \.key) { wrong, right in
                HStack {
                    Text("« \(wrong) » devient « \(right) »")
                    Spacer()
                    Button("Oublier") {
                        CorrectionLearner.forget(wrong)
                        learned = CorrectionLearner.store.replacements.sorted { $0.key < $1.key }
                    }.buttonStyle(.link)
                }.font(.callout)
            }
        }
    }
}

// MARK: - Raccourcis

struct ShortcutSettings: View {
    @State private var talk = Shortcuts.talk.id
    @State private var dictation = Shortcuts.dictation.id
    @State private var zone = Shortcuts.zone
    @State private var open = Shortcuts.open.id

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            picker("Parler à Zo (maintenu)", $talk, Shortcuts.talkChoices.map { ($0.id, $0.label) }, key: "shortcutTalk")
            picker("Dictée partout (maintenue)", $dictation, Shortcuts.dictationChoices.map { ($0.id, $0.label) }, key: "shortcutDictation")
            Toggle("Envoyer une zone : Shift + Option pour capturer, Option + clic pour attacher", isOn: $zone)
                .onChange(of: zone) { _, value in UserDefaults.standard.set(value, forKey: "shortcutZone") }
            picker("Ouvrir la fenêtre Hey Zo", $open, Shortcuts.openChoices.map { ($0.id, $0.label) }, key: "shortcutOpen")
            Text("Échap arrête toujours Zo. Les raccourcis Parler et Ouvrir ne demandent aucune permission ; la dictée et l'envoi de zone lisent les touches de modification.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func picker(_ title: String, _ selection: Binding<String>, _ choices: [(String, String)], key: String) -> some View {
        Picker(title, selection: selection) {
            ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
        }
        .frame(maxWidth: 420)
        .onChange(of: selection.wrappedValue) { _, value in
            UserDefaults.standard.set(value, forKey: key)
            NotificationCenter.default.post(name: Shortcuts.changed, object: nil)
        }
    }
}

// MARK: - Agents

struct AgentSettings: View {
    @ObservedObject private var state = AppState.shared
    @State private var engine = Jobs.prefersCodex ? "codex" : "claude"
    @State private var cap = String(format: "%.2f", Jobs.costCap)
    @State private var learned = Learned.lines

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Les tâches de fond travaillent pendant que tu fais autre chose, deux à la fois au plus, chacune dans son dossier. Zo te prévient à la fin, ou quand une tâche a besoin de toi.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Moteur", selection: $engine) {
                Text("Claude Code (ton abonnement, défaut)").tag("claude")
                Text("Codex sur OpenRouter (payant)").tag("codex")
            }
            .pickerStyle(.radioGroup)
            .onChange(of: engine) { _, value in UserDefaults.standard.set(value == "codex" ? "codex" : nil, forKey: "jobEngine") }
            if engine == "codex" {
                HStack {
                    Text("Plafond par tâche, en dollars")
                    TextField("0,20", text: $cap).textFieldStyle(.roundedBorder).frame(width: 70)
                        .onSubmit {
                            if let value = Double(cap.replacingOccurrences(of: ",", with: ".")), value > 0 { UserDefaults.standard.set(value, forKey: "jobCostCap") }
                            cap = String(format: "%.2f", Jobs.costCap)
                        }
                }
            }
            HStack {
                Button("Ouvrir le dossier des tâches") {
                    try? FileManager.default.createDirectory(at: Jobs.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(Jobs.root)
                }
                Button("Arrêter toutes les tâches") { Task { @MainActor in Jobs.shared.stopAll() } }
                    .disabled(!state.jobs.contains { $0.status == .running })
            }
            Text("\(state.jobs.filter { $0.status == .running }.count) en cours, \(state.jobs.filter { $0.status == .waiting }.count) qui attendent ta réponse.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Appris par les tâches").font(.headline).padding(.top, 6)
            Text("Une tâche qui découvre une méthode ou un piège le note ; les suivantes le reçoivent avec leur consigne.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if learned.isEmpty { Text("Rien pour l'instant.").font(.callout).foregroundStyle(.secondary) }
            ForEach(learned, id: \.self) { line in
                HStack(alignment: .top) {
                    Text(line).font(.callout)
                    Spacer()
                    Button("Oublier") { Learned.forget(line); learned = Learned.lines }.buttonStyle(.link).font(.caption)
                }
            }
            if !learned.isEmpty { Button("Tout oublier") { Learned.clear(); learned = [] }.buttonStyle(.link).font(.caption) }
        }
    }
}

// MARK: - Routines

struct RoutineSettings: View {
    @State private var routines = Routines.all
    @State private var hints = Routines.connectorHints
    @State private var newTitle = ""
    @State private var newBrief = ""
    @State private var newHour = 9
    @State private var said: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Chaque routine lance une tâche de fond Claude Code (ton abonnement) une fois par jour, à partir de son heure. Pas de tâche système : la minuterie tourne dans Hey Zo, Mac allumé et toi devant, jamais pendant un appel ni un partage d'écran.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach($routines) { $routine in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Toggle(routine.title, isOn: $routine.enabled)
                        Spacer()
                        Picker("", selection: $routine.hour) { ForEach(5..<23) { Text("dès \($0) h").tag($0) } }.frame(width: 100)
                    }
                    HStack(spacing: 12) {
                        Toggle("En semaine seulement", isOn: $routine.weekdaysOnly).font(.caption)
                        Button("Lancer maintenant") { said = RoutineClock.shared.run(routine) }.buttonStyle(.link).font(.caption)
                        if !routine.isMorning {
                            Button("Supprimer") { routines.removeAll { $0.id == routine.id } }.buttonStyle(.link).font(.caption)
                        }
                        Spacer()
                        Text(routine.lastRun.map { "dernière : " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "jamais lancée")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(routine.isMorning ? "Lit tes mails, ton agenda et tes apps connectées, sans rien envoyer, et propose au plus 3 choses à faire dans Suggestions. Zo te le dit en une phrase."
                         : routine.brief)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                .padding(.vertical, 4)
            }
            if let said { Text(said).font(.caption) }
            Text("Nouvelle routine").font(.headline).padding(.top, 6)
            TextField("Nom (ex. : Point sur les relances)", text: $newTitle).textFieldStyle(.roundedBorder)
            TextField("Consigne complète de la tâche", text: $newBrief, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(2...5)
            HStack {
                Picker("Heure", selection: $newHour) { ForEach(5..<23) { Text("dès \($0) h").tag($0) } }.frame(width: 160)
                Button("Ajouter") {
                    routines.append(Routine(title: newTitle.trimmingCharacters(in: .whitespaces), brief: newBrief.trimmingCharacters(in: .whitespacesAndNewlines), hour: newHour))
                    newTitle = ""; newBrief = ""
                }
                .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty || newBrief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Toggle("Proposer de connecter l'app devant quand Zo n'y a pas accès (Composio)", isOn: $hints)
                .onChange(of: hints) { _, value in Routines.connectorHints = value }
                .padding(.top, 6)
        }
        // Relit avant d'écrire : la minuterie a pu noter un lancement entre-temps.
        .onChange(of: routines) { _, value in
            let runs = Dictionary(uniqueKeysWithValues: Routines.all.map { ($0.id, $0.lastRun) })
            Routines.all = value.map { var item = $0; item.lastRun = runs[item.id] ?? item.lastRun; return item }
        }
    }
}

// MARK: - Général

struct GeneralSettings: View {
    @ObservedObject private var state = AppState.shared
    @State private var twoStage = AppSettings.twoStage
    @State private var effort = AppSettings.thinkingEffort
    @State private var confirmClear = false
    @State private var keepCaptures = Captures.enabled
    @State private var shelf = ShelfController.enabled
    @State private var meetings = UserDefaults.standard.object(forKey: "meetingSurface") as? Bool ?? true
    @State private var continuous = ContinuousListening.enabled
    @State private var facts = Memory.facts
    @AppStorage("mascot") private var mascot = "nuage"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Personnage").font(.headline)
            HStack(spacing: 10) {
                ForEach(Mascot.all) { pack in
                    Button { mascot = pack.id } label: {
                        VStack(spacing: 4) {
                            ZoCloud(size: 54, mascot: pack)
                            Text(pack.name).font(.caption)
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.85)))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Mascot.named(mascot) == pack ? Color.accentColor : .clear, lineWidth: 2))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Personnage \(pack.name)")
                }
            }
            Divider()
            Toggle("Premier étage rapide (Haiku répond ou passe la main au grand cerveau)", isOn: $twoStage)
                .onChange(of: twoStage) { _, value in AppSettings.twoStage = value; NotificationCenter.default.post(name: Shortcuts.brainChanged, object: nil) }
            Picker("Réflexion des modèles Claude", selection: $effort) {
                Text("Courte").tag("low"); Text("Moyenne").tag("medium"); Text("Longue").tag("high")
            }
            .pickerStyle(.segmented).frame(maxWidth: 320)
            .onChange(of: effort) { _, value in AppSettings.thinkingEffort = value }
            Text("Plus longue = réponses plus sûres, premier mot plus lent.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("\(state.history.count) questions dans l'historique (200 au plus), gardées sur ce Mac.").font(.callout)
            Toggle("Garder l'image de l'écran de chaque question dans l'historique", isOn: $keepCaptures)
                .onChange(of: keepCaptures) { _, value in Captures.enabled = value }
            Text("Coupé par défaut. Les images restent sur ce Mac et partent avec leur question.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle("Rayon de notes au bord droit de l'écran (la souris collée au bord l'ouvre)", isOn: $shelf)
                .onChange(of: shelf) { _, value in ShelfController.enabled = value }
            Toggle("Prévenir dans l'encoche quand une réunion du Calendrier commence", isOn: $meetings)
                .onChange(of: meetings) { _, value in UserDefaults.standard.set(value, forKey: "meetingSurface") }
            Toggle("Écoute continue au casque : après une réponse, Zo réécoute seul (le silence ferme la phrase)", isOn: $continuous)
                .onChange(of: continuous) { _, value in ContinuousListening.enabled = value }
            Text("Le rayon s'ouvre aussi depuis le menu Hey Zo. La réunion se lit dans le Calendrier du Mac si son accès est déjà donné, avec Rejoindre quand il y a un lien de visio.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Effacer l'historique", role: .destructive) { confirmClear = true }.disabled(state.history.isEmpty)
                Button("Ouvrir le dossier de Zo") { NSWorkspace.shared.open(AppState.historyURL.deletingLastPathComponent()) }
            }
            Divider()
            Text("Mémoire").font(.headline)
            Text("Ce que Zo a retenu quand tu lui as dit « retiens que… ». Dis-lui « oublie que… », ou retire une ligne ici.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if facts.isEmpty { Text("Rien pour l'instant.").font(.callout).foregroundStyle(.secondary) }
            ForEach(facts, id: \.id) { fact in
                HStack(alignment: .top) {
                    Text(fact.text).font(.callout)
                    Spacer()
                    Button("Oublier") { _ = Memory.forgetTool(fact.id); facts = Memory.facts }.buttonStyle(.link).font(.caption)
                }
            }
        }
        .confirmationDialog("Effacer les \(state.history.count) questions de l'historique ?", isPresented: $confirmClear) {
            Button("Effacer", role: .destructive) { state.history.removeAll(); Captures.prune(keeping: []) }
        } message: { Text("Les dessins gardés et les tâches restent.") }
    }
}

// MARK: - Développeur

struct DeveloperSettings: View {
    @State private var anthropic = UserDefaults.standard.string(forKey: "anthropicBaseURL") ?? ""
    @State private var openRouter = UserDefaults.standard.string(forKey: "openRouterBaseURL") ?? ""
    @State private var ducking = AppSettings.voiceDucking

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pour tester une panne ou un faux serveur. Vide = l'adresse officielle.").foregroundStyle(.secondary)
            field("Adresse de l'API Anthropic", $anthropic, placeholder: "https://api.anthropic.com", key: "anthropicBaseURL")
            field("Adresse d'OpenRouter", $openRouter, placeholder: "https://openrouter.ai/api/v1", key: "openRouterBaseURL")
            Toggle("Baisser le son des autres apps quand Zo parle (essai réel pas encore fait)", isOn: $ducking)
                .onChange(of: ducking) { _, value in AppSettings.voiceDucking = value }
            HStack {
                Button("Ouvrir le journal") {
                    NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/HeyZo.log"))
                }
                Button("Copier le chemin du selftest") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("\"\(Bundle.main.executablePath ?? "HeyZo")\" --selftest", forType: .string)
                }
            }
            Text("Liens utiles : heyzo://ask?q=…, heyzo://fenetre, heyzo://panel, heyzo://stop, heyzo://garder.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func field(_ title: String, _ text: Binding<String>, placeholder: String, key: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout)
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).frame(maxWidth: 380)
                .onSubmit {
                    let value = text.wrappedValue.trimmingCharacters(in: .whitespaces)
                    UserDefaults.standard.set(value.hasPrefix("http") ? value : nil, forKey: key)
                    NotificationCenter.default.post(name: Shortcuts.brainChanged, object: nil)
                }
        }
    }
}

extension Shortcuts {
    /// Un réglage du cerveau a changé hors de BrainSettings : main.swift recharge le cerveau.
    static let brainChanged = Notification.Name("HeyZoBrainChanged")
}
