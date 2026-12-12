import AppKit
import Combine
import SwiftUI

/// Le panneau d'encoche : maison de Hey Zo, en haut au centre de l'écran principal.
/// Replié = silhouette de l'encoche (ailes vivantes quand Zo travaille), survol = anneau qui se remplit
/// puis aperçu, clic = panneau complet (accueil, dernière réponse, réglages et journal).
/// consent : carte d'accord de prise de main ; drive : bandeau pendant que Zo conduit.
enum NotchMode { case collapsed, peek, expanded, consent, drive, surface }
enum NotchTab { case home, chat, settings, log, viewer }
enum NotchInput { case voice, text }

struct NotchActions {
    var ask: (String) -> Void
    var stop: () -> Void
    var forget: () -> Void
    var openSettings: (SettingsSection) -> Void
    var openLog: () -> Void
    var brainChanged: () -> Void
    var quit: () -> Void
    var pressBegan: () -> Void
    var pressEnded: () -> Void
    /// Échap d'abord à Zo (envoi de zone, coupure, dessin) ; vrai s'il a réagi, sinon l'encoche se replie.
    var escape: () -> Bool = { false }
}

final class NotchModel: ObservableObject {
    @Published var mode: NotchMode = .collapsed
    @Published var hasNotch = false
    @Published var notchWidth: CGFloat = 190
    @Published var barHeight: CGFloat = 24
    @Published var draft = ""
    /// Vrai pendant que l'anneau de survol se remplit, avant l'aperçu.
    @Published var dwelling = false
    @Published var tab: NotchTab = .home
    /// Section de réglages ouverte (nil = la liste).
    @Published var settingsDetail: SettingsSection?
    /// Fichier montré par l'onglet visionneuse.
    @Published var viewing: URL?
    @Published var input: NotchInput = .voice
}

/// Panneau qui peut prendre le clavier (pour le champ de question) sans activer l'app.
final class NotchWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Vue d'hébergement qui accepte le premier clic sans activer l'app.
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct NotchVeil: View {
    @ObservedObject var model: NotchModel
    var body: some View {
        LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.4),
                               .init(color: .black.opacity(0.75), location: 0.6), .init(color: .black.opacity(0.3), location: 0.82),
                               .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .opacity(model.mode == .expanded ? 1 : model.mode == .peek ? 0.85 : 0)
            .animation(.easeInOut(duration: 0.5), value: model.mode)
            .allowsHitTesting(false)
    }
}

final class NotchController {
    /// Temps de remplissage de l'anneau avant l'aperçu : traverser le haut de l'écran n'ouvre rien.
    static let dwellSeconds = 0.4

    let model = NotchModel()
    private let overlayModel: OverlayModel
    private let actions: NotchActions
    private var window: NotchWindow?
    private var veil: NSPanel?
    private var hoverTimer: Timer?
    private var pointerInside = false
    private var collapseWork: DispatchWorkItem?
    private var peekWork: DispatchWorkItem?
    private var cancellables: Set<AnyCancellable> = []
    private var outsideClickMonitor: Any?
    private var escapeMonitor: Any?

    init(overlayModel: OverlayModel, actions: NotchActions) {
        self.overlayModel = overlayModel
        self.actions = actions
    }

    func install() {
        let window = NotchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isMovable = false
        let takeover = MainActor.assumeIsolated { Takeover.shared.model }
        let root = NotchRootView(model: model, overlay: overlayModel, state: AppState.shared,
                                 connectors: ConnectorRegistry.shared, takeover: takeover, actions: wrappedActions())
        window.contentView = ClickThroughHostingView(rootView: root)
        self.window = window
        installVeil()

        measureScreen()
        layout(animated: false)
        window.orderFrontRegardless()
        // On lit la position de la souris plutôt que des zones de suivi : l'overlay plein écran, au-dessus,
        // privait l'encoche de ses événements d'entrée, et la souris collée au bord haut n'en envoie pas.
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 1 / 15, repeats: true) { [weak self] _ in self?.pollPointer() }

