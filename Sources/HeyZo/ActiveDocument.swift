import AppKit
import ApplicationServices
import PDFKit

/// Le document ouvert au premier plan, lu sur demande (mécanisme de HeyClicky) :
/// fenêtre active → AXDocument → lecture du fichier (texte, RTF, Word, PDF) ; navigateur → texte de la page par l'accessibilité ;
/// sinon le texte du champ actif. Délai maximum partout (une demande d'accès au dossier peut bloquer), texte tronqué au besoin.
enum ActiveDocument {
    struct Info {
        let app: String
        let title: String?
        let location: String? // chemin du fichier ou adresse de la page
        var text: String?
        var truncated = false
        var source = ""

        /// Bloc envoyé au modèle lourd.
        var prompt: String? {
            guard let text, !text.isEmpty else { return nil }
            let name = [title, location].compactMap { $0 }.first ?? app
            return "Document ouvert dans \(app) (« \(name) », lu par \(source)\(truncated ? ", tronqué" : "")) :\n<document>\n\(text)\n</document>"
        }
    }

    static let maxCharacters = 30_000
    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser",
        "com.microsoft.edgemac", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]
    private static let chromium: Set<String> = [
        "com.google.Chrome", "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
    ]

    /// Ce qu'on sait sans rien lire (instantané) : l'app au premier plan et le titre de sa fenêtre.
    static func glance() -> Info? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let window = focusedWindow(app.processIdentifier)
        return Info(app: app.localizedName ?? "?", title: window.flatMap { string($0, kAXTitleAttribute) }, location: nil)
    }

    /// Lecture complète, `seconds` au plus. nil si rien de lisible.
    static func read(within seconds: Double = 2) async -> Info? {
        let started = Date()
        let result = await withTaskGroup(of: Info?.self) { group in
            group.addTask { readNow() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        Log.write("document : \(result.map { "\($0.source), \($0.text?.count ?? 0) caractères\($0.truncated ? " (tronqué)" : "")" } ?? "rien de lisible ou trop lent") en \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
        return result
    }

    private static func readNow() -> Info? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier, bundle = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? "?"
        let window = focusedWindow(pid)
        let title = window.flatMap { string($0, kAXTitleAttribute) }

        if browsers.contains(bundle), let window {
            if chromium.contains(bundle) { // Chromium n'expose la page qu'une fois l'accessibilité demandée
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
            if let area = find(role: "AXWebArea", under: window, budget: 400) {
                var info = Info(app: name, title: title, location: url(area, "AXURL")?.absoluteString, source: "la page web")
                (info.text, info.truncated) = pageText(area)
                if info.text?.isEmpty == false { return info }
            }
        }
        if let window, let document = string(window, "AXDocument"), let fileURL = URL(string: document), fileURL.isFileURL {
            var info = Info(app: name, title: title, location: fileURL.path, source: "le fichier")
            (info.text, info.truncated) = fileText(fileURL)
            if info.text?.isEmpty == false { return info }
        }
        // Repli : le texte du champ où est le curseur (Notes, Mail, un éditeur sans AXDocument).
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var focused: AnyObject?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let element = focused,
           CFGetTypeID(element) == AXUIElementGetTypeID(), string(element as! AXUIElement, kAXRoleAttribute) != "AXSecureTextField",
           let value = string(element as! AXUIElement, kAXValueAttribute), value.count > 40 {
            var info = Info(app: name, title: title, location: nil, source: "le champ actif")
            (info.text, info.truncated) = clip(value)
            return info
        }
        return nil
    }

    // MARK: Fichier

    static func fileText(_ url: URL) -> (String?, Bool) {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            guard let pdf = PDFDocument(url: url) else { return (nil, false) }
            var text = ""
            for index in 0..<min(pdf.pageCount, 30) {
                text += (pdf.page(at: index)?.string ?? "") + "\n"
                if text.count > maxCharacters { break }
            }
            let (clipped, cut) = clip(text)
            return (clipped, cut || pdf.pageCount > 30)
        }
        let rich: Set<String> = ["rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "webarchive", "wordml"]
        if rich.contains(ext), let attributed = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
            return clip(attributed.string)
        }
        // Texte brut seulement si c'est vraiment du texte (pas une image ou un paquet).
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]), values.isDirectory != true,
              (values.fileSize ?? 0) < 8_000_000, let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
              !text.contains("\u{0}") else { return (nil, false) }
        return clip(text)
    }

    static func clip(_ text: String) -> (String, Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > maxCharacters ? (String(trimmed.prefix(maxCharacters)), true) : (trimmed, false)
    }

    // MARK: Page web (arbre d'accessibilité)

    /// Textes et titres de la page, dans l'ordre, sans répéter un texte identique à son voisin.
    private static func pageText(_ area: AXUIElement) -> (String?, Bool) {
        var parts: [String] = []
        var total = 0, visited = 0
        var truncated = false
        func walk(_ element: AXUIElement, depth: Int) {
            guard visited < 8000, depth < 60, !truncated else { return }
            visited += 1
            let role = string(element, kAXRoleAttribute) ?? ""
            if role == "AXStaticText" || role == "AXHeading" {
                let text = (string(element, kAXValueAttribute) ?? string(element, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, parts.last != text {
                    parts.append(role == "AXHeading" ? "\n## \(text)" : text)
                    total += text.count + 1
                    if total > maxCharacters { truncated = true; return }
                }
                if role == "AXStaticText" { return }
            }
            for child in children(element) { walk(child, depth: depth + 1) }
        }
        walk(area, depth: 0)
        let joined = parts.joined(separator: " ")
        return (joined.isEmpty ? nil : clip(joined).0, truncated)
    }

    // MARK: Accessibilité

    private static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var window: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success, let window,
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private static func find(role wanted: String, under root: AXUIElement, budget: Int) -> AXUIElement? {
        var queue = [root], seen = 0
        while !queue.isEmpty, seen < budget {
            let element = queue.removeFirst()
            seen += 1
            if string(element, kAXRoleAttribute) == wanted { return element }
            queue += children(element)
        }
        return nil
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let array = value as? [AnyObject] else { return [] }
        return array.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func url(_ element: AXUIElement, _ attribute: String) -> URL? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? URL ?? (value as? String).flatMap(URL.init(string:))
    }
}
