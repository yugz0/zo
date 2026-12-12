import AppKit
import SwiftUI

// Le curseur compagnon (triangle, suivi au ressort, vol en arc minuté, barres de voix, spinner, bulle qui pop)
// reprend la logique de farzaa/clicky, licence MIT, Copyright (c) 2026 Farza. Texte complet : LICENSES/clicky-MIT.txt.
// Le moteur de traits (Sketch.swift et MarkView) est notre code.

enum ZoStyle {
    static var ink: Color { AppSettings.cursorColor.color }
    static var inkText: Color { AppSettings.cursorColor == .chartreuse ? .black : .white }
    static let pillBackground = Color(red: 0.07, green: 0.07, blue: 0.08).opacity(0.92)
    static let pillText = Color.white
    static let highlighter = Color(red: 1.0, green: 0.86, blue: 0.25).opacity(0.38)
    static let fade = Animation.easeInOut(duration: 0.4)
    static let follow = Animation.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0)
    static let pop = Animation.spring(response: 0.4, dampingFraction: 0.6)
    static func stroke(_ duration: Double) -> Animation { .timingCurve(0.35, 0.2, 0.55, 0.95, duration: duration) }
}

extension CursorColor {
    var color: Color {
        switch self {
        case .red: return Color(red: 0.937, green: 0.024, blue: 0.024)   // #EF0606, rouge vif
        case .chartreuse: return Color(red: 0.84, green: 1.0, blue: 0.25)
        }
    }
}

enum OverlayPhase { case hidden, listening, thinking, speaking }
enum PointerMode { case following, flying, pointing, returning }

/// Une marque posée à l'écran, en coordonnées du bureau (voir `Desktop`).
struct MarkItem: Identifiable {
    enum Style { case stroke, highlight, pill, badge }
    let id = UUID()
    let style: Style
    let strokes: [Sketch.Stroke]
    let rect: CGRect
    let label: String
    let labelPosition: CGPoint
    let anchor: CGPoint
    let duration: Double
    var progress: CGFloat = 0
    var labelShown = false

    func moved(by delta: CGPoint) -> MarkItem {
        func shift(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + delta.x, y: point.y + delta.y) }
        return MarkItem(style: style, strokes: strokes.map { $0.map(shift) }, rect: rect.offsetBy(dx: delta.x, dy: delta.y),
                        label: label, labelPosition: shift(labelPosition), anchor: shift(anchor), duration: duration)
    }

    var path: Path {
        var path = Path()
        for stroke in strokes {
            guard let first = stroke.first else { continue }
            path.move(to: first)
            for point in stroke.dropFirst() { path.addLine(to: point) }
        }
        return path
    }
}

final class OverlayModel: ObservableObject {
    @Published var phase: OverlayPhase = .hidden
    @Published var audioLevel: CGFloat = 0
    @Published var transcript = ""
    @Published var caption = ""
    @Published var pointer: CGPoint = .zero
    @Published var pointerRotation: Double = -35
    @Published var pointerScale: CGFloat = 1
    @Published var mode: PointerMode = .following
    @Published var bubble = ""
    @Published var bubbleShown = false
    @Published var marks: [MarkItem] = []
    @Published var idleHidden = false
    /// Le Mac ne peut pas faire entendre Zo (sourdine, volume nul) : avis dans l'encoche avec un bouton.
    @Published var silence: SystemOutput.Silence?
    /// La réponse a été copiée dans le presse-papiers parce qu'elle n'a pas pu être entendue.
    @Published var silenceAnswerCopied = false
    /// Vrai quand Zo dit un message d'erreur : le rond d'état de l'encoche passe en orange.
    @Published var isError = false
}

