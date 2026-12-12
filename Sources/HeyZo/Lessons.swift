import AppKit

/// Dessins gardés (« Save drawing » de HeyClicky) : un dossier par dessin dans Application Support/HeyZo/Leçons,
/// nommé « aaaa-MM-jj HH.mm titre ». Dedans : carte.json (l'appel de l'outil carte, rejouable tel quel),
/// lecon.json (titre, date, phrases, taille), ecran.jpg (l'écran sous le dessin) et affiche.png (le dessin fini, s'il est encore là).
/// shortcut: la voix n'est pas enregistrée, le lecteur la redit avec la voix du moment ; à faire si l'utilisateur veut la voix d'origine.
@MainActor enum Lessons {
    nonisolated(unsafe) static var root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/Leçons", isDirectory: true)

    enum Outcome: Equatable { case saved(URL), alreadySaved(URL), nothing, failed }

    /// Phrase pour le modèle (résultat de garder_dessin) et pour la voix.
    static func sentence(_ outcome: Outcome) -> String {
        switch outcome {
        case .saved: return "C'est gardé dans tes dessins."
        case .alreadySaved: return "Ce dessin est déjà dans tes dessins."
        case .nothing: return "Je n'ai pas de dessin récent à garder."
        case .failed: return "Je n'ai pas réussi à garder ce dessin."
        }
    }

    /// Garde le dernier dessin de Card, avec son image : rendue s'il est encore à l'écran, sinon celle prise avant l'effacement.
    static func keepLast() -> Outcome {
        guard var drawing = Card.shared.lastDrawing else { return .nothing }
        if let saved = drawing.saved { return .alreadySaved(saved) }
        let outcome = save(drawing, poster: Card.shared.hasInk ? { Card.shared.render(to: $0) } : nil)
        if case .saved(let url) = outcome {
            drawing.saved = url
            Card.shared.lastDrawing = drawing
        }
        return outcome
    }

    static func save(_ drawing: Card.Drawing, date: Date = Date(), poster: ((URL) -> Bool)? = nil) -> Outcome {
        let folder = root.appendingPathComponent(folderName(drawing.title, date: date), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: drawing.input, options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent("carte.json"))
            var lesson: [String: Any] = ["titre": drawing.title, "date": ISO8601DateFormatter().string(from: date), "phrases": drawing.phrases]
            if let screen = drawing.screen {
                try screen.jpegData.write(to: folder.appendingPathComponent("ecran.jpg"))
                lesson["ecran"] = [screen.pixelWidth, screen.pixelHeight]
            }
            try JSONSerialization.data(withJSONObject: lesson, options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent("lecon.json"))
            let posterFile = folder.appendingPathComponent("affiche.png")
            let wrote = poster?(posterFile) == true
                || drawing.poster.map { (try? FileManager.default.copyItem(at: $0, to: posterFile)) != nil } == true
            if !wrote { Log.write("dessin gardé sans son image") }
            Log.write("dessin gardé : \(folder.lastPathComponent)")
            return .saved(folder)
        } catch {
            Log.write("dessin pas gardé : \(error)")
            return .failed
        }
    }

    /// « 2026-11-15 00.52 Seuil de rentabilité » : sans / \ : ? % * | " < >, 80 caractères de titre au plus.
    nonisolated static func folderName(_ title: String, date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "fr_FR")
        format.dateFormat = "yyyy-MM-dd HH.mm"
        let clean = String(title.unicodeScalars.filter { !"/\\:?%*|\"<>".unicodeScalars.contains($0) && !CharacterSet.newlines.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return format.string(from: date) + " " + String((clean.isEmpty ? "Dessin" : clean).prefix(80))
    }

    /// Dessins gardés, le plus récent d'abord.
    nonisolated static func all() -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("carte.json").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}
