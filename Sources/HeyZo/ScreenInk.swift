import AppKit
import QuartzCore

/// Ligne de temps des traits d'une phrase, partagée par la carte et l'écran.
/// Chaque geste a une durée naturelle et un moment où le suivant peut partir ; flush les étale sur la phrase dite.
@MainActor final class Pacer {
    private struct Step { let duration: Double; let advance: Double; let last: Bool; let run: (CFTimeInterval, Double) -> Void }
    private var steps: [Step] = []
    private var lineStart: CFTimeInterval = 0, lineEnd: CFTimeInterval = 0, timeline: CFTimeInterval = 0

    func reset() { steps = []; lineStart = 0; lineEnd = 0; timeline = 0 }

    /// La voix commence une phrase de `seconds` : ses traits partent juste après et finissent avec ses derniers mots.
    func line(seconds: Double) {
        let now = CACurrentMediaTime()
        lineStart = now + 0.08
        lineEnd = now + max(seconds - 0.12, 0.5)
    }

    func queue(_ duration: Double, advance: Double, last: Bool = false, _ run: @escaping (CFTimeInterval, Double) -> Void) {
        steps.append(Step(duration: duration, advance: advance, last: last, run: run))
    }

    /// Trop chargé : tout accélère (jusqu'à ×10). Trop vide : le stylo ralentit de 40 % au plus, le reste devient un repos final.
    /// Les boutons (last) n'apparaissent qu'une fois tout le reste de la phrase tracé.
    func flush() {
        guard !steps.isEmpty else { return }
        let start = max(CACurrentMediaTime() + 0.02, timeline, lineStart)
        let normal = steps.filter { !$0.last }
        let natural = normal.dropLast().reduce(0) { $0 + $1.advance } + (normal.last?.duration ?? 0)
        let (pen, gap) = lineEnd > 0 ? CardStyle.pace(natural: natural, available: lineEnd - start) : (1, 1)
        var t = start, end = start
        for step in normal {
            step.run(t, step.duration * pen)
            end = max(end, t + step.duration * pen)
            t += step.advance * gap
        }
        for step in steps where step.last { step.run(end + 0.15, step.duration) }
        timeline = t
        steps.removeAll()
    }

    /// Durée naturelle d'un trait selon sa longueur.
    static func penDuration(_ length: CGFloat) -> Double { min(max(0.25 + Double(length) / 1400, 0.3), 1.4) }
    static let penCurve = CAMediaTimingFunction(controlPoints: 0.35, 0.2, 0.55, 0.95)

    /// Animation de 0 à la valeur finale, qui part à son heure (invisible avant).
    static func animate(_ layer: CALayer, _ key: String, duration: Double, at start: CFTimeInterval,
                        curve: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut)) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = 0
        animation.toValue = 1
        animation.beginTime = start
        animation.duration = duration
        animation.fillMode = .backwards
        animation.timingFunction = curve
        layer.add(animation, forKey: key)
    }
}

/// Géométrie pure des marques d'écran (testée dans SelfTest). Calque : points, origine en bas à gauche.
enum ScreenInk {
    /// Rayon d'un anneau autour d'une chose : pilule si le petit côté ≤ 56, rond (nil) si petit et presque carré, sinon 8 à 18.
    static func ringRadius(_ size: CGSize) -> CGFloat? {
        let short = min(size.width, size.height), long = max(size.width, size.height)
        if short <= 56 { return short / 2 }
        if long <= 120, long / max(short, 1) < 1.4 { return nil }
        return min(max(short * 0.12, 8), 18)
    }

