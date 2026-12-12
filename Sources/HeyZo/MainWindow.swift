import AppKit
import SwiftUI

/// Fenêtre principale de Hey Zo (la fenêtre de HeyClicky) : barre latérale avec Accueil, Suggestions et Historique.
/// L'encoche reste l'endroit du quotidien ; ici on retrouve tout à tête reposée.
enum MainSection: String, CaseIterable, Identifiable {
    case home = "Accueil", suggestions = "Suggestions", history = "Historique", stats = "Statistiques"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .home: return "house"
        case .suggestions: return "lightbulb"
        case .history: return "clock.arrow.circlepath"
        case .stats: return "chart.bar"
        }
    }
}

struct MainActions {
    let ask: (String) -> Void
    let replay: (URL) -> Void
    let openSettings: () -> Void
}

final class MainWindowController {
    private var window: NSWindow?
    private let selection = MainSelection()
    var actions: MainActions?

    func show(_ section: MainSection = .home) {
        selection.section = section
        if window == nil, let actions {
            let window = NSWindow(contentViewController: NSHostingController(rootView: MainView(selection: selection, actions: actions)))
            window.title = "Hey Zo"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 820, height: 560))
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("HeyZoMain")
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

final class MainSelection: ObservableObject { @Published var section: MainSection = .home }

struct MainView: View {
    @ObservedObject var selection: MainSelection
    let actions: MainActions
    @ObservedObject private var suggestions = Suggestions.shared

