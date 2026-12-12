import AppKit
import AVFoundation
import Carbon
import CoreAudio

/// Les 4 raccourcis réglables (onglet Raccourcis) : parler, dicter, envoyer une zone, ouvrir Hey Zo.
/// Des choix tout faits plutôt qu'un enregistreur de touches : chaque choix est sûr (pas de conflit système connu).
enum Shortcuts {
    struct Hotkey: Equatable {
        let id: String, label: String, keyCode: UInt32, modifiers: UInt32
    }

    static let talkChoices = [
        Hotkey(id: "ctrl-opt-space", label: "⌃⌥Espace", keyCode: 49, modifiers: UInt32(controlKey | optionKey)),
        Hotkey(id: "opt-space", label: "⌥Espace", keyCode: 49, modifiers: UInt32(optionKey)),
        Hotkey(id: "ctrl-shift-space", label: "⌃⇧Espace", keyCode: 49, modifiers: UInt32(controlKey | shiftKey)),
        Hotkey(id: "ctrl-opt-z", label: "⌃⌥Z", keyCode: 6, modifiers: UInt32(controlKey | optionKey)),
    ]
    static let openChoices = [
        Hotkey(id: "none", label: "Aucun", keyCode: 0, modifiers: 0),
        Hotkey(id: "ctrl-opt-h", label: "⌃⌥H", keyCode: 4, modifiers: UInt32(controlKey | optionKey)),
        Hotkey(id: "ctrl-opt-o", label: "⌃⌥O", keyCode: 31, modifiers: UInt32(controlKey | optionKey)),
    ]

    /// Dictée : deux modificateurs maintenus ensemble, ou rien.
    struct Combo: Equatable {
        let id, label: String
        let flags: NSEvent.ModifierFlags
    }
    static let dictationChoices = [
        Combo(id: "fn-ctrl", label: "Fn + Contrôle", flags: [.function, .control]),
        Combo(id: "fn-opt", label: "Fn + Option", flags: [.function, .option]),
        Combo(id: "fn-shift", label: "Fn + Majuscule", flags: [.function, .shift]),
        Combo(id: "off", label: "Désactivée", flags: []),
    ]

    private static func pick<T>(_ list: [T], _ key: String, id: (T) -> String) -> T {
        list.first { id($0) == UserDefaults.standard.string(forKey: key) } ?? list[0]
    }
    static var talk: Hotkey { pick(talkChoices, "shortcutTalk", id: \.id) }
    static var open: Hotkey { pick(openChoices, "shortcutOpen", id: \.id) }
    static var dictation: Combo { pick(dictationChoices, "shortcutDictation", id: \.id) }
    /// Shift + Option (capture) et Option + clic (attache) de l'envoi de zone.
    static var zone: Bool { UserDefaults.standard.object(forKey: "shortcutZone") as? Bool ?? true }

    /// Vrai si les modificateurs tenus sont exactement la combinaison de dictée (fonction pure, testée).
    static func dictationHeld(_ flags: NSEvent.ModifierFlags, combo: Combo = dictation) -> Bool {
        let held = flags.intersection([.function, .control, .option, .shift, .command])
        return !combo.flags.isEmpty && held == combo.flags
    }

    /// Prévenu quand un raccourci change (le raccourci Carbon se réenregistre).
    static let changed = Notification.Name("HeyZoShortcutsChanged")
}

/// Micros d'entrée (CoreAudio) : liste, choix gardé par son UID, appliqué au moteur d'écoute avant chaque démarrage.
enum Microphones {
    struct Device: Identifiable, Equatable { let id: AudioDeviceID, uid: String, name: String }

    /// UID du micro choisi, nil = micro par défaut du système.
    static var chosenUID: String? {
        get { UserDefaults.standard.string(forKey: "microphoneUID") }
        set { UserDefaults.standard.set(newValue, forKey: "microphoneUID") }
    }

    static func inputs() -> [Device] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr, streamSize > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return Device(id: id, uid: uid, name: name)
        }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// Branche le micro choisi sur le moteur, avant d'en lire le format. Micro débranché : celui du système, sans erreur.
    static func apply(to engine: AVAudioEngine) {
        guard let uid = chosenUID, let device = inputs().first(where: { $0.uid == uid }),
              let unit = engine.inputNode.audioUnit else { return }
        var id = device.id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr { Log.write("micro « \(device.name) » pas branché (\(status)), micro du système") }
    }
}
