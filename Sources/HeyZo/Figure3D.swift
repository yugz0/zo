import AppKit
import JavaScriptCore
import SceneKit

/// Figures 3D, sur le mécanisme observé chez HeyClicky : le modèle écrit un petit programme, une pièce par ligne
/// (f.cyl({ r, h, at, mat: 'steel' })), avec f.tick((t) => …) pour faire bouger les pièces. Ici le programme tourne
/// dans un JSContext isolé (ni réseau, ni fichiers, ni DOM) et SceneKit dessine en Metal, lumière de studio.
final class FigureBuilder: @unchecked Sendable {
    static let maxParts = 400
    let root = SCNNode()
    let queue = DispatchQueue(label: "heyzo.figure")
    private(set) var partCount = 0
    private(set) var labelCount = 0
    private var nodes: [SCNNode] = []
    private var pendingLabels: [(text: String, parent: SCNNode, at: SCNVector3)] = []
    private var context: JSContext?
    private var error: String?
    private var timer: DispatchSourceTimer?
    private var hasTicks = false
    /// Figure bâtie pendant que le programme s'écrit : chaque pièce entre dès qu'elle est créée.
    var live = false

    /// Programme entier d'un coup. Renvoie nil si tout va bien, sinon le message d'erreur pour le modèle. À appeler sur `queue`.
    func build(code: String) -> String? {
        guard begin() else { return "moteur JavaScript indisponible" }
        return run(code) ?? complete()
    }

    /// Exécute un morceau du programme (des instructions complètes) ; les const restent visibles d'un morceau à l'autre.
    func run(_ code: String) -> String? {
        if error == nil, !code.isEmpty { context?.evaluateScript(code) }
        return error
    }

    /// Fin du programme : vérifie qu'il y a des pièces, pose les étiquettes.
    func complete() -> String? {
        if let error { return error }
        guard partCount > 0 else { return "aucune pièce : appelle f.box, f.cyl, f.sphere…" }
        finish()
        return nil
    }

    /// Prépare le contexte JavaScript et l'API f.
    func begin() -> Bool {
        guard context == nil else { return true }
        guard let context = JSContext() else { return false }
        self.context = context
        context.exceptionHandler = { [weak self] _, exception in
            guard let self, self.error == nil, let exception else { return }
            let line = exception.objectForKeyedSubscript("line")?.toInt32() ?? 0
            self.error = "\(exception.toString() ?? "erreur")" + (line > 0 ? " (ligne \(line))" : "")
        }
        let part: @convention(block) (String, JSValue) -> Int = { [weak self] kind, options in
            self?.addPart(kind, Self.dictionary(options)) ?? -1
        }
        let set: @convention(block) (Int, String, JSValue) -> Void = { [weak self] id, property, value in
            self?.set(id, property, value)
        }
        let get: @convention(block) (Int, String) -> [Double] = { [weak self] id, property in
            guard let node = self?.node(id) else { return [0, 0, 0] }
            let v = property == "rot" ? node.eulerAngles : property == "scale" ? node.scale : node.position
            let k = property == "rot" ? 180 / Double.pi : 1
            return [Double(v.x) * k, Double(v.y) * k, Double(v.z) * k]
        }
        let motion: @convention(block) (Int, String, JSValue) -> Void = { [weak self] id, kind, options in
            self?.motion(id, kind, Self.dictionary(options))
        }
        let label: @convention(block) (String, Int, JSValue) -> Void = { [weak self] text, id, at in
            guard let self, !text.isEmpty else { return }
            self.pendingLabels.append((String(text.prefix(40)), self.node(id) ?? self.root, Self.vector(at.toArray()) ?? SCNVector3Zero))
        }
        let ticks: @convention(block) () -> Void = { [weak self] in self?.hasTicks = true }
        for (name, block) in [("__part", part), ("__set", set), ("__get", get), ("__motion", motion),
                              ("__label", label), ("__hasTicks", ticks)] as [(String, Any)] {
            context.setObject(block, forKeyedSubscript: name as NSString)
        }
        context.evaluateScript(Self.prelude)
        return true
    }

