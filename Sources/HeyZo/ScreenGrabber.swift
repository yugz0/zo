import AppKit
import ScreenCaptureKit

/// Une capture d'un écran, réduite à 1280 px de large, sans les fenêtres de Hey Zo.
/// `number` = écran 1 (celui sous la souris), écran 2, etc., tel que le modèle le voit.
struct ScreenSnapshot {
    let jpegData: Data
    let pixelWidth: Int
    let pixelHeight: Int
    let screen: NSScreen
    var number = 1
}

/// Coordonnées communes à tout le bureau, en points, origine en haut à gauche de l'écran principal, y vers le bas.
/// L'overlay les utilise pour que la flèche passe d'un écran à l'autre.
enum Desktop {
    private static var top: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }
    static func rect(of screen: NSScreen) -> CGRect {
        CGRect(x: screen.frame.minX, y: top - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
    }
    static var mouse: CGPoint { CGPoint(x: NSEvent.mouseLocation.x, y: top - NSEvent.mouseLocation.y) }
}

enum ScreenGrabber {
    static let maximumDimension = 1280

    static func screenUnderCursor() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Tous les écrans en parallèle ; l'écran de la demande passe en premier (écran 1).
    static func captureAll(primary: NSScreen) async throws -> [ScreenSnapshot] {
        let screens = [primary] + NSScreen.screens.filter { $0 != primary }
        return try await withThrowingTaskGroup(of: ScreenSnapshot.self) { group in
            for (index, screen) in screens.enumerated() {
                group.addTask {
                    var snapshot = try await capture(screen: screen)
                    snapshot.number = index + 1
                    return snapshot
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }.sorted { $0.number < $1.number }
        }
    }

    /// `sourceRect` (points locaux à l'écran, origine en haut à gauche) = loupe sur une zone, à pleine résolution.
    static func capture(screen: NSScreen, sourceRect: CGRect? = nil) async throws -> ScreenSnapshot {
        let (display, filter) = try await source(for: screen)

        let configuration = SCStreamConfiguration()
        let aspectRatio = CGFloat(display.width) / CGFloat(display.height)
        if let sourceRect, sourceRect.width > 1, sourceRect.height > 1 {
            configuration.sourceRect = sourceRect
            let scale = min(screen.backingScaleFactor, CGFloat(maximumDimension) / max(sourceRect.width, sourceRect.height))
            configuration.width = Int(sourceRect.width * scale)
            configuration.height = Int(sourceRect.height * scale)
        } else if display.width >= display.height {
            configuration.width = maximumDimension
            configuration.height = Int(CGFloat(maximumDimension) / aspectRatio)
        } else {
            configuration.height = maximumDimension
            configuration.width = Int(CGFloat(maximumDimension) * aspectRatio)
        }
        configuration.showsCursor = true

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard let jpegData = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw GrabError.encodingFailed
        }
        return ScreenSnapshot(jpegData: jpegData, pixelWidth: configuration.width, pixelHeight: configuration.height, screen: screen)
    }

    /// Zone choisie pour un envoi à une autre app : PNG pleine résolution Retina, sans curseur ni fenêtres de Zo.
    /// Plafond de 4096 px sur le grand côté (HeyClicky n'en a pas ; un plein écran 5K pèserait 20 à 40 Mo).
    static func captureRegionPNG(screen: NSScreen, localRect: CGRect) async throws -> Data {
        let (_, filter) = try await source(for: screen)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = localRect
        let scale = min(screen.backingScaleFactor, 4096 / max(localRect.width, localRect.height, 1))
        configuration.width = max(1, Int(localRect.width * scale))
        configuration.height = max(1, Int(localRect.height * scale))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw GrabError.encodingFailed }
        return png
    }

    /// L'écran voulu, sans nos propres fenêtres (overlay, encoche, sélection) : le modèle ne se voit pas lui-même.
    private static func source(for screen: NSScreen) async throws -> (SCDisplay, SCContentFilter) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayIdentifier = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        guard let display = content.displays.first(where: { $0.displayID == displayIdentifier }) ?? content.displays.first else {
            throw GrabError.noDisplay
        }
        let ownApplications = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        return (display, SCContentFilter(display: display, excludingApplications: ownApplications, exceptingWindows: []))
    }

    enum GrabError: Error { case noDisplay, encodingFailed }
}