        // Les ailes s'ouvrent quand Zo travaille : on suit la phase de l'overlay.
        overlayModel.$phase.removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.layout(animated: true) }.store(in: &cancellables)
        // Carte d'accord et bandeau de conduite : l'encoche les montre d'elle-même, sans voler le clavier de l'app conduite.
        takeover.$phase.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .consent: self.setMode(.consent)
            case .driving, .ended: self.setMode(.drive)
            case .none: if self.model.mode == .consent || self.model.mode == .drive { self.setMode(.collapsed) }
            }
        }.store(in: &cancellables)
        // Surfaces (réunion, mot appris, dictée) : seulement quand l'encoche est au repos, jamais par-dessus une carte ou le panneau.
        Surfaces.shared.$current.receive(on: RunLoop.main).sink { [weak self] surface in
            guard let self else { return }
            if surface != nil, self.model.mode == .collapsed { self.setMode(.surface) }
            else if surface == nil, self.model.mode == .surface { self.setMode(.collapsed) }
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .heyZoExpandNotch)
            .sink { [weak self] _ in self?.setMode(.expanded) }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.measureScreen(); self?.layout(animated: false); self?.placeVeil() }.store(in: &cancellables)
        Log.write("encoche installée (encoche matérielle : \(model.hasNotch), largeur \(Int(model.notchWidth)))")
    }

    /// Voile : un dégradé noir sur toute la largeur du haut de l'écran, sous le panneau, qui dépasse la bande noire quand il s'ouvre.
    private func installVeil() {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: NotchVeil(model: model))
        veil = panel
        placeVeil()
        panel.orderFrontRegardless()
    }

    private func placeVeil() {
        guard let screen, let veil else { return }
        let height: CGFloat = 380
        veil.setFrame(NSRect(x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width, height: height), display: true)
    }

    func setMode(_ mode: NotchMode) {
        guard model.mode != mode else { return }
        Log.write("encoche : \(mode)")
        model.mode = mode
        model.dwelling = false
        layout(animated: true)
        if mode == .expanded {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
            installDismissMonitors()
        } else {
            removeDismissMonitors()
        }
        if mode == .collapsed {
            window?.resignKey()
            model.tab = .home
            model.draft = model.draft.trimmingCharacters(in: .whitespaces).isEmpty ? "" : model.draft
        }
    }

    /// Le panneau complet se ferme au clic ailleurs ou sur Échap, pas en quittant la zone (on y règle des choses).
    private func installDismissMonitors() {
        removeDismissMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.setMode(.collapsed)
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            if event.isARepeat || self?.actions.escape() == true { return nil }
            self?.setMode(.collapsed)
            return nil
        }
    }

    private func removeDismissMonitors() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        outsideClickMonitor = nil
        escapeMonitor = nil
    }

    // MARK: Survol

    private func pollPointer() {
        guard let window else { return }
        let inside = window.frame.insetBy(dx: 0, dy: -3).contains(NSEvent.mouseLocation)
        guard inside != pointerInside else { return }
        pointerInside = inside
        hoverChanged(inside)
    }

    private func hoverChanged(_ inside: Bool) {
        if inside {
            collapseWork?.cancel()
            guard model.mode == .collapsed, !model.dwelling else { return }
            model.dwelling = true
            layout(animated: true)
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.model.mode == .collapsed else { return } // une carte d'accord a pu s'ouvrir entre-temps
                self.setMode(.peek)
            }
            peekWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.dwellSeconds, execute: work)
        } else {
            peekWork?.cancel()
            if model.dwelling {
                model.dwelling = false
                layout(animated: true)
            }
            guard model.mode == .peek else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.model.mode == .peek else { return }
                self.setMode(.collapsed)
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    // MARK: Taille et position

    private var screen: NSScreen? { NSScreen.screens.first }

    private func measureScreen() {
        guard let screen else { return }
        let topInset = screen.safeAreaInsets.top
        model.hasNotch = topInset > 0
        if model.hasNotch, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            model.notchWidth = screen.frame.width - left.width - right.width
            model.barHeight = topInset
        } else {
            model.notchWidth = 180
            model.barHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
        }
    }

    static func size(for mode: NotchMode, model: NotchModel, active: Bool) -> CGSize {
        switch mode {
        case .collapsed: return CGSize(width: model.notchWidth + (active || model.dwelling ? 132 : 0), height: model.barHeight)
        case .peek: return CGSize(width: max(model.notchWidth + 190, 400), height: model.barHeight + 96)
        case .expanded: return CGSize(width: max(model.notchWidth + 300, 480), height: model.barHeight + 430)
        case .consent: return CGSize(width: max(model.notchWidth + 190, 420), height: model.barHeight + 132)
        case .drive: return CGSize(width: max(model.notchWidth + 190, 400), height: model.barHeight + 40)
        case .surface: return CGSize(width: max(model.notchWidth + 230, 440), height: model.barHeight + 58)
        }
    }

    private func layout(animated: Bool) {
        guard let window, let screen else { return }
        let active = overlayModel.phase != .hidden
        let target = Self.size(for: model.mode, model: model, active: active)
        let frame = NSRect(x: screen.frame.midX - target.width / 2, y: screen.frame.maxY - target.height,
                           width: target.width, height: target.height)
        let growing = target.width >= window.frame.width && target.height >= window.frame.height
        // On agrandit la fenêtre tout de suite (la forme s'anime dedans), on la réduit après l'animation.
        if growing || !animated {
            window.setFrame(frame, display: true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, Self.size(for: self.model.mode, model: self.model, active: self.overlayModel.phase != .hidden) == target else { return }
                window.setFrame(frame, display: true)
            }
        }
    }

    private func wrappedActions() -> NotchActions {
        NotchActions(
            ask: { [weak self] question in
                self?.model.draft = ""
                // Dans le chat le panneau reste ouvert : la réponse arrive en bulle.
                if self?.model.tab != .chat { self?.setMode(.collapsed) }
                // Laisse le panneau se replier avant la capture (il est de toute façon exclu de la capture).
                let fromChat = self?.model.tab == .chat
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { AppState.shared.askedFromChat = fromChat; self?.actions.ask(question) }
            },
            stop: actions.stop,
            forget: actions.forget,
            openSettings: { [weak self] section in self?.setMode(.collapsed); self?.actions.openSettings(section) },
            openLog: actions.openLog,
            brainChanged: actions.brainChanged,
            quit: actions.quit, pressBegan: actions.pressBegan, pressEnded: actions.pressEnded, escape: actions.escape)
    }
}

