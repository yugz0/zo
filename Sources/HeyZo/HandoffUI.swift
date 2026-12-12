import AppKit
import Combine
import SwiftUI

/// Interface de l'envoi de zone : panneaux de sélection (un par écran, voile, bandeau, barre d'actions) et pastille
/// « Envoi vers <app> ». Mesures relevées chez HeyClicky : niveau 8, zone de 6 pt au moins, barre à 12 pt de la zone
/// et 16 pt du bord, bandeau de 28 pt (noir 0,72, trait blanc 0,18), pastille rayon 14.

enum HandoffAction { case writeComment, speakComment, queue }

final class HandoffBarModel: ObservableObject {
    enum Stage { case drag, choose, text, voice }
    @Published var stage: Stage = .drag
    @Published var comment = ""
    @Published var heard = ""
    var onAction: (HandoffAction) -> Void = { _ in }
    var onSubmit: () -> Void = {}
    var onStopVoice: () -> Void = {}
    var onCancel: () -> Void = {}

    var banner: String {
        stage == .drag ? "Glisse pour capturer une zone  •  Échap ou clic droit pour annuler"
                       : "Choisis une action en dessous  •  Échap ou clic droit pour annuler"
    }
}

private let barFill = Color(red: 0.07, green: 0.07, blue: 0.08).opacity(0.96)

struct HandoffBar: View {
    @ObservedObject var model: HandoffBarModel
    @FocusState private var focused: Bool

    var body: some View {
        content
            .padding(.horizontal, 12).frame(height: 52)
            .background(RoundedRectangle(cornerRadius: 14).fill(barFill))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.12), lineWidth: 0.8))
            .environment(\.colorScheme, .dark)
            .fixedSize()
    }

    @ViewBuilder private var content: some View {
        switch model.stage {
        case .drag, .choose:
            HStack(spacing: 8) {
                ZoChip(title: "Envoyer avec du texte", symbol: "text.bubble") { model.onAction(.writeComment) }
                ZoChip(title: "Envoyer avec la voix", symbol: "mic.fill") { model.onAction(.speakComment) }
                ZoChip(title: "Pas tout de suite", symbol: "tray.and.arrow.down") { model.onAction(.queue) }
            }
        case .text:
            HStack(spacing: 8) {
                TextField("Ton commentaire, Entrée pour envoyer", text: $model.comment)
                    .textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(.white).frame(width: 300)
                    .focused($focused).onSubmit { model.onSubmit() }.onExitCommand { model.onCancel() }
                ZoChip(title: "Envoyer", symbol: "paperplane.fill") { model.onSubmit() }
            }
            .onAppear { DispatchQueue.main.async { focused = true } }
        case .voice:
            ZoButton(action: model.onStopVoice) { s in
                HStack(spacing: 8) {
                    Image(systemName: "stop.fill")
                    Text(model.heard.isEmpty ? "J'écoute… clique pour arrêter" : model.heard).lineLimit(1).truncationMode(.head)
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(s.active ? 1 : 0.85))
                .frame(maxWidth: 360, alignment: .leading)
            }
        }
    }
}

struct HandoffBanner: View {
    @ObservedObject var model: HandoffBarModel

    var body: some View {
        Text(model.banner).font(.system(size: 12)).foregroundStyle(.white)
            .padding(.horizontal, 16).frame(height: 28)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
            .fixedSize()
    }
}

// MARK: Sélection

/// Prend le clavier sans activer Hey Zo : l'app de l'utilisateur reste au premier plan derrière le voile.
final class HandoffPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { (contentView as? HandoffCanvas)?.owner?.cancel() }
}

final class HandoffCanvas: NSView {
    weak var owner: HandoffSelection?
    let screen: NSScreen
    private(set) var rect: CGRect?
    private var anchor: CGPoint?
    private let dim = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let bar: NSHostingView<HandoffBar>
    private let banner: NSHostingView<HandoffBanner>

