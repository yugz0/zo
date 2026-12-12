import Carbon
import Foundation

/// Raccourcis globaux via l'API Carbon : parler (maintenu, réglable, ⌃⌥Espace par défaut) et ouvrir Hey Zo (facultatif).
/// Pourquoi Carbon plutôt qu'un CGEvent tap : il ne demande pas la permission
/// Accessibilité, et il donne bien l'appui ET le relâchement de la touche.
final class PushToTalkHotkey {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onOpen: (() -> Void)?

    private var references: [EventHotKeyRef] = []
    private var eventHandlerReference: EventHandlerRef?
    private var isHeld = false
    private static let signature = OSType(0x48455A4F) // "HEZO"

    func register() {
        if eventHandlerReference == nil {
            var eventTypes = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
            ]
            let selfPointer = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return noErr }
                let hotkey = Unmanaged<PushToTalkHotkey>.fromOpaque(userData).takeUnretainedValue()
                let kind = GetEventKind(event)
                var identifier = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                DispatchQueue.main.async {
                    if identifier.id == 2 { if kind == UInt32(kEventHotKeyPressed) { hotkey.onOpen?() }; return }
                    if kind == UInt32(kEventHotKeyPressed) {
                        hotkey.handlePress()
                    } else if kind == UInt32(kEventHotKeyReleased) {
                        hotkey.handleRelease()
                    }
                }
                return noErr
            }, eventTypes.count, &eventTypes, selfPointer, &eventHandlerReference)
            NotificationCenter.default.addObserver(forName: Shortcuts.changed, object: nil, queue: .main) { [weak self] _ in self?.register() }
        }
        references.forEach { UnregisterEventHotKey($0) }
        references = []
        isHeld = false
        for (number, key) in [(UInt32(1), Shortcuts.talk), (UInt32(2), Shortcuts.open)] where key.modifiers != 0 {
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(key.keyCode, key.modifiers, EventHotKeyID(signature: Self.signature, id: number),
                                             GetApplicationEventTarget(), 0, &reference)
            if let reference { references.append(reference) }
            Log.write("hotkey \(key.label) enregistré, statut \(status)")
        }
    }

    /// Carbon n'envoie pas de répétition pour un raccourci : un second appui sans relâchement veut dire
    /// que le relâchement s'est perdu (fenêtre système au premier plan). On repart au lieu de tout ignorer.
    private func handlePress() {
        Log.write(isHeld ? "raccourci : appui (relâchement précédent perdu)" : "raccourci : appui")
        isHeld = true
        onPress?()
    }

    private func handleRelease() {
        Log.write("raccourci : relâché")
        guard isHeld else { return }
        isHeld = false
        onRelease?()
    }
}
