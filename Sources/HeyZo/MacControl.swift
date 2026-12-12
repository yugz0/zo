import AppKit
import ApplicationServices
import Carbon

/// Exécute les actions du toolset computer use d'Anthropic (computer_toolset_20260801) sur un écran.
/// Les coordonnées reçues sont des pixels de la capture de cet écran ; on les ramène en points du bureau,
/// le repère de CGEvent (origine en haut à gauche de l'écran principal, y vers le bas).
@MainActor
final class MacControl {
    /// Marque nos propres événements : le guet d'Échap ignore un Échap tapé par Zo.
    nonisolated static let eventTag: Int64 = 0x5A6F_5A6F

    let screen: NSScreen
    private var pixelSize: CGSize
    private var mouseHeld = false
    private let source = CGEventSource(stateID: .hidSystemState)

    struct Outcome { var text = "OK"; var jpeg: Data?; var isError = false }

    init(snapshot: ScreenSnapshot) {
        screen = snapshot.screen
        pixelSize = CGSize(width: snapshot.pixelWidth, height: snapshot.pixelHeight)
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Phrase montrée dans l'encoche pendant l'action.
    nonisolated static func activity(for member: String) -> String {
        switch member {
        case "screenshot", "zoom", "cursor_position": return "Zo pilote · je regarde"
        case "type": return "Zo pilote · j'écris"
        case "key", "hold_key": return "Zo pilote · raccourci"
        case "scroll": return "Zo pilote · je fais défiler"
        case "wait": return "Zo pilote · j'attends"
        case "mouse_move": return "Zo pilote · je bouge la souris"
        default: return "Zo pilote · je clique"
        }
    }

    func execute(_ member: String, _ input: [String: Any]) async -> Outcome {
        guard Self.isTrusted else {
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return Outcome(text: "Hey Zo n'a pas l'accès Accessibilité : dis à l'utilisateur de l'autoriser dans Réglages Système, Confidentialité, Accessibilité.", isError: true)
        }
        let flags = Self.modifiers(input["text"] as? String)
        do {
            switch member {
            case "screenshot":
                try await Task.sleep(for: .milliseconds(350)) // laisse l'interface finir de bouger
                let snapshot = try await ScreenGrabber.capture(screen: screen)
                pixelSize = CGSize(width: snapshot.pixelWidth, height: snapshot.pixelHeight)
                return Outcome(text: "", jpeg: snapshot.jpegData)
            case "zoom":
                guard let region = input["region"] as? [Double], region.count == 4 else { return Self.bad("region attendu : [x0, y0, x1, y1]") }
                let local = localRect(CGRect(x: region[0], y: region[1], width: region[2] - region[0], height: region[3] - region[1]))
                let snapshot = try await ScreenGrabber.capture(screen: screen, sourceRect: local)
                return Outcome(text: "", jpeg: snapshot.jpegData)
            case "left_click", "right_click", "middle_click", "double_click", "triple_click":
                let point = try target(input["coordinate"])
                click(member, at: point, flags: flags)
                try await settleFocus(after: point)
            case "left_click_drag":
                let start = try target(input["start_coordinate"]), end = try target(input["coordinate"])
                try await drag(from: start, to: end, flags: flags)
            case "mouse_move":
                move(to: try target(input["coordinate"]))
            case "left_mouse_down":
                post(mouse: .leftMouseDown, at: Desktop.mouse, button: .left); mouseHeld = true
            case "left_mouse_up":
                post(mouse: .leftMouseUp, at: Desktop.mouse, button: .left); mouseHeld = false
            case "cursor_position":
                let pixel = toPixel(Desktop.mouse)
                return Outcome(text: "X=\(Int(pixel.x)), Y=\(Int(pixel.y))")
            case "scroll":
                if input["coordinate"] != nil { move(to: try target(input["coordinate"])) }
                scroll(direction: input["scroll_direction"] as? String ?? "down", amount: input["scroll_amount"] as? Int ?? 3, flags: flags)
            case "type":
                guard let text = input["text"] as? String else { return Self.bad("text manquant") }
                if Self.focusIsSecure() {
                    return Outcome(text: "Refusé : le champ actif est un mot de passe. Demande à l'utilisateur de le taper lui-même.", isError: true)
                }
                try await type(text)
            case "key", "hold_key":
                guard let combo = input["text"] as? String, let key = Self.parseKey(combo) else { return Self.bad("touche inconnue : \(input["text"] ?? "")") }
                let seconds = member == "hold_key" ? min(input["duration"] as? Double ?? 1, 30) : 0
                for _ in 0..<min(max(input["repeat"] as? Int ?? 1, 1), 100) {
                    post(key: key.code, down: true, flags: key.flags)
                    if seconds > 0 { try await Task.sleep(for: .seconds(seconds)) }
                    post(key: key.code, down: false, flags: key.flags)
                    try await Task.sleep(for: .milliseconds(15))
                }
            case "wait":
                try await Task.sleep(for: .seconds(min(input["duration"] as? Double ?? 1, 30)))
            default:
                return Self.bad("action inconnue : \(member)")
            }
        } catch is CancellationError {
            releaseHeld()
            return Outcome(text: "Arrêté par l'utilisateur.", isError: true)
        } catch {
            return Self.bad("\(error)")
        }
        return Outcome()
    }

    /// Relâche le bouton si Zo a été coupé en plein glisser.
    func releaseHeld() {
        if mouseHeld { post(mouse: .leftMouseUp, at: Desktop.mouse, button: .left); mouseHeld = false }
    }

    // MARK: Coordonnées

    nonisolated static func point(pixel: CGPoint, screenRect: CGRect, pixelSize: CGSize) -> CGPoint {
        CGPoint(x: screenRect.minX + pixel.x * screenRect.width / pixelSize.width,
                y: screenRect.minY + pixel.y * screenRect.height / pixelSize.height)
    }

    private func target(_ value: Any?) throws -> CGPoint {
        guard let pair = value as? [Double], pair.count == 2 else {
            if value == nil { return Desktop.mouse } // clic sans coordonnée = à la position actuelle
            throw ControlError.badCoordinate
        }
        let rect = Desktop.rect(of: screen)
        let point = Self.point(pixel: CGPoint(x: pair[0], y: pair[1]), screenRect: rect, pixelSize: pixelSize)
        guard rect.insetBy(dx: -1, dy: -1).contains(point) else { throw ControlError.badCoordinate }
        return point
    }

    private func toPixel(_ point: CGPoint) -> CGPoint {
        let rect = Desktop.rect(of: screen)
        return CGPoint(x: (point.x - rect.minX) * pixelSize.width / rect.width, y: (point.y - rect.minY) * pixelSize.height / rect.height)
    }

    /// Zone de la capture → points locaux à l'écran (origine en haut à gauche), pour ScreenCaptureKit.
    private func localRect(_ pixels: CGRect) -> CGRect {
        let scaleX = screen.frame.width / pixelSize.width, scaleY = screen.frame.height / pixelSize.height
        return CGRect(x: pixels.minX * scaleX, y: pixels.minY * scaleY, width: pixels.width * scaleX, height: pixels.height * scaleY)
    }

    // MARK: Souris

    private func post(mouse type: CGEventType, at point: CGPoint, button: CGMouseButton, clicks: Int = 1, flags: CGEventFlags = []) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        if !flags.isEmpty { event.flags = flags }
        event.post(tap: .cghidEventTap)
    }

