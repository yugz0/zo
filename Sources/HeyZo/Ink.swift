import AppKit
import AVFoundation
import Combine
import QuartzCore

/// Ce que Zo a dessiné reste à l'écran, comme chez HeyClicky : jusqu'au bouton Effacer (ou Échap), ou jusqu'à ce que l'écran change.
/// Écran changé (app, Space, clic, défilement) pendant la réponse : seules les marques qui pointent l'écran partent.
/// Après la réponse : les cartes et notes restent, le reste part ; sans carte ni note, tout part.
@MainActor final class InkBoard {
    static let shared = InkBoard()

    /// Branchés par Companion : la flèche et ses marques, et « Zo est en train de répondre ».
    var overlay: OverlayController? { didSet { watchOverlay() } }
    var isNarrating: () -> Bool = { false }

    private let pill = ClearPill()
    private var shownAt: Date?
    private var watchers: [Any] = []
    private var marksWatch: AnyCancellable?
    private var lastStale = Date.distantPast

    var hasInk: Bool { Card.shared.hasInk || Figure3D.shared.isOpen || SourcesPlate.shared.isShown || (overlay?.hasLiveMarks ?? false) }

    /// À appeler dès que l'encre change (marque posée, carte fermée…) : la pilule suit.
    func changed() {
        if hasInk {
            if shownAt == nil { shownAt = Date() }
            // Garder seulement si le dessin à l'écran est le dernier dessin réussi (pas une simple flèche de l'overlay).
            let drawing = Card.shared.hasInk ? Card.shared.lastDrawing : nil
            pill.show(on: Card.shared.screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) },
                      canKeep: drawing.map { $0.saved == nil })
        } else {
            shownAt = nil
            pill.hide()
        }
    }

    /// Tout part, au stylo à l'envers. reason : pour le journal (bouton, Échap, nouvelle question…).
    func clear(_ reason: String, sound: Bool = true) {
        guard hasInk else { return }
        let seconds = shownAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let marks = Card.shared.close(animated: true) + (overlay?.eraseMarks() ?? 0)
        Figure3D.shared.close(animated: true)
        SourcesPlate.shared.hide()
        if sound { EraseSound.play() }
        Log.write("dessin effacé (\(reason)), \(marks) marques, visible \(seconds) s")
        shownAt = nil
        pill.hide()
    }

    /// L'écran a changé sous le dessin.
    func stale(_ why: String) {
        guard hasInk, Date().timeIntervalSince(lastStale) > 0.3 else { return } // un défilement envoie des dizaines d'événements
        lastStale = Date()
        if Guide.shared.isWatching { return } // la cible du guide attend justement ce clic
        let pointing = (overlay?.eraseMarks() ?? 0) + Card.shared.dropPointing()
        if isNarrating() {
            Log.write("écran changé (\(why)) pendant la réponse : \(pointing) marques qui pointaient l'écran retirées")
        } else if Card.shared.hasNotes || Figure3D.shared.isOpen || SourcesPlate.shared.isShown {
            Log.write("écran changé (\(why)) : \(pointing) marques retirées, les cartes restent")
        } else {
            clear("écran changé : \(why), rien à garder", sound: false)
            return
        }
        changed()
    }

    /// Guets posés une fois : app, Space, clic et défilement ailleurs que chez Zo. Les gestes que Zo fait lui-même portent sa marque.
    func install() {
        guard watchers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        watchers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  !["com.apple.screencaptureui", "com.apple.screencapture"].contains(app.bundleIdentifier ?? "") else { return }
            MainActor.assumeIsolated { InkBoard.shared.stale("app changée, \(app.localizedName ?? "?")") }
        })
        watchers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InkBoard.shared.stale("Space changé") }
        })
        let events = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != MacControl.eventTag else { return }
            let why = event.type == .scrollWheel ? "défilement" : "clic"
            MainActor.assumeIsolated { InkBoard.shared.stale(why) }
        }
        if let events { watchers.append(events) }
        // Échap : géré par Companion (un seul guet, Zo occupé d'abord, sinon le dessin)
        pill.onClear = { InkBoard.shared.clear("bouton Effacer") }
        pill.onKeep = {
            let outcome = Lessons.keepLast()
            InkBoard.shared.changed() // la pilule passe à « Gardé »
            return outcome
        }
    }

    private func watchOverlay() {
        marksWatch = overlay?.model.$marks.receive(on: RunLoop.main).sink { _ in
            MainActor.assumeIsolated { InkBoard.shared.changed() }
        }
    }

    /// Le stylo repasse à l'envers, la dernière marque d'abord : 0,4 s par marque, décalage 0,03 s, étalement 0,3 s au plus.
    /// Trait (masque) : strokeEnd revient à 0 ; texte écrit : le masque se referme ; le reste fond. Renvoie la durée totale.
    @discardableResult
    static func unink(_ layers: [CALayer]) -> Double {
        guard !layers.isEmpty else { return 0 }
        let stagger = stagger(layers.count)
        let begin = CACurrentMediaTime()
        for (index, layer) in layers.enumerated() {
            let start = begin + Double(index) * stagger
            if let mask = layer.mask as? CAShapeLayer {
                retreat(mask, "strokeEnd", at: start)
            } else if let shape = layer as? CAShapeLayer, shape.fillColor == nil, shape.strokeColor != nil {
                retreat(shape, "strokeEnd", at: start)
            } else if let mask = layer.mask {
                retreat(mask, "transform.scale.x", at: start)
            } else {
                retreat(layer, "opacity", at: start)
            }
        }
        return eraseDuration + stagger * Double(layers.count - 1)
    }

    /// Cadence HeyClicky : 0,4 s par marque, easeInOutSine, décalage 0,03 s étalé sur 0,3 s au plus.
    nonisolated static let eraseDuration = 0.4
    nonisolated static let eraseCurve = (0.455, 0.03, 0.515, 0.955)
    nonisolated static func stagger(_ count: Int) -> Double { count > 1 ? min(0.03, 0.3 / Double(count - 1)) : 0 }
    private static let timing = CAMediaTimingFunction(controlPoints: Float(eraseCurve.0), Float(eraseCurve.1), Float(eraseCurve.2), Float(eraseCurve.3))

    private static func retreat(_ layer: CALayer, _ key: String, at start: CFTimeInterval) {
        let from = layer.presentation()?.value(forKeyPath: key) ?? layer.value(forKeyPath: key) ?? 1
        // le tracé encore en cours sur cette propriété s'arrête là où il en est
        for name in layer.animationKeys() ?? [] where (layer.animation(forKey: name) as? CAPropertyAnimation)?.keyPath == key {
            layer.removeAnimation(forKey: name)
        }
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = 0
        animation.beginTime = start
        animation.duration = eraseDuration
        animation.fillMode = .backwards
        animation.timingFunction = timing
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(0, forKeyPath: key)
        CATransaction.commit()
        layer.add(animation, forKey: "zo.erase." + key)
    }
}