// MARK: - Forme et mouvement

private let notchSpring = Animation.spring(response: 0.4, dampingFraction: 0.82)

/// Silhouette d'encoche : petites oreilles concaves en haut (elle se fond dans la barre des menus),
/// coins arrondis en bas. Les deux rayons s'animent, ce qui fait « sortir » le panneau de l'encoche.
struct NotchShape: Shape {
    var top: CGFloat
    var bottom: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(top, bottom) }
        set { top = newValue.first; bottom = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let t = min(top, rect.width / 4, rect.height / 2)
        let b = max(min(bottom, (rect.height - t) / 2, (rect.width - 2 * t) / 2), 0)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + t, y: rect.minY + t), control: CGPoint(x: rect.minX + t, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.minX + t, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: b)
        path.addArc(tangent1End: CGPoint(x: rect.maxX - t, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX - t, y: rect.minY), radius: b)
        path.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY + t))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.maxX - t, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

private extension View {
    /// Entrée en cascade : chaque bloc monte et apparaît 40 ms après le précédent.
    func rise(_ index: Int, _ shown: Bool) -> some View {
        opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 6)
            .animation(.easeOut(duration: 0.28).delay(0.08 + Double(index) * 0.04), value: shown)
    }
}

private let notchContentTransition = AnyTransition.asymmetric(
    insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.1)),
    removal: .opacity.animation(.easeIn(duration: 0.08)))
private let tabTransition = AnyTransition.opacity.combined(with: .offset(x: 14))

// MARK: - Racine

struct NotchRootView: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var overlay: OverlayModel
    @ObservedObject var state: AppState
    @ObservedObject var connectors: ConnectorRegistry
    @ObservedObject var takeover: TakeoverModel
    let actions: NotchActions
    @ObservedObject private var surfaces = Surfaces.shared

    private var active: Bool { overlay.phase != .hidden }

    var body: some View {
        let size = NotchController.size(for: model.mode, model: model, active: active)
        let open = model.mode != .collapsed
        let shape = NotchShape(top: open ? 14 : 6, bottom: open ? 24 : 10)
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if model.mode == .expanded { CornerGlows(active: active).transition(.opacity) }
                content
                    .padding(.horizontal, open ? 14 : 6)
                    .frame(width: size.width, height: size.height, alignment: .top)
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .background(shape.fill(Color.black).shadow(color: .black.opacity(open ? 0.4 : 0), radius: 16, y: 6))
            .contentShape(Rectangle())
            .onTapGesture { if model.mode == .peek { tapPeek() } }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(notchSpring, value: model.mode)
        .animation(notchSpring, value: active)
        .animation(notchSpring, value: model.dwelling)
        .preferredColorScheme(.dark)
    }

    private func tapPeek() {
        // Le contrôleur écoute le mode : passer par une notification évite une référence circulaire.
        NotificationCenter.default.post(name: .heyZoExpandNotch, object: nil)
    }

    @ViewBuilder private var content: some View {
        switch model.mode {
        case .collapsed: CollapsedPill(model: model, overlay: overlay)
        case .peek: PeekView(model: model, overlay: overlay, state: state).transition(notchContentTransition)
        case .expanded:
            ExpandedPanel(model: model, overlay: overlay, state: state, connectors: connectors, actions: actions)
                .transition(notchContentTransition)
        case .consent: TakeoverConsentView(takeover: takeover, barHeight: model.barHeight).transition(notchContentTransition)
        case .drive: TakeoverBannerView(takeover: takeover, barHeight: model.barHeight).transition(notchContentTransition)
        case .surface:
            if let surface = surfaces.current { SurfaceView(surface: surface, barHeight: model.barHeight).transition(notchContentTransition) }
        }
    }
}

extension Notification.Name {
    static let heyZoExpandNotch = Notification.Name("heyZoExpandNotch")
}

// MARK: - Replié

/// Invisible dans une encoche matérielle au repos ; ailes vivantes quand Zo travaille ou qu'on survole.
struct CollapsedPill: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var overlay: OverlayModel

    var body: some View {
        let active = overlay.phase != .hidden
        HStack(spacing: 0) {
            if active {
                StateDot(phase: overlay.phase, level: overlay.audioLevel, error: overlay.isError)
                    .frame(width: 60).transition(.opacity)
            } else if model.dwelling {
                Color.clear.frame(width: 60)
            }
            Spacer(minLength: model.notchWidth)
            if active {
                PhaseGlyph(phase: overlay.phase, level: overlay.audioLevel).frame(width: 60).transition(.opacity)
            } else if model.dwelling {
                DwellRing().frame(width: 60).transition(.opacity)
            } else if !model.hasNotch {
                // Sans encoche matérielle, un petit repère pour savoir où survoler.
                Capsule().fill(ZoStyle.ink.opacity(0.85)).frame(width: 18, height: 4)
                    .frame(maxWidth: .infinity)
                    .offset(x: -model.notchWidth / 2)
            }
        }
        .frame(height: model.barHeight)
    }
}