    /// Fait avancer les animations de f.tick ; t en secondes. À appeler sur `queue`.
    func tick(_ t: Double) {
        guard hasTicks, error == nil, let context else { return }
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        context.objectForKeyedSubscript("__tick")?.call(withArguments: [t])
        SCNTransaction.commit()
        if let error { Log.write("figure 3D : tick arrêté, \(error)"); hasTicks = false }
    }

    func startTicking() {
        guard hasTicks else { return }
        let start = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 60)
        timer.setEventHandler { [weak self] in self?.tick(Date().timeIntervalSince(start)) }
        timer.resume()
        self.timer = timer
    }

    func stop() { timer?.cancel(); timer = nil }

    // MARK: Pièces

    private func node(_ id: Int) -> SCNNode? { nodes.indices.contains(id) ? nodes[id] : nil }

    private func addPart(_ kind: String, _ o: [String: Any]) -> Int {
        guard partCount < Self.maxParts else { return -1 }
        func n(_ key: String, _ fallback: Double) -> CGFloat { CGFloat(max(0.001, (o[key] as? Double) ?? fallback)) }
        let geometry: SCNGeometry?
        switch kind {
        case "box": geometry = SCNBox(width: n("w", 1), height: n("h", 1), length: n("d", 1),
                                      chamferRadius: min(n("w", 1), n("h", 1), n("d", 1)) * CGFloat((o["round"] as? Double) ?? 0.04))
        case "cyl":
            let c = SCNCylinder(radius: n("r", 0.5), height: n("h", 1)); c.radialSegmentCount = 64; geometry = c
        case "cone":
            let c = SCNCone(topRadius: CGFloat((o["top"] as? Double) ?? 0), bottomRadius: n("r", 0.5), height: n("h", 1))
            c.radialSegmentCount = 64; geometry = c
        case "sphere":
            let s = SCNSphere(radius: n("r", 0.5)); s.segmentCount = 64; geometry = s
        case "torus":
            let t = SCNTorus(ringRadius: n("r", 0.5), pipeRadius: n("tube", ((o["r"] as? Double) ?? 0.5) * 0.25))
            t.ringSegmentCount = 96; geometry = t
        case "capsule":
            let r = n("r", 0.25); geometry = SCNCapsule(capRadius: r, height: max(n("h", 1), 2 * r))
        case "tube":
            let r = n("r", 0.5); geometry = SCNTube(innerRadius: min(n("inner", Double(r) * 0.7), r * 0.98), outerRadius: r, height: n("h", 1))
        case "pyramid": geometry = SCNPyramid(width: n("w", 1), height: n("h", 1), length: n("d", 1))
        case "group": geometry = nil
        default: error = "pièce inconnue : \(kind)"; return -1
        }
        let node = SCNNode(geometry: geometry)
        if let geometry { geometry.firstMaterial = Self.material(o) }
        node.name = o["name"] as? String
        if let at = Self.vector(o["at"]) { node.position = at }
        if let rot = Self.vector(o["rot"]) { node.eulerAngles = Self.radians(rot) }
        let parent = (o["parent"] as? Double).flatMap { self.node(Int($0)) } ?? root
        parent.addChildNode(node)
        nodes.append(node)
        if geometry != nil {
            partCount += 1
            if live { node.opacity = 0; node.runAction(.fadeIn(duration: 0.35)) }
        }
        return nodes.count - 1
    }

    private func set(_ id: Int, _ property: String, _ value: JSValue) {
        guard let node = node(id) else { return }
        if property == "show" { node.isHidden = !value.toBool(); return }
        if property == "color", let color = Self.color(value.toString()) { node.geometry?.firstMaterial?.diffuse.contents = color; return }
        guard let v = Self.vector(value.toArray()) else { return }
        switch property {
        case "pos": node.position = v
        case "rot": node.eulerAngles = Self.radians(v)
        case "scale": node.scale = v
        default: break
        }
    }

    private func motion(_ id: Int, _ kind: String, _ o: [String: Any]) {
        guard let node = node(id) else { return }
        let axis = Self.vector(o["axis"]) ?? SCNVector3(0, 1, 0)
        let period = max(0.2, (o["period"] as? Double) ?? (kind == "spin" ? 6 : 2))
        if kind == "spin" {
            node.runAction(.repeatForever(.rotate(by: .pi * 2, around: axis, duration: period)))
        } else {
            let amount = CGFloat((o["amount"] as? Double) ?? 0.1)
            let up = SCNAction.move(by: SCNVector3(axis.x * amount, axis.y * amount, axis.z * amount), duration: period / 2)
            up.timingMode = .easeInEaseOut
            node.runAction(.repeatForever(.sequence([up, up.reversed()])))
        }
    }

    /// Fin du programme : étiquettes à la taille de la figure, pièces qui entrent une à une (comme au stylo chez HeyClicky).
    private func finish() {
        let (low, high) = root.boundingBox
        let size = max(Double(high.x - low.x), Double(high.y - low.y), Double(high.z - low.z), 0.1)
        for (text, parent, at) in pendingLabels {
            guard let label = Self.labelNode(text, height: size * 0.07) else { continue }
            label.position = at
            label.constraints = [SCNBillboardConstraint()]
            parent.addChildNode(label)
            labelCount += 1
        }
        guard !live else { return }
        var index = 0
        root.enumerateChildNodes { node, _ in
            guard node.geometry != nil else { return }
            let delay = min(Double(index) * 0.05, 1.4)
            node.opacity = 0
            node.runAction(.sequence([.wait(duration: delay), .fadeIn(duration: 0.35)]))
            index += 1
        }
    }

    // MARK: Conversions

    /// L'API côté modèle. `f` est déjà là ; les poignées de pièces lisent et écrivent pos, rot, scale, show, color.
    private static let prelude = """
    const __h = id => ({ id,
      get pos() { return __get(id, 'pos') }, set pos(v) { __set(id, 'pos', v) },
      get rot() { return __get(id, 'rot') }, set rot(v) { __set(id, 'rot', v) },
      get scale() { return __get(id, 'scale') }, set scale(v) { __set(id, 'scale', typeof v === 'number' ? [v, v, v] : v) },
      set show(v) { __set(id, 'show', !!v) }, set color(v) { __set(id, 'color', String(v)) },
      spin(o) { __motion(id, 'spin', o || {}); return this }, bob(o) { __motion(id, 'bob', o || {}); return this } });
    const __ticks = [];
    function __tick(t) { for (const fn of __ticks) fn(t) }
    const f = { tick(fn) { if (typeof fn === 'function') { __ticks.push(fn); __hasTicks() } },
      label(text, at) { __label(String(text), at && at.id !== undefined ? at.id : -1, Array.isArray(at) ? at : [0, 0, 0]) } };
    for (const k of ['box', 'cyl', 'cone', 'sphere', 'torus', 'capsule', 'tube', 'pyramid', 'group'])
      f[k] = (o = {}) => { const p = Object.assign({}, o); if (p.parent) p.parent = p.parent.id; return __h(__part(k, p)) };
    """

    private static func dictionary(_ value: JSValue) -> [String: Any] {
        (value.toDictionary() ?? [:]).reduce(into: [:]) { result, pair in
            if let key = pair.key as? String { result[key] = (pair.value as? NSNumber)?.doubleValue ?? pair.value }
        }
    }

    static func vector(_ value: Any?) -> SCNVector3? {
        guard let array = value as? [Any], array.count == 3 else { return nil }
        let numbers = array.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard numbers.count == 3, numbers.allSatisfy(\.isFinite) else { return nil }
        return SCNVector3(numbers[0], numbers[1], numbers[2])
    }

    private static func radians(_ degrees: SCNVector3) -> SCNVector3 {
        SCNVector3(degrees.x * .pi / 180, degrees.y * .pi / 180, degrees.z * .pi / 180)
    }

    /// Matières nommées, en couleurs réelles (acier, laiton, bois…) plutôt qu'en couleurs de jouet.
    private static let materials: [String: (hex: String, metal: Double, rough: Double, alpha: Double)] = [
        "steel": ("#9AA0A6", 1, 0.35, 1), "aluminium": ("#C8CCD0", 1, 0.3, 1), "aluminum": ("#C8CCD0", 1, 0.3, 1),
        "chrome": ("#E8E8E8", 1, 0.08, 1), "brass": ("#C9A44C", 1, 0.3, 1), "copper": ("#C07A4A", 1, 0.3, 1),
        "gold": ("#D4AF37", 1, 0.2, 1), "iron": ("#5A5D60", 0.9, 0.6, 1), "rubber": ("#232323", 0, 0.9, 1),
        "plastic": ("#DADADA", 0, 0.4, 1), "wood": ("#A0703F", 0, 0.7, 1), "ceramic": ("#F2EFE8", 0, 0.25, 1),
        "glass": ("#CFE8F0", 0, 0.05, 0.35), "water": ("#3D8FD1", 0, 0.1, 0.6), "matte": ("#BBBBBB", 0, 0.85, 1),
        "paint": ("#BBBBBB", 0, 0.45, 1), "glow": ("#FFE08A", 0, 0.5, 1),
    ]

    private static func material(_ o: [String: Any]) -> SCNMaterial {
        let preset = materials[(o["mat"] as? String)?.lowercased() ?? ""] ?? ("#C8C8C8", 0, 0.5, 1)
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        let color = color(o["color"] as? String) ?? color(preset.hex)!
        material.diffuse.contents = color
        material.metalness.contents = preset.metal
        material.roughness.contents = preset.rough
        let alpha = (o["opacity"] as? Double) ?? preset.alpha
        if alpha < 1 { material.transparency = CGFloat(max(0.05, alpha)); material.isDoubleSided = true }
        if o["mat"] as? String == "glow" || o["glow"] != nil { material.emission.contents = color }
        return material
    }

    private static let colorNames = [
        "red": "#C0392B", "rouge": "#C0392B", "blue": "#2E6FD8", "bleu": "#2E6FD8", "green": "#3E9B4F", "vert": "#3E9B4F",
        "yellow": "#E8C547", "jaune": "#E8C547", "orange": "#E07B2E", "white": "#F2F2F0", "blanc": "#F2F2F0",
        "black": "#1E1E1E", "noir": "#1E1E1E", "grey": "#8B8E93", "gray": "#8B8E93", "gris": "#8B8E93",
        "purple": "#7D5BA6", "violet": "#7D5BA6", "pink": "#D98BA0", "rose": "#D98BA0", "brown": "#7A5230", "marron": "#7A5230",
    ]

    static func color(_ text: String?) -> NSColor? {
        guard var hex = text?.lowercased() else { return nil }
        hex = colorNames[hex] ?? hex
        guard hex.hasPrefix("#"), hex.count == 7, let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    /// Une pastille de texte (encre sombre sur blanc), en plan toujours tourné vers la caméra.
    private static func labelNode(_ text: String, height: Double) -> SCNNode? {
        let font = NSFont.systemFont(ofSize: 44, weight: .semibold)
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(white: 0.12, alpha: 1)])
        let textSize = attributed.size()
        let pixels = CGSize(width: ceil(textSize.width) + 48, height: 72)
        guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(NSColor(white: 1, alpha: 0.94).cgColor)
        context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: pixels), cornerWidth: 36, cornerHeight: 36, transform: nil))
        context.fillPath()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        attributed.draw(at: CGPoint(x: 24, y: (pixels.height - textSize.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        let plane = SCNPlane(width: height * pixels.width / pixels.height, height: height)
        plane.firstMaterial?.diffuse.contents = image
        plane.firstMaterial?.lightingModel = .constant
        plane.firstMaterial?.readsFromDepthBuffer = false // l'étiquette reste lisible devant les pièces
        let node = SCNNode(geometry: plane)
        node.renderingOrder = 100
        return node
    }
}

/// La fenêtre de la figure, posée sur l'écran dans le rectangle choisi par le modèle. On peut la tourner à la souris.
/// Comme chez HeyClicky, la figure se bâtit pendant que le modèle écrit : chaque instruction complète s'exécute dès qu'elle arrive.
@MainActor final class Figure3D: NSObject {
    static let shared = Figure3D()
    private var panel: NSPanel?
    private var builder: FigureBuilder?
    private var camera: SCNNode?
    private var floor: SCNNode?
    private var turntable: SCNNode?
    /// Figure en cours d'écriture : l'outil qu'elle suit et la part du programme déjà exécutée (en unités UTF-16).
    private var live: (id: String, builder: FigureBuilder, fed: Int, failed: Bool)?
    private var finishedID: String?

    func close() {
        builder?.stop()
        builder = nil
        live = nil
        panel?.orderOut(nil)
        panel = nil
    }

    var isOpen: Bool { panel != nil }

    /// Fermeture en fondu (bouton Effacer, Échap) ; la figure se détache tout de suite pour qu'une nouvelle puisse s'ouvrir.
    func close(animated: Bool) {
        guard animated, let panel else { return close() }
        self.panel = nil
        close()
        panel.orderFront(nil)
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel.animator().alphaValue = 0 },
                                             completionHandler: { panel.orderOut(nil) })
    }

    @objc private func closeClicked() { close(); InkBoard.shared.changed(); Log.write("figure 3D fermée") }

    /// Un morceau de plus de l'outil figure_3d pendant le flux : fenêtre dès que le rectangle est connu, puis instructions complètes.
    func feed(id: String, json: String, snapshots: [ScreenSnapshot]) {
        guard id != finishedID, let partial = Self.partialFigure(json), let rect = partial.rect else { return }
        if live?.id != id {
            guard let frame = Self.cocoaFrame(rect, screen: partial.screen, snapshots: snapshots) else { return }
            close()
            let builder = FigureBuilder()
            builder.live = true
            builder.queue.async { _ = builder.begin() }
            present(builder, in: frame, spin: true)
            self.builder = builder
            live = (id, builder, 0, false)
            Log.write("figure 3D : fenêtre ouverte pendant l'écriture")
        }
        guard let current = live, !current.failed else { return }
        let cut = Self.completeStatements(partial.code)
        guard cut > current.fed, let chunk = String(partial.code.utf16.dropFirst(current.fed).prefix(cut - current.fed)) else { return }
        live?.fed = cut
        let builder = current.builder
        builder.queue.async { [weak self] in
            let error = builder.run(chunk)
            let box = builder.root.boundingBox, sphere = builder.root.boundingSphere
            DispatchQueue.main.async {
                guard let self, self.live?.id == id else { return }
                if let error { self.live?.failed = true; Log.write("figure 3D : erreur pendant l'écriture, reprise à la fin (\(error))") }
                self.reframe(box: box, sphere: sphere)
            }
        }
    }

    /// Exécute l'outil figure_3d : fin du programme commencé pendant le flux, sinon programme entier. Le texte revient au modèle.
    func show(input: [String: Any], snapshots: [ScreenSnapshot], id: String) async -> (text: String, isError: Bool) {
        func number(_ key: String) -> Double? { (input[key] as? NSNumber)?.doubleValue }
        guard let code = input["code"] as? String, !code.isEmpty,
              let x = number("x"), let y = number("y"), let w = number("w"), let h = number("h"), w >= 24, h >= 24 else {
            return ("Il faut code, x, y, w, h (pixels de la capture).", true)
        }
        finishedID = id
        let spin = (input["spin"] as? Bool) ?? true
        let started = Date()

        if let current = live, current.id == id, !current.failed, code.utf16.count >= current.fed {
            let rest = String(code.utf16.dropFirst(current.fed)) ?? ""
            let builder = current.builder
            let error = await Self.onQueue(builder) { $0.run(rest) ?? $0.complete() }
            live = nil
            if error == nil {
                Log.write("figure 3D : \(builder.partCount) pièces, \(builder.labelCount) étiquettes, bâtie pendant l'écriture, fin en \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
                finishShowing(builder, spin: spin)
                return Self.success(builder)
            }
            Log.write("figure 3D : la version bâtie en direct échoue (\(error!)), on reprend le programme entier")
        }

        guard let frame = Self.cocoaFrame([x, y, w, h], screen: (input["screen"] as? NSNumber)?.intValue ?? 1, snapshots: snapshots) else {
            return ("Écran inconnu.", true)
        }
        let builder = FigureBuilder()
        let error = await Self.onQueue(builder) { $0.build(code: code) }
        Log.write("figure 3D : \(builder.partCount) pièces, \(builder.labelCount) étiquettes en \(String(format: "%.2f", Date().timeIntervalSince(started))) s\(error.map { ", erreur \($0)" } ?? "")")
        if let error { close(); return ("Erreur dans le programme : \(error)", true) }
        close()
        present(builder, in: frame, spin: spin)
        self.builder = builder
        finishShowing(builder, spin: spin)
        return Self.success(builder)
    }

    private static func success(_ builder: FigureBuilder) -> (text: String, isError: Bool) {
        ("Figure affichée : \(builder.partCount) pièces, \(builder.labelCount) étiquettes. Elle reste à l'écran jusqu'à la prochaine question.", false)
    }

    private func finishShowing(_ builder: FigureBuilder, spin: Bool) {
        if !spin { turntable?.removeAllActions() }
        reframe(box: builder.root.boundingBox, sphere: builder.root.boundingSphere)
        builder.queue.async { builder.startTicking() }
    }

    /// Travail sur la file de la figure, abandonné au bout de 3 s.
    private static func onQueue(_ builder: FigureBuilder, _ work: @escaping @Sendable (FigureBuilder) -> String?) async -> String? {
        await withCheckedContinuation { continuation in
            let once = OnceFlag()
            // shortcut: un programme qui boucle sans fin bloque sa file pour toujours (JSC n'a pas de coupure publique) ; on l'abandonne.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if once.claim() { continuation.resume(returning: "le programme a pris plus de 3 s, simplifie-le") }
            }
            builder.queue.async {
                let result = work(builder)
                if once.claim() { continuation.resume(returning: result) }
            }
        }
    }

    /// Rectangle en pixels de capture → cadre Cocoa de la fenêtre, gardé dans son écran.
    private static func cocoaFrame(_ rect: [Double], screen number: Int, snapshots: [ScreenSnapshot]) -> CGRect? {
        guard rect.count == 4, let snapshot = snapshots.first(where: { $0.number == number }) else { return nil }
        let screenRect = Desktop.rect(of: snapshot.screen)
        let pixelSize = CGSize(width: snapshot.pixelWidth, height: snapshot.pixelHeight)
        let topLeft = MacControl.point(pixel: CGPoint(x: rect[0], y: rect[1]), screenRect: screenRect, pixelSize: pixelSize)
        let bottomRight = MacControl.point(pixel: CGPoint(x: rect[0] + rect[2], y: rect[1] + rect[3]), screenRect: screenRect, pixelSize: pixelSize)
        var frame = CGRect(x: topLeft.x, y: topLeft.y, width: max(220, bottomRight.x - topLeft.x), height: max(220, bottomRight.y - topLeft.y))
        frame.origin.x = min(max(frame.minX, screenRect.minX), screenRect.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, screenRect.minY), screenRect.maxY - frame.height)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Caméra et sol suivent la figure qui grandit.
    private func reframe(box: (min: SCNVector3, max: SCNVector3), sphere: (center: SCNVector3, radius: Float)) {
        guard let camera, let floor, sphere.radius > 0 else { return }
        let r = Double(sphere.radius), c = sphere.center
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.6
        camera.position = SCNVector3(c.x, c.y + r * 0.7, c.z + r * 3.1)
        camera.look(at: c)
        camera.camera?.zFar = r * 40
        (floor.geometry as? SCNPlane)?.width = r * 6
        (floor.geometry as? SCNPlane)?.height = r * 6
        floor.position = SCNVector3(c.x, box.min.y - 0.001, c.z)
        SCNTransaction.commit()
    }

    private func present(_ builder: FigureBuilder, in frame: CGRect, spin: Bool) {
        let scene = SCNScene()
        scene.background.contents = NSColor.clear
        scene.lightingEnvironment.contents = Self.studioSky()
        scene.lightingEnvironment.intensity = 1.4

        let turntable = SCNNode()
        turntable.addChildNode(builder.root)
        scene.rootNode.addChildNode(turntable)
        if spin { turntable.runAction(.repeatForever(.rotate(by: .pi * 2, around: SCNVector3(0, 1, 0), duration: 24))) }

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        key.light?.castsShadow = true
        key.light?.shadowMode = .deferred
        key.light?.shadowColor = NSColor(white: 0, alpha: 0.35)
        key.light?.shadowRadius = 6
        key.eulerAngles = SCNVector3(-1.0, 0.6, 0)
        scene.rootNode.addChildNode(key)

        let floor = SCNNode(geometry: SCNPlane(width: 6, height: 6))
        floor.geometry?.firstMaterial?.lightingModel = .shadowOnly
        floor.eulerAngles = SCNVector3(-Double.pi / 2, 0, 0)
        floor.position = SCNVector3(0, -1, 0)
        scene.rootNode.addChildNode(floor)

        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 35
        camera.position = SCNVector3(0, 0.7, 3.1)
        camera.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(camera)

        let view = SCNView(frame: CGRect(origin: .zero, size: frame.size))
        view.scene = scene
        view.pointOfView = camera
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl = true
        view.isPlaying = true
        view.rendersContinuously = true

        let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Fermer la figure")!,
                                   target: self, action: #selector(closeClicked))
        closeButton.isBordered = false
        closeButton.contentTintColor = NSColor(white: 0.35, alpha: 0.9)
        closeButton.frame = CGRect(x: frame.width - 30, y: frame.height - 30, width: 22, height: 22)
        closeButton.autoresizingMask = [.minXMargin, .minYMargin]
        view.addSubview(closeButton)

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = view
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.3; panel.animator().alphaValue = 1 }
        self.panel = panel
        self.camera = camera
        self.floor = floor
        self.turntable = turntable
        reframe(box: builder.root.boundingBox, sphere: builder.root.boundingSphere)
    }

    // MARK: Lecture du flux

    /// Lit un JSON d'outil encore incomplet : le rectangle (s'il est déjà écrit avant le code) et le code reçu jusqu'ici.
    nonisolated static func partialFigure(_ json: String) -> (rect: [Double]?, screen: Int, code: String)? {
        guard let key = json.range(of: "\"code\"") else { return nil }
        let head = String(json[..<key.lowerBound])
        func number(_ name: String) -> Double? {
            guard let match = head.range(of: "\"\(name)\"\\s*:\\s*-?[0-9.]+", options: .regularExpression) else { return nil }
            return Double(head[match].split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "")
        }
        let values = ["x", "y", "w", "h"].compactMap(number)
        var rest = json[key.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "\n" }
        guard rest.first == "\"" else { return nil }
        rest = rest.dropFirst()
        var code = ""
        var iterator = rest.makeIterator()
        decoding: while let char = iterator.next() {
            switch char {
            case "\"": break decoding
            case "\\":
                guard let escaped = iterator.next() else { break decoding }
                switch escaped {
                case "n": code.append("\n")
                case "t": code.append("\t")
                case "r": code.append("\r")
                case "b", "f": break
                case "u":
                    var hex = ""
                    for _ in 0..<4 { guard let h = iterator.next() else { break decoding }; hex.append(h) }
                    if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) { code.unicodeScalars.append(scalar) }
                default: code.append(escaped) // \" \\ \/
                }
            default: code.append(char)
            }
        }
        return (values.count == 4 ? values : nil, Int(number("screen") ?? 1), code)
    }

    /// Fin de la dernière instruction complète (après un retour à la ligne hors parenthèses, accolades, crochets et chaînes), en UTF-16.
    nonisolated static func completeStatements(_ code: String) -> Int {
        var depth = 0, cut = 0, offset = 0
        var quote: UInt16? = nil, escaped = false, comment = false, previous: UInt16 = 0
        for unit in code.utf16 {
            offset += 1
            defer { previous = unit }
            if comment { if unit == 10 { comment = false; if depth == 0 { cut = offset } }; continue }
            if let q = quote {
                if escaped { escaped = false } else if unit == 92 { escaped = true } else if unit == q { quote = nil }
                continue
            }
            switch unit {
            case 34, 39, 96: quote = unit                // " ' `
            case 47 where previous == 47: comment = true // //
            case 40, 91, 123: depth += 1                 // ( [ {
            case 41, 93, 125: depth = max(0, depth - 1)  // ) ] }
            case 10 where depth == 0: cut = offset
            default: break
            }
        }
        return cut
    }

    /// Ciel de studio pour les reflets : blanc en haut, gris doux en bas.
    private static func studioSky() -> CGImage? {
        guard let context = CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: [NSColor(white: 0.25, alpha: 1).cgColor, NSColor(white: 0.7, alpha: 1).cgColor,
                                                 NSColor(white: 1, alpha: 1).cgColor] as CFArray, locations: [0, 0.5, 1]) else { return nil }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 128), options: [])
        return context.makeImage()
    }
}

/// Premier arrivé gagne, entre le délai et la fin du programme.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