/// Les pilules « Garder » et « Effacer » en bas de l'écran du dessin, visibles tant qu'il reste de l'encre (jumelées comme chez HeyClicky).
/// Effacer (ou Échap) : tout part. Garder : le dessin va dans les dessins gardés, la pilule devient « Gardé ».
@MainActor final class ClearPill {
    var onClear: (() -> Void)?
    var onKeep: (() -> Lessons.Outcome)?
    private var panel: NSPanel?
    private var keepButton: PillButton?
    private var screenFrame: CGRect?
    private var shown = false
    private var keepState: Bool?

    /// canKeep : un dessin pas encore gardé (nil : rien à garder, la pilule Garder disparaît).
    func show(on target: NSScreen?, canKeep: Bool?) {
        guard let target = target ?? NSScreen.main else { return }
        let panel = self.panel ?? make()
        if keepState != canKeep {
            keepState = canKeep
            keepButton?.isHidden = canKeep == nil
            keepButton?.setTitle(canKeep == false ? "Gardé" : "Garder")
            panel.setContentSize(panel.contentView?.fittingSize ?? panel.frame.size)
            if shown {
                place(panel, in: target.visibleFrame, animated: false) // la paire reste centrée
                Log.write("pilule Garder : \(canKeep.map { $0 ? "proposée" : "Gardé" } ?? "retirée") (\(Int(panel.frame.width)) pt de large)")
            }
        }
        if shown, screenFrame == target.frame { return } // NSScreen change d'instance : on compare le cadre
        shown = true
        screenFrame = target.frame
        place(panel, in: target.visibleFrame, animated: true)
        Log.write("pilules affichées (\(Int(panel.frame.width)) × \(Int(panel.frame.height)), Garder \(keepState.map { $0 ? "proposé" : "déjà fait" } ?? "absent"))")
    }