/// État de Zo : le petit nuage du site (il bouge quand Zo écoute, réfléchit ou parle ; yeux orange en cas d'erreur).
struct StateDot: View {
    let phase: OverlayPhase
    let level: CGFloat
    var error = false

    var body: some View {
        ZoCloud(size: 28, lively: phase != .hidden, eyes: error ? .orange : nil)
    }
}

/// Anneau de survol : se remplit pendant le délai d'ouverture.
struct DwellRing: View {
    @State private var progress: CGFloat = 0

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.15), lineWidth: 2)
            Circle().trim(from: 0, to: progress)
                .stroke(ZoStyle.ink, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 12, height: 12)
        .onAppear { withAnimation(.linear(duration: NotchController.dwellSeconds)) { progress = 1 } }
    }
}

/// Glyphe d'état à droite : barres de voix (écoute, parole), points qui se rassemblent puis tournent (réflexion).
struct PhaseGlyph: View {
    let phase: OverlayPhase
    let level: CGFloat

    var body: some View {
        switch phase {
        case .listening: BreathingBars(level: level, speaking: false)
        case .thinking: ThinkingDots()
        case .speaking: BreathingBars(level: 0, speaking: true)
        case .hidden: EmptyView()
        }
    }
}

/// Cinq barres qui respirent doucement au repos et montent avec le niveau de voix.
struct BreathingBars: View {
    let level: CGFloat
    let speaking: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 36)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<5) { index in
                    let weight: CGFloat = [0.5, 0.8, 1, 0.8, 0.5][index]
                    let breath = CGFloat(0.5 + 0.5 * sin(t * 2 * .pi / 1.6 + Double(index) * 0.6))
                    // shortcut: la synthèse ne donne pas de niveau, on simule une voix ; brancher un tap audio si besoin.
                    let voice = speaking ? CGFloat(0.35 + 0.65 * abs(sin(t * 7 + Double(index) * 1.3))) : level
                    Capsule().fill(ZoStyle.ink).frame(width: 2.5, height: 3 + breath * 2 + voice * 12 * weight)
                }
            }
            .frame(height: 18)
        }
    }
}

/// Réflexion : trois points alignés se rassemblent en 0,45 s, puis tournent en rond (un tour en 0,9 s).
struct ThinkingDots: View {
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60)) { context in
            let t = context.date.timeIntervalSince(start)
            let linear = min(t / 0.45, 1)
            let gather = linear * linear * (3 - 2 * linear)
            let angle = max(t - 0.45, 0) * 2 * .pi / 0.9
            ZStack {
                ForEach(0..<3) { index in
                    let spread = CGFloat(index - 1) * 9
                    let a = angle + Double(index) * 2 * .pi / 3
                    let x = spread + (CGFloat(cos(a)) * 4.5 - spread) * gather
                    let y = CGFloat(sin(a)) * 4.5 * gather
                    Circle().fill(ZoStyle.ink).frame(width: 4, height: 4)
                        .offset(x: x, y: y)
                        .opacity(0.5 + 0.5 * gather)
                }
            }
            .frame(width: 26, height: 16)
        }
    }
}

/// Lueurs de la couleur de Zo dans les coins bas du panneau, qui dérivent lentement.
struct CornerGlows: View {
    let active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            GeometryReader { geometry in
                ZStack {
                    glow.position(x: 24 + 16 * sin(t / 3.1), y: geometry.size.height - 6 + 10 * cos(t / 2.7))
                    glow.position(x: geometry.size.width - 24 + 16 * cos(t / 3.4), y: geometry.size.height - 6 + 10 * sin(t / 2.9))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var glow: some View {
        Circle().fill(ZoStyle.ink.opacity(active ? 0.34 : 0.18)).frame(width: 160, height: 160).blur(radius: 55)
    }
}

// MARK: - Aperçu

private func statusLine(overlay: OverlayModel, state: AppState) -> String {
    switch overlay.phase {
    case .listening: return overlay.transcript.isEmpty ? "J'écoute…" : overlay.transcript
    case .thinking: return state.activity ?? "Je réfléchis…"
    case .speaking: return overlay.caption
    case .hidden:
        if !state.secretsLoaded { return "Je démarre…" }
        return "Maintiens ⌃⌥Espace et parle"
    }
}

/// Aperçu au survol : état, début de la dernière réponse, le nuage incrusté en bas à droite.
struct PeekView: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var overlay: OverlayModel
    @ObservedObject var state: AppState

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZoCloud(size: 120).offset(x: 6, y: 40).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.frame(height: model.barHeight - 4)
                HStack(spacing: 10) {
                    StateDot(phase: overlay.phase, level: overlay.audioLevel, error: overlay.isError)
                    Text(statusLine(overlay: overlay, state: state))
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.white).lineLimit(2)
                }
                Text(state.history.first?.answer ?? "Clique pour ouvrir : accueil, chat, réglages.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.55)).lineLimit(2)
            }
            .padding(.leading, 18).padding(.trailing, 130).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Connexion à Anthropic : affichée seulement quand quelque chose cloche (le modèle et le reste se règlent dans les réglages).
struct ConnectionBadge: View {
    @ObservedObject var state: AppState
    var body: some View {
        let (color, text): (Color, String) = {
            switch state.anthropic {
            case .connected: return (.green, state.brainName.contains("haiku") ? "Haiku" : "Sonnet")
            case .checking: return (.yellow, "Vérification")
            case .notConfigured: return (state.brainName.hasPrefix("Claude Code") ? .green : .orange,
                                         state.brainName.hasPrefix("Claude Code") ? "Claude Code" : "Pas de clé")
            case .needsWorkspace, .failed: return (.red, "Compte")
            }
        }()
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.7))
        }
    }
}

