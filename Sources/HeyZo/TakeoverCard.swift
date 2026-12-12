import SwiftUI

/// Carte d'accord dans l'encoche (DriveConsentNotchSurface chez HeyClicky) : ce que Zo propose, Approuver ou Pas maintenant.
/// La fenêtre d'encoche n'active pas l'app : l'app que Zo va conduire garde son clavier.
struct TakeoverConsentView: View {
    @ObservedObject var takeover: TakeoverModel
    let barHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.frame(height: barHeight - 4)
            Text(takeover.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(2)
            Text(takeover.line).font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(2)
            HStack(spacing: 8) {
                ZoButton(action: { takeover.onAnswer(true) }) { s in
                    Label("Approuver", systemImage: "checkmark").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(s.pressed ? 0.8 : s.hover ? 1 : 0.92)))
                        .zoRing(s.focused, Capsule())
                }
                ZoChip(title: "Pas maintenant", symbol: "xmark") { takeover.onAnswer(false) }
                Spacer(minLength: 4)
                Text("ou dis oui").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(.horizontal, 18).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Bandeau pendant la conduite : « Zo conduit, ne touche pas la souris », la touche esc, puis « À toi. ».
struct TakeoverBannerView: View {
    @ObservedObject var takeover: TakeoverModel
    let barHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: barHeight - 2)
            HStack(spacing: 8) {
                Image(systemName: takeover.phase == .ended ? "hand.raised" : "cursorarrow.motionlines")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                Text(takeover.banner).font(.system(size: 12, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.4), value: takeover.banner)
                Spacer(minLength: 4)
                if takeover.phase == .driving {
                    Text("esc").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.45), lineWidth: 1))
                    Text("pour arrêter").font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(.horizontal, 18)
            .frame(maxHeight: .infinity)
        }
    }
}