    private func move(to point: CGPoint) { post(mouse: .mouseMoved, at: point, button: .left) }

    private func click(_ member: String, at point: CGPoint, flags: CGEventFlags) {
        move(to: point)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = switch member {
        case "right_click": (.rightMouseDown, .rightMouseUp, .right)
        case "middle_click": (.otherMouseDown, .otherMouseUp, .center)
        default: (.leftMouseDown, .leftMouseUp, .left)
        }
        let count = member == "double_click" ? 2 : member == "triple_click" ? 3 : 1
        for clicks in 1...count {
            post(mouse: down, at: point, button: button, clicks: clicks, flags: flags)
            post(mouse: up, at: point, button: button, clicks: clicks, flags: flags)
        }
    }

    /// Un clic sur une autre app la passe au premier plan de façon asynchrone : sans attendre,
    /// la saisie suivante part dans l'app d'avant. On attend que l'app sous le clic soit devant (1 s au plus).
    private func settleFocus(after point: CGPoint) async throws {
        var element: AXUIElement?
        var pid: pid_t = 0
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
           let element, AXUIElementGetPid(element, &pid) == .success, pid != ProcessInfo.processInfo.processIdentifier {
            for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await Task.sleep(for: .milliseconds(120)) // le champ cliqué prend le focus
    }

    private func drag(from start: CGPoint, to end: CGPoint, flags: CGEventFlags) async throws {
        move(to: start)
        post(mouse: .leftMouseDown, at: start, button: .left, flags: flags); mouseHeld = true
        for step in 1...12 {
            let t = CGFloat(step) / 12
            post(mouse: .leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), button: .left, flags: flags)
            try await Task.sleep(for: .milliseconds(16))
        }
        post(mouse: .leftMouseUp, at: end, button: .left, flags: flags); mouseHeld = false
    }