// MARK: - Panneau complet

private let bubbleGray = Color(white: 0.23)
private var bubbleRed: LinearGradient { LinearGradient(colors: [Color(red: 0.96, green: 0.3, blue: 0.3), ZoStyle.ink], startPoint: .top, endPoint: .bottom) }

/// Bulle de conversation : rouge à droite pour toi, grise à gauche pour Zo.
private struct ChatBubble: View {
    let text: String
    let mine: Bool
    var failed = false

    var body: some View {
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 56) }
            Text(text).font(.system(size: 13)).foregroundStyle(failed ? Color.orange : .white)
                .textSelection(.enabled)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(mine ? AnyShapeStyle(bubbleRed) : AnyShapeStyle(bubbleGray)))
                .shadow(color: mine ? ZoStyle.ink.opacity(0.3) : .clear, radius: 8)
            if !mine { Spacer(minLength: 56) }
        }
    }
}

struct ExpandedPanel: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var overlay: OverlayModel
    @ObservedObject var state: AppState
    @ObservedObject var connectors: ConnectorRegistry
    let actions: NotchActions
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar
            Group {
                switch model.tab {
                case .home: home.transition(tabTransition)
                case .chat: NotchChatTab(model: model, overlay: overlay, state: state, actions: actions).transition(tabTransition)
                case .settings: NotchSettingsTab(model: model, state: state, connectors: connectors, actions: actions).transition(tabTransition)
                case .log: NotchLogTab(model: model, actions: actions).transition(tabTransition)
                case .viewer:
                    if let url = model.viewing { NotchViewerTab(model: model, url: url).transition(tabTransition) }
                }
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .onAppear { shown = true }
    }

    /// Barre du haut, de part et d'autre de l'encoche : à gauche le nuage (accueil) et le chat dans une pastille, à droite les réglages.
    private var topBar: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                segment("Accueil", selected: model.tab == .home) { ZoCloud(size: 24) } action: { select(.home) }
                segment("Chat", selected: model.tab == .chat) {
                    Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 14, weight: .semibold))
                } action: { select(.chat) }
            }
            .padding(3).background(Capsule().fill(Color.white.opacity(0.08)))
            Spacer(minLength: model.notchWidth + 8)
            gearPill
        }
        .frame(height: model.barHeight)
    }

    /// Item du segment : 42 × 24, sélectionné = blanc 14 % + halo, survol 6 %, pressé 12 %.
    private func segment<Label: View>(_ help: String, selected: Bool, @ViewBuilder label: () -> Label,
                                      action: @escaping () -> Void) -> some View {
        let content = label()
        return ZoButton(action: action) { s in
            content
                .foregroundStyle(selected ? Color.white : .white.opacity(s.active ? 0.9 : 0.65))
                .frame(width: 42, height: 24)
                .background(Capsule().fill(Color.white.opacity(selected ? 0.14 : s.pressed ? 0.12 : s.hover ? 0.06 : 0))
                    .shadow(color: selected ? ZoStyle.ink.opacity(0.65) : .clear, radius: 8))
                .zoRing(s.focused, Capsule())
        }
        .help(help)
        .accessibilityLabel(help)
    }

    /// Pastille Réglages : 44 × 30, repos 8 %, survol 12 %, pressé 15 %, sélectionné 14 % + halo.
    private var gearPill: some View {
        let selected = model.tab == .settings || model.tab == .log
        return ZoButton(action: { select(model.tab == .settings ? .home : .settings) }) { s in
            Image(systemName: "gearshape.fill").font(.system(size: 14, weight: .semibold))
                .foregroundStyle(selected ? Color.white : .white.opacity(s.active ? 0.9 : 0.65))
                .frame(width: 44, height: 30)
                .background(Capsule().fill(Color.white.opacity(selected ? 0.14 : s.pressed ? 0.15 : s.hover ? 0.12 : 0.08))
                    .shadow(color: selected ? ZoStyle.ink.opacity(0.65) : .clear, radius: 8))
                .zoRing(s.focused, Capsule())
        }
        .help("Réglages")
        .accessibilityLabel("Réglages")
    }

    private func select(_ tab: NotchTab) {
        withAnimation(notchSpring) { model.tab = tab; model.settingsDetail = nil }
    }

    /// Accueil : « Salut Alex. » avec le nuage incrusté en haut à droite, aperçu de la dernière conversation, tâches.
    private var home: some View {
        ZStack(alignment: .topTrailing) {
            ZoCloud(size: 190).offset(x: 12, y: -26).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.greeting()).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                    Text(statusLine(overlay: overlay, state: state))
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.55)).lineLimit(2)
                        .frame(maxWidth: 240, alignment: .leading)
                }
                .rise(0, shown)
                Spacer(minLength: 56)
                conversationPreview.rise(2, shown)
                if !state.jobs.isEmpty { jobsList.rise(2, shown) }
                Spacer(minLength: 0)
                bottomLine.rise(3, shown)
            }
        }
    }

    /// Aperçu de la conversation : dernière question et dernière réponse, bouton pour ouvrir le chat.
    private var conversationPreview: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let record = state.history.first {
                HStack {
                    Text("DERNIÈRE CONVERSATION").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
                    Spacer()
                    Text(record.date.formatted(date: .omitted, time: .shortened)).font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
                }
                ChatBubble(text: record.question, mine: true)
                ChatBubble(text: record.answer, mine: false, failed: record.failed).lineLimit(3)
                HStack {
                    ZoChip(title: "Ouvrir la conversation", symbol: "bubble.left.and.bubble.right") { select(.chat) }
                    Spacer()
                    Text("\(state.history.count * 2) messages").font(.system(size: 10)).foregroundStyle(.white.opacity(0.35))
                }
            } else {
                Text("Rien pour l'instant. Maintiens ⌃⌥Espace et parle : je regarde l'écran sous ta souris, je réponds à voix haute et je dessine dessus.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    /// Tâches de fond : état, résultat en une ligne, fichier à ouvrir.
    private var jobsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tâches").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.45))
            ForEach(state.jobs.prefix(3)) { job in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: job.status == .done ? "checkmark.circle.fill" : job.status == .failed ? "exclamationmark.circle.fill"
                          : job.status == .waiting ? "questionmark.circle.fill" : "circle.dotted")
                        .font(.system(size: 13))
                        .foregroundStyle(job.status == .done ? ZoStyle.ink : job.status == .failed ? .orange : .white.opacity(0.6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.title ?? job.label).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                        Text(job.status == .running ? job.activity : job.status == .waiting ? (job.question ?? "") : (job.summary ?? job.status.rawValue))
                            .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if let file = job.artifacts.first {
                        ZoChip(title: "Ouvrir", symbol: "arrow.up.forward.square") {
                            guard file.hasPrefix("/") else { if let url = URL(string: file) { NSWorkspace.shared.open(url) }; return }
                            let url = URL(fileURLWithPath: file)
                            if Viewer.kind(url) == .none { NSWorkspace.shared.open(url); return }
                            withAnimation(notchSpring) { model.viewing = url; model.tab = .viewer }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
    }

    /// Ligne du bas : ce que fait Zo, bouton Arrêter, alerte de connexion seulement si besoin.
    private var bottomLine: some View {
        HStack(spacing: 8) {
            if let silence = overlay.silence {
                VStack(alignment: .leading, spacing: 2) {
                    Text(silence.message).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
                    if overlay.silenceAnswerCopied {
                        Text("Ma réponse est dans ton presse-papiers, ⌘V pour la coller.").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                    }
                }
                ZoChip(title: silence.fixTitle, symbol: silence == .muted ? "speaker.wave.2.fill" : "speaker.plus.fill") {
                    SystemOutput.restore(silence)
                    overlay.silence = nil
                }
            } else if state.isBusy || overlay.phase == .thinking {
                ZoCloud(size: 26, lively: true)
                Text(state.activity ?? "Je travaille…").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            } else if case .connected = state.anthropic {
            } else {
                ConnectionBadge(state: state)
            }
            Spacer()
            if state.isBusy || overlay.phase != .hidden { ZoChip(title: "Arrêter", symbol: "stop.fill", action: actions.stop) }
        }
        .frame(minHeight: 26)
    }

    static func greeting() -> String {
        let name = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        return name.isEmpty ? "Salut." : "Salut \(name)."
    }

    static func color(_ status: ConnectorStatus) -> Color {
        switch status {
        case .ready: return .green
        case .needsPermission: return .yellow
        case .denied: return .red
        case .off: return .white.opacity(0.25)
        }
    }

    static func statusText(_ status: ConnectorStatus) -> String {
        switch status {
        case .ready: return "Connecté"
        case .needsPermission: return "Permission à donner"
        case .denied: return "Refusé dans Réglages Système"
        case .off: return "Désactivé"
        }
    }
}

// MARK: - Chat dans l'encoche

/// La conversation en bulles, fond quadrillé, champ en bas avec micro (maintenir pour parler) et envoi.
struct NotchChatTab: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var overlay: OverlayModel
    @ObservedObject var state: AppState
    let actions: NotchActions
    @FocusState private var focused: Bool
    @State private var holding = false
    @State private var micHover = false

    private var thinking: Bool { state.isBusy || overlay.phase == .thinking }
    private var canSend: Bool { !model.draft.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        if state.history.isEmpty && !thinking {
                            Text("Pose ta question ci-dessous, ou maintiens le micro (ou ⌃⌥Espace) et parle.")
                                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5)).padding(.top, 40)
                        }
                        ForEach(Array(state.history.prefix(30).reversed())) { record in
                            ChatBubble(text: record.question, mine: true)
                            ChatBubble(text: record.answer, mine: false, failed: record.failed)
                            if let sources = record.sources, !sources.isEmpty {
                                Text("Sources : " + sources.joined(separator: ", ")).font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.45)).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 13)
                            }
                        }
                        if thinking { thinkingBubble }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.vertical, 8)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: state.history.count) { _, _ in withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: thinking) { _, _ in withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) } }
            }
        .contentMargins(.top, 26, for: .scrollContent).padding(.top, -12).zoFade()
            .background(Canvas { gc, size in
                for x in stride(from: 8.0, to: size.width, by: 16) {
                    for y in stride(from: 8.0, to: size.height, by: 16) {
                        gc.fill(Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)), with: .color(.white.opacity(0.07)))
                    }
                }
            })
            inputRow
        }
        .onAppear { focused = true }
    }

    /// Zo réfléchit : le petit nuage du site rebondit dans une bulle grise.
    private var thinkingBubble: some View {
        HStack(spacing: 6) {
            ZoCloud(size: 34, lively: true)
            Text(state.activity ?? "Je réfléchis…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
        }
        .padding(.leading, 6).padding(.trailing, 13).padding(.vertical, 2)
        .background(Capsule().fill(bubbleGray))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            Circle().fill(LinearGradient(colors: [Color(red: 0.96, green: 0.3, blue: 0.3), ZoStyle.ink], startPoint: .top, endPoint: .bottom))
                .frame(width: 38, height: 38)
                .overlay(Image(systemName: "mic.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white))
                .shadow(color: ZoStyle.ink.opacity(holding ? 0.9 : 0.55), radius: holding ? 14 : 8)
                .scaleEffect(holding ? 1.08 : 1)
                .brightness(micHover && !holding ? 0.08 : 0)
                .animation(.easeOut(duration: 0.15), value: holding)
                .animation(.easeOut(duration: 0.15), value: micHover)
                .onHover { micHover = $0 }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !holding { holding = true; actions.pressBegan() } }
                    .onEnded { _ in holding = false; actions.pressEnded() })
                .help("Maintiens pour parler")
                .accessibilityLabel("Parler")
            HStack(spacing: 8) {
                TextField("Écris à Zo…", text: $model.draft).textFieldStyle(.plain).font(.system(size: 13))
                    .focused($focused).onSubmit(send)
                ZoButton(action: send) { s in
                    Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(canSend ? ZoStyle.ink : Color.white.opacity(0.28))
                            .brightness(canSend ? (s.pressed ? -0.18 : s.hover ? 0.1 : 0) : 0))
                        .zoRing(s.focused, Circle())
                }
                .disabled(!canSend)
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(height: 38)
            .background(Capsule().fill(Color.white.opacity(0.06)))
            .overlay(Capsule().stroke(focused ? ZoStyle.ink.opacity(0.9) : Color.white.opacity(0.12), lineWidth: 2))
            .shadow(color: focused ? ZoStyle.ink.opacity(0.4) : .clear, radius: 8)
            if state.isBusy || overlay.phase != .hidden {
                ZoButton(action: actions.stop) { s in
                    Image(systemName: "stop.fill").font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color.white.opacity(s.pressed ? 0.15 : s.hover ? 0.12 : 0.08)))
                        .zoRing(s.focused, Circle())
                }
                .help("Arrêter")
            }
        }
    }

    private func send() {
        let question = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        actions.ask(question)
    }
}

