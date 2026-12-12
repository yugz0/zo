import AppKit
import SwiftUI

/// Accueil guidé : bienvenue, permissions, cerveau, entretien de départ, premier essai. S'ouvre seul au tout premier
/// lancement (pas de dossier HeyZo encore), sinon par le menu Hey Zo > Accueil guidé.
enum Onboarding {
    static var done: Bool {
        get { UserDefaults.standard.bool(forKey: "onboardingDone") }
        set { UserDefaults.standard.set(newValue, forKey: "onboardingDone") }
    }

    /// Premier lancement : rien de fait et aucun fichier de Hey Zo sur ce Mac (fonction pure, testée).
    static func isFirstLaunch(done: Bool, supportFolderExists: Bool) -> Bool { !done && !supportFolderExists }

    static var supportFolderExists: Bool {
        FileManager.default.fileExists(atPath: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HeyZo").path)
    }

    /// Questions de l'entretien de départ et la phrase de mémoire de chaque réponse.
    static let questions: [(question: String, placeholder: String, fact: (String) -> String)] = [
        ("Comment veux-tu que je t'appelle ?", "Alex", { "Il veut qu'on l'appelle \($0)" }),
        ("Sur quoi tu travailles en ce moment ?", "mes projets, mes études…", { "En ce moment, il travaille sur : \($0)" }),
        ("Qui sont les gens importants autour de toi ?", "prénoms et qui ils sont", { "Les gens importants pour lui : \($0)" }),
        ("Comment je dois te parler ?", "court et direct, détaillé, tutoiement…", { "Façon de lui parler : \($0)" }),
        ("Qu'est-ce que tu veux que je fasse le plus pour toi ?", "mails, agenda, recherche…", { "Ce qu'il attend surtout de Zo : \($0)" }),
    ]

    /// Faits à retenir depuis les réponses, réponses vides ignorées (fonction pure, testée).
    static func facts(_ answers: [String]) -> [String] {
        zip(questions, answers).compactMap { item, answer in
            let clean = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : item.fact(clean)
        }
    }

    static func remember(_ answers: [String]) -> Int {
        var known = Memory.facts
        var added = 0
        for fact in facts(answers) {
            let result = Memory.saving(fact, to: known)
            if result.new { known = result.facts; added += 1 }
        }
        if added > 0 { Memory.store(known); Log.write("accueil : \(added) fait(s) retenu(s) à l'entretien") }
        return added
    }
}

final class OnboardingController {
    private var window: NSWindow?
    var onBrainChanged: () -> Void = {}

    func show() {
        if window == nil {
            let view = OnboardingView(onBrainChanged: { [weak self] in self?.onBrainChanged() }, close: { [weak self] in self?.window?.close() })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Bienvenue dans Hey Zo"
            window.styleMask = [.titled, .closable]
            window.setContentSize(NSSize(width: 620, height: 560))
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct OnboardingView: View {
    let onBrainChanged: () -> Void
    let close: () -> Void
    @State private var step = 0
    @State private var answers = Array(repeating: "", count: Onboarding.questions.count)
    @State private var remembered: Int?
    private let titles = ["Bienvenue", "Permissions", "Cerveau", "Faisons connaissance", "C'est parti"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach(titles.indices, id: \.self) { index in
                    Capsule().fill(index <= step ? Color.accentColor : Color.secondary.opacity(0.25)).frame(height: 4)
                }
            }
            .padding(.bottom, 18)
            Text(titles[step]).font(.title2.weight(.semibold)).padding(.bottom, 10)
            ScrollView { page.frame(maxWidth: .infinity, alignment: .leading) }
            HStack {
                if step > 0 { Button("Retour") { step -= 1 } }
                Spacer()
                if step < titles.count - 1 {
                    if step == 3 { Button("Passer") { step += 1 } }
                    Button(step == 3 ? "Retenir et continuer" : "Continuer") {
                        if step == 3 { remembered = Onboarding.remember(answers) }
                        step += 1
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Terminer") { Onboarding.done = true; close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 14)
        }
        .padding(24)
        .frame(width: 620, height: 560)
    }

    @ViewBuilder private var page: some View {
        switch step {
        case 0:
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 16) {
                    ZoCloud(size: 90, lively: true)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Moi c'est Zo. Je vis dans l'encoche de ton Mac, je vois ton écran quand tu me parles, et je réponds à voix haute.")
                        Text("Maintiens \(Shortcuts.talk.label), parle, relâche : c'est tout. Je peux montrer où cliquer, lire le document ouvert, chercher sur le web, gérer ton agenda et tes mails, et lancer des tâches longues pendant que tu fais autre chose.")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Cinq petites étapes, deux minutes. Tout se retrouve ensuite dans Réglages.").font(.callout).foregroundStyle(.secondary)
            }
        case 1:
            VStack(alignment: .leading, spacing: 10) {
                Text("Le micro pour t'entendre, l'écran pour voir ce que tu regardes, l'accessibilité pour écrire et cliquer quand tu me le demandes.")
                    .foregroundStyle(.secondary)
                SettingsSection.permissions.content(onChange: onBrainChanged)
            }
        case 2:
            SettingsSection.account.content(onChange: onBrainChanged)
        case 3:
            VStack(alignment: .leading, spacing: 12) {
                Text("Quelques questions pour que je te connaisse. Tout reste sur ce Mac, dans ma mémoire (Réglages, Général), et tu peux tout oublier.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(Onboarding.questions.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Onboarding.questions[index].question).font(.callout.weight(.medium))
                        TextField(Onboarding.questions[index].placeholder, text: $answers[index], axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(1...3)
                    }
                }
            }
        default:
            VStack(alignment: .leading, spacing: 12) {
                if let remembered, remembered > 0 { Label("J'ai retenu \(remembered) chose(s) sur toi.", systemImage: "brain") }
                Text("Essaie maintenant : maintiens \(Shortcuts.talk.label) et demande « qu'est-ce que je regarde ? », ou « montre-moi où on règle la luminosité ».")
                Text("Ensuite, à ton rythme :").font(.callout.weight(.medium)).padding(.top, 4)
                Text("• Réglages, Intégrations : connecte Gmail, ton agenda, Notion en un clic.").foregroundStyle(.secondary)
                Text("• Réglages, Routines : les suggestions du matin.").foregroundStyle(.secondary)
                Text("• Menu Hey Zo > Ouvrir Hey Zo : historique, suggestions, statistiques.").foregroundStyle(.secondary)
            }
        }
    }
}
