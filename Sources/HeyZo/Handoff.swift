import AppKit
import ApplicationServices
import Carbon

/// Envoi d'une zone d'écran à une autre app (le handoff de HeyClicky, relevé dans son binaire, plan-etape-5-envoi-zone.md) :
/// Option + clic attache l'app sous la souris, un tap Shift + Option ouvre la sélection, la zone part en PNG,
/// l'app reçoit « @chemin » et le commentaire par Cmd+V, puis Retour.

// MARK: Gestes (logique pure, testée dans SelfTest)

enum HandoffGestureEvent: Equatable { case attach(CGPoint), shiftOptionTap }

struct HandoffGestureMachine {
    /// Caps Lock ne compte pas ; tout autre modificateur casse le geste.
    static let relevant: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .function, .numericPad, .help]
    static let tapLimit: TimeInterval = 0.4

    private var chordStart: TimeInterval?
    private var counters: (keys: UInt32, scrolls: UInt32) = (0, 0)

    /// L'accord commence à l'état exact Shift + Option ; le tap part au relâchement si c'est rapide et qu'aucune touche
    /// ni molette n'a bougé entre-temps. Ajouter un autre modificateur annule.
    mutating func flagsChanged(_ flags: NSEvent.ModifierFlags, now: TimeInterval, keys: UInt32, scrolls: UInt32) -> HandoffGestureEvent? {
        let mods = flags.intersection(Self.relevant)
        if mods == [.shift, .option] {
            if chordStart == nil { chordStart = now; counters = (keys, scrolls) }
            return nil
        }
        guard let start = chordStart else { return nil }
        chordStart = nil
        guard mods.isSubset(of: [.shift, .option]), now - start <= Self.tapLimit,
              keys == counters.keys, scrolls == counters.scrolls else { return nil }
        return .shiftOptionTap
    }

    func leftMouseDown(_ flags: NSEvent.ModifierFlags, at point: CGPoint) -> HandoffGestureEvent? {
        flags.intersection(Self.relevant) == .option ? .attach(point) : nil
    }
}

// MARK: Géométrie de la sélection (repère AppKit de l'écran, y vers le haut)

enum HandoffGeometry {
    static let minimumSide: CGFloat = 6
    static let gap: CGFloat = 12
    static let margin: CGFloat = 16

    static func isValid(_ rect: CGRect) -> Bool { !rect.isNull && rect.width >= minimumSide && rect.height >= minimumSide }

    /// Barre sous la zone, au-dessus s'il n'y a pas la place, toujours dans l'écran.
    static func barOrigin(rect: CGRect, bounds: CGRect, size: CGSize) -> CGPoint {
        let x = clamp(rect.midX - size.width / 2, bounds.minX + margin, bounds.maxX - size.width - margin)
        var y = rect.minY - gap - size.height
        if y < bounds.minY + margin { y = rect.maxY + gap }
        return CGPoint(x: x, y: clamp(y, bounds.minY + margin, bounds.maxY - size.height - margin))
    }

    /// Zone de la vue (origine en bas à gauche) → repère de ScreenCaptureKit (origine en haut à gauche de l'écran).
    static func topLeft(_ rect: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { max(low, min(value, high)) }
}

// MARK: Texte collé

enum HandoffText {
    /// Chemins en mentions `@chemin` (Claude Code et Codex les lisent comme des fichiers), puis le commentaire.
    static func clipboard(paths: [String], comment: String) -> String {
        let mentions = paths.map { "@" + $0 }.joined(separator: " ")
        let comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if mentions.isEmpty { return comment }
        return comment.isEmpty ? mentions : mentions + "\n\n" + comment
    }

    static func queued(_ count: Int) -> String { count == 1 ? "Zone en attente" : "\(count) zones en attente" }
}

// MARK: Fichiers

enum HandoffFiles {
    static var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-handoff", isDirectory: true) }

    static func write(_ pngs: [Data], now: Date = Date(), in folder: URL = directory) throws -> [URL] {
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw HandoffFailure.tempDirectory }
        let stamp = Int(now.timeIntervalSince1970 * 1000)
        return try pngs.enumerated().map { index, data in
            let url = folder.appendingPathComponent("handoff-\(stamp)-\(index).png")
            do { try data.write(to: url) } catch { throw HandoffFailure.imageWrite }
            return url
        }
    }

