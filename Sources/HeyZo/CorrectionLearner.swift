import Foundation

/// Retient tes corrections après une dictée (mécanisme de HeyClicky) : le champ est relu 8 s puis 20 s après l'insertion ;
/// un mot que tu as remplacé par un mot proche (« clicky » → « Clicky », « glinte » → « Glint ») est gardé et corrigé
/// tout seul aux dictées suivantes. Les termes connus aident aussi la reconnaissance et le nettoyage.
enum CorrectionLearner {
    struct Store: Codable {
        var replacements: [String: String] = [:] // mot reconnu (minuscules) → bon mot
    }

    static let seedTerms = ["Claude", "Glint", "Pecora", "Nivine", "Hey Zo", "Zo", "Notion"]
    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/dictation.json")
    private(set) static var store: Store = (try? JSONDecoder().decode(Store.self, from: Data(contentsOf: file))) ?? Store()

    static var terms: [String] { Array(Set(seedTerms + store.replacements.values)).sorted() }

    /// Oublie une correction apprise (onglet Dictée).
    static func forget(_ wrong: String) {
        store.replacements[wrong] = nil
        try? JSONEncoder().encode(store).write(to: file)
    }

    /// Corrections déjà apprises, mot entier, sans tenir compte de la casse.
    static func apply(_ text: String, rules: [String: String] = store.replacements) -> String {
        var result = text
        for (wrong, right) in rules {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: wrong) + "(?![\\p{L}\\p{N}])"
            result = result.replacingOccurrences(of: pattern, with: right, options: [.regularExpression, .caseInsensitive])
        }
        return result
    }

    /// Relit le champ deux fois et apprend ce qui a changé.
    static func watch(_ field: DictationTarget, inserted: String) {
        for delay in [8.0, 20.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard let now = field.currentValue else { return }
                let found = corrections(inserted: inserted, now: now)
                guard !found.isEmpty else { return }
                for (wrong, right) in found { store.replacements[wrong.lowercased()] = right }
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? JSONEncoder().encode(store).write(to: file)
                Log.write("dictée : appris " + found.map { "« \($0.0) » → « \($0.1) »" }.joined(separator: ", "))
                if let (wrong, right) = found.first { Surfaces.shared.wordLearned(wrong: wrong, right: right) }
            }
        }
    }

    /// Remplacements d'un mot par un mot proche entre le texte inséré et ce que le champ contient maintenant.
    /// Fonction pure (testée dans SelfTest).
    static func corrections(inserted: String, now: String) -> [(String, String)] {
        let said = words(inserted), current = words(now)
        guard said.count >= 2, current.count >= said.count else { return [] }
        // La fenêtre du champ qui ressemble le plus au texte inséré (même nombre de mots).
        var best: (start: Int, same: Int)?
        for start in 0...(current.count - said.count) {
            let same = (0..<said.count).filter { said[$0] == current[start + $0] }.count
            if best == nil || same > best!.same { best = (start, same) }
        }
        guard let best, best.same < said.count, Double(best.same) >= Double(said.count) * 0.6 else { return [] }
        var found: [(String, String)] = []
        for index in 0..<said.count where said[index] != current[best.start + index] {
            let wrong = said[index], right = current[best.start + index]
            let a = wrong.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            let b = right.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            let distance = levenshtein(a, b)
            if a == b || (distance <= max(1, max(a.count, b.count) / 2) && min(a.count, b.count) >= 3) { found.append((wrong, right)) }
        }
        return found
    }

    private static func words(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'-")).inverted).filter { !$0.isEmpty }
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var previous = row[0]
            row[0] = i
            for j in 1...b.count {
                let current = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = current
            }
        }
        return row[b.count]
    }
}