    private func place(_ panel: NSPanel, in visible: CGRect, animated: Bool) {
        let size = panel.frame.size
        let resting = CGPoint(x: visible.midX - size.width / 2, y: visible.minY + 18)
        guard animated else { panel.setFrameOrigin(resting); return }
        panel.setFrameOrigin(CGPoint(x: resting.x, y: resting.y - 10))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(resting)
        }
    }

    func hide() {
        guard shown, let panel else { return }
        shown = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.4
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { if !self.shown { panel.orderOut(nil) } } })
    }

    private func make() -> NSPanel {
        let button = PillButton(title: "Effacer", hint: "esc") { [weak self] in self?.onClear?() }
        button.toolTip = "Enlever le dessin de l'écran (ou Échap)"
        let keep = PillButton(title: "Garder", hint: nil) { [weak self] in
            guard let self, self.keepState == true, let outcome = self.onKeep?() else { return }
            Log.write("bouton Garder : \(Lessons.sentence(outcome))")
            if case .failed = outcome { NSSound.beep() }
        }
        keep.toolTip = "Garder ce dessin dans tes dessins (menu Hey Zo, Dessins gardés)"
        keepButton = keep
        keep.isHidden = true // état de départ = keepState nil (rien à garder)
        let row = NSStackView(views: [keep, button])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6) // place pour l'ombre
        let size = row.fittingSize
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = row
        self.panel = panel
        return panel
    }
}

/// Pilule de verre sombre : un mot et sa touche, qui s'éclaire au survol.
final class PillButton: NSView {
    private let action: () -> Void
    private let glass = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?

    func setTitle(_ title: String) {
        label.stringValue = title
        setAccessibilityLabel(title)
    }

    init(title: String, hint: String?, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 17
        glass.layer?.masksToBounds = true
        addSubview(glass)
        label.stringValue = title
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        var parts: [NSView] = [label]
        if let hint {
            let key = NSTextField(labelWithString: hint)
            key.font = .systemFont(ofSize: 11, weight: .medium)
            key.textColor = NSColor.white.withAlphaComponent(0.55)
            key.wantsLayer = true
            key.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
            key.layer?.borderWidth = 1
            key.layer?.cornerRadius = 4
            parts.append(key)
        }
        let row = NSStackView(views: parts)
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 14)
        addSubview(row)
        for view in [glass, row] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }

    override func mouseEntered(with event: NSEvent) { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; glass.animator().alphaValue = 0.85 } }
    override func mouseExited(with event: NSEvent) { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; glass.animator().alphaValue = 1 } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        layer?.add({ let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 0.6; a.toValue = 1; a.duration = 0.3; return a }(), forKey: "press")
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action()
    }
}

/// Son d'effacement fait maison (aucun son de HeyClicky) : un frottement de gomme sur papier de 0,75 s,
/// bruit filtré qui monte puis s'éteint, deux variantes tirées au hasard.
enum EraseSound {
    private static let players: [AVAudioPlayer] = (0..<2).compactMap { seed in
        guard let player = try? AVAudioPlayer(data: wav(seed: seed + 7)) else { return nil }
        player.volume = 0.32
        player.prepareToPlay()
        return player
    }

    static func play() {
        guard let player = players.randomElement() else { return }
        player.currentTime = 0
        player.play()
    }

    /// WAV 16 bits mono 44,1 kHz (fonction pure, testée dans SelfTest).
    static func wav(seed: Int, seconds: Double = 0.75) -> Data {
        let rate = 44_100, count = Int(Double(rate) * seconds)
        var random = SeededRandom(seed: seed)
        var samples = [Int16](repeating: 0, count: count)
        var low = 0.0, band = 0.0
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            let envelope = min(t / 0.06, 1) * pow(max(0, 1 - t / seconds), 1.6)
            let strokes = 0.65 + 0.35 * sin(2 * .pi * 7.5 * t) // trois allers-retours de gomme
            let noise = random.next() * 2 - 1
            low += 0.18 * (noise - low)       // passe-bas : enlève le sifflement
            band += 0.5 * (low - band)
            let value = (low - band * 0.6) * envelope * strokes * 2.4
            samples[index] = Int16(max(-1, min(1, value)) * 22_000)
        }
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(count * 2))
        samples.forEach { put($0) }
        return data
    }
}