    /// HeyClicky ne nettoie jamais ; ces images montrent l'écran, on ne les garde pas plus de 24 h.
    static func purgeOld(in folder: URL = directory, olderThan age: TimeInterval = 86_400, now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "png" {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            if now.timeIntervalSince(date) > age { try? FileManager.default.removeItem(at: file) }
        }
    }
}

// MARK: Presse-papiers

/// Le presse-papiers de l'utilisateur, tous types compris, pour le rendre après un collage.
struct PasteboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    static func take(_ board: NSPasteboard) -> PasteboardSnapshot {
        PasteboardSnapshot(items: board.pasteboardItems?.map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        } ?? [])
    }

    /// Rend l'ancien contenu, sauf si quelqu'un a copié entre-temps (changeCount différent) : on ne touche alors à rien.
    @discardableResult
    func restore(to board: NSPasteboard, ifChangeCountIs expected: Int?) -> Bool {
        if let expected, board.changeCount != expected { return false }
        board.clearContents()
        let objects = items.map { types -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        }
        if !objects.isEmpty { board.writeObjects(objects) }
        return true
    }
}

// MARK: Erreurs dites à l'utilisateur

enum HandoffFailure: Error, Equatable {
    case accessibility, notAttached, appGone, secureField, queueFull, microphone, activation, keystroke, tempDirectory, imageWrite
    case capture(String)

    /// Une phrase, qui dit quoi faire (HeyClicky n'affiche rien, il journalise seulement).
    func message(app: String) -> String {
        switch self {
        case .accessibility: return "Il faut l'accès Accessibilité pour envoyer dans une autre app."
        case .notAttached: return "Attache d'abord une app : Option + clic dans son champ."
        case .appGone: return "\(app) est fermée. Attache une autre app."
        case .secureField: return "Je n'envoie rien dans un champ de mot de passe."
        case .queueFull: return "\(HandoffManager.maximumQueue) zones au plus. Envoie celles-là d'abord."
        case .microphone: return "Micro indisponible. Vérifie les permissions."
        case .activation: return "Je n'arrive pas à passer sur \(app). Clique dessus puis recommence."
        case .capture(let detail): return "La capture a échoué : \(detail)."
        case .keystroke, .tempDirectory, .imageWrite: return "L'envoi a échoué. Regarde le journal."
        }
    }
}

// MARK: Cible

/// L'app attachée par Option + clic : son pid, son nom, le champ trouvé sous le clic (s'il y en a un).
struct HandoffTarget {
    let pid: pid_t
    let app: String
    let bundle: String
    let element: AXUIElement?
    /// Cadre du champ, repère CGEvent (origine en haut à gauche de l'écran principal).
    let frame: CGRect?
    /// Point du clic, repère AppKit.
    let clickPoint: CGPoint

    var isRunning: Bool { NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false }

    /// L'app est trouvée par la liste des fenêtres (les fenêtres de Zo, toujours devant, ne comptent pas), puis le champ
    /// par l'accessibilité : l'élément sous le clic et 6 parents au plus. Sans champ trouvé, seuls les terminaux et les apps
    /// Electron (arbre d'accessibilité souvent vide) sont attachés : le Cmd+V ira dans leur champ actif. Ailleurs, un
    /// Option + clic ordinaire (Finder, Dock, Slack) ne change pas l'attache, pour ne jamais coller ni valider au mauvais endroit.
    static func attach(at point: CGPoint) -> Result<HandoffTarget, HandoffFailure> {
        guard AXIsProcessTrusted() else { return .failure(.accessibility) }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let cgPoint = CGPoint(x: point.x, y: top - point.y)
        guard let pid = ownerOfWindow(at: cgPoint) else { return .failure(.notAttached) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var hit: AXUIElement?
        var field: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(cgPoint.x), Float(cgPoint.y), &hit) == .success {
            var current = hit
            for _ in 0...6 {
                guard let element = current else { break }
                let role = DictationTarget.string(element, kAXRoleAttribute) ?? ""
                if role == "AXSecureTextField" || DictationTarget.string(element, kAXSubroleAttribute) == "AXSecureTextField" {
                    return .failure(.secureField)
                }
                // Une fenêtre ou une page web active répond aussi « focalisée » : seul un vrai champ compte.
                if DictationTarget.textRoles.contains(role) || (isFocused(element) && !["AXWindow", "AXWebArea", "AXApplication"].contains(role)) {
                    field = element; break
                }
                current = parent(of: element)
            }
        }
        let running = NSRunningApplication(processIdentifier: pid)
        guard running?.activationPolicy == .regular else { return .failure(.notAttached) } // Dock, agents de la barre des menus
        let bundle = running?.bundleIdentifier ?? ""
        if field == nil, !DictationTarget.pasteFirst.contains(bundle), !isElectron(running) { return .failure(.notAttached) }
        return .success(HandoffTarget(pid: pid, app: running?.localizedName ?? "l'app", bundle: running?.bundleIdentifier ?? "",
                                      element: field, frame: field.flatMap(DictationTarget.frame), clickPoint: point))
    }

