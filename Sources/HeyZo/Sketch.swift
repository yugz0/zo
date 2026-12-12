import CoreGraphics
import Foundation

/// Hasard reproductible : le même dessin tremble toujours de la même façon (pas de scintillement).
struct SeededRandom {
    private var state: UInt32
    init(seed: Int) { state = UInt32(truncatingIfNeeded: seed &* 2_654_435_761) | 1 }
    mutating func next() -> Double {
        state = state &* 1_664_525 &+ 1_013_904_223
        return Double(state) / Double(UInt32.max)
    }
    mutating func sign() -> Double { next() < 0.5 ? -1 : 1 }
}

/// Géométrie « main levée » : chaque forme est une liste de traits (polylignes), dessinés dans l'ordre.
enum Sketch {
    typealias Stroke = [CGPoint]

    /// Cercle qui dépasse un peu son départ (1,06 tour), rayon qui ondule et dérive légèrement.
    static func circle(center: CGPoint, rx: CGFloat, ry: CGFloat, random: inout SeededRandom) -> Stroke {
        let count = max(28, Int((rx + ry) / 2.2))
        let start = random.next() * 2 * .pi
        let phase1 = random.next() * 2 * .pi, phase2 = random.next() * 2 * .pi
        let drift = 0.02 * random.sign()
        return (0...count).map { index in
            let t = Double(index) / Double(count)
            let angle = start + t * 2 * .pi * 1.06
            let wobble = 1 + 0.018 * sin(2 * angle + phase1) + 0.012 * sin(3 * angle + phase2) + drift * t
            return CGPoint(x: center.x + rx * wobble * cos(angle), y: center.y + ry * wobble * sin(angle))
        }
    }

    /// Segment légèrement bombé d'un côté (3 % de sa longueur, entre 2 et 7 points).
    static func bowedLine(from a: CGPoint, to b: CGPoint, random: inout SeededRandom) -> Stroke {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0 else { return [a, b] }
        let bow = (length < 24 ? length * 0.03 : min(max(length * 0.03, 2), 7)) * (0.6 + 0.4 * random.next()) * random.sign()
        let normal = CGPoint(x: -(b.y - a.y) / length, y: (b.x - a.x) / length)
        let control = CGPoint(x: (a.x + b.x) / 2 + normal.x * bow, y: (a.y + b.y) / 2 + normal.y * bow)
        return quadratic(a, control, b, steps: max(8, Int(length / 12)))
    }

    /// Cadre : quatre bords bombés tracés d'une traite depuis le coin haut gauche.
    static func box(_ rect: CGRect, random: inout SeededRandom) -> Stroke {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
                       CGPoint(x: rect.minX + 3, y: rect.minY - 1)]
        var stroke: Stroke = []
        for index in 0..<4 { stroke += bowedLine(from: corners[index], to: corners[index + 1], random: &random).dropFirst(index == 0 ? 0 : 1) }
        return stroke
    }

    /// Flèche : tige un peu courbe, puis tête en chevron de 16 points à ±π/7.
    static func arrow(from a: CGPoint, to b: CGPoint, random: inout SeededRandom) -> [Stroke] {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 1 else { return [] }
        let bend = min(length * 0.12, 40) * random.sign()
        let normal = CGPoint(x: -(b.y - a.y) / length, y: (b.x - a.x) / length)
        let control = CGPoint(x: (a.x + b.x) / 2 + normal.x * bend, y: (a.y + b.y) / 2 + normal.y * bend)
        let shaft = quadratic(a, control, b, steps: max(12, Int(length / 10)))
        let direction = atan2(b.y - control.y, b.x - control.x)
        let wing = { (offset: Double) in CGPoint(x: b.x - 16 * cos(direction + offset), y: b.y - 16 * sin(direction + offset)) }
        return [shaft, [wing(.pi / 7), b, wing(-.pi / 7)]]
    }

    static func check(at point: CGPoint, size: CGFloat) -> Stroke {
        [CGPoint(x: point.x - size * 0.5, y: point.y), CGPoint(x: point.x - size * 0.1, y: point.y + size * 0.4),
         CGPoint(x: point.x + size * 0.55, y: point.y - size * 0.5)]
    }

    static func cross(at point: CGPoint, size: CGFloat, random: inout SeededRandom) -> [Stroke] {
        let half = size / 2
        return [bowedLine(from: CGPoint(x: point.x - half, y: point.y - half), to: CGPoint(x: point.x + half, y: point.y + half), random: &random),
                bowedLine(from: CGPoint(x: point.x + half, y: point.y - half), to: CGPoint(x: point.x - half, y: point.y + half), random: &random)]
    }

    static func length(_ strokes: [Stroke]) -> CGFloat {
        strokes.reduce(0) { total, stroke in
            total + zip(stroke, stroke.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        }
    }

    /// Durée d'un trait, en unités d'une capture de 1280 de large : longue forme = trait plus long, borné.
    static func drawDuration(length: CGFloat, screenWidth: CGFloat) -> Double {
        let units = Double(length) * 1280 / Double(max(screenWidth, 1))
        return min(max(0.25 + units / 1400, 0.3), 1.4)
    }

    private static func quadratic(_ a: CGPoint, _ control: CGPoint, _ b: CGPoint, steps: Int) -> Stroke {
        (0...steps).map { index in
            let t = CGFloat(index) / CGFloat(steps), u = 1 - t
            return CGPoint(x: u * u * a.x + 2 * u * t * control.x + t * t * b.x,
                           y: u * u * a.y + 2 * u * t * control.y + t * t * b.y)
        }
    }
}
