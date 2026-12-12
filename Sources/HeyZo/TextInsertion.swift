import AppKit
import ApplicationServices
import Carbon

/// Le champ visé par une dictée, capturé à l'appui des touches (mécanisme de HeyClicky), et l'insertion du texte dedans :
/// accessibilité (vérifiée en relisant le champ), sinon collage (Cmd-V, presse-papiers rendu ensuite),
/// sinon le texte reste dans le presse-papiers et Zo le dit.
struct DictationTarget {
    let element: AXUIElement
    let pid: pid_t
    let app: String
    let bundle: String
    let role: String
    let frame: CGRect?
    let singleLine: Bool
    let before: String // texte juste avant le curseur (300 caractères au plus)
    let after: String

    enum Refusal: String { case secure = "un champ de mot de passe", address = "la barre d'adresse", none = "aucun champ de texte" }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let pasteFirst: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "io.alacritty", "com.github.wez.wezterm",
    ]

    /// Le champ actif maintenant, ou la raison pour laquelle on ne dicte pas dedans.
    static func focused() -> Result<DictationTarget, RefusalError> {
        if IsSecureEventInputEnabled() { return .failure(.init(.secure)) }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return .failure(.init(.none)) }
        let element = value as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let role = string(element, kAXRoleAttribute) ?? ""
        let subrole = string(element, kAXSubroleAttribute) ?? ""
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return .failure(.init(.secure)) }
        let identity = [string(element, "AXIdentifier"), string(element, kAXDescriptionAttribute), string(element, kAXTitleAttribute)]
            .compactMap { $0?.lowercased() }.joined(separator: " ")
        if identity.contains("address") || identity.contains("adresse") || identity.contains("url") { return .failure(.init(.address)) }
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        let editable = textRoles.contains(role) || settable.boolValue || hasAttribute(element, kAXSelectedTextRangeAttribute)
        guard editable else { return .failure(.init(.none)) }
        let app = NSRunningApplication(processIdentifier: pid)
        let (before, after) = surroundings(element)
        return .success(DictationTarget(element: element, pid: pid, app: app?.localizedName ?? "?", bundle: app?.bundleIdentifier ?? "",
                                  role: role, frame: frame(element),
                                  singleLine: ["AXTextField", "AXSearchField", "AXComboBox"].contains(role),
                                  before: before, after: after))
    }

    struct RefusalError: Error { let reason: Refusal; init(_ reason: Refusal) { self.reason = reason } }

    enum Outcome: String { case accessibility = "accessibilité", paste = "collage", clipboard = "presse-papiers" }

    /// Insère au curseur du champ capturé. S'il n'a plus le focus, on accepte un champ de même rôle au même endroit.
    func insert(_ raw: String) -> Outcome {
        let text = singleLine ? raw.replacingOccurrences(of: "\n", with: " ") : raw
        let now = try? Self.focused().get()
        let sameField = now.map { CFEqual($0.element, element) || ($0.role == role && $0.frame == frame && $0.pid == pid) } ?? false
        guard sameField else {
            Self.copy(text)
            return .clipboard
        }
        let electron = NSRunningApplication(processIdentifier: pid)?.bundleURL
            .map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } ?? false
        if !Self.pasteFirst.contains(bundle), !electron {
            let before = Self.string(element, kAXValueAttribute)
            if AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success,
               let after = Self.string(element, kAXValueAttribute), after != before, after.contains(text) {
                return .accessibility
            }
        }
        return Self.paste(text) ? .paste : .clipboard
    }

    /// Cmd-V avec le texte, puis le presse-papiers d'avant revient (0,5 s plus tard, le temps que l'app colle).
    static func paste(_ text: String) -> Bool {
        let board = NSPasteboard.general
        let saved = PasteboardSnapshot.take(board)
        board.clearContents()
        board.setString(text, forType: .string)
        let change = board.changeCount
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down) else { return false } // V
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: MacControl.eventTag)
            event.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { saved.restore(to: board, ifChangeCountIs: change) }
        return true
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Valeur actuelle du champ (pour l'apprenant), nil s'il n'est plus lisible.
    var currentValue: String? { Self.string(element, kAXValueAttribute) }

    private static func surroundings(_ element: AXUIElement) -> (String, String) {
        guard let value = string(element, kAXValueAttribute), !value.isEmpty else { return ("", "") }
        var range: AnyObject?
        var cursor = CFRange(location: value.utf16.count, length: 0)
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success, let range {
            AXValueGetValue(range as! AXValue, .cfRange, &cursor)
        }
        let utf16 = Array(value.utf16)
        let start = max(0, min(cursor.location, utf16.count)), end = max(start, min(cursor.location + cursor.length, utf16.count))
        let before = String(utf16CodeUnits: Array(utf16[max(0, start - 300)..<start]), count: start - max(0, start - 300))
        let after = String(utf16CodeUnits: Array(utf16[end..<min(utf16.count, end + 300)]), count: min(utf16.count, end + 300) - end)
        return (before, after)
    }

    private static func hasAttribute(_ element: AXUIElement, _ name: String) -> Bool {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        var position: AnyObject?, size: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success, let position, let size else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }
}