    init(screen: NSScreen, model: HandoffBarModel) {
        self.screen = screen
        bar = NSHostingView(rootView: HandoffBar(model: model))
        banner = NSHostingView(rootView: HandoffBanner(model: model))
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        // shortcut: opacité du voile 0,35 (celle de HeyClicky n'a pas été lue dans son binaire), à régler à l'essai.
        dim.fillColor = NSColor.black.withAlphaComponent(0.35).cgColor
        dim.fillRule = .evenOdd
        // Un pixel transparent laisse passer le clic à l'app dessous : la zone garde un voile presque invisible.
        edge.fillColor = NSColor.black.withAlphaComponent(0.01).cgColor
        edge.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        edge.lineWidth = 1
        layer?.addSublayer(dim)
        layer?.addSublayer(edge)
        bar.isHidden = true
        addSubview(bar)
        addSubview(banner)
        setRect(nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) inutilisé") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let size = banner.fittingSize
        let usable = usableBounds
        banner.frame = CGRect(x: (bounds.width - size.width) / 2, y: usable.maxY - size.height - 8, width: size.width, height: size.height)
        placeBar()
    }

    /// L'écran sans la barre des menus ni le Dock, dans le repère de la vue : la barre des menus (niveau 24) passe devant nous.
    private var usableBounds: CGRect {
        let visible = screen.visibleFrame
        return CGRect(x: visible.minX - screen.frame.minX, y: visible.minY - screen.frame.minY, width: visible.width, height: visible.height)
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .cursorUpdate, .mouseMoved, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    // Les rectangles de curseur ne marchent pas toujours quand l'app n'est pas active : on pose le curseur au mouvement.
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) {
        (bar.isHidden || !bar.frame.contains(convert(event.locationInWindow, from: nil)) ? NSCursor.crosshair : NSCursor.arrow).set()
    }

    override func mouseDown(with event: NSEvent) {
        guard owner?.allowsNewDrag == true else { return }
        anchor = convert(event.locationInWindow, from: nil)
        owner?.began(on: self)
        setRect(nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let point = convert(event.locationInWindow, from: nil)
        let drawn = CGRect(x: min(anchor.x, point.x), y: min(anchor.y, point.y), width: abs(point.x - anchor.x), height: abs(point.y - anchor.y))
        setRect(drawn.intersection(bounds)) // un glissé vers l'autre écran ne sort pas de celui-ci
    }

    override func mouseUp(with event: NSEvent) {
        guard anchor != nil else { return }
        anchor = nil
        if let rect, HandoffGeometry.isValid(rect) { owner?.froze(self, rect) } else { owner?.cancel() } // trop petit : rien n'est pris
    }

    override func rightMouseDown(with event: NSEvent) { owner?.cancel() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { owner?.cancel() } else { super.keyDown(with: event) }
    }

    func setRect(_ newRect: CGRect?) {
        rect = newRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGMutablePath()
        path.addRect(bounds)
        if let newRect { path.addRect(newRect) }
        dim.path = path
        edge.path = newRect.map { CGPath(rect: $0, transform: nil) }
        CATransaction.commit()
        placeBar()
    }

    func placeBar() {
        guard let rect, owner?.model.stage != .drag else { bar.isHidden = true; return }
        bar.layoutSubtreeIfNeeded() // sinon fittingSize peut garder la largeur de l'étape d'avant
        let size = bar.fittingSize
        bar.frame = CGRect(origin: HandoffGeometry.barOrigin(rect: rect, bounds: usableBounds, size: size), size: size)
        bar.isHidden = false
    }
}

@MainActor
final class HandoffSelection {
    let model = HandoffBarModel()
    /// Zone figée : écran et rectangle dans le repère de capture (origine en haut à gauche de l'écran).
    var onFrozen: (NSScreen, CGRect) -> Void = { _, _ in }
    var onCancel: () -> Void = {}

    private var panels: [HandoffPanel] = []
    private var active: HandoffCanvas?
    private var cancellable: AnyCancellable?

    /// Une fois le commentaire commencé, un clic à côté ne relance pas la sélection (on perdrait le texte).
    var allowsNewDrag: Bool { model.stage == .drag || model.stage == .choose }

