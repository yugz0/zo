import AppKit
import ApplicationServices

/// Visée précise des marques sans texte, deux mécanismes repris de HeyClicky :
/// 1. recaler la boîte du modèle sur le vrai contrôle trouvé dessous (arbre d'accessibilité, local, instantané) ;
/// 2. pour une icône décrite (option aim), un court appel dédié où le modèle « clique » l'élément avec l'outil computer :
///    dans ce mode il vise bien mieux qu'en écrivant des coordonnées à la main (≈ 0,5 centime, 1 à 3 s).
enum Aim {
    /// Rôles qu'on accepte d'entourer : de vrais contrôles, pas un groupe ou une fenêtre entière.
    private static let roles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXSearchField",
        "AXComboBox", "AXSlider", "AXLink", "AXImage", "AXMenuBarItem", "AXMenuItem", "AXDisclosureTriangle", "AXCell",
        "AXStaticText", "AXIncrementor", "AXColorWell", "AXTabButton",
    ]

    /// Le contrôle sous `point` (bureau, points) dont la taille ressemble à `size` ; nil s'il n'y en a pas de plausible.
    @MainActor static func control(at point: CGPoint, near size: CGSize) -> (rect: CGRect, role: String)? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, var element = hit else { return nil }
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success, pid == ProcessInfo.processInfo.processIdentifier { return nil }
        let wanted = max(size.width * size.height, 1)
        for _ in 0..<4 { // l'élément touché, puis ses parents (un texte dans un bouton → le bouton)
            if let role = string(element, kAXRoleAttribute), roles.contains(role), let rect = frame(element),
               rect.width >= 6, rect.height >= 6, rect.width <= 640, rect.height <= 320,
               rect.insetBy(dx: -2, dy: -2).contains(point) {
                let ratio = rect.width * rect.height / wanted
                if ratio > 0.2, ratio < 5 { return (rect, role) }
            }
            var parent: AnyObject?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let next = parent, CFGetTypeID(next) == AXUIElementGetTypeID() else { break }
            element = next as! AXUIElement
        }
        return nil
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var position: AnyObject?, size: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// Passe de visée : où est `what` sur cette capture (pixels de capture) ? nil si absent, sans clé API ou trop lent.
    static func locate(_ what: String, hint: CGPoint, jpeg: Data, pixelSize: CGSize) async -> CGPoint? {
        guard let key = Secrets.read(.anthropicAPIKey) else { return nil }
        let width = Int(pixelSize.width), height = Int(pixelSize.height)
        let body: [String: Any] = [
            "model": AppSettings.modelIdentifier,
            "max_tokens": 1024,
            "output_config": ["effort": "low"], // une visée, pas un raisonnement (la réflexion ne se coupe pas sur ce modèle)
            "tools": [["type": "computer_toolset_20260801"]],
            "system": "L'image jointe est la capture actuelle de l'écran de l'utilisateur, \(width) × \(height) pixels : c'est l'écran que tu "
                + "pilotes. Regarde-la attentivement, trouve l'élément demandé et clique au centre (left_click), coordonnées en pixels "
                + "de cette capture, sans rien écrire. Seulement si tu ne le vois vraiment nulle part, réponds : absent.",
            "messages": [["role": "user", "content": [
                ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                ["type": "text", "text": "Clique sur : \(what). Il devrait être vers (\(Int(hint.x)), \(Int(hint.y)))."],
            ]]],
        ]
        var request = URLRequest(url: URL(string: "\(AppSettings.anthropicBaseURL)/v1/messages")!)
        request.httpMethod = "POST"
        for (name, value) in AppSettings.anthropicHeaders(apiKey: key) { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.timeoutInterval = 12
        let started = Date()
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        request.httpBody = data
        guard let (reply, response) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            Log.write("visée : « \(what) » sans réponse")
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let usage = json["usage"] as? [String: Any]
        let blocks = json["content"] as? [[String: Any]] ?? []
        let pair = blocks.lazy.compactMap { ($0["input"] as? [String: Any])?["coordinate"] as? [Double] }.first { $0.count == 2 }
        Log.write("visée : « \(what) » → \(pair.map { "(\(Int($0[0])), \(Int($0[1])))" } ?? "rien") en \(String(format: "%.1f", Date().timeIntervalSince(started))) s, "
                  + "HTTP \(status), \(usage?["input_tokens"] ?? "?") + \(usage?["output_tokens"] ?? "?") jetons"
                  + (pair == nil ? ", réponse : \(blocks.map { ($0["text"] as? String) ?? ($0["type"] as? String ?? "") }.joined(separator: " | ").prefix(200))" : ""))
        guard let pair, pair[0] >= 0, pair[1] >= 0, pair[0] <= pixelSize.width, pair[1] <= pixelSize.height else { return nil }
        return CGPoint(x: pair[0], y: pair[1])
    }
}
