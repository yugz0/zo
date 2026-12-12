import SwiftUI

/// États d'un bouton du panneau : survol, pressé, focus clavier (voir la page Atomes du fichier de design).
struct ZoButtonState {
    var hover = false
    var pressed = false
    var focused = false
    /// Survol ou pressé : le texte monte d'un cran.
    var active: Bool { hover || pressed }
}

/// Bouton du panneau : suit le survol, le pressé (échelle 0,96, retour en 150 ms) et le focus clavier, et laisse l'étiquette se dessiner selon l'état.
struct ZoButton<Label: View>: View {
    var pressScale: CGFloat = 0.96
    let action: () -> Void
    @ViewBuilder let label: (ZoButtonState) -> Label
    @State private var hover = false
    @State private var pressed = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            label(ZoButtonState(hover: hover, pressed: pressed, focused: focused))
                .scaleEffect(pressed ? pressScale : 1)
        }
        .buttonStyle(ZoPressTracker(pressed: $pressed))
        .onHover { hover = $0 }
        .focused($focused)
        .focusEffectDisabled()
        .animation(.easeOut(duration: 0.15), value: hover)
        .animation(.easeOut(duration: 0.15), value: pressed)
    }
}

private struct ZoPressTracker: ButtonStyle {
    @Binding var pressed: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onChange(of: configuration.isPressed) { _, value in pressed = value }
    }
}

extension View {
    /// Anneau de focus clavier : 2 pt en encre, décalé de 2.
    func zoRing<S: Shape>(_ on: Bool, _ shape: S) -> some View {
        overlay(shape.stroke(ZoStyle.ink.opacity(0.9), lineWidth: 2).padding(-2).opacity(on ? 1 : 0))
    }
}

/// Pastille secondaire : fond blanc à 8 %, 12 % au survol, 15 % pressé.
struct ZoChip: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        ZoButton(action: action) { s in
            Label(title, systemImage: symbol).font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(s.active ? 1 : 0.8))
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(s.pressed ? 0.15 : s.hover ? 0.12 : 0.08)))
                .zoRing(s.focused, Capsule())
        }
    }
}

/// Lien texte en encre : souligné au survol, atténué pressé.
struct ZoLink: View {
    let title: String
    let action: () -> Void

    var body: some View {
        ZoButton(pressScale: 1, action: action) { s in
            Text(title).font(.system(size: 11)).underline(s.hover).foregroundStyle(ZoStyle.ink)
                .opacity(s.pressed ? 0.65 : 1)
        }
    }
}

extension View {
    /// Fondu en haut (et un peu en bas) d'une zone qui défile : le contenu s'efface sous la barre au lieu d'être coupé net.
    func zoFade(top: CGFloat = 26, bottom: CGFloat = 16) -> some View {
        mask(VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: top)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: bottom)
        })
    }
}