    func open() {
        let mouse = NSEvent.mouseLocation
        panels = NSScreen.screens.map { screen in
            let panel = HandoffPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = NSWindow.Level(rawValue: 8) // modalPanel, comme HeyClicky
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.acceptsMouseMovedEvents = true
            let canvas = HandoffCanvas(screen: screen, model: model)
            canvas.owner = self
            panel.contentView = canvas
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            return panel
        }
        (panels.first { NSMouseInRect(mouse, $0.frame, false) } ?? panels.first)?.makeKey()
        NSCursor.crosshair.set()
        // la barre change de largeur avec l'étape (boutons, champ, écoute) : on la replace après chaque changement
        cancellable = model.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.active?.placeBar() } }
    }

    func close() {
        cancellable = nil
        panels.forEach { $0.orderOut(nil) }
        panels = []
        active = nil
        NSCursor.arrow.set()
    }

    func began(on canvas: HandoffCanvas) {
        model.stage = .drag
        for panel in panels { if let other = panel.contentView as? HandoffCanvas, other !== canvas { other.setRect(nil) } }
        active = canvas
    }

    func froze(_ canvas: HandoffCanvas, _ rect: CGRect) {
        active = canvas
        canvas.window?.makeKey()
        model.stage = .choose
        canvas.placeBar()
        onFrozen(canvas.screen, HandoffGeometry.topLeft(rect, height: canvas.bounds.height))
    }

    func cancel() { onCancel() }
}

// MARK: Pastille « Envoi vers <app> »

final class HandoffPillModel: ObservableObject {
    @Published var app: String?
    @Published var queued = 0
    @Published var message: String?
    var onDetach: () -> Void = {}

    var label: String {
        "Envoi vers \(app ?? "")" + (queued > 0 ? " · \(HandoffText.queued(queued).lowercased())" : "")
    }
}

struct HandoffPillView: View {
    @ObservedObject var model: HandoffPillModel

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "triangle.fill").font(.system(size: 7)).rotationEffect(.degrees(90)).foregroundStyle(ZoStyle.ink)
            Text(model.message ?? model.label).font(.system(size: 12, weight: .medium)).foregroundStyle(ZoStyle.pillText).lineLimit(1)
            if model.message == nil, model.app != nil {
                ZoButton(action: model.onDetach) { s in
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(s.active ? 1 : 0.7))
                        .frame(width: 18, height: 18).background(Circle().fill(Color.white.opacity(s.hover ? 0.2 : 0.12)))
                }
                .help("Détacher")
                .accessibilityLabel("Détacher \(model.app ?? "")")
            }
        }
        .padding(.leading, 12).padding(.trailing, model.message == nil && model.app != nil ? 9 : 12).frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 14).fill(ZoStyle.pillBackground))
        .fixedSize()
    }
}

@MainActor
final class HandoffPill {
    let model = HandoffPillModel()
    private var panel: NSPanel?
    private var host: NSHostingView<HandoffPillView>?
    private var flashToken = 0
    private var target: HandoffTarget?

    func show(_ target: HandoffTarget, queued: Int) {
        self.target = target
        model.app = target.app
        model.queued = queued
        place()
    }

    func hide() {
        target = nil
        model.app = nil
        guard model.message == nil else { return }
        panel?.orderOut(nil)
    }

    /// Message de 2,5 s à la place du libellé (près du champ attaché, sinon près de la souris).
    func flash(_ message: String) {
        flashToken += 1
        let token = flashToken
        model.message = message
        place()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, token == self.flashToken else { return }
            self.model.message = nil
            if self.target == nil { self.panel?.orderOut(nil) } else { self.place() }
        }
    }

    private func place() {
        let panel = panel ?? makePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        var origin: CGPoint
        var below: CGFloat?
        if let frame = target?.frame {
            let field = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height) // repère AppKit
            origin = CGPoint(x: field.minX, y: field.maxY + 8)
            below = field.minY - 8 - size.height
        } else {
            let point = target?.clickPoint ?? NSEvent.mouseLocation
            origin = CGPoint(x: point.x + 12, y: point.y + 12)
        }
        let screen = NSScreen.screens.first { NSMouseInRect(origin, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        if origin.y + size.height > visible.maxY, let below { origin.y = below }
        origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
        origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: 9) // au-dessus des panneaux de sélection (8) : ses messages restent lisibles
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        let host = NSHostingView(rootView: HandoffPillView(model: model))
        panel.contentView = host
        self.panel = panel
        self.host = host
        return panel
    }
}