/// Une fenêtre transparente par écran, qui laisse passer les clics. Toutes affichent le même modèle en
/// coordonnées du bureau : la flèche et les traits apparaissent sur l'écran où ils tombent, et la flèche
/// passe d'un écran à l'autre en volant.
final class OverlayController {
    let model = OverlayModel()
    private var panels: [NSPanel] = []
    private var screenObserver: Any?
    private var tickTimer: Timer?
    private var flightTimer: Timer?
    private var generation = 0
    private var bubbleToken = 0
    private var queue: [(DrawMark, [ScreenSnapshot])] = []
    private var drawing = false
    private var returnStartMouse: CGPoint = .zero

    func start() {
        buildPanels()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in self?.buildPanels() }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func buildPanels() {
        panels.forEach { $0.orderOut(nil) }
        panels = NSScreen.screens.map { screen in
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.contentView = NSHostingView(rootView: OverlayView(model: model, area: Desktop.rect(of: screen)))
            panel.setFrame(screen.frame, display: false)
            panel.orderFrontRegardless()
            return panel
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { model.pointer = followPoint }
        Log.write("overlay : \(panels.count) écran(s) \(NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ", "))")
    }

    // MARK: Demande

    /// Début d'une demande : les fenêtres repassent devant (une app plein écran a pu les recouvrir).
    func show() {
        panels.forEach { $0.orderFrontRegardless() }
    }

    /// Nouvelle demande : l'ancien dessin s'efface au stylo à l'envers et la flèche revient à la souris.
    func resetTarget() {
        generation += 1
        bubbleToken += 1
        queue.removeAll()
        drawing = false
        flightTimer?.invalidate()
        flightTimer = nil
        eraseMarks()
        model.bubbleShown = false
        model.bubble = ""
        model.mode = .following
        model.pointerScale = 1
        model.pointerRotation = -35
    }

    /// Fin de demande : la bulle s'éteint et la flèche rentre vers la souris. Le dessin reste (comme HeyClicky)
    /// jusqu'au bouton Effacer, Échap ou un changement d'écran (InkBoard).
    func hide() {
        generation += 1
        bubbleToken += 1
        queue.removeAll()
        drawing = false
        withAnimation(ZoStyle.fade) { model.phase = .hidden }
        withAnimation(.easeOut(duration: 0.5)) { model.bubbleShown = false }
        flyHome()
    }

    /// [CLEAR] dit par le modèle.
    func clearDrawing() { eraseMarks() }

    // MARK: Bulle

    /// La bulle à côté de la flèche pop, puis la phrase s'écrit lettre par lettre (30 à 60 ms).
    func say(_ sentence: String) {
        bubbleToken += 1
        let token = bubbleToken
        model.bubble = ""
        withAnimation(ZoStyle.pop) { model.bubbleShown = true }
        stream(Array(sentence), index: 0, token: token)
    }

    private func stream(_ characters: [Character], index: Int, token: Int) {
        guard token == bubbleToken, index < characters.count else { return }
        model.bubble.append(characters[index])
        DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 0.03...0.06)) { [weak self] in
            self?.stream(characters, index: index + 1, token: token)
        }
    }

    // MARK: Dessin

    /// Lance des marques réparties sur `duration` secondes (durée estimée de la phrase dite).
    func play(_ marks: [DrawMark], snapshots: [ScreenSnapshot], over duration: Double) {
        guard !marks.isEmpty else { return }
        let generationAtStart = generation
        let slot = duration / Double(marks.count)
        for (index, mark) in marks.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + slot * Double(index)) { [weak self] in
                guard let self, generationAtStart == self.generation else { return }
                self.queue.append((mark, snapshots))
                self.runQueue()
            }
        }
    }

    /// Une marque à la fois : la flèche vole jusqu'à elle, puis le trait se dessine.
    private func runQueue() {
        guard !drawing, !queue.isEmpty else { return }
        let (mark, snapshots) = queue.removeFirst()
        drawing = true
        let generationAtStart = generation
        let next = { [weak self] in
            guard let self, generationAtStart == self.generation else { return }
            self.drawing = false
            self.runQueue()
        }
        switch mark {
        case .cardBeat: // la carte gère ses traits elle-même (Companion l'appelle avant)
            next()
        case .clear:
            let count = eraseMarks()
            let wait = count > 0 ? InkBoard.eraseDuration + InkBoard.stagger(count) * Double(count - 1) : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: next)
        case .draw(let annotation):
            guard let item = Self.item(for: annotation, snapshots: snapshots) else {
                Log.write("dessin ignoré : écran \(annotation.screen) inconnu")
                next()
                return
            }
            Log.write("dessin \(annotation.kind.rawValue)\(annotation.values.map { Int($0) }) écran \(annotation.screen) → bureau(\(Int(item.anchor.x)),\(Int(item.anchor.y))) « \(annotation.label) »")
            model.mode = .flying
            fly(to: item.anchor) { [weak self] in
                guard let self, generationAtStart == self.generation else { return }
                self.model.mode = .pointing
                self.model.pointerRotation = -35
                self.draw(item, then: next)
            }
        }
    }

    private func draw(_ item: MarkItem, then next: @escaping () -> Void) {
        model.marks.append(item)
        let id = item.id
        // Au tour suivant, pour que SwiftUI affiche d'abord le trait vide puis l'anime.
        DispatchQueue.main.async { [weak self] in
            let animation = item.style == .highlight ? Animation.easeOut(duration: 0.35) : ZoStyle.stroke(item.duration)
            withAnimation(animation) { self?.update(id) { $0.progress = 1 } }
        }
        let popsAlone = item.style == .pill || item.style == .badge
        let labelDelay = popsAlone ? 0.0 : item.duration * 0.8
        if popsAlone || !item.label.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + labelDelay) { [weak self] in
                withAnimation(ZoStyle.pop) { self?.update(id) { $0.labelShown = true } }
                Self.popSound?.play()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(item.duration, labelDelay + 0.25), execute: next)
    }

    /// Chaque trait se retrace à l'envers en 0,4 s, du dernier au premier (cadence d'InkBoard). Renvoie le nombre de marques.
    @discardableResult func eraseMarks() -> Int {
        let items = model.marks.filter { !erasing.contains($0.id) }
        guard !items.isEmpty else { return 0 }
        let stagger = InkBoard.stagger(items.count)
        let curve = InkBoard.eraseCurve
        for (offset, item) in items.reversed().enumerated() {
            erasing.insert(item.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(offset) * stagger) { [weak self] in
                withAnimation(.timingCurve(curve.0, curve.1, curve.2, curve.3, duration: InkBoard.eraseDuration)) {
                    self?.update(item.id) { $0.progress = 0; $0.labelShown = false }
                }
            }
        }
        let total = Double(items.count - 1) * stagger + InkBoard.eraseDuration
        let identifiers = Set(items.map(\.id))
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.05) { [weak self] in
            self?.model.marks.removeAll { identifiers.contains($0.id) }
            self?.erasing.subtract(identifiers)
        }
        return items.count
    }
    /// Marques en train de s'effacer (pour ne pas les effacer deux fois).
    private var erasing = Set<UUID>()
    /// Des marques restent à l'écran sans être déjà en train de s'effacer (sinon la pilule Effacer revient le temps de l'animation).
    var hasLiveMarks: Bool { model.marks.contains { !erasing.contains($0.id) } }

    private func update(_ id: UUID, _ change: (inout MarkItem) -> Void) {
        guard let index = model.marks.firstIndex(where: { $0.id == id }) else { return }
        change(&model.marks[index])
    }

    private static let popSound: NSSound? = {
        let sound = NSSound(named: "Pop")
        sound?.volume = 0.35
        return sound
    }()

    // MARK: Curseur (logique farzaa/clicky, MIT)

    private var mouseLocal: CGPoint { Desktop.mouse }

    private var followPoint: CGPoint { CGPoint(x: mouseLocal.x + 35, y: mouseLocal.y + 25) }

    private func tick() {
        model.idleHidden = AppSettings.hideIdleCursor && model.phase == .hidden && model.mode == .following && model.marks.isEmpty
        switch model.mode {
        case .following:
            model.pointer = followPoint
        case .returning:
            // Pendant le retour seulement, un vrai mouvement de souris (> 100 points) le fait rejoindre la souris tout de suite.
            if hypot(mouseLocal.x - returnStartMouse.x, mouseLocal.y - returnStartMouse.y) > 100 {
                flightTimer?.invalidate()
                flightTimer = nil
                model.pointerScale = 1
                model.pointerRotation = -35
                model.mode = .following
            }
        case .flying, .pointing:
            break
        }
    }

    private func flyHome() {
        guard model.mode != .following else { return }
        returnStartMouse = mouseLocal
        model.mode = .returning
        fly(to: followPoint) { [weak self] in
            guard let self, self.model.mode == .returning else { return }
            self.model.pointerRotation = -35
            self.model.mode = .following
        }
    }

    /// Durée du vol selon la distance : 0,6 s pour un saut court, jusqu'à 1,4 s pour traverser l'écran.
    static func flightDuration(distance: CGFloat) -> Double { min(max(Double(distance) / 800, 0.6), 1.4) }

    /// Vol image par image sur une Bézier quadratique en arc, adouci (smoothstep), pointe dans le sens du vol,
    /// et la flèche grossit jusqu'à 1,3 fois au milieu.
    private func fly(to destination: CGPoint, completion: @escaping () -> Void) {
        flightTimer?.invalidate()
        let start = model.pointer
        // La flèche reste dans l'écran de sa destination, à 20 points du bord.
        let areas = NSScreen.screens.map(Desktop.rect(of:))
        let area = (areas.first { $0.contains(destination) } ?? areas.first ?? .zero).insetBy(dx: 20, dy: 20)
        let end = CGPoint(x: min(max(destination.x, area.minX), area.maxX), y: min(max(destination.y, area.minY), area.maxY))
        let distance = hypot(end.x - start.x, end.y - start.y)
        let frames = max(1, Int(Self.flightDuration(distance: distance) * 60))
        let control = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 - min(distance * 0.2, 80))
        var frame = 0
        flightTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            frame += 1
            guard frame <= frames else {
                timer.invalidate()
                self.flightTimer = nil
                self.model.pointer = end
                self.model.pointerScale = 1
                completion()
                return
            }
            let linear = Double(frame) / Double(frames)
            let t = linear * linear * (3 - 2 * linear)
            let u = 1 - t
            self.model.pointer = CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                                         y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
            let tangentX = 2 * u * (control.x - start.x) + 2 * t * (end.x - control.x)
            let tangentY = 2 * u * (control.y - start.y) + 2 * t * (end.y - control.y)
            self.model.pointerRotation = atan2(tangentY, tangentX) * 180 / .pi + 90
            self.model.pointerScale = 1 + sin(linear * .pi) * 0.3
        }
    }

    // MARK: Géométrie d'une marque

    /// Convertit une balise (pixels de la capture de son écran) en marque sur le bureau. Nil si l'écran est inconnu.
    static func item(for annotation: Annotation, snapshots: [ScreenSnapshot]) -> MarkItem? {
        guard let snapshot = snapshots.first(where: { $0.number == annotation.screen }),
              let item = localItem(for: annotation, snapshot: snapshot) else { return nil }
        let origin = Desktop.rect(of: snapshot.screen).origin
        return item.moved(by: origin)
    }

    /// La même marque en points de son écran (origine en haut à gauche de cet écran).
    private static func localItem(for annotation: Annotation, snapshot: ScreenSnapshot) -> MarkItem? {
        let frame = snapshot.screen.frame
        let scaleX = frame.width / CGFloat(snapshot.pixelWidth)
        let scaleY = frame.height / CGFloat(snapshot.pixelHeight)
        let v = annotation.values.map { CGFloat($0) }
        func point(_ x: Int, _ y: Int) -> CGPoint { CGPoint(x: v[x] * scaleX, y: v[y] * scaleY) }
        func rect(centerX: Int) -> CGRect {
            let center = point(centerX, centerX + 1)
            let width = v[centerX + 2] * scaleX, height = v[centerX + 3] * scaleY
            return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
        }
        var random = SeededRandom(seed: Int(v.reduce(0, +) * 7) &+ annotation.kind.rawValue.count)
        let label = annotation.label

        func stroked(_ strokes: [Sketch.Stroke], labelAt: CGPoint, anchor: CGPoint, extra: Double = 0) -> MarkItem {
            MarkItem(style: .stroke, strokes: strokes, rect: .zero, label: label, labelPosition: labelAt, anchor: anchor,
                     duration: Sketch.drawDuration(length: Sketch.length(strokes), screenWidth: frame.width) + extra)
        }

        switch annotation.kind {
        case .point:
            let center = point(0, 1)
            let radius = min(max(v.count > 2 ? v[2] : 36, 14), 220) * scaleX + 7
            let circle = Sketch.circle(center: center, rx: radius, ry: radius, random: &random)
            return stroked([circle], labelAt: CGPoint(x: center.x, y: center.y - radius - 18),
                           anchor: CGPoint(x: center.x + radius * 0.72 + 8, y: center.y + radius * 0.72 + 12))
        case .box:
            let zone = rect(centerX: 0).insetBy(dx: -7, dy: -7)
            return stroked([Sketch.box(zone, random: &random)], labelAt: CGPoint(x: zone.midX, y: zone.minY - 18),
                           anchor: CGPoint(x: zone.maxX + 8, y: zone.maxY + 12))
        case .arrow:
            let from = point(0, 1), to = point(2, 3)
            return stroked(Sketch.arrow(from: from, to: to, random: &random), labelAt: CGPoint(x: from.x, y: from.y - 18),
                           anchor: CGPoint(x: from.x + 8, y: from.y + 12), extra: 0.16)
        case .underline:
            let from = point(0, 1), to = CGPoint(x: v[2] * scaleX, y: from.y)
            return stroked([Sketch.bowedLine(from: from, to: to, random: &random)], labelAt: CGPoint(x: (from.x + to.x) / 2, y: from.y + 18),
                           anchor: CGPoint(x: to.x + 8, y: to.y + 12))
        case .highlight:
            let zone = rect(centerX: 0)
            return MarkItem(style: .highlight, strokes: [], rect: zone, label: label, labelPosition: CGPoint(x: zone.midX, y: zone.minY - 18),
                            anchor: CGPoint(x: zone.maxX + 8, y: zone.maxY + 12), duration: 0.35)
        case .label:
            let at = point(0, 1)
            guard !label.isEmpty else { return nil }
            return MarkItem(style: .pill, strokes: [], rect: .zero, label: label, labelPosition: at,
                            anchor: CGPoint(x: at.x + 40, y: at.y + 16), duration: 0.25)
        case .number:
            let at = point(0, 1)
            return MarkItem(style: .badge, strokes: [], rect: CGRect(x: at.x - 13, y: at.y - 13, width: 26, height: 26),
                            label: label.isEmpty ? "1" : label, labelPosition: at, anchor: CGPoint(x: at.x + 18, y: at.y + 20), duration: 0.25)
        case .check:
            let at = point(0, 1)
            return stroked([Sketch.check(at: at, size: 24)], labelAt: CGPoint(x: at.x, y: at.y - 26), anchor: CGPoint(x: at.x + 20, y: at.y + 22))
        case .cross:
            let at = point(0, 1)
            return stroked(Sketch.cross(at: at, size: 22, random: &random), labelAt: CGPoint(x: at.x, y: at.y - 26),
                           anchor: CGPoint(x: at.x + 20, y: at.y + 22))
        }
    }
}

