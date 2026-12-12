import SwiftUI

/// Personnages de Zo : des packs dessinés ici (forme en boules fondues, couleurs du corps, du halo et des yeux).
/// Le nuage givré reste celui par défaut ; le choix se fait dans Réglages, Général.
struct Mascot: Identifiable, Equatable {
    let id: String
    let name: String
    /// Boules du corps (x, y, rayon) dans une boîte de 240, et le pavé qui les soude.
    let circles: [[CGFloat]]
    let core: CGRect
    /// Centre du reflet blanc en haut du corps.
    let shine: CGPoint
    let body: Color
    let glow: Color
    /// Dégradé des yeux, du haut vers le bas.
    let eyes: [Color]

    static let all: [Mascot] = [
        Mascot(id: "nuage", name: "Nuage givré",
               circles: [[115, 93, 43], [163, 111, 39], [156, 155, 31], [107, 155, 35], [72, 126, 34]], core: CGRect(x: 80, y: 100, width: 80, height: 65), shine: CGPoint(x: 108, y: 78),
               body: Color(red: 0.97, green: 0.965, blue: 0.95), glow: Color(red: 0.937, green: 0.024, blue: 0.024),
               eyes: [Color(red: 0.62, green: 0.016, blue: 0.016), Color(red: 0.937, green: 0.024, blue: 0.024), Color(red: 0.96, green: 0.3, blue: 0.3)]),
        Mascot(id: "galet", name: "Galet",
               circles: [[92, 145, 48], [148, 145, 48], [120, 118, 52]], core: CGRect(x: 75, y: 120, width: 90, height: 70), shine: CGPoint(x: 112, y: 96),
               body: Color(red: 0.78, green: 0.75, blue: 0.7), glow: Color(red: 0.95, green: 0.62, blue: 0.15),
               eyes: [Color(red: 0.45, green: 0.25, blue: 0.02), Color(red: 0.9, green: 0.55, blue: 0.08), Color(red: 1, green: 0.8, blue: 0.4)]),
        Mascot(id: "goutte", name: "Goutte",
               circles: [[120, 148, 56], [120, 98, 34], [120, 70, 18], [120, 52, 9]], core: CGRect(x: 92, y: 90, width: 56, height: 60), shine: CGPoint(x: 112, y: 84),
               body: Color(red: 0.62, green: 0.82, blue: 1), glow: Color(red: 0.1, green: 0.45, blue: 0.95),
               eyes: [Color(red: 0.02, green: 0.15, blue: 0.4), Color(red: 0.06, green: 0.3, blue: 0.75), Color(red: 0.4, green: 0.6, blue: 1)]),
        Mascot(id: "braise", name: "Braise",
               circles: [[120, 150, 52], [96, 112, 30], [146, 104, 26], [122, 78, 20], [104, 66, 10]], core: CGRect(x: 82, y: 105, width: 76, height: 60), shine: CGPoint(x: 96, y: 98),
               body: Color(red: 1, green: 0.58, blue: 0.2), glow: Color(red: 1, green: 0.25, blue: 0.05),
               eyes: [Color(red: 0.45, green: 0.12, blue: 0), Color(red: 0.95, green: 0.85, blue: 0.2), Color(red: 1, green: 1, blue: 0.75)]),
    ]

    /// Le pack choisi, le nuage si l'identifiant est inconnu (fonction pure, testée).
    static func named(_ id: String) -> Mascot { all.first { $0.id == id } ?? all[0] }
}

/// Le personnage de Zo dessiné (par défaut le nuage givré, même forme que FrostCloud.tsx du site).
/// Presque immobile : il respire à peine, cligne des yeux et regarde à gauche puis à droite.
/// `lively` : petit rebond et balancement (état « Zo parle ou réfléchit »). `eyes` : couleur imposée (erreur en orange).
struct ZoCloud: View {
    var size: CGFloat
    var lively = false
    var eyes: Color? = nil
    /// Pour l'aperçu des Réglages ; sinon le pack choisi.
    var mascot: Mascot? = nil
    @AppStorage("mascot") private var chosen = "nuage"

    private var pack: Mascot { mascot ?? Mascot.named(chosen) }
    private var accent: Color { eyes ?? pack.glow }
    // Regard : position x des yeux dans la boucle de 7 s (temps normalisé, décalage).
    private static let glance: [(Double, CGFloat)] = [(0, 0), (0.12, 0), (0.2, -11), (0.36, -11), (0.46, 0), (0.56, 12), (0.74, 12), (0.84, 0), (1, 0)]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { gc, canvasSize in
                draw(&gc, canvasSize, t)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Zo, \(pack.name.lowercased())")
    }

