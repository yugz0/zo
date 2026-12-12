import AppKit
import EventKit
import SwiftUI

/// Une surface d'encoche : un court bandeau qui descend de l'encoche quelques secondes, avec un bouton facultatif.
struct NotchSurface: Equatable {
    let id = UUID()
    let symbol: String
    let title: String
    let detail: String
    var actionTitle: String?
    var action: (() -> Void)?
    static func == (a: NotchSurface, b: NotchSurface) -> Bool { a.id == b.id }
}

/// File des surfaces : une à la fois, 7 secondes chacune ; l'encoche suit `current`.
final class Surfaces: ObservableObject {
    static let shared = Surfaces()
    @Published var current: NotchSurface?
    private var hideWork: DispatchWorkItem?

    func show(_ surface: NotchSurface, seconds: Double = 7) {
        DispatchQueue.main.async {
            self.current = surface
            Log.write("surface : \(surface.title)")
            self.hideWork?.cancel()
            let work = DispatchWorkItem { [weak self] in if self?.current == surface { self?.current = nil } }
            self.hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    func dismiss() { DispatchQueue.main.async { self.current = nil } }

    // MARK: Surfaces toutes faites

    /// La dictée n'a pas trouvé son champ : le texte est au presse-papiers.
    func dictationCopied(_ text: String) {
        show(NotchSurface(symbol: "doc.on.clipboard", title: "Ta dictée est dans le presse-papiers", detail: String(text.prefix(90)),
                          actionTitle: "Recopier", action: { DictationTarget.copy(text) }))
    }

    /// Un mot appris au dictionnaire de la dictée.
    func wordLearned(wrong: String, right: String) {
        show(NotchSurface(symbol: "character.book.closed", title: "Mot appris : \(right)", detail: "« \(wrong) » s'écrira désormais « \(right) ».",
                          actionTitle: "Oublier", action: { CorrectionLearner.forget(wrong) }))
    }
}

/// Réunion qui commence : regarde le Calendrier du Mac chaque minute, seulement si l'accès est déjà donné
/// (aucune demande de permission ici). Le lien de visio, s'il y en a un, devient le bouton Rejoindre.
enum Meetings {
    struct Event: Equatable { let id, title: String; let start: Date; let allDay: Bool; let text: String }

    /// Prochaine réunion à annoncer : commence dans les 2 minutes (ou a commencé il y a moins d'une), pas encore annoncée (fonction pure, testée).
    static func next(_ events: [Event], now: Date, announced: Set<String>) -> Event? {
        events.filter { !$0.allDay && !announced.contains($0.id) && $0.start.timeIntervalSince(now) <= 120 && $0.start.timeIntervalSince(now) > -60 }
            .min { $0.start < $1.start }
    }

    /// Lien de visio trouvé dans l'adresse, le lieu ou les notes (fonction pure, testée).
    static func link(_ text: String) -> URL? {
        let pattern = #"https://[^\s<>"]*(meet\.google\.com|zoom\.us/j|teams\.microsoft\.com|teams\.live\.com|whereby\.com|facetime\.apple\.com)[^\s<>"]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return URL(string: String(text[range]))
    }

    private static let store = EKEventStore()
    private static var announced: Set<String> = []
    private static var timer: Timer?

    static func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in check() }
    }

    static func check() {
        guard UserDefaults.standard.object(forKey: "meetingSurface") as? Bool ?? true,
              EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-60), end: now.addingTimeInterval(180), calendars: nil)
        let events = store.events(matching: predicate).map {
            Event(id: ($0.calendarItemIdentifier) + "\($0.startDate.timeIntervalSince1970)", title: $0.title ?? "Réunion", start: $0.startDate,
                  allDay: $0.isAllDay, text: [$0.url?.absoluteString, $0.location, $0.notes].compactMap { $0 }.joined(separator: " "))
        }
        guard let event = next(events, now: now, announced: announced) else { return }
        announced.insert(event.id)
        let minutes = max(0, Int((event.start.timeIntervalSince(now) / 60).rounded()))
        let url = link(event.text)
        Surfaces.shared.show(NotchSurface(symbol: "video", title: minutes == 0 ? "Ça commence : \(event.title)" : "Dans \(minutes) min : \(event.title)",
                                          detail: event.start.formatted(date: .omitted, time: .shortened),
                                          actionTitle: url == nil ? nil : "Rejoindre", action: url.map { link in { NSWorkspace.shared.open(link) } }),
                             seconds: 20)
    }
}