// MARK: - Vues

/// Vue d'un écran : `area` = place de cet écran sur le bureau. Ce qui tombe ailleurs est hors cadre.
struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    let area: CGRect

    private var pointer: CGPoint { CGPoint(x: model.pointer.x - area.minX, y: model.pointer.y - area.minY) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(model.marks) { MarkView(item: $0).offset(x: -area.minX, y: -area.minY) }
            bubble
            PointerView(model: model)
                .position(pointer)
                .animation(model.mode == .following ? ZoStyle.follow : nil, value: model.pointer)
        }
        .frame(width: area.width, height: area.height, alignment: .topLeading)
        .clipped()
    }

    private var bubbleText: String {
        switch model.phase {
        case .listening: return model.transcript
        case .thinking: return model.caption
        case .speaking, .hidden: return model.bubble
        }
    }

    @ViewBuilder private var bubble: some View {
        let text = bubbleText
        let shown = !text.isEmpty && (model.phase == .listening || model.phase == .thinking || model.bubbleShown)
        let width: CGFloat = 300
        let pointer = self.pointer
        let flip = pointer.x + 14 + width > area.width - 12
        Text(text)
            .font(.system(size: 14, weight: .medium, design: .rounded))
            .foregroundColor(model.phase == .thinking ? ZoStyle.pillText.opacity(0.7) : ZoStyle.pillText)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(ZoStyle.pillBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(ZoStyle.ink.opacity(0.35)))
            .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
            .frame(width: width, alignment: flip ? .trailing : .leading)
            .scaleEffect(shown ? 1 : 0.5, anchor: flip ? .topTrailing : .topLeading)
            .opacity(shown ? 1 : 0)
            .animation(ZoStyle.pop, value: shown)
            .offset(x: flip ? pointer.x - 14 - width : pointer.x + 14,
                    y: min(pointer.y + 14, area.height - 140))
            .animation(model.mode == .following ? ZoStyle.follow : nil, value: model.pointer)
    }
}

