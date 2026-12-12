import AppKit
import CoreAudio

/// La sortie son du Mac : Zo vérifie avant chaque réponse qu'on peut l'entendre (comme HeyClicky : Mac muet ou volume à zéro).
/// Lecture : canal principal (élément 0) d'abord, sinon le plus fort des canaux 1 et 2. Seuil du volume nul : 0,0005.
enum SystemOutput {
    enum Silence: Equatable {
        case muted, volumeZero

        var message: String {
            switch self {
            case .muted: return "Ton Mac est en sourdine, tu ne peux pas m'entendre."
            case .volumeZero: return "Ton volume est à zéro, tu ne peux pas m'entendre."
            }
        }
        var fixTitle: String { self == .muted ? "Réactiver le son" : "Mettre le volume à 50 %" }
    }

    static let silentVolume: Float = 0.0005

    // MARK: Règles (pures, testées dans SelfTest)

    static func volume(master: Float?, channels: [Float?]) -> Float? {
        master ?? channels.compactMap { $0 }.max()
    }

    /// Muet si le canal principal l'est, sinon si tous les canaux lus le sont. Nil : l'appareil ne dit rien.
    static func isMuted(master: Bool?, channels: [Bool?]) -> Bool? {
        if let master { return master }
        let known = channels.compactMap { $0 }
        return known.isEmpty ? nil : known.allSatisfy { $0 }
    }

    /// Un appareil sans volume ni sourdine (HDMI, certains USB) ne déclenche jamais d'alerte.
    static func classify(volume: Float?, muted: Bool?) -> Silence? {
        if muted == true { return .muted }
        if let volume, volume <= silentVolume { return .volumeZero }
        return nil
    }

    // MARK: Lecture réelle

    static func current() -> Silence? {
        guard let device = defaultOutputDevice() else { return nil }
        let volume = volume(master: readVolume(device, element: 0), channels: [readVolume(device, element: 1), readVolume(device, element: 2)])
        let muted = isMuted(master: readMute(device, element: 0), channels: [readMute(device, element: 1), readMute(device, element: 2)])
        return classify(volume: volume, muted: muted)
    }

    /// Bluetooth en sortie : pas de traitement vocal (le casque passerait en qualité téléphone).
    static func outputIsBluetooth() -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Casque en sortie : Bluetooth, ou la prise casque du Mac (source « hdpn »). Sert à l'écoute continue.
    static func outputIsHeadset() -> Bool {
        if outputIsBluetooth() { return true }
        guard let device = defaultOutputDevice() else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                                 mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &source) == noErr else { return false }
        return source == 0x6864_706E // 'hdpn'
    }

    /// Bouton de l'avis : sourdine levée ou volume à 50 % sur tous les canaux modifiables, puis relecture.
    /// shortcut: pas de touche « muet » simulée en dernier recours (HeyClicky le fait), elle peut inverser un état changé entre-temps.
    @discardableResult
    static func restore(_ silence: Silence) -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        for element: UInt32 in [0, 1, 2] {
            switch silence {
            case .muted: write(device, kAudioDevicePropertyMute, element: element, value: UInt32(0))
            case .volumeZero: write(device, kAudioDevicePropertyVolumeScalar, element: element, value: Float32(0.5))
            }
        }
        let fixed = current() != silence
        Log.write("son du Mac : \(silence == .muted ? "sourdine levée" : "volume mis à 50 %")\(fixed ? "" : ", sans effet (à régler dans Réglages Système > Son)")")
        return fixed
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func read<T>(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, element: UInt32, as initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func readVolume(_ device: AudioObjectID, element: UInt32) -> Float? {
        read(device, kAudioDevicePropertyVolumeScalar, element: element, as: Float32(0))
    }

    private static func readMute(_ device: AudioObjectID, element: UInt32) -> Bool? {
        read(device, kAudioDevicePropertyMute, element: element, as: UInt32(0)).map { $0 != 0 }
    }

    private static func write<T>(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, element: UInt32, value: T) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(device, &address),
              AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue else { return }
        var value = value
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }
}