    /// Contour d'un anneau à la main : chaque côté long se courbe une fois (d'un côté tiré au hasard),
    /// et le stylo dépasse un peu son point de départ.
    static func ring(_ rect: CGRect, random: inout SeededRandom) -> [CGPoint] {
        var points: [CGPoint]
        if let radius = ringRadius(rect.size) {
            points = rounded(rect, radius: radius) { length in
                length > 40 ? CGFloat(random.next() < 0.5 ? -1 : 1) * min(3, length * 0.02) : 0
            }
        } else {
            points = ellipse(rect, wobble: 0.4, random: &random)
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let overshoot = min(3, points.count)
        for index in 0..<overshoot { points.append(push(points[index], from: center, by: 1.5 * CGFloat(index + 1))) }
        return points
    }

    /// Rectangle arrondi échantillonné tous les 6 pt, dans le sens horaire depuis le haut gauche.
    /// bow(longueur) = écart du milieu de chaque côté droit (vers l'extérieur si positif).
    static func rounded(_ r: CGRect, radius: CGFloat, bow: (CGFloat) -> CGFloat = { _ in 0 }) -> [CGPoint] {
        let rad = max(0, min(radius, r.width / 2, r.height / 2))
        var points: [CGPoint] = []
        func side(_ a: CGPoint, _ b: CGPoint, outward: CGPoint) {
            let length = hypot(b.x - a.x, b.y - a.y)
            let count = max(1, Int(length / 6))
            let bend = bow(length)
            for index in 0..<count {
                let t = CGFloat(index) / CGFloat(count), lift = bend * sin(.pi * t)
                points.append(CGPoint(x: a.x + (b.x - a.x) * t + outward.x * lift, y: a.y + (b.y - a.y) * t + outward.y * lift))
            }
        }
        func arc(_ c: CGPoint, _ from: CGFloat, _ to: CGFloat) {
            let count = max(2, Int(abs(to - from) * rad / 6))
            for index in 0..<count {
                let angle = from + (to - from) * CGFloat(index) / CGFloat(count)
                points.append(CGPoint(x: c.x + rad * cos(angle), y: c.y + rad * sin(angle)))
            }
        }
        side(CGPoint(x: r.minX + rad, y: r.maxY), CGPoint(x: r.maxX - rad, y: r.maxY), outward: CGPoint(x: 0, y: 1))
        arc(CGPoint(x: r.maxX - rad, y: r.maxY - rad), .pi / 2, 0)
        side(CGPoint(x: r.maxX, y: r.maxY - rad), CGPoint(x: r.maxX, y: r.minY + rad), outward: CGPoint(x: 1, y: 0))
        arc(CGPoint(x: r.maxX - rad, y: r.minY + rad), 0, -.pi / 2)
        side(CGPoint(x: r.maxX - rad, y: r.minY), CGPoint(x: r.minX + rad, y: r.minY), outward: CGPoint(x: 0, y: -1))
        arc(CGPoint(x: r.minX + rad, y: r.minY + rad), -.pi / 2, -.pi)
        side(CGPoint(x: r.minX, y: r.minY + rad), CGPoint(x: r.minX, y: r.maxY - rad), outward: CGPoint(x: -1, y: 0))
        arc(CGPoint(x: r.minX + rad, y: r.maxY - rad), .pi, .pi / 2)
        return points
    }

    /// Ellipse inscrite, du haut gauche dans le sens horaire, rayon qui tremble de ±wobble pt.
    static func ellipse(_ r: CGRect, wobble: CGFloat, random: inout SeededRandom) -> [CGPoint] {
        let count = max(24, Int(.pi * (r.width + r.height) / 2 / 6))
        let start = CGFloat.pi * 0.75
        return (0..<count).map { index in
            let angle = start - 2 * .pi * CGFloat(index) / CGFloat(count)
            let jitter = CGFloat(random.next() * 2 - 1) * wobble
            return CGPoint(x: r.midX + (r.width / 2 + jitter) * cos(angle), y: r.midY + (r.height / 2 + jitter) * sin(angle))
        }
    }

    static func push(_ p: CGPoint, from c: CGPoint, by d: CGFloat) -> CGPoint {
        let length = max(hypot(p.x - c.x, p.y - c.y), 0.001)
        return CGPoint(x: p.x + (p.x - c.x) / length * d, y: p.y + (p.y - c.y) / length * d)
    }

    /// Où poser la pilule qui nomme une marque : 16 positions autour (écart 5) dans l'ordre de HeyClicky,
    /// la première dans l'écran qui ne chevauche ni pilule ni marque l'emporte ; à défaut, la moins gênante,
    /// et `busy` (0..1, densité de l'écran réel sous la pilule) départage : une place plus calme un peu plus loin gagne.
    static func place(_ size: CGSize, near mark: CGRect, avoiding taken: [CGRect], in bounds: CGRect,
                      busy: (CGRect) -> CGFloat = { _ in 0 }, gap: CGFloat = 5) -> CGRect {
        let w = size.width, h = size.height, step = h + 4, far = 3 * gap + h
        func at(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
        let above = mark.maxY + gap, below = mark.minY - gap - h
        let midX = mark.midX - w / 2, midY = mark.midY - h / 2
        let candidates: [(CGRect, Bool)] = [
            (at(midX, above), false), (at(midX, below), false),
            (at(mark.maxX + gap, midY), false), (at(mark.minX - gap - w, midY), false),
            (at(mark.maxX - w, above), false), (at(mark.maxX - w, below), false),
            (at(mark.maxX + gap, above), false), (at(mark.minX - gap - w, above), false),
            (at(mark.maxX + gap, below), false), (at(mark.minX - gap - w, below), false),
            (at(midX, above + step), false), (at(midX, below - step), false),
            (at(midX, mark.maxY + far), true), (at(midX, mark.minY - far - h), true),
            (at(mark.maxX + far, midY), true), (at(mark.minX - far - w, midY), true),
        ]
        func overlap(_ r: CGRect) -> CGFloat {
            let outside = r.width * r.height - area(r.intersection(bounds))
            return taken.reduce(outside * 4) { $0 + area($1.insetBy(dx: -4, dy: -4).intersection(r)) }
        }
        let scored = candidates.enumerated().map { index, entry in
            (rect: entry.0, cost: overlap(entry.0) * 1000 + busy(entry.0) + 0.004 * CGFloat(index) + (entry.1 ? 0.02 : 0))
        }
        var best = scored.min { $0.cost < $1.cost }!.rect
        best.origin.x = min(max(best.minX, bounds.minX), bounds.maxX - w)
        best.origin.y = min(max(best.minY, bounds.minY), bounds.maxY - h)
        return best
    }

    private static func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }

    /// Capsule (rayon = demi-hauteur).
    static func capsule(_ rect: CGRect) -> CGPath {
        let radius = min(rect.width, rect.height) / 2
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// Gélule « gel Aqua » en 6 couches plates : ombre 10 % 1 pt plus bas, bord débordant de 1 pt, corps low,
    /// bande mid sur les 78 % du haut, bande top à 75 % sur les 42 % du haut, reflet blanc 60 % sur la moitié haute rentrée.
    static func gel(_ size: CGSize) -> CALayer {
        let colors = CardStyle.gel
        let box = CALayer()
        box.frame = CGRect(origin: .zero, size: size)
        let full = CGRect(origin: .zero, size: size)
        func shape(_ rect: CGRect, _ color: NSColor) -> CAShapeLayer {
            let layer = CAShapeLayer()
            layer.path = capsule(rect)
            layer.fillColor = color.cgColor
            return layer
        }
        /// Capsule entière coupée net à l'horizontale : seule sa part haute (fraction de la hauteur) reste.
        func band(_ rect: CGRect, top fraction: CGFloat, _ color: NSColor) -> CALayer {
            let clip = CALayer()
            clip.frame = CGRect(x: 0, y: rect.maxY - rect.height * fraction, width: size.width, height: rect.height * fraction)
            clip.masksToBounds = true
            let inner = shape(rect.offsetBy(dx: 0, dy: -clip.frame.minY), color)
            inner.frame = CGRect(origin: .zero, size: size)
            clip.addSublayer(inner)
            return clip
        }
        box.addSublayer(shape(full.offsetBy(dx: 0, dy: -1), CardStyle.hex(0x1C1E24, 0.10)))
        box.addSublayer(shape(full.insetBy(dx: -1, dy: -1), colors.rim))
        box.addSublayer(shape(full, colors.low))
        box.addSublayer(band(full, top: 0.78, colors.mid))
        box.addSublayer(band(full, top: 0.42, colors.top.withAlphaComponent(0.75)))
        let g = max(1.5, 0.09 * size.height)
        box.addSublayer(band(full.insetBy(dx: g, dy: g), top: 0.5, NSColor(white: 1, alpha: 0.6)))
        return box
    }

    /// Texte posé sur l'écran réel avec deux halos (larges puis serrés) pour rester lisible sur n'importe quelle app.
    static func haloText(_ string: String, font: NSFont, color: NSColor, halos: [(NSColor, CGFloat)], width: CGFloat) -> CALayer {
        let front = CardView.textLayer(string, font: font, color: color, width: width, align: .left)
        let box = CALayer()
        box.frame = front.frame
        for (halo, line) in halos {
            let back = CATextLayer()
            back.string = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: halo, .strokeColor: halo,
                                                                          .strokeWidth: line / font.pointSize * 100])
            back.isWrapped = true
            back.contentsScale = front.contentsScale
            back.frame = box.bounds
            box.addSublayer(back)
        }
        front.frame = box.bounds
        box.addSublayer(front)
        return box
    }
}