/// Une marque : trait main levée qui se dessine, surligneur qui balaie, pastille ou badge qui pop.
struct MarkView: View {
    let item: MarkItem

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch item.style {
            case .stroke:
                let style = StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)
                item.path.trim(from: 0, to: item.progress)
                    .stroke(Color.black.opacity(0.28), style: StrokeStyle(lineWidth: 6.5, lineCap: .round, lineJoin: .round))
                item.path.trim(from: 0, to: item.progress)
                    .stroke(ZoStyle.ink, style: style)
                    .shadow(color: ZoStyle.ink.opacity(0.65), radius: 6)
            case .highlight:
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(ZoStyle.highlighter)
                    .frame(width: item.rect.width * item.progress, height: item.rect.height)
                    .offset(x: item.rect.minX, y: item.rect.minY)
            case .badge:
                Text(item.label)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(ZoStyle.inkText)
                    .frame(width: item.rect.width, height: item.rect.height)
                    .background(Circle().fill(ZoStyle.ink).shadow(color: ZoStyle.ink.opacity(0.6), radius: 6))
                    .scaleEffect(item.labelShown ? 1 : 0.5)
                    .opacity(item.labelShown ? 1 : 0)
                    .position(item.labelPosition)
            case .pill:
                EmptyView()
            }
            if !item.label.isEmpty && item.style != .badge {
                Text(item.label)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(ZoStyle.inkText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(ZoStyle.ink))
                    .fixedSize()
                    .scaleEffect(item.labelShown ? 1 : 0.5)
                    .opacity(item.labelShown ? 1 : 0)
                    .position(item.labelPosition)
            }
        }
    }
}

