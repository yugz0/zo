import AppKit

/// Suggestions spontanées (« Je peux faire N choses pour toi aujourd'hui » de HeyClicky), gardées sur le disque.
/// Oui lance une tâche de fond avec le brief ; Non merci garde la raison, relue par le générateur du matin (Routines).
struct Suggestion: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case pending, accepted, declined, expired }
    var id = UUID()
    let date: Date
    let title: String
    /// Consigne complète de la tâche de fond lancée si l'utilisateur dit oui.
    let brief: String
    /// Pourquoi maintenant, en une phrase.
    let why: String
    var status: Status = .pending
    var reason: String?
    /// Lien heyzo:// ouvert par Oui à la place d'une tâche (suggestion de connecteur).
    var link: String?
}

final class Suggestions: ObservableObject {
    static let shared = Suggestions()
    /// Une suggestion sans réponse expire au bout d'un jour.
    static let lifetime: TimeInterval = 24 * 3600

    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/suggestions.json")

    @Published var items: [Suggestion] = Suggestions.load() { didSet { Self.save(items) } }

    var pending: [Suggestion] { items.filter { $0.status == .pending } }

    static func load(from url: URL = url) -> [Suggestion] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Suggestion].self, from: data)) ?? []
    }

    static func save(_ items: [Suggestion], to url: URL = url) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(items.prefix(100))).write(to: url, options: .atomic)
    }

    func add(_ new: [Suggestion]) { items.insert(contentsOf: new, at: 0) }

    /// Oui : la tâche part, la phrase de Jobs revient pour l'afficher.
    @MainActor func accept(_ id: UUID) -> String? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        items[index].status = .accepted
        Log.write("suggestion acceptée : « \(items[index].title) »")
        if let link = items[index].link, let url = URL(string: link) {
            NSWorkspace.shared.open(url)
            return nil
        }
        return Jobs.shared.start(items[index].brief, label: items[index].title)
    }

    func decline(_ id: UUID, reason: String?) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].status = .declined
        items[index].reason = reason?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        Log.write("suggestion refusée : « \(items[index].title) »\(items[index].reason.map { ", raison : \($0)" } ?? "")")
    }

    /// Passe en « expirée » ce qui attend depuis plus d'un jour (fonction pure, testée).
    static func expire(_ items: [Suggestion], now: Date = Date()) -> [Suggestion] {
        items.map { item in
            var item = item
            if item.status == .pending, now.timeIntervalSince(item.date) > lifetime { item.status = .expired }
            return item
        }
    }

    func expireOld() {
        let updated = Self.expire(items)
        if updated != items { items = updated }
    }

    /// Refus récents avec leur raison, pour que le générateur ne repropose pas la même chose.
    var recentRefusals: [String] {
        items.filter { $0.status == .declined }.prefix(10).map { "« \($0.title) »" + ($0.reason.map { " (raison : \($0))" } ?? "") }
    }
}