    private func scroll(direction: String, amount: Int, flags: CGEventFlags) {
        let lines = Int32(max(1, min(amount, 50)) * 3)
        let (vertical, horizontal): (Int32, Int32) = switch direction {
        case "up": (lines, 0)
        case "left": (0, lines)
        case "right": (0, -lines)
        default: (-lines, 0)
        }
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        if !flags.isEmpty { event.flags = flags }
        event.post(tap: .cghidEventTap)
    }

    // MARK: Clavier

    private func post(key code: CGKeyCode, down: Bool, flags: CGEventFlags = [], unicode: [UniChar] = []) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event.flags = flags
        if !unicode.isEmpty { event.keyboardSetUnicodeString(stringLength: unicode.count, unicodeString: unicode) }
        event.post(tap: .cghidEventTap)
    }

    /// Caractère par caractère : certaines apps (Electron) perdent les morceaux plus longs.
    private func type(_ text: String) async throws {
        for character in text {
            try Task.checkCancellation()
            switch character {
            case "\n", "\r\n": post(key: 36, down: true); post(key: 36, down: false)
            case "\t": post(key: 48, down: true); post(key: 48, down: false)
            default:
                let units = Array(String(character).utf16)
                post(key: 0, down: true, unicode: units); post(key: 0, down: false, unicode: units)
            }
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    private static let namedKeys: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "kp_enter": 76, "tab": 48, "space": 49, "backspace": 51, "delete": 117,
        "escape": 53, "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119,
        "page_up": 116, "pageup": 116, "prior": 116, "page_down": 121, "pagedown": 121, "next": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
        "f10": 109, "f11": 103, "f12": 111,
    ]

    static func modifiers(_ text: String?) -> CGEventFlags {
        var flags: CGEventFlags = []
        for part in (text ?? "").lowercased().split(separator: "+") {
            switch part.trimmingCharacters(in: .whitespaces) {
            case "cmd", "command", "super", "meta", "win": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "fn": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
        return flags
    }

    /// « cmd+shift+s », « Return », « ctrl+a » → touche physique de la disposition actuelle (AZERTY compris) + modificateurs.
    static func parseKey(_ combo: String, layout: [Character: CGKeyCode]? = nil) -> (code: CGKeyCode, flags: CGEventFlags)? {
        let parts = combo.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, !last.isEmpty else { return nil }
        let flags = modifiers(parts.dropLast().joined(separator: "+"))
        let name = last.lowercased()
        if let code = namedKeys[name] { return (code, flags) }
        if name.count == 1, let code = (layout ?? layoutKeys())[Character(name)] { return (code, flags) }
        return nil
    }

    /// Caractère → touche, lu dans la disposition clavier active (un « a » n'est pas au même endroit en AZERTY).
    static func layoutKeys() -> [Character: CGKeyCode] {
        var map: [Character: CGKeyCode] = [:]
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return map }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        data.withUnsafeBytes { buffer in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for code in 0..<128 {
                var dead: UInt32 = 0, length = 0
                var characters = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &characters)
                if status == noErr, length == 1, let character = String(utf16CodeUnits: characters, count: 1).lowercased().first,
                   map[character] == nil {
                    map[character] = CGKeyCode(code)
                }
            }
        }
        return map
    }

    // MARK: Garde-fou

    /// Vrai si le champ qui a le focus est un champ de mot de passe (Zo n'y tape jamais).
    static func focusIsSecure() -> Bool {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused else { return false }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element as! AXUIElement, kAXSubroleAttribute as CFString, &subrole)
        return (subrole as? String) == (kAXSecureTextFieldSubrole as String)
    }

    private static func bad(_ message: String) -> Outcome { Outcome(text: "Erreur : \(message)", isError: true) }

    enum ControlError: Error, CustomStringConvertible {
        case badCoordinate
        var description: String { "coordonnée hors de l'écran 1 ou mal formée" }
    }
}