/// Triangle, barres de voix et spinner restent tous dans l'arbre et passent de l'un à l'autre en fondu,
/// pour que la flèche ne « saute » jamais.
struct PointerView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        let triangleShown = model.phase == .hidden || model.phase == .speaking
        ZStack {
            CursorArrow()
                .frame(width: 24, height: 24)
                .rotationEffect(.degrees(model.pointerRotation + 35))
                .shadow(color: ZoStyle.ink, radius: 8 + (model.pointerScale - 1) * 20)
                .scaleEffect(model.pointerScale)
                .opacity(triangleShown ? 1 : 0)
                .animation(model.mode == .flying || model.mode == .returning ? nil : .easeInOut(duration: 0.3), value: model.pointerRotation)
            CursorVoiceBars(level: model.audioLevel, active: model.phase == .listening)
                .opacity(model.phase == .listening ? 1 : 0)
            CursorSpinner()
                .opacity(model.phase == .thinking ? 1 : 0)
        }
        .animation(.easeIn(duration: 0.2), value: model.phase)
        .frame(width: 60, height: 60)
        .opacity(model.idleHidden ? 0 : 1)
        .animation(.easeInOut(duration: 0.3), value: model.idleHidden)
    }
}

/// Flèche pleine dans la couleur de Zo, contour blanc (tracé de la flèche de recent.design, canevas 28 pt, pointe en 5, 4).
struct CursorArrow: View {
    var body: some View {
        ZStack {
            CursorArrowShape().fill(ZoStyle.ink)
            CursorArrowShape().stroke(Color.white, style: StrokeStyle(lineWidth: 2.05556 * 24 / 28, lineJoin: .round))
        }
    }
}

