import Foundation

/// « Appris » de HeyClicky : une tâche de fond peut finir par un bloc <LEARNED> de 3 lignes au plus
/// (« Sujet : ce qui a marché »). Les lignes sont gardées et redonnées aux tâches suivantes.
enum Learned {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/appris.json")
    /// Au-delà, les plus anciennes partent : les consignes des tâches restent courtes.
    static let limit = 30

    static var lines: [String] {
        (try? JSONDecoder().decode([String].self, from: Data(contentsOf: url))) ?? []
    }

    static func save(_ lines: [String]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(lines).write(to: url, options: .atomic)
    }

    static func add(_ new: [String]) {
        guard !new.isEmpty else { return }
        save(merge(lines, new))
        Log.write("appris : " + new.joined(separator: " | "))
    }

    static func forget(_ line: String) { save(lines.filter { $0 != line }) }
    static func clear() { save([]) }

    /// Le plus récent d'abord ; une ligne au même sujet (avant les deux points) remplace l'ancienne (fonction pure, testée).
    static func merge(_ old: [String], _ new: [String], limit: Int = limit) -> [String] {
        func subject(_ line: String) -> String {
            String(line.split(separator: ":", maxSplits: 1).first ?? Substring(line)).trimmingCharacters(in: .whitespaces).lowercased()
        }
        let subjects = Set(new.map(subject))
        return Array((new + old.filter { !subjects.contains(subject($0)) }).prefix(limit))
    }

    /// Lignes du bloc <LEARNED>…</LEARNED> (ou d'une ligne LEARNED:), 3 au plus, 160 caractères chacune (fonction pure, testée).
    static func parse(_ text: String) -> [String] {
        var found: [String] = []
        if let regex = try? NSRegularExpression(pattern: #"<\s*LEARNED\s*>(.*?)<\s*/\s*LEARNED\s*>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text) {
            found = text[range].components(separatedBy: .newlines)
        } else {
            found = text.components(separatedBy: .newlines).compactMap { line in
                let clean = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
                return clean.hasPrefix("LEARNED:") ? String(clean.dropFirst(8)) : nil
            }
        }
        return found.map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-•*"))) }
            .filter { $0.count > 3 }.prefix(3).map { String($0.prefix(160)) }
    }

    /// Paragraphe ajouté aux consignes des tâches (vide s'il n'y a rien).
    static func rules(_ lines: [String]) -> String {
        lines.isEmpty ? "" : "\nCe que tes tâches précédentes ont appris (sers-t'en si ça s'applique) :\n" + lines.map { "- " + $0 }.joined(separator: "\n")
    }
}