    /// Première fenêtre (de l'avant vers l'arrière) sous le point, hors Hey Zo et barre des menus (le Dock est écarté par l'appelant).
    private static func ownerOfWindow(at point: CGPoint) -> pid_t? {
        let own = ProcessInfo.processInfo.processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let layer = window[kCGWindowLayer as String] as? Int, layer < Int(CGWindowLevelForKey(.mainMenuWindow)),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point) else { continue }
            return pid
        }
        return nil
    }

    private static func isElectron(_ app: NSRunningApplication?) -> Bool {
        guard let url = app?.bundleURL else { return false }
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
    }

    private static func isFocused(_ element: AXUIElement) -> Bool {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &value) == .success && (value as? Bool) == true
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}

// MARK: Livraison

@MainActor
enum HandoffDelivery {
    /// PNG sur le disque, texte `@chemin … + commentaire` au presse-papiers, app activée, 80 ms, focus remis, 180 ms,
    /// Cmd+V au pid, 80 ms, Retour au pid ; l'ancien presse-papiers revient 0,6 s plus tard si personne n'a copié.
    /// shortcut: seulement le Cmd+V au pid ; HeyClicky tape le texte à la place pour Obsidian, à ajouter si l'utilisateur s'en sert.
    static func deliver(_ target: HandoffTarget, pngs: [Data], comment: String) async throws -> Bool {
        let paths = try HandoffFiles.write(pngs).map(\.path)
        let board = NSPasteboard.general
        let saved = PasteboardSnapshot.take(board)
        board.clearContents()
        board.setString(HandoffText.clipboard(paths: paths, comment: comment), forType: .string)
        // Les historiques de presse-papiers (Maccy, Raycast, Alfred) ne gardent pas ce texte de passage.
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let change = board.changeCount
        guard let app = NSRunningApplication(processIdentifier: target.pid), await activate(app) else {
            saved.restore(to: board, ifChangeCountIs: nil)
            throw HandoffFailure.activation
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        if let element = target.element { AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
        try? await Task.sleep(nanoseconds: 180_000_000)
        let pasted = post(key: MacControl.layoutKeys()["v"] ?? 9, flags: .maskCommand, to: target.pid)
        try? await Task.sleep(nanoseconds: 80_000_000)
        let submitted = pasted && post(key: 36, flags: [], to: target.pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { saved.restore(to: board, ifChangeCountIs: change) }
        guard pasted else { throw HandoffFailure.keystroke }
        return submitted
    }

    /// Depuis macOS 14 une app inactive (Zo) ne peut pas toujours en activer une autre, et activate dit oui quand même :
    /// on vérifie l'app au premier plan, puis on repasse par LaunchServices, qui active à coup sûr.
    private static func activate(_ app: NSRunningApplication) async -> Bool {
        func frontmost(within seconds: Double) async -> Bool {
            let limit = Date().addingTimeInterval(seconds)
            repeat {
                try? await Task.sleep(nanoseconds: 40_000_000)
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { return true }
            } while Date() < limit
            return false
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { return true }
        app.activate(options: [])
        if await frontmost(within: 0.3) { return true }
        guard let url = app.bundleURL else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        let ok = await frontmost(within: 0.6)
        Log.write("envoi de zone : activation de \(app.localizedName ?? "?") par LaunchServices \(ok ? "réussie" : "ratée")")
        return ok
    }

    /// Touche bas puis haut, marquée comme venant de Zo (les guets l'ignorent), envoyée à l'app seule.
    private static func post(key: CGKeyCode, flags: CGEventFlags, to pid: pid_t) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return false }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: MacControl.eventTag)
            event.postToPid(pid)
        }
        return true
    }
}