    private func fillBody(_ layer: inout GraphicsContext, _ color: Color, grow: CGFloat = 0) {
        for c in pack.circles {
            let (x, y, r) = (c[0], c[1], c[2] + grow)
            layer.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)), with: .color(color))
        }
        layer.fill(Path(pack.core.insetBy(dx: -grow, dy: -grow)), with: .color(color))
    }

    private func draw(_ gc: inout GraphicsContext, _ canvasSize: CGSize, _ t: TimeInterval) {
        let k = min(canvasSize.width, canvasSize.height) / 240
        var g = gc
        g.scaleBy(x: k, y: k)
        // Ombre au sol.
        g.drawLayer { l in
            l.addFilter(.blur(radius: 5))
            l.fill(Path(ellipseIn: CGRect(x: 62, y: 203, width: 116, height: 14)), with: .color(accent.opacity(0.4)))
        }
        // Mouvement du corps.
        let bob: CGFloat = lively ? CGFloat(-abs(sin(t * 4.5))) * 14 : 0
        let sway: Double = lively ? sin(t * 2.2) * 5 : 0
        let breath = 1 + 0.01 * sin(t * 2 * .pi / 4)
        g.translateBy(x: 120, y: 205 + bob)
        g.rotate(by: .degrees(sway))
        g.scaleBy(x: breath, y: breath)
        g.translateBy(x: -120, y: -205)
        // Halo rouge diffus.
        g.drawLayer { l in
            l.addFilter(.blur(radius: 9))
            fillBody(&l, accent.opacity(0.18), grow: 2)
        }
        // Liseré rouge puis corps givré : mêmes boules fondues (flou puis seuil sur l'opacité).
        for (grow, color) in [(CGFloat(1.4), accent.opacity(0.5)), (0, pack.body)] {
            g.drawLayer { l in
                l.addFilter(.alphaThreshold(min: 0.5, color: color))
                l.addFilter(.blur(radius: 3.5))
                fillBody(&l, .white, grow: grow)
            }
        }
        // Reflet en haut, ventre teinté de rouge.
        g.drawLayer { l in
            l.addFilter(.blur(radius: 5))
            l.fill(Path(ellipseIn: CGRect(x: pack.shine.x - 30, y: pack.shine.y - 12, width: 60, height: 24)), with: .color(.white.opacity(0.8)))
        }
        g.drawLayer { l in
            l.addFilter(.blur(radius: 12))
            l.fill(Path(ellipseIn: CGRect(x: 66, y: 150, width: 108, height: 36)), with: .color(accent.opacity(0.13)))
        }
        // Yeux : regard à gauche et à droite, clignement.
        let phase = (t / 7).truncatingRemainder(dividingBy: 1)
        let dx = Self.interpolate(Self.glance, phase)
        let blinkPhase = (t / 3.4).truncatingRemainder(dividingBy: 1)
        let blink = Self.interpolate([(0, 1), (0.9, 1), (0.94, 0.08), (0.98, 1), (1, 1)], blinkPhase)
        g.translateBy(x: dx, y: 122)
        g.scaleBy(x: 1, y: blink)
        g.translateBy(x: 0, y: -122)
        for x in [96.5, 127.5] as [CGFloat] {
            let eye = Path(roundedRect: CGRect(x: x, y: 106, width: 18, height: 31), cornerRadius: 9)
            let stops = eyes.map { [$0.opacity(0.7), $0, $0.opacity(0.75)] } ?? pack.eyes
            g.fill(eye, with: .linearGradient(Gradient(stops: [.init(color: stops[0], location: 0),
                                                                .init(color: stops[1], location: 0.3),
                                                                .init(color: stops[2], location: 1)]),
                                              startPoint: CGPoint(x: x, y: 106), endPoint: CGPoint(x: x, y: 137)))
        }
    }

    private static func interpolate(_ keys: [(Double, CGFloat)], _ t: Double) -> CGFloat {
        for index in 1..<keys.count where t <= keys[index].0 {
            let (t0, v0) = keys[index - 1], (t1, v1) = keys[index]
            let f = t1 == t0 ? 1 : CGFloat((t - t0) / (t1 - t0))
            return v0 + (v1 - v0) * f
        }
        return keys.last?.1 ?? 0
    }
}

/// Icône de marque d'un connecteur : tuile dessinée à la main (Calendrier, Rappels, Safari, Notion), à remplacer par les logos officiels.
struct ConnectorLogo: View {
    let kind: ConnectorKind
    var size: CGFloat = 26

    var body: some View {
        let radius = size * 0.27
        ZStack {
            switch kind {
            case .calendar:
                Color.white
                VStack(spacing: 0) {
                    Color(red: 1, green: 0.23, blue: 0.19).frame(height: size * 0.3)
                        .overlay(Text("SAM").font(.system(size: size * 0.2, weight: .bold)).foregroundStyle(.white))
                    Text("\(Calendar.current.component(.day, from: Date()))")
                        .font(.system(size: size * 0.58, weight: .light)).foregroundStyle(Color(white: 0.11))
                        .frame(maxHeight: .infinity)
                }
            case .reminders:
                Color.white
                VStack(spacing: size * 0.12) {
                    ForEach([Color.orange, Color.blue, Color.red], id: \.self) { color in
                        HStack(spacing: size * 0.12) {
                            Circle().fill(color).frame(width: size * 0.2, height: size * 0.2)
                            Rectangle().fill(Color(white: 0.82)).frame(height: 1.5)
                        }
                    }
                }
                .padding(.horizontal, size * 0.2)
            case .launcher:
                LinearGradient(colors: [Color(red: 0.35, green: 0.78, blue: 0.98), Color(red: 0.04, green: 0.52, blue: 1)], startPoint: .top, endPoint: .bottom)
                Circle().stroke(.white, lineWidth: 1.4).frame(width: size * 0.78, height: size * 0.78)
                Image(systemName: "location.north.fill").font(.system(size: size * 0.42)).foregroundStyle(.white)
                    .rotationEffect(.degrees(45))
            case .notion:
                Color.white
                RoundedRectangle(cornerRadius: size * 0.1).stroke(.black, lineWidth: 1.6).frame(width: size * 0.7, height: size * 0.7)
                Text("N").font(.system(size: size * 0.5, weight: .bold, design: .serif)).foregroundStyle(.black)
            default:
                Color(white: 0.1)
                Image(systemName: kind.symbol).font(.system(size: size * 0.42)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
    }
}