    var body: some View {
        NavigationSplitView {
            List(MainSection.allCases, selection: Binding(get: { selection.section }, set: { if let s = $0 { selection.section = s } })) { section in
                Label(section.rawValue, systemImage: section.symbol)
                    .badge(section == .suggestions ? suggestions.pending.count : 0)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(180)
        } detail: {
            switch selection.section {
            case .home: MainHome(actions: actions, show: { selection.section = $0 })
            case .suggestions: SuggestionsView()
            case .history: HistoryView(actions: actions)
            case .stats: StatsView()
            }
        }
        .tint(ZoStyle.ink)
        .onAppear { suggestions.expireOld() }
    }
}

// MARK: - Accueil

struct MainHome: View {
    let actions: MainActions
    let show: (MainSection) -> Void
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var suggestions = Suggestions.shared
    @State private var question = ""
    @State private var drawings: [URL] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ExpandedPanel.greeting()).font(.largeTitle.weight(.semibold))
                    Text("Maintiens ⌃⌥Espace et parle, ou écris ta question ici.").foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Demande à Zo…", text: $question).textFieldStyle(.roundedBorder)
                        .onSubmit(send)
                    Button("Demander", action: send).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], alignment: .leading, spacing: 14) {
                    card("Suggestions", "lightbulb", action: suggestions.pending.isEmpty ? nil : { show(.suggestions) }) {
                        if suggestions.pending.isEmpty {
                            Text("Rien pour l'instant. Zo en propose le matin, d'après tes tâches et tes apps.").foregroundStyle(.secondary)
                        } else {
                            Text("Je peux faire \(suggestions.pending.count) chose\(suggestions.pending.count > 1 ? "s" : "") pour toi aujourd'hui.")
                            ForEach(suggestions.pending.prefix(3)) { Text("• " + $0.title).lineLimit(1) }
                        }
                    }
                    card("Tâches récentes", "checklist", action: nil) {
                        if state.jobs.isEmpty {
                            Text("Aucune tâche lancée depuis le démarrage. Demande à Zo « fais-moi en fond… ».").foregroundStyle(.secondary)
                        }
                        ForEach(state.jobs.prefix(4)) { job in
                            HStack(alignment: .top) {
                                Text(job.title ?? job.label).lineLimit(1)
                                Spacer()
                                Text(job.status.rawValue).foregroundStyle(.secondary)
                            }
                            if let file = job.artifacts.first {
                                Button("Ouvrir le résultat") { NSWorkspace.shared.open(file.hasPrefix("/") ? URL(fileURLWithPath: file) : URL(string: file)!) }
                                    .buttonStyle(.link)
                            }
                        }
                    }
                    card("Dernières questions", "bubble.left.and.bubble.right", action: state.history.isEmpty ? nil : { show(.history) }) {
                        if state.history.isEmpty { Text("Pas encore de conversation.").foregroundStyle(.secondary) }
                        ForEach(state.history.prefix(4)) { record in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(record.question).lineLimit(1)
                                Text(record.answer).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    card("Dessins gardés", "scribble.variable", action: nil) {
                        if drawings.isEmpty { Text("Bouton Garder sous un dessin pour le retrouver ici.").foregroundStyle(.secondary) }
                        ForEach(drawings.prefix(4), id: \.self) { folder in
                            HStack {
                                Text(folder.lastPathComponent.dropFirst(17)).lineLimit(1)
                                Spacer()
                                Button("Rejouer") { actions.replay(folder) }.buttonStyle(.link)
                            }
                        }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { drawings = Lessons.all() }
    }

    private func send() {
        let text = question.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        question = ""
        AppState.shared.askedFromChat = true // sources sous la réponse, pas sur une plaque
        actions.ask(text)
    }

    private func card<Content: View>(_ title: String, _ symbol: String, action: (() -> Void)?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                if let action { Button("Tout voir", action: action).buttonStyle(.link).font(.caption) }
            }
            content().font(.callout)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }
}

// MARK: - Suggestions

struct SuggestionsView: View {
    @ObservedObject private var suggestions = Suggestions.shared
    @State private var declining: UUID?
    @State private var reason = ""
    @State private var note: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Suggestions").font(.title.weight(.semibold))
                Text("Chaque matin, Zo regarde tes tâches récentes et tes apps et te propose ce qu'il peut faire pour toi. Oui lance une tâche de fond ; un refus avec sa raison l'aide à mieux viser.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let note { Text(note).font(.callout) }
                if suggestions.pending.isEmpty { Text("Aucune suggestion en attente.").foregroundStyle(.secondary).padding(.top, 8) }
                ForEach(suggestions.pending) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.headline)
                        Text(item.why).foregroundStyle(.secondary)
                        if declining == item.id {
                            HStack {
                                TextField("Pourquoi pas ? (facultatif)", text: $reason).textFieldStyle(.roundedBorder)
                                    .onSubmit { decline(item.id) }
                                Button("Envoyer") { decline(item.id) }
                                Button("Annuler") { declining = nil }.buttonStyle(.link)
                            }
                        } else {
                            HStack {
                                Button("Oui, fais-le") { Task { @MainActor in note = suggestions.accept(item.id) } }
                                Button("Non merci") { declining = item.id; reason = "" }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                }
                let past = suggestions.items.filter { $0.status != .pending }
                if !past.isEmpty {
                    Text("Déjà vues").font(.headline).padding(.top, 10)
                    ForEach(past.prefix(20)) { item in
                        HStack {
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Text(item.status == .accepted ? "lancée" : item.status == .declined ? "refusée" : "expirée").foregroundStyle(.secondary)
                        }.font(.callout)
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func decline(_ id: UUID) {
        suggestions.decline(id, reason: reason)
        declining = nil
    }
}

// MARK: - Historique

struct HistoryView: View {
    let actions: MainActions
    @ObservedObject private var state = AppState.shared
    @State private var search = ""

    /// Conversations du jour, d'hier, puis par date, filtrées par la recherche (fonction pure, testée).
    static func grouped(_ records: [InteractionRecord], search: String, now: Date = Date()) -> [(day: String, records: [InteractionRecord])] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        let kept = needle.isEmpty ? records : records.filter {
            $0.question.localizedCaseInsensitiveContains(needle) || $0.answer.localizedCaseInsensitiveContains(needle)
        }
        let calendar = Calendar.current
        let format = DateFormatter()
        format.locale = Locale(identifier: "fr_FR")
        format.dateFormat = "EEEE d MMMM"
        var groups: [(day: String, records: [InteractionRecord])] = []
        for record in kept {
            let day = calendar.isDate(record.date, inSameDayAs: now) ? "Aujourd'hui"
                : calendar.isDate(record.date, inSameDayAs: calendar.date(byAdding: .day, value: -1, to: now)!) ? "Hier"
                : format.string(from: record.date).capitalized
            if groups.last?.day == day { groups[groups.count - 1].records.append(record) } else { groups.append((day, [record])) }
        }
        return groups
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Historique").font(.title.weight(.semibold))
                Spacer()
                TextField("Chercher", text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
            }
            .padding([.horizontal, .top], 28).padding(.bottom, 12)
            List {
                ForEach(Self.grouped(state.history, search: search), id: \.day) { group in
                    Section(group.day) {
                        ForEach(group.records) { row($0) }
                    }
                }
            }
            if state.history.isEmpty {
                Text("Les 200 dernières questions s'affichent ici.").foregroundStyle(.secondary).padding(28)
            }
        }
    }

    private func row(_ record: InteractionRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(record.question).font(.body.weight(.medium)).lineLimit(2)
                Spacer()
                Text(record.date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Text(record.answer).foregroundStyle(record.failed ? .orange : .secondary).textSelection(.enabled)
            if let capture = record.capture {
                Button("Voir l'écran de cette question") { NSWorkspace.shared.open(Captures.folder.appendingPathComponent(capture)) }
                    .buttonStyle(.link).font(.caption)
            }
            HStack(spacing: 12) {
                Text(([record.brainName] + record.toolsUsed + (record.sources ?? []).prefix(3).map { "source \($0)" }).joined(separator: " · "))
                    .lineLimit(1)
                if let first = record.firstSpeechSeconds { Text(String(format: "1re phrase %.1f s", first)) }
                Spacer()
                Button("Copier") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(record.answer, forType: .string)
                }.buttonStyle(.link)
                Button("Reposer") { actions.ask(record.question) }.buttonStyle(.link)
            }
            .font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Statistiques

/// Panneau de stats : coût, jetons, cache lu et écrit, temps de chaque étape (capture, premier dessin, première phrase, fin).
struct StatsView: View {
    @ObservedObject private var state = AppState.shared

    struct Summary: Equatable { let questions: Int; let dollars: Double; let firstSpeech: Double?; let cacheShare: Double? }

    /// Totaux d'une période (fonction pure, testée). cacheShare : part des jetons d'entrée relus du cache.
    static func summary(_ records: [InteractionRecord], since: Date) -> Summary {
        let kept = records.filter { $0.date >= since && !$0.failed }
        let speeches = kept.compactMap(\.firstSpeechSeconds)
        let read = kept.compactMap(\.cacheRead).reduce(0, +)
        let fresh = kept.compactMap(\.tokensIn).reduce(0, +) + kept.compactMap(\.cacheWrite).reduce(0, +)
        return Summary(questions: kept.count, dollars: kept.compactMap(\.cost).reduce(0, +),
                       firstSpeech: speeches.isEmpty ? nil : speeches.reduce(0, +) / Double(speeches.count),
                       cacheShare: read + fresh > 0 ? Double(read) / Double(read + fresh) : nil)
    }

    var body: some View {
        let calendar = Calendar.current
        let today = Self.summary(state.history, since: calendar.startOfDay(for: Date()))
        let week = Self.summary(state.history, since: calendar.date(byAdding: .day, value: -7, to: Date())!)
        VStack(alignment: .leading, spacing: 16) {
            Text("Statistiques").font(.title.weight(.semibold))
            HStack(spacing: 14) {
                tile("Aujourd'hui", today)
                tile("7 derniers jours", week)
            }
            Table(state.history.filter { !$0.failed }.prefix(60).map { $0 }) {
                TableColumn("Heure") { Text($0.date.formatted(date: .abbreviated, time: .shortened)) }.width(110)
                TableColumn("Question") { Text($0.question).lineLimit(1) }
                TableColumn("Capture") { Text(Self.seconds($0.captureSeconds)) }.width(58)
                TableColumn("Dessin") { Text(Self.seconds($0.markSeconds)) }.width(52)
                TableColumn("1re phrase") { Text(Self.seconds($0.firstSpeechSeconds)) }.width(66)
                TableColumn("Fin") { Text(Self.seconds($0.totalSeconds)) }.width(52)
                TableColumn("Jetons") { Text($0.tokensIn == nil ? "" : "\(Self.k($0.tokensIn ?? 0)) / \(Self.k($0.tokensOut ?? 0))") }.width(76)
                TableColumn("Cache lu / écrit") { Text($0.cacheRead == nil ? "" : "\(Self.k($0.cacheRead ?? 0)) / \(Self.k($0.cacheWrite ?? 0))") }.width(96)
                TableColumn("Coût") { Text($0.cost.map(Self.cents) ?? "") }.width(60)
            }
            Text("Jetons : entrée neuve / sortie. Le cache relu coûte 20 fois moins que l'entrée neuve. Les tours d'avant ce panneau n'ont pas ces chiffres.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(28)
    }

    private func tile(_ title: String, _ summary: Summary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text("\(summary.questions) question\(summary.questions > 1 ? "s" : ""), \(Self.cents(summary.dollars))")
            Text("Première phrase en \(summary.firstSpeech.map { String(format: "%.1f s", $0) } ?? "?") en moyenne").foregroundStyle(.secondary)
            Text("Cache relu : \(summary.cacheShare.map { "\(Int($0 * 100)) %" } ?? "?") de l'entrée").foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
    }

    static func seconds(_ value: Double?) -> String { value.map { String(format: "%.1f s", $0) } ?? "" }
    static func k(_ value: Int) -> String { value >= 1000 ? "\(value / 1000) k" : "\(value)" }
    static func cents(_ dollars: Double) -> String {
        String(format: "%.1f c", dollars * 100).replacingOccurrences(of: ".", with: ",")
    }
}