struct CursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 28
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        var path = Path()
        path.move(to: p(5.08814, 5.36283))
        path.addLine(to: p(10.4791, 20.7254))
        path.addCurve(to: p(12.3417, 20.7884), control1: p(10.781, 21.5857), control2: p(11.9824, 21.6263))
        path.addLine(to: p(15.0192, 14.5442))
        path.addCurve(to: p(15.5442, 14.0192), control1: p(15.1203, 14.3083), control2: p(15.3083, 14.1203))
        path.addLine(to: p(21.7884, 11.3417))
        path.addCurve(to: p(21.7254, 9.47907), control1: p(22.6263, 10.9824), control2: p(22.5857, 9.78096))
        path.addLine(to: p(6.36285, 4.08812))
        path.addCurve(to: p(5.08814, 5.36283), control1: p(5.57154, 3.81044), control2: p(4.81046, 4.57152))
        path.closeSubpath()
        return path
    }
}

/// Cinq barres qui suivent la voix, avec une petite respiration au repos.
struct CursorVoiceBars: View {
    let level: CGFloat
    let active: Bool
    private let profile: [CGFloat] = [0.4, 0.7, 1.0, 0.7, 0.4]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 36.0, paused: !active)) { context in
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(ZoStyle.ink)
                        .frame(width: 2, height: height(index, date: context.date))
                }
            }
            .shadow(color: ZoStyle.ink.opacity(0.6), radius: 6)
            .animation(.linear(duration: 0.08), value: level)
        }
    }

    private func height(_ index: Int, date: Date) -> CGFloat {
        let phase = CGFloat(date.timeIntervalSinceReferenceDate * 3.6) + CGFloat(index) * 0.35
        let eased = pow(min(max(level - 0.008, 0) * 2.85, 1), 0.76)
        return 3 + eased * 10 * profile[index] + (sin(phase) + 1) / 2 * 1.5
    }
}

struct CursorSpinner: View {
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0.15, to: 0.85)
            .stroke(AngularGradient(colors: [ZoStyle.ink.opacity(0), ZoStyle.ink], center: .center),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .frame(width: 14, height: 14)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .shadow(color: ZoStyle.ink.opacity(0.6), radius: 6)
            .onAppear { withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { spinning = true } }
    }
}