/// Luminance de la capture, réduite (480 px de large) : densité sous une pilule et couleur d'encre selon le fond.
struct GrayMap {
    let width: Int, height: Int
    private let bytes: [UInt8]

    init?(jpeg: Data) {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 0 else { return nil }
        let w = 480, h = max(1, Int(CGFloat(image.height) / CGFloat(image.width) * 480))
        var buffer = [UInt8](repeating: 0, count: w * h)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        width = w
        height = h
        bytes = buffer
    }

    /// Moyenne (0..1) et écart type (0..1) de la luminance dans une zone donnée en fractions de l'écran (haut gauche).
    func stats(_ unit: CGRect) -> (mean: CGFloat, spread: CGFloat) {
        let x0 = max(0, Int(unit.minX * CGFloat(width))), x1 = min(width, Int(ceil(unit.maxX * CGFloat(width))))
        let y0 = max(0, Int(unit.minY * CGFloat(height))), y1 = min(height, Int(ceil(unit.maxY * CGFloat(height))))
        guard x1 > x0, y1 > y0 else { return (1, 0) }
        var sum = 0.0, squares = 0.0
        for y in y0..<y1 { for x in x0..<x1 { let v = Double(bytes[y * width + x]) / 255; sum += v; squares += v * v } }
        let n = Double((x1 - x0) * (y1 - y0)), mean = sum / n
        return (CGFloat(mean), CGFloat(sqrt(max(0, squares / n - mean * mean))))
    }
}

