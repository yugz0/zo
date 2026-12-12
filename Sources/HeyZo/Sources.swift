import AppKit
import CoreImage

/// Un site lu par Zo pendant une recherche web (comme la ligne « Sources » de HeyClicky : un site = une icône grise et son nom).
struct WebSource: Equatable {
    let host: String
    let url: URL

    /// Hôte affichable : minuscules, sans « www. ». Nil pour une adresse qui n'est pas une page web publique.
    static func host(of url: URL) -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), var host = url.host?.lowercased(), host.contains("."),
              !host.hasSuffix(".local"), host.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789.:").inverted) != nil
        else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// Un site listé deux fois n'apparaît qu'une fois ; ordre gardé, `limit` sites au plus.
    static func dedupe(_ urls: [String], limit: Int = 5) -> [WebSource] {
        var seen = Set<String>(), out: [WebSource] = []
        for text in urls {
            guard out.count < limit, let url = URL(string: text), let host = host(of: url), seen.insert(host).inserted else { continue }
            out.append(WebSource(host: host, url: url))
        }
        return out
    }
}

/// Ce que la réponse en cours a trouvé sur le web : les pages citées d'abord, sinon les premiers résultats.
/// Le cerveau écrit depuis son flux (n'importe quel fil) ; Companion lit à la fin de la réponse.
final class WebSources: @unchecked Sendable {
    static let shared = WebSources()
    private let lock = NSLock()
    private var citedURLs: [String] = []
    private var foundURLs: [String] = []

    func begin() { lock.withLock { citedURLs = []; foundURLs = [] } }
    func found(_ url: String) { lock.withLock { foundURLs.append(url) } }
    func cited(_ url: String) { lock.withLock { citedURLs.append(url) } }

    var list: [WebSource] {
        lock.withLock { citedURLs.isEmpty ? WebSource.dedupe(Array(foundURLs.prefix(6)), limit: 3) : WebSource.dedupe(citedURLs) }
    }
}

/// La petite plaque papier « Sources » posée sur l'écran après une réponse qui a cherché sur le web
/// (sous la carte s'il y en a une, sinon au-dessus de la pilule Effacer). Du gris posé direct sur l'écran serait illisible.
@MainActor final class SourcesPlate {
    static let shared = SourcesPlate()
    private var panel: NSPanel?
    private(set) var isShown = false

    func show(_ sources: [WebSource], under card: NSRect?, on screen: NSScreen?) {
        guard !sources.isEmpty, let screen = screen ?? NSScreen.main else { return }
        hide(animated: false)
        let row = SourcesRow(sources: sources, width: min(screen.visibleFrame.width - 48, 640))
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
        let visible = screen.visibleFrame
        var origin = CGPoint(x: visible.midX - size.width / 2, y: visible.minY + 64)
        if let card {
            origin = CGPoint(x: card.minX, y: card.minY - size.height - 8)
            if origin.y < visible.minY + 60 { origin.y = card.maxY + 8 } // pas de place dessous : au-dessus de la carte
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        }
        panel.setFrameOrigin(CGPoint(x: origin.x, y: origin.y - 8))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(origin)
        }
        self.panel = panel
        isShown = true
        Log.write("sources affichées : \(sources.map(\.host).joined(separator: ", "))")
        InkBoard.shared.changed()
    }

    func hide(animated: Bool = true) {
        guard let panel else { return }
        self.panel = nil
        isShown = false
        guard animated else { panel.orderOut(nil); return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 },
                                             completionHandler: { panel.orderOut(nil) })
    }
}

/// « Sources » puis, par site, son icône en gris et son nom en gris ; un clic ouvre la page.
private final class SourcesRow: NSView {
    init(sources: [WebSource], width: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = CardStyle.board.cgColor
        layer?.cornerRadius = 10
        layer?.borderColor = CardStyle.hex(0x1C1E24, 0.10).cgColor
        layer?.borderWidth = 1
        let title = NSTextField(labelWithString: "Sources")
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = CardStyle.grey
        var views: [NSView] = [title]
        for source in sources {
            let icon = NSImageView()
            icon.image = FaviconCache.placeholder(source.host)
            icon.imageScaling = .scaleProportionallyUpOrDown
            NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 13), icon.heightAnchor.constraint(equalToConstant: 13)])
            FaviconCache.load(source.host) { [weak icon] image in icon?.image = image }
            let name = LinkLabel(source.host, url: source.url)
            let site = NSStackView(views: [icon, name])
            site.spacing = 4
            views.append(site)
        }
        let row = NSStackView(views: views)
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: width),
        ])
        setAccessibilityLabel("Sources : " + sources.map(\.host).joined(separator: ", "))
    }

    required init?(coder: NSCoder) { fatalError() }
}

private final class LinkLabel: NSTextField {
    private let url: URL
    init(_ text: String, url: URL) {
        self.url = url
        super.init(frame: .zero)
        stringValue = text
        isEditable = false
        isBordered = false
        drawsBackground = false
        font = .systemFont(ofSize: 12)
        textColor = CardStyle.grey
        lineBreakMode = .byTruncatingTail
        toolTip = url.absoluteString
    }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseDown(with event: NSEvent) { NSWorkspace.shared.open(url) }
}

/// Icônes de site : demandées au site lui-même (/favicon.ico, aucun service tiers), passées en gris, gardées en mémoire.
@MainActor enum FaviconCache {
    private static var images: [String: NSImage] = [:]

    static func load(_ host: String, done: @escaping (NSImage) -> Void) {
        if let image = images[host] { return done(image) }
        guard let url = URL(string: "https://\(host)/favicon.ico") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        Task {
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, data.count < 200_000,
                  let image = NSImage(data: data), let grey = grey(image) else { return }
            images[host] = grey
            done(grey)
        }
    }

    nonisolated static func grey(_ image: NSImage) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let filter = CIFilter(name: "CIColorControls")
        filter?.setValue(CIImage(cgImage: cg), forKey: kCIInputImageKey)
        filter?.setValue(0, forKey: kCIInputSaturationKey)
        guard let output = filter?.outputImage, let result = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: result, size: NSSize(width: 13, height: 13))
    }

    /// En attendant l'icône (ou si le site n'en a pas) : la première lettre dans un rond gris.
    static func placeholder(_ host: String) -> NSImage {
        NSImage(size: NSSize(width: 13, height: 13), flipped: false) { rect in
            CardStyle.hex(0xC9C8CD).setFill()
            NSBezierPath(ovalIn: rect).fill()
            let letter = String(host.prefix(1)).uppercased() as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8, weight: .bold), .foregroundColor: NSColor.white]
            let size = letter.size(withAttributes: attributes)
            letter.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
            return true
        }
    }
}