// MARK: - Onglets réglages et journal

struct TabHeader<Trailing: View>: View {
    let title: String
    let back: NotchTab
    @ObservedObject var model: NotchModel
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack {
            ZoButton(pressScale: 1, action: { withAnimation(notchSpring) { model.tab = back; model.settingsDetail = nil } }) { s in
                Label(title, systemImage: "chevron.left").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(s.hover ? 0.8 : 1)).opacity(s.pressed ? 0.65 : 1)
                    .zoRing(s.focused, Rectangle())
            }
            Spacer()
            trailing
        }
    }
}

/// Réglages dans le panneau : une liste (compte, modèle, voix, curseur, permissions, connecteurs, journal),
/// chaque ligne ouvre sa section. Le modèle et les connecteurs ne sont plus ailleurs dans le panneau.
struct NotchSettingsTab: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var state: AppState
    @ObservedObject var connectors: ConnectorRegistry
    let actions: NotchActions

    var body: some View {
        if let section = model.settingsDetail { detail(section) } else { list }
    }

    private var list: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 2) {
                Text("Réglages").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 6)
                ForEach(SettingsSection.allCases) { section in
                    row(icon: AnyView(tile(Image(systemName: section.symbol), highlighted: section == .cursor)),
                        title: section.rawValue, value: AnyView(value(section))) {
                        withAnimation(notchSpring) { model.settingsDetail = section }
                    }
                }
                row(icon: AnyView(tile(Image(systemName: "list.bullet.rectangle"), highlighted: false)), title: "Journal", value: AnyView(EmptyView())) {
                    withAnimation(notchSpring) { model.tab = .log }
                }
                row(icon: AnyView(tile(Image(systemName: "power"), highlighted: false)), title: "Quitter Hey Zo", value: AnyView(EmptyView()), action: actions.quit)
            }
        }
        .contentMargins(.top, 26, for: .scrollContent).padding(.top, -12).zoFade()
    }

    private func tile(_ image: Image, highlighted: Bool) -> some View {
        image.font(.system(size: 12, weight: .semibold))
            .foregroundStyle(highlighted ? ZoStyle.ink : .white.opacity(0.7))
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))
    }

    private func row(icon: AnyView, title: String, value: AnyView, action: @escaping () -> Void) -> some View {
        ZoButton(pressScale: 1, action: action) { s in
            HStack(spacing: 10) {
                icon
                Text(title).font(.system(size: 13)).foregroundStyle(.white.opacity(0.92))
                Spacer()
                value
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.35))
            }
            .padding(.horizontal, 8).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(s.pressed ? 0.08 : s.hover ? 0.05 : 0)))
            .contentShape(Rectangle())
            .zoRing(s.focused, RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder private func value(_ section: SettingsSection) -> some View {
        switch section {
        case .connectors:
            HStack(spacing: 6) {
                ForEach(ConnectorKind.shown) { kind in
                    ZStack(alignment: .bottomTrailing) {
                        ConnectorLogo(kind: kind, size: 20)
                        Circle().fill(ExpandedPanel.color(connectors.statuses[kind] ?? .off)).frame(width: 7, height: 7)
                            .overlay(Circle().stroke(Color.black, lineWidth: 1.5)).offset(x: 2, y: 2)
                    }
                }
            }
        default:
            Text(summary(section)).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
        }
    }

    private func summary(_ section: SettingsSection) -> String {
        switch section {
        case .account:
            switch state.anthropic {
            case .connected(let key, _): return key
            case .checking: return "Vérification"
            case .notConfigured: return "Pas de clé"
            case .needsWorkspace, .failed: return "À revoir"
            }
        case .brain: return state.brainName.contains("haiku") ? "Haiku" : state.brainName
        case .voice: return AppSettings.voiceProvider.rawValue.capitalized
        case .cursor: return AppSettings.cursorColor.title
        case .permissions: return "\([state.microphone, state.speech, state.screen, state.accessibility].filter { $0 == .granted }.count) sur 4"
        case .connectors, .developer: return ""
        case .microphone: return Microphones.chosenUID.flatMap { uid in Microphones.inputs().first { $0.uid == uid }?.name } ?? "Système"
        case .dictation: return Shortcuts.dictation.label
        case .shortcuts: return Shortcuts.talk.label
        case .agents: return Jobs.prefersCodex ? "Codex" : "Claude Code"
        case .routines: return Routines.all.filter(\.enabled).isEmpty ? "Aucune" : "\(Routines.all.filter(\.enabled).count) allumée(s)"
        case .general: return AppSettings.twoStage ? "Deux étages" : "Un étage"
        }
    }

    private func detail(_ section: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TabHeader(title: section.rawValue, back: .settings, model: model) {
                ZoLink(title: "Fenêtre complète") { actions.openSettings(section) }
            }
            ScrollView {
                Group {
                    section.content(onChange: actions.brainChanged)
                }
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .tint(ZoStyle.ink)
            }
        .contentMargins(.top, 10, for: .scrollContent).zoFade(top: 10)
        }
    }
}

