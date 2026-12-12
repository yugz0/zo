import AppKit
import ScreenCaptureKit
import Vision

/// Texte visible de chaque écran (OCR Vision local, pleine résolution), lu en fond pendant que le modèle réfléchit.
/// Une marque qui nomme son texte (option find) se recale dessus au pixel près : le modèle donne l'idée et une position
/// approximative, l'écran donne la position exacte. Même principe que HeyClicky, qui recale la boîte du modèle sur le vrai contrôle.
enum TextFinder {
    private struct Line {
        let text: String
        let rect: CGRect // bureau, points, haut gauche
        let box: (Range<String.Index>) -> CGRect?
    }

    private static let lock = NSLock()
    private static var lines: [Int: [Line]] = [:]
    private static var groups: [Int: DispatchGroup] = [:]
    private static var generation = 0

    /// Lance la lecture de tous les écrans de la question (écran n = snapshot.number). Appelé juste après les captures.
    @MainActor static func prepare(_ snapshots: [ScreenSnapshot]) {
        lock.lock()
        generation += 1
        let current = generation
        lines = [:]
        groups = [:]
        let targets = snapshots.compactMap { snapshot -> (Int, CGDirectDisplayID, CGRect, CGFloat, DispatchGroup)? in
            guard let id = snapshot.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            let group = DispatchGroup()
            group.enter()
            groups[snapshot.number] = group
            return (snapshot.number, id, Desktop.rect(of: snapshot.screen), snapshot.screen.backingScaleFactor, group)
        }
        lock.unlock()
        let started = Date()
        for (number, display, rect, scale, group) in targets {
            capture(display: display, size: CGSize(width: rect.width * scale, height: rect.height * scale)) { image in
                let found = image.map { read($0, in: rect) } ?? []
                lock.lock()
                if generation == current { lines[number] = found }
                lock.unlock()
                Log.write("écran \(number) : \(found.count) lignes de texte lues en \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
                group.leave()
            }
        }
    }

    /// Le texte `needle` sur l'écran `screen`, au plus près de `hint` (bureau, points). Attend la lecture au plus 0,8 s.
    static func find(_ needle: String, near hint: CGRect, screen: Int) -> CGRect? {
        lock.lock()
        let group = groups[screen]
        lock.unlock()
        _ = group?.wait(timeout: .now() + 0.8)
        lock.lock()
        let all = lines[screen] ?? []
        lock.unlock()
        let wanted = needle.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard wanted.count >= 2 else { return nil }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

        var candidates = all.compactMap { line in line.text.range(of: wanted, options: options).flatMap(line.box) }
        if candidates.isEmpty {
            // Texte sur plusieurs lignes : les lignes entièrement contenues dans le texte cherché, empilées, forment un bloc.
            let parts = all.filter { $0.text.count >= 4 && wanted.range(of: $0.text, options: options) != nil }
                .sorted { $0.rect.minY < $1.rect.minY }
            var blocks: [CGRect] = []
            for part in parts {
                if let last = blocks.last, part.rect.minY - last.maxY < part.rect.height * 1.2,
                   part.rect.minX < last.maxX, part.rect.maxX > last.minX {
                    blocks[blocks.count - 1] = last.union(part.rect)
                } else {
                    blocks.append(part.rect)
                }
            }
            candidates = blocks
        }
        let center = CGPoint(x: hint.midX, y: hint.midY)
        return candidates.min { hypot($0.midX - center.x, $0.midY - center.y) < hypot($1.midX - center.x, $1.midY - center.y) }
    }

    private static func capture(display: CGDirectDisplayID, size: CGSize, done: @escaping (CGImage?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            guard let content, let target = content.displays.first(where: { $0.displayID == display }) else { return done(nil) }
            let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            configuration.showsCursor = false
            SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: target, excludingApplications: own, exceptingWindows: []),
                                             configuration: configuration) { image, _ in done(image) }
        }
    }

    private static func read(_ image: CGImage, in rect: CGRect) -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["fr-FR", "en-US"]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        func desktop(_ b: CGRect) -> CGRect {
            CGRect(x: rect.minX + b.minX * rect.width, y: rect.minY + (1 - b.maxY) * rect.height,
                   width: b.width * rect.width, height: b.height * rect.height)
        }
        return (request.results ?? []).compactMap { observation in
            guard let best = observation.topCandidates(1).first else { return nil }
            return Line(text: best.string, rect: desktop(observation.boundingBox)) { range in
                (try? best.boundingBox(for: range)).map { desktop($0.boundingBox) }
            }
        }
    }
}