/// Bandeau sous l'encoche.
struct SurfaceView: View {
    let surface: NotchSurface
    let barHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: barHeight)
            HStack(spacing: 10) {
                Image(systemName: surface.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(ZoStyle.ink)
                VStack(alignment: .leading, spacing: 2) {
                    Text(surface.title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    Text(surface.detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                }
                Spacer(minLength: 6)
                if let title = surface.actionTitle, let action = surface.action {
                    ZoChip(title: title, symbol: "arrow.right") { action(); Surfaces.shared.dismiss() }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
}

// MARK: - Rayon de notes

/// Notes rapides gardées dans notes.json : écrites dans le rayon, ou par Zo (outil note_ajouter, « note ça »).
enum Notes {
    struct Note: Codable, Identifiable, Equatable { var id = UUID(); let text: String; let date: Date }
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HeyZo/notes.json")
    static let changed = Notification.Name("HeyZoNotesChanged")

    static var all: [Note] {
        get { (try? JSONDecoder().decode([Note].self, from: Data(contentsOf: url))) ?? [] }
        set {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(Array(newValue.prefix(200))).write(to: url, options: .atomic)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    static func add(_ text: String) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        all = [Note(text: String(clean.prefix(2000)), date: Date())] + all
        return true
    }

    static func remove(_ id: UUID) { all = all.filter { $0.id != id } }

    static func addTool(_ text: String) -> String { add(text) ? "Noté dans le rayon." : "Rien à noter." }
    static func listTool() -> String {
        let notes = all.prefix(15)
        return notes.isEmpty ? "Le rayon de notes est vide." : notes.map { "- \($0.text)" }.joined(separator: "\n")
    }
}

/// Panneau qui prend le clavier sans activer l'app (champ de nouvelle note).
final class ShelfWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Rayon au bord droit de l'écran : la souris collée au bord (0,4 s) le fait glisser, il repart quand elle s'éloigne.
/// Réglage Général « Rayon de notes », coupé par défaut ; le menu Hey Zo l'ouvre toujours.
final class ShelfController {
    static let shared = ShelfController()
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "notesShelf") }
        set { UserDefaults.standard.set(newValue, forKey: "notesShelf") }
    }
    private static let size = CGSize(width: 300, height: 440)

    private var window: ShelfWindow?
    private var timer: Timer?
    private var edgeSince: Date?
    private var leftSince: Date?
    private(set) var isOpen = false

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.poll() }
    }

    private var screen: NSScreen? { NSScreen.main ?? NSScreen.screens.first }

    private func frame(open: Bool) -> NSRect {
        guard let screen else { return .zero }
        let visible = screen.visibleFrame
        let x = open ? visible.maxX - Self.size.width - 8 : screen.frame.maxX + 2
        return NSRect(x: x, y: visible.midY - Self.size.height / 2, width: Self.size.width, height: Self.size.height)
    }

    private func poll() {
        guard let screen else { return }
        let mouse = NSEvent.mouseLocation
        if isOpen {
            let inside = window?.frame.insetBy(dx: -24, dy: -24).contains(mouse) ?? false
            if inside || window?.isKeyWindow == true && NSApp.isActive { leftSince = nil; return }
            if leftSince == nil { leftSince = Date() }
            if Date().timeIntervalSince(leftSince!) > 0.6 { close() }
            return
        }
        guard Self.enabled else { return }
        let onEdge = mouse.x >= screen.frame.maxX - 2 && abs(mouse.y - screen.visibleFrame.midY) < Self.size.height / 2
        if !onEdge { edgeSince = nil; return }
        if edgeSince == nil { edgeSince = Date() }
        if Date().timeIntervalSince(edgeSince!) > 0.4 { open() }
    }

    func open() {
        if window == nil {
            let panel = ShelfWindow(contentRect: frame(open: false), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.contentView = NSHostingView(rootView: ShelfView())
            window = panel
        }
        isOpen = true
        leftSince = nil
        window?.setFrame(frame(open: false), display: false)
        window?.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            window?.animator().setFrame(frame(open: true), display: true)
        }
    }

    func close() {
        isOpen = false
        edgeSince = Date.distantFuture // la souris doit quitter le bord avant de rouvrir
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.4
            window?.animator().setFrame(frame(open: false), display: true)
        }, completionHandler: { [weak self] in if self?.isOpen == false { self?.window?.orderOut(nil) } })
    }

    func toggle() { isOpen ? close() : open() }
}

private struct ShelfView: View {
    @State private var notes = Notes.all
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Notes").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text("\(notes.count)").font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
            }
            TextField("Nouvelle note, puis Entrée", text: $draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(.white).lineLimit(1...4)
                .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))
                .onSubmit { if Notes.add(draft) { draft = "" } }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if notes.isEmpty {
                        Text("Rien pour l'instant. Écris ici, ou dis à Zo « note ça ».").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
                    }
                    ForEach(notes) { note in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.9)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 10) {
                                Text(note.date.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 10)).foregroundStyle(.white.opacity(0.35))
                                Spacer()
                                Button("Copier") { DictationTarget.copy(note.text) }.buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
                                Button("Supprimer") { Notes.remove(note.id) }.buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
                            }
                        }
                        .padding(9).background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 300, height: 440)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(white: 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
        .onReceive(NotificationCenter.default.publisher(for: Notes.changed).receive(on: RunLoop.main)) { _ in notes = Notes.all }
    }
}