/// Marques sur l'écran réel (pièces s.*), au stylo écran : 3,5 pt, épaisseur constante, halo de sa couleur 65 % sur 12 pt.
/// Positions en pixels de capture (comme les captures que voit le modèle), tailles en points.
extension CardScene {
    private func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        local(CGPoint(x: screenRect.minX + x * pixelScale, y: screenRect.minY + y * pixelScale))
    }

    private func box(_ item: CardItem) -> CGRect? {
        guard let x = item.number("x"), let y = item.number("y"), let w = item.number("w"), let h = item.number("h") else { return nil }
        let corner = at(x, y + h)
        return CGRect(x: corner.x, y: corner.y, width: max(w * pixelScale, 2), height: max(h * pixelScale, 2))
    }

    /// Fond de l'écran réel sous une zone du calque : (luminance moyenne, densité).
    private func ground(_ rect: CGRect) -> (mean: CGFloat, spread: CGFloat) {
        guard let gray else { return (1, 0) }
        let size = root.bounds.size
        return gray.stats(CGRect(x: rect.minX / size.width, y: 1 - rect.maxY / size.height,
                                 width: rect.width / size.width, height: rect.height / size.height))
    }

    /// Recale une marque comme HeyClicky : avec find (le texte visé, tel qu'à l'écran), sur ce texte lu par l'OCR ;
    /// sinon un anneau ou un projecteur se recale sur le vrai contrôle trouvé sous sa boîte (accessibilité).
    /// Les coordonnées du modèle ne servent plus qu'à choisir l'endroit. Rien de trouvé : on garde sa boîte.
    private func snapped(_ item: CardItem) -> CardItem {
        guard let x = item.number("x"), let y = item.number("y") else { return item }
        let w = item.number("w") ?? 0, h = item.number("h") ?? 0
        let hint = CGRect(x: screenRect.minX + x * pixelScale, y: screenRect.minY + y * pixelScale, width: w * pixelScale, height: h * pixelScale)
        func moved(to found: CGRect, _ why: String) -> CardItem {
            let px = Double((found.minX - screenRect.minX) / pixelScale), py = Double((found.minY - screenRect.minY) / pixelScale)
            let pw = Double(found.width / pixelScale), ph = Double(found.height / pixelScale)
            var o = item.o
            switch item.kind {
            case "s.underline": o["x"] = px; o["w"] = pw; o["y"] = py + ph
            case "s.strike": o["x"] = px; o["w"] = pw; o["y"] = py + ph / 2
            case "s.point": o["x"] = px + pw / 2; o["y"] = py + ph / 2
            default: o["x"] = px; o["y"] = py; o["w"] = pw; o["h"] = ph
            }
            Log.write("écran : \(why), recalé de \(Int(hypot(found.midX - hint.midX, found.midY - hint.midY))) pt")
            return CardItem(kind: item.kind, o: o, beat: item.beat)
        }
        if let needle = item.string("find") {
            if let found = TextFinder.find(needle, near: hint, screen: number) { return moved(to: found, "« \(needle) » trouvé") }
            Log.write("écran : « \(needle) » introuvable")
        }
        guard ["s.ring", "s.spotlight", "s.target"].contains(item.kind), w > 0, h > 0, screenRect.contains(CGPoint(x: hint.midX, y: hint.midY)),
              let control = Aim.control(at: CGPoint(x: hint.midX, y: hint.midY), near: hint.size) else { return item }
        return moved(to: control.rect, "contrôle \(control.role)")
    }

    func draw(_ raw: CardItem) {
        let item = snapped(raw)
        drawn += 1
        var random = SeededRandom(seed: 7919 &* drawn)
        let n = item.number
        let label = item.string("label")
        switch item.kind {
        case "s.ring":
            guard let target = box(item)?.insetBy(dx: -4, dy: -4) else { return }
            pen([ScreenInk.ring(target, random: &random)])
            name(target, label)
        case "s.target": // mode guidé : la seule cible de l'étape, qui respire tant qu'on attend le clic
            guard let target = box(item)?.insetBy(dx: -4, dy: -4) else { return }
            pen([ScreenInk.ring(target, random: &random)])
            name(target, label)
            breathe(target)
            if let x = n("x"), let y = n("y"), let w = n("w"), let h = n("h") {
                Guide.shared.show(.init(rect: CGRect(x: screenRect.minX + x * pixelScale, y: screenRect.minY + y * pixelScale,
                                                  width: w * pixelScale, height: h * pixelScale),
                                     label: label ?? "la cible", hover: item.o["hover"] as? Bool == true))
            }
        case "s.frame":
            guard let area = box(item)?.insetBy(dx: -3, dy: -3) else { return }
            let radius = n("r").map { $0 + 3 } ?? (area.width > 2.5 * area.height && area.height < 60 ? area.height / 2 : 8)
            marquee(area, radius: radius)
            name(area, label)
        case "s.point":
            guard let x = n("x"), let y = n("y") else { return }
            let center = at(x, y)
            let circle = CGRect(x: center.x - 12, y: center.y - 12, width: 24, height: 24)
            pen([ScreenInk.ellipse(circle, wobble: 0.4, random: &random) + [ScreenInk.ellipse(circle, wobble: 0, random: &random)[0]]])
            dot(center, radius: 3)
            name(circle, label)
        case "s.ink", "s.arrow", "s.connect":
            var line: [CGPoint]
            if item.kind == "s.ink" {
                let raw = ((item.o["points"] as? [[NSNumber]]) ?? []).compactMap { $0.count >= 2 ? at($0[0].doubleValue, $0[1].doubleValue) : nil }
                guard raw.count >= 2 else { return }
                line = item.o["curve"] as? Bool == true ? CardView.smooth(raw) : raw
            } else {
                guard let x1 = n("x1"), let y1 = n("y1"), let x2 = n("x2"), let y2 = n("y2") else { return }
                let a = at(x1, y1), b = at(x2, y2)
                let bend = item.kind == "s.connect" ? 0.2 * hypot(b.x - a.x, b.y - a.y) : (n("bend") ?? 0) * pixelScale
                line = CardView.curve(from: a, to: b, bend: -bend)
            }
            let arrow = item.kind != "s.ink" || item.o["arrow"] as? Bool == true
            pen([line] + (arrow ? [CardView.head(line, size: 16)].compactMap { $0 } : []))
            let bounds = CGRect(x: line.map(\.x).min()!, y: line.map(\.y).min()!, width: 1, height: 1)
                .union(CGRect(x: line.map(\.x).max()!, y: line.map(\.y).max()!, width: 1, height: 1))
            taken.append(bounds.insetBy(dx: -2, dy: -2))
            let middle = line[line.count / 2]
            name(CGRect(x: middle.x - 2, y: middle.y - 2, width: 4, height: 4), label, register: false)
        case "s.underline", "s.strike":
            guard let x = n("x"), let y = n("y"), let w = n("w") else { return }
            let strike = item.kind == "s.strike"
            let a = at(x - (strike ? 2 : 0), y), b = at(x + w + (strike ? 2 : 0), y)
            let drop: CGFloat = strike ? 0 : -3
            let count = max(2, Int((b.x - a.x) / 8))
            pen([(0...count).map { index in
                let t = CGFloat(index) / CGFloat(count)
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + drop + CGFloat(random.next() * 0.6 - 0.3))
            }], width: 3)
            taken.append(CGRect(x: a.x, y: a.y + drop - 3, width: b.x - a.x, height: 6))
        case "s.check":
            guard let x = n("x"), let y = n("y") else { return }
            let c = at(x, y), s = n("size") ?? 12
            pen([[CGPoint(x: c.x - 0.6 * s, y: c.y), CGPoint(x: c.x - 0.15 * s, y: c.y - 0.5 * s), CGPoint(x: c.x + 0.7 * s, y: c.y + 0.6 * s)]])
            taken.append(CGRect(x: c.x - 0.6 * s, y: c.y - 0.6 * s, width: 1.3 * s, height: 1.2 * s))
        case "s.cross":
            guard let x = n("x"), let y = n("y") else { return }
            let c = at(x, y), s = n("size") ?? 10
            pen([[CGPoint(x: c.x - s, y: c.y + s), CGPoint(x: c.x + s, y: c.y - s)],
                 [CGPoint(x: c.x + s, y: c.y + s), CGPoint(x: c.x - s, y: c.y - s)]], separate: true)
            taken.append(CGRect(x: c.x - s, y: c.y - s, width: 2 * s, height: 2 * s))
        case "s.num":
            guard let x = n("x"), let y = n("y"), let number = item.string("n") ?? n("n").map({ String(Int($0)) }) else { return }
            let r = n("r") ?? 9, c = at(x, y)
            let badge = ScreenInk.gel(CGSize(width: 2 * r, height: 2 * r))
            badge.frame.origin = CGPoint(x: c.x - r, y: c.y - r)
            let digits = CardView.textLayer(number, font: .systemFont(ofSize: 1.15 * r, weight: .bold), color: CardStyle.ink, width: 4 * r, align: .center)
            digits.frame.origin = CGPoint(x: r - digits.frame.width / 2 + (number.allSatisfy { $0 == "1" } ? 0.6 : 0), y: r - digits.frame.height / 2 - 0.4)
            badge.addSublayer(digits)
            show(badge)
            taken.append(badge.frame)
        case "s.label":
            guard let x = n("x"), let y = n("y") else { return }
            let point = at(x, y)
            name(CGRect(x: point.x, y: point.y, width: 0, height: 0), item.string("text"), register: false)
        case "s.write":
            guard let x = n("x"), let y = n("y"), let text = item.string("text") else { return }
            let font = CardStyle.hand(n("size") ?? 24)
            let probe = CardStyle.measure(text, size: font.pointSize, width: n("w") ?? 420)
            let corner = at(x, y)
            let spot = CGRect(x: corner.x, y: corner.y - probe.height, width: probe.width, height: probe.height)
            let light = ground(spot.insetBy(dx: -8, dy: -8)).mean > 0.5
            let layer = ScreenInk.haloText(text, font: font, color: light ? CardStyle.ink : .white,
                                           halos: light ? [(NSColor(white: 1, alpha: 0.35), 7), (NSColor(white: 1, alpha: 0.85), 3)]
                                                        : [(CardStyle.hex(0x080E1E, 0.16), 7), (CardStyle.hex(0x080E1E, 0.45), 3)],
                                           width: (n("w") ?? 420) + 10)
            layer.frame.origin = CGPoint(x: spot.minX, y: corner.y - layer.frame.height)
            show(layer, characters: text.count)
            taken.append(spot)
        case "s.spotlight":
            let pad = n("pad") ?? 10, radius = n("r") ?? 14
            let path = CGMutablePath()
            path.addRect(root.bounds)
            if let hole = box(item)?.insetBy(dx: -pad, dy: -pad) {
                path.addPath(CGPath(roundedRect: hole, cornerWidth: radius, cornerHeight: radius, transform: nil))
                taken.append(hole)
            }
            let shade = CAShapeLayer()
            shade.path = path
            shade.fillRule = .evenOdd
            shade.fillColor = CardStyle.hex(0x0B0D11, n("alpha") ?? 0.84).cgColor
            root.insertSublayer(shade, at: 0) // sous toutes les marques et les photos
            pacer.queue(0.45, advance: 0.2) { start, real in Pacer.animate(shade, "opacity", duration: real, at: start) }
        case "s.sticky":
            guard let x = n("x"), let y = n("y"), let text = item.string("text") else { return }
            sticky(at: at(x, y), text: text, color: item.string("color").flatMap { CardStyle.tones[$0] } ?? CardStyle.tones["butter"]!,
                   side: n("size") ?? 170, tilt: n("tilt") ?? -2, textSize: n("textSize") ?? 22)
        default: break
        }
    }

    /// Traits au stylo écran ; une flèche se trace fût puis tête. separate = traits qui s'enchaînent sans se fondre (croix).
    private func pen(_ strokes: [[CGPoint]], width: CGFloat = 3.5, separate: Bool = false) {
        let color = CardStyle.accent
        for (index, line) in strokes.enumerated() where line.count > 1 {
            let layer = CAShapeLayer()
            let path = CGMutablePath()
            path.addLines(between: line)
            layer.path = path
            layer.strokeColor = color.cgColor
            layer.fillColor = nil
            layer.lineWidth = width
            layer.lineCap = .round
            layer.lineJoin = .round
            layer.shadowColor = color.cgColor
            layer.shadowOpacity = 0.65
            layer.shadowRadius = 12
            layer.shadowOffset = .zero
            root.addSublayer(layer)
            let length = Sketch.length([line])
            let head = index > 0 && !separate && length < 40
            let duration = head ? 0.16 : Pacer.penDuration(length)
            pacer.queue(duration, advance: index + 1 < strokes.count ? duration : duration * 0.7) { start, real in
                Pacer.animate(layer, "strokeEnd", duration: real, at: start, curve: Pacer.penCurve)
            }
        }
    }

    /// Halo doux qui va et vient (1,2 s, sans rebond ni changement de taille) : « c'est ici que tu cliques ».
    private func breathe(_ area: CGRect) {
        let halo = CAShapeLayer()
        let ring = area.insetBy(dx: -6, dy: -6)
        halo.path = CGPath(roundedRect: ring, cornerWidth: min(ring.height / 2, 14), cornerHeight: min(ring.height / 2, 14), transform: nil)
        halo.fillColor = CardStyle.accent.withAlphaComponent(0.10).cgColor
        halo.strokeColor = CardStyle.accent.withAlphaComponent(0.5).cgColor
        halo.lineWidth = 6
        halo.shadowColor = CardStyle.accent.cgColor
        halo.shadowOpacity = 0.8
        halo.shadowRadius = 14
        halo.shadowOffset = .zero
        halo.opacity = 0
        root.addSublayer(halo)
        pacer.queue(0.5, advance: 0) { start, _ in
            let wave = CABasicAnimation(keyPath: "opacity")
            wave.fromValue = 0.15
            wave.toValue = 0.75
            wave.duration = 1.2
            wave.autoreverses = true
            wave.repeatCount = .infinity
            wave.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            wave.beginTime = start
            wave.fillMode = .backwards
            halo.opacity = 0.15
            halo.add(wave, forKey: "breathe")
        }
    }

    private func dot(_ center: CGPoint, radius: CGFloat) {
        let layer = CAShapeLayer()
        layer.path = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
        layer.fillColor = CardStyle.accent.cgColor
        layer.shadowColor = CardStyle.accent.cgColor
        layer.shadowOpacity = 0.65
        layer.shadowRadius = 12
        layer.shadowOffset = .zero
        root.addSublayer(layer)
        pacer.queue(0.2, advance: 0.08) { start, real in Pacer.animate(layer, "opacity", duration: real, at: start) }
    }

    /// Une zone : teinte de l'encre à 7 % et pointillés 8/5, ouverte depuis le coin haut gauche comme une sélection (0,55 s).
    private func marquee(_ area: CGRect, radius: CGFloat) {
        let holder = CALayer()
        holder.anchorPoint = CGPoint(x: 0, y: 1)
        holder.frame = area
        let shape = CAShapeLayer()
        shape.frame = holder.bounds
        shape.path = CGPath(roundedRect: holder.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        shape.fillColor = CardStyle.accent.withAlphaComponent(0.07).cgColor
        shape.strokeColor = CardStyle.accent.cgColor
        shape.lineWidth = 2.5
        shape.lineDashPattern = [8, 5]
        shape.shadowColor = CardStyle.accent.cgColor
        shape.shadowOpacity = 0.4
        shape.shadowRadius = 6
        shape.shadowOffset = .zero
        holder.addSublayer(shape)
        root.addSublayer(holder)
        pacer.queue(0.55, advance: 0.4) { start, real in
            Pacer.animate(holder, "transform.scale", duration: real, at: start, curve: CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.3, 1))
            Pacer.animate(holder, "opacity", duration: min(real, 0.2), at: start)
        }
        taken.append(area)
    }

    /// Nomme une marque d'une pilule placée là où elle gêne le moins (sur l'écran réel aussi : les zones chargées coûtent).
    private func name(_ mark: CGRect, _ text: String?, register: Bool = true) {
        if register { taken.append(mark) }
        guard let text, !text.isEmpty else { return }
        let size: CGFloat = 12
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let pill = CGSize(width: min(textWidth + size * 1.9, root.bounds.width / 2), height: size * 1.9)
        let spot = ScreenInk.place(pill, near: mark, avoiding: taken, in: root.bounds.insetBy(dx: 4, dy: 4),
                                   busy: { [weak self] in min(1, (self?.ground($0).spread ?? 0) * 3) })
        taken.append(spot)
        let gel = ScreenInk.gel(pill)
        gel.frame.origin = spot.origin
        let words = CardView.textLayer(text, font: font, color: CardStyle.ink, width: pill.width - size * 0.8, align: .center)
        words.truncationMode = .end
        words.frame = CGRect(x: size * 0.4, y: (pill.height - words.frame.height) / 2 - 0.5, width: pill.width - size * 0.8, height: words.frame.height)
        gel.addSublayer(words)
        show(gel)
    }

    /// Apparition d'un bloc (pilule, pastille, post-it) ou d'un texte écrit de gauche à droite.
    private func show(_ layer: CALayer, characters: Int? = nil) {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        func sharpen(_ layer: CALayer) { layer.contentsScale = scale; layer.sublayers?.forEach(sharpen) }
        sharpen(layer)
        root.addSublayer(layer)
        guard let characters else {
            pacer.queue(0.25, advance: 0.12) { start, real in Pacer.animate(layer, "opacity", duration: real, at: start) }
            return
        }
        let mask = CALayer()
        mask.anchorPoint = CGPoint(x: 0, y: 0.5)
        mask.frame = layer.bounds.insetBy(dx: -8, dy: -8)
        mask.backgroundColor = NSColor.black.cgColor
        layer.mask = mask
        let count = Double(characters)
        pacer.queue(0.4 + 0.015 * count, advance: (0.35 + 0.012 * count) * 0.7) { start, real in
            Pacer.animate(mask, "transform.scale.x", duration: real, at: start)
        }
    }

    /// Post-it carré : coin bas droit coupé de 24 et replié, penché, double ombre, scotch en haut, texte manuscrit en haut à gauche.
    private func sticky(at corner: CGPoint, text: String, color: NSColor, side: CGFloat, tilt: CGFloat, textSize: CGFloat) {
        let frame = CGRect(x: corner.x, y: corner.y - side, width: side, height: side)
        let note = CALayer()
        note.frame = frame
        let paper = CGMutablePath()
        paper.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: side - 24, y: 0), CGPoint(x: side, y: 24),
                                 CGPoint(x: side, y: side), CGPoint(x: 0, y: side)])
        paper.closeSubpath()
        for (offset, opacity) in [(CGFloat(3), Float(0.07)), (1, 0.08)] {
            let shadow = CAShapeLayer()
            shadow.path = paper
            shadow.fillColor = NSColor.clear.cgColor
            shadow.shadowPath = paper
            shadow.shadowColor = CardStyle.hex(0x1C1E24).cgColor
            shadow.shadowOpacity = opacity
            shadow.shadowRadius = offset
            shadow.shadowOffset = CGSize(width: 0, height: -offset)
            note.addSublayer(shadow)
        }
        let body = CAShapeLayer()
        body.path = paper
        body.fillColor = color.cgColor
        note.addSublayer(body)
        let fold = CAShapeLayer()
        let flap = CGMutablePath()
        flap.addLines(between: [CGPoint(x: side - 24, y: 0), CGPoint(x: side, y: 24), CGPoint(x: side - 24, y: 24)])
        flap.closeSubpath()
        fold.path = flap
        fold.fillColor = NSColor(white: 0, alpha: 0.12).cgColor
        note.addSublayer(fold)
        let tape = CALayer()
        tape.frame = CGRect(x: side * 0.3, y: side - 10, width: side * 0.4, height: 20)
        tape.backgroundColor = NSColor(white: 1, alpha: 0.55).cgColor
        tape.setAffineTransform(CGAffineTransform(rotationAngle: 2 * .pi / 180))
        note.addSublayer(tape)
        let words = CardView.textLayer(text, font: CardStyle.hand(textSize), color: CardStyle.ink, width: side - 32, align: .left)
        words.frame = CGRect(x: 16, y: max(8, side - 40 - min(words.frame.height, side - 50) + textSize * 0.9),
                             width: side - 32, height: min(words.frame.height, side - 50))
        note.addSublayer(words)
        note.setAffineTransform(CGAffineTransform(rotationAngle: tilt * .pi / 180))
        show(note)
        taken.append(frame)
    }
}