/// Fin du journal, rafraîchie chaque seconde.
struct NotchLogTab: View {
    @ObservedObject var model: NotchModel
    let actions: NotchActions
    @State private var lines: [String] = []
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TabHeader(title: "Journal", back: .settings, model: model) {
                HStack(spacing: 10) {
                    ZoLink(title: "Copier") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                    }
                    ZoLink(title: "Ouvrir le fichier", action: actions.openLog)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(lines.indices, id: \.self) { index in
                            Text(lines[index]).font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Self.color(lines[index]))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .id(index)
                        }
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onAppear(perform: reload)
                .onReceive(timer) { _ in
                    let count = lines.count
                    reload()
                    if lines.count != count { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(lines.count - 1, anchor: .bottom) } }
                }
            }
        .contentMargins(.top, 10, for: .scrollContent).zoFade(top: 10)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
        }
    }

    private func reload() {
        let fresh = Self.tail(of: Log.fileURL)
        if fresh != lines { lines = fresh }
    }

    /// Dernières lignes du fichier, sans le lire en entier.
    static func tail(of url: URL, bytes: UInt64 = 24_000) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        if size > bytes, !lines.isEmpty { lines.removeFirst() } // première ligne coupée
        return lines
    }

    private static func color(_ line: String) -> Color {
        let lower = line.lowercased()
        if ["erreur", "impossible", "abandonnée", "bloquée"].contains(where: lower.contains) { return .orange }
        if lower.contains("dessin") || lower.contains("balise") { return ZoStyle.ink }
        return .white.opacity(0.7)
    }
}
