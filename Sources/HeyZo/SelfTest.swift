import AVFoundation
import AppKit
import QuartzCore
import CoreGraphics
import Foundation
import SceneKit

/// `HeyZo --selftest` : vérifications rapides de la logique pure, sans lancer l'interface.
enum SelfTest {
    /// `HeyZo --ears fichier.aiff` : le fichier passe dans les oreilles Gemini comme un appui (coûte ~0,1 centime). Imprime le texte.
    static func ears(_ path: String) -> Never {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { print("fichier illisible"); exit(1) }
        guard let ears = GeminiTranscriber(terms: CorrectionLearner.terms) else { print("pas de clé Gemini ou oreilles coupées"); exit(1) }
        let step = AVAudioFrameCount(file.processingFormat.sampleRate / 10) // 100 ms, comme le micro
        Task.detached {
            var offset: AVAudioFrameCount = 0
            while offset < buffer.frameLength {
                let count = min(step, buffer.frameLength - offset)
                let slice = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: count)!
                slice.frameLength = count
                for channel in 0..<Int(buffer.format.channelCount) {
                    slice.floatChannelData![channel].update(from: buffer.floatChannelData![channel] + Int(offset), count: Int(count))
                }
                ears.append(slice)
                offset += count
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let text = await ears.finish()
            print("texte : \(text ?? "(rien)")")
            exit(0)
        }
        dispatchMain()
    }

    /// `HeyZo --voice "texte"` : une demande à la voix en ligne, sans jouer le son (coûte ~0,1 centime). Imprime la durée reçue.
    static func voice(_ text: String) -> Never {
        print("prête : \(CloudVoice.isReady), fournisseur : \(AppSettings.voiceProvider.rawValue), modèle : \(CloudVoice.geminiModel)")
        var bytes = 0
        CloudVoice.stream(text, onAudio: { bytes += $0.count }, onEnd: { failure in
            print(failure.map { "échec : \($0)" } ?? String(format: "son reçu : %.1f s", Double(bytes) / 48_000))
            exit(failure == nil ? 0 : 1)
        })
        dispatchMain()
    }

    /// `HeyZo --models` : modèles Gemini vus par la clé du trousseau (noms et méthodes seulement, jamais la clé). Gratuit.
    static func listGeminiModels() -> Never {
        guard let key = Secrets.read(.geminiAPIKey) else { print("pas de clé Gemini"); exit(1) }
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200")!)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let models = ((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any])?["models"] as? [[String: Any]] ?? []
            print("statut \(status), \(models.count) modèles")
            for model in models {
                let methods = (model["supportedGenerationMethods"] as? [String] ?? []).joined(separator: ",")
                print("\(model["name"] as? String ?? "?")  [\(methods)]")
            }
            done.signal()
        }.resume()
        done.wait()
        exit(0)
    }

    static func run() -> Never {
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            print(condition ? "ok   \(label)" : "ÉCHEC \(label)")
            if !condition { failures += 1 }
        }

        let parser = ResponseStreamParser()
        var head: [DrawMark] = []
        var sentences: [String] = []
        parser.onHeadMarks = { head = $0 }
        parser.onSentence = { sentence, _ in if !sentence.isEmpty { sentences.append(sentence) } }
        for chunk in ["[POINT:120,", "45,30:Menu Pomme]\nClique ", "**ici**. Puis va sur https://exemple.fr ", "[ARROW:1,2:x] et c'est fini."] {
            parser.feed(chunk)
        }
        parser.finish()
        check(head == [.draw(Annotation(kind: .point, values: [120, 45, 30], label: "Menu Pomme"))], "balise de tête lue")
        check(sentences == ["Clique ici.", "Puis va sur et c'est fini."], "voix sans balise, markdown ni URL : \(sentences)")
        check(ResponseStreamParser.speakable("[CLEAR] ```swift\nlet x = 1\n``` Voilà.") == "Voilà.", "code retiré")
        let cited = ResponseStreamParser.speakable("Un bitcoin vaut 63 814 dollars ([coinbase.com](https://www.coinbase.com/price/bitcoin?utm_source=openai)).")
        check(cited == "Un bitcoin vaut 63 814 dollars.", "citation web d'OpenRouter jamais lue : « \(cited) »")
        check(FrontBrain.mustUseTool("Explique-moi comment marche une levée de fonds") && FrontBrain.mustUseTool("Où je règle la luminosité ?")
              && FrontBrain.mustUseTool("Raconte-moi l'histoire du Mont-Saint-Michel") && FrontBrain.mustUseTool("Quelle est la différence entre une SAS et une SARL ?")
              && !FrontBrain.mustUseTool("Merci beaucoup") && !FrontBrain.mustUseTool("Il est quelle heure ?") && !FrontBrain.mustUseTool("Tu préfères le thé ou le café ?"),
              "premier étage forcé vers un outil pour expliquer, raconter, comparer, où faire")
        check(ResponseStreamParser.parseMarks(in: "[POINT:none]").isEmpty, "POINT:none = pas de dessin")
        check(ResponseStreamParser.parseMarks(in: "[ARROW:1,2:x]").isEmpty, "flèche à 2 nombres refusée")

        // Un outil part (clic de la conduite) : la phrase d'avant sort tout de suite, la suite reste lisible.
        let beforeTool = ResponseStreamParser()
        var said: [String] = []
        beforeTool.onSentence = { sentence, _ in if !sentence.isEmpty { said.append(sentence) } }
        beforeTool.feed("Je m'y mets, ne touche pas la souris.")
        let early = said
        beforeTool.finish()
        beforeTool.feed("C'est fait, la phrase est écrite.")
        beforeTool.finish()
        check(early.isEmpty && said == ["Je m'y mets, ne touche pas la souris.", "C'est fait, la phrase est écrite."],
              "conduite : la phrase d'avant le clic sort quand l'outil part : \(said)")

        // Dessins synchronisés : chaque balise part avec la phrase qui la suit.
        let guide = ResponseStreamParser()
        var steps: [(String, [DrawMark])] = []
        guide.onSentence = { steps.append(($0, $1)) }
        for chunk in ["[POINT:10,20,30:A]\nVoici A. [BOX:100,50,80,40:Zone", "] Là, c'est la zone.\n[CLEAR]\n[ARROW:5,6,50,60:B] [NUM:9,9:2]\nEt B."] {
            guide.feed(chunk)
        }
        guide.finish()
        let box = Annotation(kind: .box, values: [100, 50, 80, 40], label: "Zone")
        check(steps.map(\.0) == ["Voici A.", "Là, c'est la zone.", "Et B."], "phrases du guide : \(steps.map(\.0))")
        check(steps.count == 3 && steps[1].1 == [.draw(box)], "la zone part avec sa phrase")
        check(steps.count == 3 && steps[2].1 == [.clear, .draw(Annotation(kind: .arrow, values: [5, 6, 50, 60], label: "B")),
                                                  .draw(Annotation(kind: .number, values: [9, 9], label: "2"))], "effacer, flèche puis badge")
        let all = ResponseStreamParser.parseMarks(in: "[UNDERLINE:1,2,3] [HIGHLIGHT:1,2,3,4] [LABEL:1,2:Ici] [CHECK:1,2] [CROSS:3,4]")
        check(all.count == 5, "les 5 autres balises lues : \(all.count)")

        // Géométrie main levée.
        var random = SeededRandom(seed: 42)
        let circle = Sketch.circle(center: .zero, rx: 50, ry: 50, random: &random)
        let first = atan2(circle[0].y, circle[0].x), second = atan2(circle[1].y, circle[1].x)
        var sweep: CGFloat = 0
        for (a, b) in zip(circle, circle.dropFirst()) {
            var delta = atan2(b.y, b.x) - atan2(a.y, a.x)
            if delta < -.pi { delta += 2 * .pi } else if delta > .pi { delta -= 2 * .pi }
            sweep += delta
        }
        check(abs(sweep / (2 * .pi) - 1.06) < 0.01 && first != second, "le cercle fait 1,06 tour : \(sweep / (2 * .pi))")
        var again = SeededRandom(seed: 42)
        check(Sketch.circle(center: .zero, rx: 50, ry: 50, random: &again) == circle, "même dessin, même tremblé")
        check(Sketch.drawDuration(length: 0, screenWidth: 1280) == 0.3 && Sketch.drawDuration(length: 99_999, screenWidth: 1280) == 1.4,
              "durée du trait bornée 0,3 à 1,4 s")
        check(OverlayController.flightDuration(distance: 100) == 0.6 && OverlayController.flightDuration(distance: 960) == 1.2
              && OverlayController.flightDuration(distance: 5000) == 1.4, "durée du vol selon la distance")

        // Multi-écran : suffixe :screenN, et une marque de l'écran 2 tombe bien dans l'écran 2 sur le bureau.
        let screenMarks = ResponseStreamParser.parseMarks(in: "[BOX:400,300,200,80:Réglages:screen2][CHECK:10,20:écran 3][POINT:5,6,20:Menu]")
        check(screenMarks == [.draw(Annotation(kind: .box, values: [400, 300, 200, 80], label: "Réglages", screen: 2)),
                              .draw(Annotation(kind: .check, values: [10, 20], label: "", screen: 3)),
                              .draw(Annotation(kind: .point, values: [5, 6, 20], label: "Menu", screen: 1))],
              "suffixe :screenN lu, écran 1 par défaut")
        let fakeJPEG = Data()
        let screenSnapshots = NSScreen.screens.enumerated().map { index, screen in
            ScreenSnapshot(jpegData: fakeJPEG, pixelWidth: 1280, pixelHeight: Int(1280 * screen.frame.height / screen.frame.width),
                           screen: screen, number: index + 1)
        }
        let placedOK = screenSnapshots.allSatisfy { snapshot in
            let box = Annotation(kind: .box, values: [640, Double(snapshot.pixelHeight) / 2, 100, 50], label: "", screen: snapshot.number)
            guard let item = OverlayController.item(for: box, snapshots: screenSnapshots) else { return false }
            return Desktop.rect(of: snapshot.screen).contains(item.path.boundingRect.origin)
        }
        check(placedOK && OverlayController.item(for: Annotation(kind: .check, values: [1, 1], label: "", screen: 9), snapshots: screenSnapshots) == nil,
              "marque placée sur son écran (\(screenSnapshots.count) écran(s)), écran inconnu ignoré")

        // Encoche : fin du journal sans ligne coupée, salutation selon l'heure, forme fermée et bornée.
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-selftest.log")
        try? (1...2000).map { "ligne \($0)" }.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
        let tail = NotchLogTab.tail(of: logURL, bytes: 200)
        check(tail.last == "ligne 2000" && tail.allSatisfy { $0.hasPrefix("ligne ") } && tail.count < 30, "fin du journal : \(tail.first ?? "rien") … \(tail.last ?? "")")
        check(ExpandedPanel.greeting().hasPrefix("Salut"), "salutation : \(ExpandedPanel.greeting())")
        let notchBox = NotchShape(top: 14, bottom: 24).path(in: CGRect(x: 0, y: 0, width: 300, height: 30)).boundingRect
        check(notchBox.minX >= 0 && notchBox.maxX <= 300 && notchBox.maxY <= 30, "forme d'encoche dans son cadre, même petite")

        // Pilotage : pixel de la capture → point du bureau, touches lues dans la disposition (AZERTY : le « a » est la touche 12).
        let external = CGRect(x: -238, y: -1080, width: 1920, height: 1080)
        check(MacControl.point(pixel: CGPoint(x: 640, y: 415), screenRect: external, pixelSize: CGSize(width: 1280, height: 720))
              == CGPoint(x: 722, y: -457.5), "pixel de capture → bureau sur l'écran externe")
        MainActor.assumeIsolated {
            let azerty: [Character: CGKeyCode] = ["a": 12, "q": 0]
            let cmdA = MacControl.parseKey("cmd+a", layout: azerty)
            check(cmdA?.code == 12 && cmdA?.flags == .maskCommand, "cmd+a suit la disposition AZERTY")
            let pageDown = MacControl.parseKey("ctrl+shift+Page_Down", layout: azerty)
            check(pageDown?.code == 121 && pageDown?.flags == [.maskControl, .maskShift], "touche nommée et deux modificateurs")
            check(MacControl.parseKey("Return", layout: azerty)?.code == 36 && MacControl.parseKey("cmd+zz", layout: azerty) == nil,
                  "Entrée lue, touche inconnue refusée")
            let live = MacControl.layoutKeys()
            check(live.count > 30 && live["a"] != nil, "disposition du clavier actuel lue (\(live.count) touches, a = \(live["a"].map(String.init) ?? "?"))")
        }

        // Figure 3D : le programme bâtit les pièces, tick les fait bouger, une erreur revient avec sa ligne.
        let figure = FigureBuilder()
        let figureError = figure.build(code: """
            const g = f.group({ at: [0, 1, 0] });
            const axe = f.cyl({ r: 0.05, h: 2, rot: [0, 0, 90], mat: 'steel', parent: g });
            const roue = f.torus({ r: 0.6, tube: 0.08, mat: 'brass', color: 'red' });
            f.label('Roue', roue);
            f.tick(t => { roue.pos = [0, t, 0]; roue.rot = [0, 90, 0] });
            """)
        figure.tick(2)
        let wheel = figure.root.childNodes.first { $0.geometry is SCNTorus }
        check(figureError == nil && figure.partCount == 2 && figure.labelCount == 1 && wheel?.position.y == 2
              && abs((wheel?.eulerAngles.y ?? 0) - .pi / 2) < 0.001, "figure 3D bâtie et animée (\(figureError ?? "ok"))")
        // Effacement HeyClicky : cadence, stylo à l'envers sur le masque, son à nous de 0,75 s.
        check(InkBoard.stagger(1) == 0 && InkBoard.stagger(5) == 0.03 && abs(InkBoard.stagger(21) - 0.015) < 1e-9,
              "décalage d'effacement 0,03 s plafonné à 0,3 s")
        MainActor.assumeIsolated {
            let stroke = CAShapeLayer(), mask = CAShapeLayer(), text = CALayer(), fill = CALayer()
            mask.strokeEnd = 1; stroke.mask = mask; text.mask = CALayer()
            let total = InkBoard.unink([stroke, text, fill])
            check(abs(total - 0.46) < 1e-9 && mask.strokeEnd == 0 && fill.opacity == 0
                  && (text.mask?.value(forKeyPath: "transform.scale.x") as? Double) == 0, "effacement : trait, texte, fondu (\(total) s)")
        }
        let erase = EraseSound.wav(seed: 3)
        check(erase.count == 44 + 2 * 33_075 && erase.prefix(4) == Data("RIFF".utf8) && EraseSound.wav(seed: 3) == erase
              && EraseSound.wav(seed: 10) != erase, "son d'effacement : WAV 0,75 s, deux variantes")
        // Sources du web : un site une fois, www. retiré, pas d'adresse locale ; les cités d'abord, sinon 3 trouvés.
        let sites = WebSource.dedupe(["https://www.lemonde.fr/a", "https://lemonde.fr/b", "http://192.168.1.2/x", "https://meteo.fr/", "ftp://x.org", "https://a.local/"])
        check(sites.map(\.host) == ["lemonde.fr", "meteo.fr"], "sources dédoublonnées par site : \(sites.map(\.host))")
        let collected = WebSources()
        ["https://a.com/1", "https://b.com", "https://a.com/2", "https://c.com", "https://d.com"].forEach(collected.found)
        let fallback = collected.list.map(\.host)
        collected.cited("https://www.d.com/page")
        check(fallback == ["a.com", "b.com", "c.com"] && collected.list.map(\.host) == ["d.com"], "sources : cités d'abord, sinon 3 trouvés (\(fallback))")
        let web = BrainPrompt.webTools
        check(web.map { $0["type"] as? String } == ["web_search_20260209", "web_fetch_20260209"] && web.first?["max_uses"] as? Int == 3,
              "outils web serveur, 3 recherches au plus")

        // Garde-fous jetons : la consigne a son point de cache, le corps sort toujours dans le même ordre, le coût se calcule juste.
        let body = AnthropicAPIBrain.requestBody(model: "claude-sonnet-5-5", system: "consigne", messages: [], tools: [["name": "x"]], effort: "low")
        let systemBlock = (body["system"] as? [[String: Any]])?.first
        check((systemBlock?["cache_control"] as? [String: String])?["type"] == "ephemeral", "consigne marquée pour le cache")
        var reordered: [String: Any] = [:]
        for key in body.keys.sorted().reversed() { reordered[key] = body[key] }
        check((try? AnthropicAPIBrain.encode(body)) == (try? AnthropicAPIBrain.encode(reordered)), "corps encodé à l'identique quel que soit l'ordre")
        let sonnet = Spend.dollars(["input_tokens": 2_000, "cache_read_input_tokens": 15_000, "output_tokens": 500, "web_search_requests": 1],
                                   model: "claude-sonnet-5-5") ?? -1
        check(abs(sonnet - 0.0205) < 1e-9, "coût Sonnet : 2 k entrée + 15 k relus + 500 sortie + 1 recherche = 2,05 centimes (\(sonnet))")
        check(Spend.dollars(["input_tokens": 1], model: "inconnu") == nil, "modèle sans tarif : pas de faux chiffre")

        // Prompt unique : stable (cache), les formes numérotées suivent les outils présents, chaque bloc seulement quand il sert.
        let full = BrainPrompt.oneBrain(screenCount: 2, connectors: true, drive: .propose, canFetch: false)
        let bare = BrainPrompt.oneBrain(screenCount: 1, connectors: false, drive: .none, canFetch: true)
        let driving = BrainPrompt.oneBrain(screenCount: 1, connectors: false, drive: .control, canFetch: true)
        check(full == BrainPrompt.oneBrain(screenCount: 2, connectors: true, drive: .propose, canFetch: false),
              "prompt unique identique d'une question à l'autre")
        check(full.contains("1. Il te demande de FAIRE") && full.contains("7. Tout le reste") && full.contains(BrainPrompt.proposeRules)
              && full.contains(BrainPrompt.toolRules) && full.contains(":screen2") && !full.contains("web_fetch"),
              "prompt complet : 7 formes, outils, proposition, deux écrans, pas de web_fetch sur OpenRouter")
        check(bare.contains("1. Un fait qui change") && bare.contains("5. Tout le reste") && !bare.contains("# Prise de main")
              && !bare.contains("# Agenda") && bare.contains("web_fetch") && !bare.contains(":screen2"),
              "prompt nu : 5 formes, ni prise de main ni agenda")
        check(driving.contains(BrainPrompt.controlRules) && !driving.contains(BrainPrompt.proposeRules), "prompt de conduite : les règles computer")
        check(![full, bare, driving].contains { $0.contains("—") || $0.contains("–") }, "prompt sans tiret long")

        // Cerveau OpenRouter : outils convertis, effort plafonné, flux lu sans réseau.
        let carte = OpenRouterBrain.function(BrainPrompt.cardTool)["function"] as? [String: Any]
        check(carte?["name"] as? String == "carte" && carte?["parameters"] != nil && carte?["eager_input_streaming"] == nil
              && carte?["input_schema"] == nil, "outil carte au format function, sans les clés propres à Anthropic")
        check(OpenRouterBrain.effort(base: "medium", override: "low") == "low" && OpenRouterBrain.effort(base: "low", override: "medium") == "low"
              && OpenRouterBrain.effort(base: "high", override: nil) == "high", "effort : le premier étage baisse, ne monte jamais")
        let orBody = OpenRouterBrain.requestBody(model: "openai/gpt-6.1-sol", messages: [], tools: [OpenRouterBrain.webTool], effort: "medium")
        check((orBody["reasoning"] as? [String: String])?["effort"] == "medium" && orBody["prompt_cache_key"] as? String == "heyzo-brain",
              "requête OpenRouter : effort et clé de cache")
        var orStream = OpenRouterStream()
        let orLines = [
            ": OPENROUTER PROCESSING", "",
            #"data: {"choices":[{"delta":{"content":"[POINT:none]\nSalut"}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"carte","arguments":"{\"code\":"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"c.say('a')\\nc.say('b')\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"annotations":[{"type":"url_citation","url_citation":{"url":"https://exemple.fr/a"}}]},"finish_reason":"tool_calls"}]}"#,
            #"data: {"choices":[],"usage":{"prompt_tokens":20000,"completion_tokens":300,"cost":0.0123,"prompt_tokens_details":{"cached_tokens":15000}}}"#,
            "data: [DONE]",
        ]
        var orPieces: [(Int, String)] = []
        for line in orLines { orPieces += (try? orStream.consume(line))?.pieces ?? [] }
        let orInput = (try? JSONSerialization.jsonObject(with: Data((orStream.calls[0]?.arguments ?? "").utf8))) as? [String: Any]
        check(orStream.text == "[POINT:none]\nSalut" && orStream.calls[0]?.id == "call_1" && orStream.calls[0]?.name == "carte"
              && orInput?["code"] as? String == "c.say('a')\nc.say('b')" && orPieces.contains { $0.1.contains("\\n") },
              "flux OpenRouter : texte, appel d'outil en deux morceaux, ligne de code repérée")
        check(orStream.finishReason == "tool_calls" && orStream.citations == ["https://exemple.fr/a"] && orStream.cost == 0.0123
              && orStream.tokenUsage == ["input_tokens": 5000, "cache_read_input_tokens": 15000, "cache_creation_input_tokens": 0, "output_tokens": 300],
              "flux OpenRouter : fin, citation, coût exact, jetons relus séparés")
        var orFailed = OpenRouterStream()
        check((try? orFailed.consume(#"data: {"error":{"code":502,"message":"provider down"},"choices":[{"delta":{},"finish_reason":"error"}]}"#)) == nil,
              "flux OpenRouter : une erreur en plein flux est levée")

        // Coupure de parole : Zo garde ce qu'il a vraiment dit.
        let cutTurn = Companion.truncatedTurn(question: "Q", heard: ["Phrase un.", "Phrase deux."], stillRunning: true)
        check(cutTurn?.assistantText == "Phrase un. Phrase deux. (coupé)", "tour coupé : les phrases dites puis « (coupé) »")
        check(Companion.truncatedTurn(question: "Q", heard: [], stillRunning: true)?.assistantText == "(coupé avant que je parle)"
              && Companion.truncatedTurn(question: "Q", heard: [], stillRunning: false) == nil, "coupé avant de parler, ou rien à garder")
        // Son du Mac : sourdine, volume nul, appareil muet de tout réglage.
        check(SystemOutput.classify(volume: 0.0004, muted: nil) == .volumeZero && SystemOutput.classify(volume: 0.0005, muted: false) == .volumeZero
              && SystemOutput.classify(volume: 0.001, muted: nil) == nil && SystemOutput.classify(volume: 0.5, muted: true) == .muted
              && SystemOutput.classify(volume: nil, muted: nil) == nil, "son du Mac : seuil 0,0005, sourdine d'abord, appareil sans réglage ignoré")
        check(SystemOutput.volume(master: 0.3, channels: [0.9]) == 0.3 && SystemOutput.volume(master: nil, channels: [0.2, nil, 0.6]) == 0.6
              && SystemOutput.volume(master: nil, channels: [nil]) == nil, "volume : canal principal, sinon le plus fort")
        check(SystemOutput.isMuted(master: nil, channels: [true, false]) == false && SystemOutput.isMuted(master: nil, channels: [true, true]) == true
              && SystemOutput.isMuted(master: nil, channels: []) == nil, "sourdine : tous les canaux, sinon rien")
        print("info son du Mac maintenant : \(SystemOutput.current().map { "\($0)" } ?? "audible"), Bluetooth \(SystemOutput.outputIsBluetooth())")
        let duck = Voice.duckingConfiguration(level: "min")
        check(duck.duckingLevel.rawValue == 10 && !duck.enableAdvancedDucking.boolValue && Voice.duckingConfiguration(level: "max").duckingLevel.rawValue == 30
              && Voice.duckingConfiguration(level: "?").duckingLevel.rawValue == 10, "baisse du son : niveau min (10), sans ducking avancé, comme HeyClicky")

        // Envoi de zone (handoff) : gestes, géométrie, texte collé, fichiers, presse-papiers, messages.
        var gesture = HandoffGestureMachine()
        check(gesture.leftMouseDown(.option, at: .zero) == .attach(.zero) && gesture.leftMouseDown([.option, .capsLock], at: .zero) == .attach(.zero)
              && [[.option, .command], [.option, .control], [.option, .shift], [.option, .function]].allSatisfy { gesture.leftMouseDown($0, at: .zero) == nil },
              "envoi : Option + clic seul attache (Caps Lock ignoré)")
        _ = gesture.flagsChanged(.shift, now: 0, keys: 5, scrolls: 2)
        _ = gesture.flagsChanged([.shift, .option], now: 0.1, keys: 5, scrolls: 2)
        let quickTap = gesture.flagsChanged(.option, now: 0.49, keys: 5, scrolls: 2)
        _ = gesture.flagsChanged([.shift, .option], now: 1, keys: 5, scrolls: 2)
        let slowTap = gesture.flagsChanged([], now: 1.41, keys: 5, scrolls: 2)
        _ = gesture.flagsChanged([.shift, .option], now: 2, keys: 5, scrolls: 2)
        let typedTap = gesture.flagsChanged([], now: 2.2, keys: 6, scrolls: 2)
        _ = gesture.flagsChanged([.shift, .option], now: 3, keys: 5, scrolls: 2)
        let scrolledTap = gesture.flagsChanged([], now: 3.2, keys: 5, scrolls: 3)
        _ = gesture.flagsChanged([.shift, .option], now: 4, keys: 5, scrolls: 2)
        let addedCommand = gesture.flagsChanged([.shift, .option, .command], now: 4.1, keys: 5, scrolls: 2)
        check(quickTap == .shiftOptionTap && slowTap == nil && typedTap == nil && scrolledTap == nil && addedCommand == nil,
              "envoi : tap Shift + Option de 0,4 s au plus, sans touche, molette ni autre modificateur")
        check(HandoffGeometry.isValid(CGRect(x: 0, y: 0, width: 6, height: 6)) && !HandoffGeometry.isValid(CGRect(x: 0, y: 0, width: 5.9, height: 40))
              && !HandoffGeometry.isValid(CGRect(x: 0, y: 0, width: 40, height: 5.9)) && !HandoffGeometry.isValid(.null), "envoi : zone de 6 pt au moins")
        let screenBounds = CGRect(x: 0, y: 0, width: 1000, height: 800), barSize = CGSize(width: 300, height: 52)
        check(HandoffGeometry.barOrigin(rect: CGRect(x: 400, y: 300, width: 200, height: 200), bounds: screenBounds, size: barSize) == CGPoint(x: 350, y: 236)
              && HandoffGeometry.barOrigin(rect: CGRect(x: 400, y: 20, width: 200, height: 100), bounds: screenBounds, size: barSize).y == 132
              && HandoffGeometry.barOrigin(rect: CGRect(x: 950, y: 300, width: 40, height: 40), bounds: screenBounds, size: barSize).x == 684
              && HandoffGeometry.barOrigin(rect: CGRect(x: 0, y: 300, width: 40, height: 40), bounds: screenBounds, size: barSize).x == 16
              && HandoffGeometry.barOrigin(rect: CGRect(x: 0, y: 0, width: 50, height: 50), bounds: CGRect(x: 0, y: 0, width: 100, height: 60), size: barSize) == CGPoint(x: 16, y: 16),
              "envoi : barre sous la zone, au-dessus en bas d'écran, toujours dans l'écran")
        check(HandoffGeometry.topLeft(CGRect(x: 10, y: 600, width: 100, height: 50), height: 800) == CGRect(x: 10, y: 150, width: 100, height: 50),
              "envoi : zone ramenée au repère de capture (haut à gauche)")
        check(HandoffText.clipboard(paths: ["/t/a.png", "/t/b.png"], comment: "  que penses-tu ?\n") == "@/t/a.png @/t/b.png\n\nque penses-tu ?"
              && HandoffText.clipboard(paths: ["/t/a.png"], comment: "  ") == "@/t/a.png" && HandoffText.clipboard(paths: [], comment: "c") == "c",
              "envoi : mentions @chemin puis commentaire")
        check(HandoffText.queued(1) == "Zone en attente" && HandoffText.queued(3) == "3 zones en attente", "envoi : libellés de la file")
        let handoffFolder = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-selftest-handoff-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.removeItem(at: handoffFolder)
        let written = (try? HandoffFiles.write([Data([1, 2]), Data([3])], now: Date(timeIntervalSince1970: 1), in: handoffFolder)) ?? []
        check(written.map(\.lastPathComponent) == ["handoff-1000-0.png", "handoff-1000-1.png"]
              && written.compactMap { try? Data(contentsOf: $0) } == [Data([1, 2]), Data([3])], "envoi : PNG écrits handoff-<ms>-<n>.png")
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-selftest-blocker")
        try? Data().write(to: blocker)
        check((try? HandoffFiles.write([Data([1])], in: blocker.appendingPathComponent("sous"))) == nil, "envoi : dossier impossible refusé")
        if written.count == 2 {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -25 * 3600)], ofItemAtPath: written[0].path)
            HandoffFiles.purgeOld(in: handoffFolder)
            check(!FileManager.default.fileExists(atPath: written[0].path) && FileManager.default.fileExists(atPath: written[1].path),
                  "envoi : images de plus de 24 h effacées, les récentes restent")
        }
        try? FileManager.default.removeItem(at: handoffFolder)
        try? FileManager.default.removeItem(at: blocker)
        let privateBoard = NSPasteboard(name: NSPasteboard.Name("heyzo-selftest-\(ProcessInfo.processInfo.processIdentifier)"))
        privateBoard.clearContents()
        let original = NSPasteboardItem()
        original.setString("avant", forType: .string)
        original.setData(Data([7, 7]), forType: .png)
        privateBoard.writeObjects([original])
        let snapshot = PasteboardSnapshot.take(privateBoard)
        privateBoard.clearContents()
        privateBoard.setString("@/t/a.png", forType: .string)
        let expected = privateBoard.changeCount
        check(snapshot.restore(to: privateBoard, ifChangeCountIs: expected) && privateBoard.string(forType: .string) == "avant"
              && privateBoard.data(forType: .png) == Data([7, 7]), "envoi : presse-papiers rendu tel quel (tous types)")
        privateBoard.clearContents()
        privateBoard.setString("copié par Alex", forType: .string)
        check(!snapshot.restore(to: privateBoard, ifChangeCountIs: expected) && privateBoard.string(forType: .string) == "copié par Alex",
              "envoi : presse-papiers laissé si l'utilisateur a copié entre-temps")
        privateBoard.releaseGlobally()
        let handoffFailures: [HandoffFailure] = [.accessibility, .notAttached, .appGone, .secureField, .queueFull, .microphone, .activation, .keystroke, .tempDirectory, .imageWrite, .capture("x")]
        check(handoffFailures.allSatisfy { let m = $0.message(app: "Terminal"); return !m.isEmpty && !m.contains("!") && !m.contains("—") && !m.contains(" - ") },
              "envoi : chaque échec a une phrase claire")
        check(HandoffManager.isOurs(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                     characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!) == false,
              "envoi : une vraie touche n'est pas prise pour une touche de Zo")
        check(Spend.missedCache(read: 0, sincePrevious: 60) && !Spend.missedCache(read: 9_000, sincePrevious: 60)
              && !Spend.missedCache(read: 0, sincePrevious: 400) && !Spend.missedCache(read: 0, sincePrevious: nil),
              "alerte cache raté seulement à moins de 5 min et rien relu")
        let broken = FigureBuilder().build(code: "f.box({})\nf.oups()")
        check(broken?.contains("ligne 2") == true, "erreur du programme avec sa ligne : \(broken ?? "aucune")")

        // Figure en direct : JSON coupé en plein flux, on garde les instructions complètes et on les exécute par morceaux.
        let partial = Figure3D.partialFigure(#"{"x": 900, "y": 80, "w": 450, "h": 500, "code": "const a = f.box({w: 1,\n h: 2});\nf.label(\"Bo\\\"te\", a);\nconst b = f.sph"#)
        let partialCode = partial?.code ?? ""
        let cut = Figure3D.completeStatements(partialCode)
        let complete = String(partialCode.utf16.prefix(cut)) ?? ""
        check(partial?.rect == [900, 80, 450, 500] && complete == "const a = f.box({w: 1,\n h: 2});\nf.label(\"Bo\\\"te\", a);\n",
              "JSON partiel lu, coupé après la dernière instruction : \(complete.debugDescription)")
        check(Figure3D.partialFigure(#"{"x": 9, "code": "f.box({})"#)?.rect == nil, "rectangle incomplet = pas de fenêtre")
        let chunked = FigureBuilder()
        let chunkError = chunked.begin() ? (chunked.run("const a = f.box({});\n") ?? chunked.run("f.sphere({ parent: a });\n") ?? chunked.complete()) : "pas de moteur"
        check(chunkError == nil && chunked.partCount == 2, "programme exécuté en deux morceaux (\(chunkError ?? "ok"))")

        // Voix Azure : texte échappé dans le SSML (un « & » ou un « < » casserait la demande).
        check(CloudVoice.ssml("Tom & Jerry <3", voice: "fr-FR-DeniseNeural").contains("Tom &amp; Jerry &lt;3")
              && CloudVoice.explain(401, provider: .azure).hasPrefix("clé refusée"), "SSML échappé, erreur Azure expliquée")
        // Voix Gemini en flux : seuls les step.delta de type audio portent du son.
        check(CloudVoice.geminiChunk(#"data: {"event_type":"step.delta","delta":{"type":"audio","data":"AAAB"}}"#) == Data([0, 0, 1])
              && CloudVoice.geminiChunk(#"data: {"event_type":"step.delta","delta":{"type":"text","text":"x"}}"#) == nil
              && CloudVoice.geminiChunk("event: step.delta") == nil, "morceau de son Gemini lu dans le flux")
        let calendars = [(title: "Perso", account: "iCloud"), (title: "Perso", account: "perso@example.com"), (title: "Glint", account: "glint@x.io")]
        check(ConnectorRegistry.calendarMatches(calendars, title: "perso", account: nil).count == 2
              && ConnectorRegistry.calendarMatches(calendars, title: "Perso", account: "gmail") == [1]
              && ConnectorRegistry.calendarMatches(calendars, title: "Perso (compte iCloud)", account: nil) == [0]
              && ConnectorRegistry.calendarMatches(calendars, title: "Glint", account: "") == [2], "deux « Perso » départagés par le compte")
        let search: [String: Any] = ["results": [
            ["object": "page", "id": "ab-12", "last_edited_time": "2026-11-14T10:00:00.000Z",
             "properties": ["Nom": ["type": "title", "title": [["plain_text": "Plan "], ["plain_text": "Glint"]]]]],
            ["object": "database", "id": "cd-34", "title": [["plain_text": "Tâches"]]]]]
        check(Notion.titles(fromSearch: search) == "- Plan Glint (page, id ab-12, modifiée le 2026-11-14)\n- Tâches (base, id cd-34, modifiée le )",
              "résultats Notion lus : \(Notion.titles(fromSearch: search))")
        let blocks: [String: Any] = ["results": [
            ["type": "heading_2", "heading_2": ["rich_text": [["plain_text": "Objectif"]]]],
            ["type": "to_do", "to_do": ["rich_text": [["plain_text": "Pilote"]], "checked": true]],
            ["type": "image", "image": [:]]]]
        check(Notion.text(fromBlocks: blocks) == "## Objectif\n[x] Pilote" && Notion.explain(404).contains("partagée"), "page Notion lue en texte")

        // Cartes explicatives : programme lu, erreurs et débordements signalés au modèle.
        let card = CardProgram.run("c.rect(20,20,160,80,{label:'A',tone:'mint'})\nc.arrow(180,60,300,60,{label:'paie'})\nc.button('Et après ?')")
        check(card.error == nil && card.items.map(\.kind) == ["rect", "arrow", "button"] && card.items[0].string("tone") == "mint",
              "carte lue (\(card.error ?? "ok"))")
        check(CardProgram.run("c.rect(").error != nil && CardProgram.run("c.button('x')").error != nil, "carte cassée ou vide refusée")
        check(CardProgram.outside(card.items, size: CGSize(width: 250, height: 200)) == 1, "flèche qui dépasse comptée")
        let spoken = CardProgram.run("c.say('Un.')\nc.rect(0,0,100,50)\nc.say('Deux.')\nc.arrow(0,0,50,50)")
        check(spoken.says.map(\.text) == ["Un.", "Deux."] && spoken.items.map(\.beat) == [1, 2], "phrases c.say et traits calés dessus")
        let program = CardProgram()
        _ = program.run("const large = 140\nc.say('a')\n")
        let chunk = program.run("c.rect(0, 0, large, 50)")
        check(chunk.error == nil && chunk.items.first?.number("w") == 140 && chunk.items.first?.beat == 1, "carte lancée en deux morceaux")
        let header = CardProgram.partial(#"{"title": "les llm", "heading": "Apprendre \"puis\" prédire", "w": 600, "h": 300, "code": "c.say('x')\nc.re"#)
        let headWidth = (header?.head["w"] as? NSNumber)?.doubleValue
        let headTitle = header?.head["heading"] as? String
        check(headWidth == 600 && headTitle == "Apprendre \"puis\" prédire" && header?.code == "c.say('x')\nc.re", "en-tête de carte lu pendant le flux")
        let pictured = CardProgram.run("const p = c.photo(900, 100, 260, 200, 'minaret de Samarra', 'Samarra')\nc.tie(200, 60, p)\nc.tie(200, 90, c.photo(900, 400, 260, 200, 'Süleymaniye', 'Istanbul'))")
        check(pictured.error == nil && pictured.items.map(\.kind) == ["photo", "tie", "photo", "tie"]
              && pictured.items[1].number("photo") == 0 && pictured.items[3].number("photo") == 1, "photos numérotées et reliées")
        let wiki: [String: Any] = ["query": ["pages": [["index": 2, "thumbnail": ["source": "https://b.example/2.jpg"]],
                                                     ["index": 1, "title": "Sans image"],
                                                     ["index": 3, "thumbnail": ["source": "https://b.example/3.jpg"]]]]]
        check(CardPhotos.thumbnail(in: wiki)?.absoluteString == "https://b.example/2.jpg", "photo Wikipédia la mieux classée choisie")
        let pieces = CardProgram.run("""
            const t = c.timeline(20, 20, [['VIIe siècle', 'Appel depuis les toits', 'Tout commence à Médine.'], {when: 'IXe siècle', what: 'Spirale de Samarra', say: 'Puis Samarra.'}])
            c.tie(t.rows[1].x, t.rows[1].y, c.photo(900, 100, 260, 200, 'Grande mosquée de Samarra', 'Samarra'))
            const s = c.steps(20, t.bottom + 30, ['Lire', {label: 'Prédire', sub: 'le mot suivant'}])
            c.compare(20, s.bottom + 30, 500, [{title: 'Avant', rows: ['lent']}, {title: 'Après', rows: ['rapide', 'moins cher']}])
            c.big(20, 600, '72 %', 'des cas'); c.bars(300, 600, 300, 160, [['A', 3], ['B', 5]]); c.list(20, 800, ['un', 'deux'], {numbered: true})
            c.cycle(400, 400, 120, ['A', 'B', 'C']); c.bubble(20, 900, 300, 'Salut !'); c.code(20, 980, 300, 'x = 1'); c.icon(10, 10, 'brain'); c.ring(0, 0, 50, 20)
            """)
        // Pièces de la phase 3 : courbe avec axes, ticket, coupure, légende.
        let charts = CardProgram.run("""
            const g = c.graph(20, 20, 500, 260, {x: [0, 10], y: [0, 1000], xLabel: 'mois', grid: true})
            g.plot(t => 100 * t, {label: 'ventes', say: 'Les ventes montent.'})
            const p = g.point(5, 500, {label: 'équilibre'})
            g.plot([[0, 200], [5, 400], [10, 900]], {tone: 'rose'})
            c.receipt(560, 20, 320, [['Abonnement', '20 €'], ['Options', '1 250 €', 'Puis les options.']], {title: 'Ton mois', total: ['Total', '1 270 €']})
            c.clipping(20, 320, 400, 'Le chiffre du jour', 'Le Monde')
            c.legend(20, 440, [['Ventes', 'sky'], ['Coûts', 'rose']])
            const at = g.at(10, 1000)
            """)
        let tickLabels = charts.items.filter { $0.kind == "text" && $0.o["fixed"] as? Bool == true }.compactMap { $0.string("text") }
        let curve = charts.items.first { $0.kind == "path" }
        check(charts.error == nil && charts.says.map(\.text) == ["Les ventes montent.", "Puis les options."]
              && tickLabels.contains("1 000") && tickLabels.contains("10") && tickLabels.contains("1 270 €")
              && (curve?.o["points"] as? [Any])?.count == 49 && charts.items.filter { $0.kind == "line" && $0.o["dashed"] as? Bool == true }.count >= 4,
              "pièces graphe, ticket, coupure et légende : \(charts.error ?? "\(charts.items.count) éléments")")

        // Boîtes qui se mordent : signalées ; une boîte dans une autre ou des pièces bien rangées, non.
        let bite = CardProgram.run("c.rect(30, 30, 220, 110)\nc.rect(200, 100, 220, 110)\nc.rect(500, 20, 100, 60)\nc.rect(598, 20, 100, 60)")
        let nested = CardProgram.run("c.rect(20, 20, 300, 200)\nc.rect(40, 60, 100, 40)\nc.circle(400, 100, 40)\nc.rect(500, 20, 100, 60)")
        let alone = ["c.steps(20, 20, ['Lire', 'Prédire', 'Écrire'])", "c.compare(20, 20, 500, [{title: 'Avant', rows: ['a', 'b']}, {title: 'Après', rows: ['c']}])",
                     "c.bars(20, 20, 300, 160, [['A', 3], ['B', 5], ['C', 1]])", "c.cycle(200, 200, 120, ['A', 'B', 'C', 'D'])",
                     "c.timeline(20, 20, [['1887', 'a'], ['1889', 'b'], ['1909', 'c']])", "c.big(20, 20, '72 %', 'des cas')"]
            .map { CardProgram.overlaps(CardProgram.run($0).items) }
        check(CardProgram.overlaps(bite.items) == 1 && CardProgram.overlaps(nested.items) == 0 && CardProgram.overlaps(charts.items) == 0
              && alone.allSatisfy { $0 == 0 },
              "chevauchement : deux boîtes qui se mordent signalées, boîte dans une boîte et pièces rangées non (\(CardProgram.overlaps(bite.items)) \(alone))")
        let papered = CardProgram.partial(#"{"title": "x", "paper": "dots", "w": 600, "h": 300, "code": "c.say('x')"#)
        check(papered?.head["paper"] as? String == "dots", "fond de carte : paper lu avant le code (dots)")

        // Garder un dessin : dossier daté, carte.json rejouable, phrases, écran ; deuxième Garder = déjà gardé.
        let when = ISO8601DateFormatter().date(from: "2026-11-15T00:52:00+01:00")!
        check(Lessons.folderName("Seuil : rentabilité?/x", date: when).hasSuffix(" Seuil  rentabilitéx")
              && Lessons.folderName("", date: when).hasSuffix(" Dessin"), "dessin gardé : nom de dossier nettoyé")
        MainActor.assumeIsolated {
            let realRoot = Lessons.root
            Lessons.root = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-lecons-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: Lessons.root); Lessons.root = realRoot }
            let previous = Card.shared.lastDrawing
            defer { Card.shared.lastDrawing = previous }
            guard let screen = NSScreen.screens.first else { check(false, "dessin gardé : aucun écran"); return }
            Card.shared.lastDrawing = Card.Drawing(input: ["heading": "Le seuil", "w": 600, "h": 300, "code": "c.say('a')"],
                                                   screen: ScreenSnapshot(jpegData: Data([1, 2, 3]), pixelWidth: 10, pixelHeight: 5, screen: screen),
                                                   phrases: ["a"], saved: nil, poster: nil)
            let first = Lessons.keepLast(), second = Lessons.keepLast()
            guard case .saved(let folder) = first, case .alreadySaved(folder) = second else { check(false, "dessin gardé : \(first), \(second)"); return }
            let card = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("carte.json")))) as? [String: Any]
            let lesson = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("lecon.json")))) as? [String: Any]
            check(card?["code"] as? String == "c.say('a')" && lesson?["phrases"] as? [String] == ["a"] && lesson?["titre"] as? String == "Le seuil"
                  && (try? Data(contentsOf: folder.appendingPathComponent("ecran.jpg"))) == Data([1, 2, 3]) && Lessons.all().map(\.lastPathComponent) == [folder.lastPathComponent]
                  && folder.lastPathComponent.hasSuffix(" Le seuil"),
                  "dessin gardé : carte.json, lecon.json, ecran.jpg, puis « déjà gardé »")
        }
        let timelineRow = pieces.items.first { $0.kind == "text" && $0.string("text") == "IXe siècle" }
        let tie = pieces.items.first { $0.kind == "tie" }
        check(pieces.error == nil && pieces.says.map(\.text) == ["Tout commence à Médine.", "Puis Samarra."]
              && timelineRow?.beat == 2 && (tie?.number("x") ?? 0) > 50 && pieces.items.filter { $0.kind == "rect" }.count == 11,
              "pièces de carte (frise, étapes, colonnes, chiffres…) : \(pieces.error ?? "ok")")

        let rush = CardStyle.pace(natural: 4, available: 1), calm = CardStyle.pace(natural: 1, available: 3), fine = CardStyle.pace(natural: 2, available: 2)
        check(rush == (0.25, 0.25) && calm == (1.4, 1.25) && fine == (1, 1), "pacer : accélère si chargé, ralentit au plus de 40 %")
        let felt = Sketch.felt((0...40).map { CGPoint(x: CGFloat($0) * 5, y: 0) }, width: 4).boundingBox
        check(felt.width > 199 && felt.height > 3.5 && felt.height < 4.5, "trait de feutre : contour plein de la largeur voulue (\(felt))")
        let screen = CGRect(x: 0, y: 0, width: 1500, height: 900), cardRect = CGRect(x: 100, y: 100, width: 600, height: 500)
        let placed = CardScene.clear(CGRect(x: 500, y: 150, width: 280, height: 260), of: cardRect, photos: [], in: screen)
        let nextPhoto = CardScene.clear(CGRect(x: 500, y: 150, width: 280, height: 260), of: cardRect, photos: [placed], in: screen)
        check(!placed.intersects(cardRect) && !nextPhoto.intersects(placed) && !nextPhoto.intersects(cardRect) && screen.contains(nextPhoto),
              "photos rangées hors de la carte et entre elles")
        let onScreen = CardProgram.run("screen.ring(100, 100, 40, 30, 'Bouton')\nscreen.label(10, 10, 'ici')\nscreen.spotlight()\nscreen.num(5, 5, 2)\nscreen.sticky(1, 1, 'hé', 'mint')\nconst s = 3")
        check(onScreen.error == nil && onScreen.items.map(\.kind) == ["s.ring", "s.label", "s.spotlight", "s.num", "s.sticky"]
              && onScreen.items[0].string("label") == "Bouton" && onScreen.items[3].string("n") == "2", "pièces d'écran lues (\(onScreen.error ?? "ok"))")
        let twoScreens = CardProgram.run("screen.ring(1, 1, 9, 9, 'a')\nscreen.on(2)\nscreen.underline(1, 1, 9, {find: 'Total'})\nscreen.point(2, 2, 'b', {screen: 1})\nscreen.ring(5, 5, 9, 9, 'c', {aim: 'icône'})")
        check(twoScreens.error == nil && twoScreens.items[0].number("screen") == nil && twoScreens.items[1].number("screen") == 2
              && twoScreens.items[1].string("find") == "Total" && twoScreens.items[2].number("screen") == 1
              && twoScreens.items[3].string("aim") == "icône",
              "marques réparties sur les écrans (\(twoScreens.error ?? "ok"))")
        check(ScreenInk.ringRadius(CGSize(width: 100, height: 40)) == 20 && ScreenInk.ringRadius(CGSize(width: 100, height: 90)) == nil
              && ScreenInk.ringRadius(CGSize(width: 300, height: 200)) == 18 && ScreenInk.ringRadius(CGSize(width: 130, height: 125)) == 15,
              "anneau : pilule, rond ou boîte arrondie selon la taille")
        var ringRandom = SeededRandom(seed: 3)
        let ringPoints = ScreenInk.ring(CGRect(x: 0, y: 0, width: 200, height: 80), random: &ringRandom)
        check(ringPoints.count > 20 && hypot(ringPoints.last!.x - ringPoints[2].x, ringPoints.last!.y - ringPoints[2].y) < 6,
              "anneau : le stylo dépasse un peu son départ")
        let view = CGRect(x: 0, y: 0, width: 1000, height: 600), button = CGRect(x: 400, y: 300, width: 80, height: 30), pill = CGSize(width: 70, height: 23)
        let free = ScreenInk.place(pill, near: button, avoiding: [button], in: view)
        let blocked = ScreenInk.place(pill, near: button, avoiding: [button, free], in: view)
        let edge = ScreenInk.place(pill, near: CGRect(x: 400, y: 590, width: 80, height: 8), avoiding: [], in: view)
        check(free.minY == button.maxY + 5 && abs(free.midX - button.midX) < 0.1 && blocked.maxY == button.minY - 5 && view.contains(edge) && edge.maxY <= 600,
              "pilule posée au-dessus, sinon dessous, jamais hors de l'écran")

        let beatMarks: [DrawMark] = ResponseStreamParser.parseMarks(in: "[CARD:2] Bonjour.")
        check(beatMarks == [DrawMark.cardBeat(2)] && ResponseStreamParser.stripTags("[CARD:2] Bonjour.") == " Bonjour.", "balise de phrase de carte lue")

        // Historique gardé sur le disque.
        let historyURL = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-selftest-history.json")
        AppState.saveHistory([InteractionRecord(date: Date(), question: "Q", answer: "R", brainName: "test", toolsUsed: ["Zo pilote · je clique"])], to: historyURL)
        let reloaded = AppState.loadHistory(from: historyURL)
        check(reloaded.count == 1 && reloaded[0].answer == "R" && reloaded[0].toolsUsed.count == 1, "historique relu depuis le disque")

        // Agents en arrière-plan : balises de fin et carte de résultat.
        let tags = Jobs.parse("blabla\n**SUMMARY:** Trois fichiers résumés.\nDONE_TITLE: Résumé prêt\nARTIFACTS: /tmp/a.md, pas-un-chemin, https://x.fr\nNEXT_ACTIONS: Envoie-le | Raccourcis-le | | Traduis | Imprime\nANSWER: {\"outcome\": \"ok\", \"list\": [\"un\"]}\nWAIT_FOR: ")
        check(tags.summary == "Trois fichiers résumés." && tags.title == "Résumé prêt" && tags.artifacts == ["/tmp/a.md", "https://x.fr"]
              && tags.next == ["Envoie-le", "Raccourcis-le", "Traduis"] && tags.answer?["outcome"] as? String == "ok" && tags.wait == nil,
              "tâche : balises de fin lues")
        var job = JobState(id: "t", label: "résume", task: "résume", folder: URL(fileURLWithPath: "/tmp"), engine: .codex)
        job.title = "Résumé \"prêt\""; job.answer = tags.answer; job.artifacts = tags.artifacts; job.next = tags.next
        let jobCard = Jobs.cardProgram(job)
        let ranCard = CardProgram.run(jobCard.code)
        check(ranCard.error == nil && ranCard.items.contains { $0.kind == "button" } && jobCard.height > 100,
              "tâche : carte de résultat valide (\(ranCard.error ?? "ok"))")

        // Tâches sur Codex : flux --json (lignes relevées sur codex 0.154), coût, configuration.
        let codexLines = [
            #"{"type":"thread.started","thread_id":"01a1-th"}"#,
            #"{"type":"item.completed","item":{"id":"item_0","type":"error","message":"Model metadata not found"}}"#,
            #"{"type":"error","message":"Reconnecting... 1/5"}"#,
            #"{"type":"item.started","item":{"id":"i1","type":"command_execution","command":"ls"}}"#,
            #"{"type":"item.updated","item":{"id":"i2","type":"todo_list","items":[{"text":"a","completed":true},{"text":"b","completed":false},{"text":"c","completed":false}]}}"#,
            #"{"type":"item.completed","item":{"id":"i3","type":"web_search","query":"x"}}"#,
            #"{"type":"item.completed","item":{"id":"i4","type":"agent_message","text":"Fini.\nSUMMARY: ok"}}"#,
            #"{"type":"turn.completed","usage":{"input_tokens":1000000,"cached_input_tokens":800000,"output_tokens":100000}}"#,
            #"{"type":"turn.failed","error":{"message":"401"}}"#,
        ].map(CodexEngine.event)
        check(codexLines[0]?.thread == "01a1-th" && codexLines[1] == nil && codexLines[2] == nil
              && codexLines[3]?.activity == "lance une commande" && codexLines[4]?.activity == "étape 2 sur 3"
              && codexLines[5]?.searched == true && codexLines[6]?.message == "Fini.\nSUMMARY: ok"
              && codexLines[7]?.usage?["cached_input_tokens"] == 800000 && codexLines[8]?.failure == "401",
              "tâche Codex : flux --json lu")
        // Sol : 0,2 M non relus × 2 $ + 0,8 M relus × 0,10 $ + 0,1 M sortis × 10 $ + 1 recherche × 0,01 $ = 1,49 $.
        let codexCost = CodexEngine.dollars(codexLines[7]!.usage!, searches: 1, model: "openai/gpt-6.1-sol") ?? 0
        check(abs(codexCost - 1.49) < 0.0001 && Jobs.dollarText(codexCost) == "1,49 $", "tâche Codex : coût d'un tour (\(codexCost))")
        let codexConfig = CodexEngine.config(model: "openai/gpt-6.1-sol", effort: "medium")
        check(codexConfig.contains(#"env_key = "HEYZO_OPENROUTER_KEY""#) && codexConfig.contains(#"wire_api = "responses""#)
              && codexConfig.contains("include_instructions = false") && !codexConfig.contains("sk-or"),
              "tâche Codex : configuration sans clé écrite")
        check(Jobs.protocolRules(URL(fileURLWithPath: "/tmp"), engine: .codex).contains("bac à sable")
              && Jobs.protocolRules(URL(fileURLWithPath: "/tmp")).contains("Pas de terminal"), "tâche : consignes selon le moteur")

        // Phase 6, fenêtre principale : historique groupé par jour et filtré, suggestions qui expirent.
        let now = Date()
        let historyGroups = HistoryView.grouped([
            InteractionRecord(date: now, question: "Météo à Tours", answer: "12 degrés", brainName: "Sol"),
            InteractionRecord(date: now.addingTimeInterval(-60), question: "Prix du bitcoin", answer: "60 000", brainName: "Sol"),
            InteractionRecord(date: now.addingTimeInterval(-86_400), question: "Agenda", answer: "Rien demain", brainName: "Sol")], search: "", now: now)
        check(historyGroups.map(\.day) == ["Aujourd'hui", "Hier"] && historyGroups[0].records.count == 2
              && HistoryView.grouped(historyGroups.flatMap(\.records), search: "tours", now: now).flatMap(\.records).count == 1,
              "fenêtre : historique par jour, recherche")
        let stale = Suggestion(date: now.addingTimeInterval(-90_000), title: "a", brief: "b", why: "c")
        let fresh = Suggestion(date: now, title: "d", brief: "e", why: "f")
        check(Suggestions.expire([stale, fresh], now: now).map(\.status) == [.expired, .pending], "suggestions : expirent au bout d'un jour")

        let fnCtrl = Shortcuts.dictationChoices[0], off = Shortcuts.dictationChoices.last!
        check(Shortcuts.dictationHeld([.function, .control], combo: fnCtrl) && !Shortcuts.dictationHeld([.function, .control, .option], combo: fnCtrl)
              && !Shortcuts.dictationHeld([.control], combo: fnCtrl) && !Shortcuts.dictationHeld([], combo: off)
              && Set(Shortcuts.talkChoices.map(\.id)).count == Shortcuts.talkChoices.count, "raccourcis : combinaison de dictée exacte, choix uniques")

        // Appris : bloc <LEARNED> lu, 3 lignes au plus, même sujet remplacé, redonné aux tâches suivantes.
        let learnedText = "Fini.\n<LEARNED>\n- Factures Free : dans Mon compte, onglet Factures\nPDF : exporter par Aperçu\nUn : deux\nQuatre : cinq\n</LEARNED>\nSUMMARY: ok"
        check(Learned.parse(learnedText) == ["Factures Free : dans Mon compte, onglet Factures", "PDF : exporter par Aperçu", "Un : deux"]
              && Jobs.parse(learnedText).learned.count == 3 && Learned.parse("LEARNED: Météo : wttr.in suffit") == ["Météo : wttr.in suffit"]
              && Learned.parse("SUMMARY: rien") == [], "appris : bloc lu, 3 lignes au plus")
        check(Learned.merge(["PDF : ancien", "Autre : x"], ["pdf : nouveau"]) == ["pdf : nouveau", "Autre : x"]
              && Learned.merge(Array(repeating: "a", count: 0), (1...40).map { "s\($0) : v" }).count == 30
              && Jobs.protocolRules(URL(fileURLWithPath: "/tmp"), learned: ["PDF : par Aperçu"]).contains("- PDF : par Aperçu")
              && Jobs.protocolRules(URL(fileURLWithPath: "/tmp")).contains("<LEARNED>"), "appris : fusion par sujet, redonné aux tâches")

        // Mémoire, compaction, statistiques (phase 6, point 5).
        let memoryNow = Date()
        var memory = Memory.saving("Alex prend son café sans sucre", to: [], now: memoryNow).facts
        memory = Memory.saving("Sam aime les tulipes jaunes", to: memory, now: memoryNow).facts
        check(Memory.saving("alex prend son CAFÉ sans sucre", to: memory).new == false && memory.count == 2
              && Memory.recall("quel café pour Alex ?", in: memory).first?.text == "Alex prend son café sans sucre"
              && Memory.recall("météo", in: memory).isEmpty && Memory.recall("", in: memory).count == 2, "mémoire : retenir sans doublon, retrouver par mots")
        let forgotten = Memory.forgetting("les tulipes", in: memory)
        check(forgotten.removed?.text == "Sam aime les tulipes jaunes" && forgotten.facts.count == 1
              && Memory.forgetting(memory[0].id, in: memory).removed == memory[0] && Memory.forgetting("rien", in: memory).removed == nil,
              "mémoire : oublier par phrase ou identifiant")
        check(ConnectorRegistry.tools(for: .memory).map(\.name) == ["memoire_chercher", "memoire_retenir", "memoire_oublier"]
              && BrainPrompt.toolRules.contains("memoire_retenir") && FrontBrain.mustUseTool("retiens que j'aime le thé")
              && ConnectorKind.builtIn.contains(.memory), "mémoire : outils, consignes, passage au grand cerveau")
        let turns = (1...14).map { ConversationTurn(userText: "q\($0)", assistantText: "r\($0)") }
        check(Compaction.split(Array(turns.prefix(12))) == nil && Compaction.split(turns)?.old.count == 10
              && Compaction.split(turns)?.kept.first?.userText == "q11", "compaction : au-delà de 12 échanges, garde les 4 derniers")
        var statRecord = InteractionRecord(date: memoryNow, question: "a", answer: "b", brainName: "Sol")
        statRecord.cost = 0.012; statRecord.tokensIn = 1000; statRecord.cacheRead = 3000; statRecord.cacheWrite = 0; statRecord.firstSpeechSeconds = 2
        var failedRecord = statRecord; failedRecord.failed = true
        let stats = StatsView.summary([statRecord, statRecord, failedRecord], since: memoryNow.addingTimeInterval(-10))
        check(stats.questions == 2 && abs(stats.dollars - 0.024) < 1e-9 && stats.firstSpeech == 2 && stats.cacheShare == 0.75
              && StatsView.cents(0.024) == "2,4 c", "statistiques : totaux, part du cache")

        // Routines et suggestions du matin (phase 6, point 6).
        var paris = Calendar(identifier: .gregorian); paris.timeZone = TimeZone(identifier: "Europe/Paris")!
        let monday8 = paris.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 8))!
        let saturday8 = paris.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 8))!
        var morning = Routine(title: Routines.morningTitle, brief: "", hour: 7)
        let morningDue = Routines.due(morning, now: monday8, calendar: paris)
        let tooEarly = Routines.due(morning, now: monday8.addingTimeInterval(-2 * 3600), calendar: paris)
        morning.lastRun = monday8.addingTimeInterval(-600)
        let ranToday = Routines.due(morning, now: monday8, calendar: paris)
        morning.lastRun = monday8.addingTimeInterval(-86400); morning.weekdaysOnly = true
        check(morningDue && !tooEarly && !ranToday && Routines.due(morning, now: monday8, calendar: paris)
              && !Routines.due(morning, now: saturday8, calendar: paris) && !Routines.defaults[0].enabled
              && Routines.blocker(idle: 5, micBusy: false, sharing: false, zoBusy: false, jobsFull: false) == nil
              && Routines.blocker(idle: 5, micBusy: true, sharing: false, zoBusy: false, jobsFull: false) != nil
              && Routines.blocker(idle: 3600, micBusy: false, sharing: false, zoBusy: false, jobsFull: false) != nil,
              "routines : dues une fois par jour, coupées par défaut, attendent un appel ou l'absence")
        let morningText = Routines.morningBrief(date: monday8, jobs: ["« Relances »"], refusals: ["« Trier les mails » (raison : pas utile)"], memory: [])
        let parsedSuggestions = Routines.parseSuggestions("""
        SUMMARY: Je peux faire 2 choses.
        <SUGGESTIONS>[{"titre": "Préparer la visio", "brief": "Prépare la visio de 11 h", "pourquoi": "elle est ce matin"},
        {"titre": "", "brief": "vide"}, {"titre": "Relancer Paul", "brief": "Rédige la relance"}]</SUGGESTIONS>
        """)
        check(morningText.contains("<SUGGESTIONS>") && morningText.contains("Trier les mails") && morningText.contains("lundi")
              && parsedSuggestions.map(\.title) == ["Préparer la visio", "Relancer Paul"] && parsedSuggestions[0].why == "elle est ce matin"
              && Routines.parseSuggestions("rien").isEmpty, "routines : consigne du matin, suggestions lues")
        check(Routines.connectorHint(bundle: "com.tinyspeck.slackmacgap", connected: ["gmail"], hinted: []) == "slack"
              && Routines.connectorHint(bundle: "com.tinyspeck.slackmacgap", connected: ["slack"], hinted: []) == nil
              && Routines.connectorHint(bundle: "com.tinyspeck.slackmacgap", connected: [], hinted: ["slack"]) == nil
              && Routines.connectorHint(bundle: "com.apple.finder", connected: [], hinted: []) == nil,
              "routines : connecteur proposé une seule fois pour l'app devant")

        // Lieux et bourse (phase 6, point 7).
        let placeText = Places.lines([Places.Place(name: "Boulangerie Paul", address: "12 rue Nationale 37000 Tours", phone: "+33 2 47 00 00 00",
                                                   site: nil, latitude: 47.39, longitude: 0.69)])
        check(placeText.contains("Boulangerie Paul, 12 rue Nationale") && placeText.contains("maps.apple.com/?q=Boulangerie%20Paul&ll=47.39,0.69")
              && Places.lines([]).hasPrefix("Aucun lieu") && ConnectorKind.builtIn.contains(.places)
              && ConnectorRegistry.tools(for: .places).first?.name == "lieux_chercher" && FrontBrain.mustUseTool("une pharmacie près de la gare"),
              "lieux : une ligne par lieu, lien Plans, outil toujours prêt")
        let searchJSON: [String: Any] = ["quotes": [["symbol": "MC.PA", "quoteType": "EQUITY"], ["symbol": "X", "quoteType": "OPTION"],
                                                    ["symbol": "^FCHI", "quoteType": "INDEX"]]]
        let chartJSON: [String: Any] = ["chart": ["result": [["meta": ["symbol": "MC.PA", "shortName": "LVMH", "currency": "EUR",
            "fullExchangeName": "Paris", "regularMarketPrice": 404.8, "chartPreviousClose": 400.0, "regularMarketTime": 1794587700.0]]]]]
        let lvmh = Markets.parseChart(chartJSON)
        check(Markets.symbols(searchJSON) == ["MC.PA", "^FCHI"] && lvmh?.price == 404.8 && Markets.parseChart([:]) == nil
              && lvmh.map { Markets.line($0, timeZone: TimeZone(identifier: "Europe/Paris")!) } == "LVMH (MC.PA, Paris) : 404,80 EUR, +1,20 % sur la veille, cours du 13/11 à 17:35."
              && BrainPrompt.toolRules.contains("bourse_cours") && FrontBrain.mustUseTool("le cours de LVMH"),
              "bourse : symbole cherché, cours et variation en français")

        // Visionneuses de l'encoche (phase 6, point 8).
        let markdownBlocks = Viewer.blocks("""
        # Relances
        Trois **mails** à faire,
        avant midi.

        - Paul
        2. Marie
        | Nom | Ville |
        |-----|:-----:|
        | Paul | Tours |
        ```
        let a = 1
        ```
        ---
        """)
        check(markdownBlocks == [.heading(1, "Relances"), .paragraph("Trois **mails** à faire, avant midi."), .item(marker: "•", text: "Paul"),
                                 .item(marker: "2.", text: "Marie"), .table([["Nom", "Ville"], ["Paul", "Tours"]]), .code("let a = 1"), .rule],
              "visionneuse : Markdown en blocs (titre, paragraphe, listes, tableau, code)")
        check(Viewer.table("nom,ville\n\"Dupont, Paul\",\"dit \"\"oui\"\"\"\r\nMarie,Tours\n", separator: ",")
                == [["nom", "ville"], ["Dupont, Paul", "dit \"oui\""], ["Marie", "Tours"]]
              && Viewer.table("a\tb", separator: "\t") == [["a", "b"]]
              && Viewer.kind(URL(fileURLWithPath: "/x/r.md")) == .markdown && Viewer.kind(URL(fileURLWithPath: "/x/r.xlsx")) == .quickLook
              && Viewer.kind(URL(fileURLWithPath: "/x/r.pdf")) == .none, "visionneuse : CSV avec guillemets, TSV, type de fichier")

        // Connecteurs MCP perso (phase 6, point 9) : noms, accord, config des tâches, puis un vrai échange stdio
        // avec un faux serveur Python local (gratuit, rien ne sort du Mac).
        let customServer = MCPServer(id: "ab12cd", name: "Fichiers Pro", address: "npx -y serveur", tokenVariable: "GITHUB_TOKEN",
                                  tools: [.init(name: "read_file", description: "Lit", schema: #"{"type":"object","properties":{"path":{"type":"string"}}}"#, readOnly: true),
                                          .init(name: "write file!", description: "Écrit", schema: "{}", readOnly: false)])
        let readSpec = CustomMCP.spec(customServer, customServer.tools[0]), writeSpec = CustomMCP.spec(customServer, customServer.tools[1])
        let mcpJob = CustomMCP.jobServers([customServer, MCPServer(name: "Web", address: "https://exemple.fr/mcp")], tokens: ["ab12cd": "secret"])
        let commandEntry = mcpJob.servers["mcp_fichierspro"] as? [String: Any]
        check(readSpec.name == "mcp_fichierspro_read_file" && writeSpec.name == "mcp_fichierspro_writefile"
              && (readSpec.inputSchema["properties"] as? [String: Any])?["accord"] == nil
              && (writeSpec.inputSchema["properties"] as? [String: Any])?["accord"] != nil && writeSpec.description.contains("oui")
              && (commandEntry?["args"] as? [String]) == ["-lc", "npx -y serveur"]
              && (commandEntry?["env"] as? [String: String]) == ["GITHUB_TOKEN": "${HEYZO_MCP_AB12CD}"]
              && mcpJob.environment == ["HEYZO_MCP_AB12CD": "secret"]
              && (mcpJob.servers["mcp_web"] as? [String: Any])?["headers"] == nil
              && Secrets.Key.mcp("ab12cd").rawValue == "mcp-ab12cd"
              && !Composio.jobConfig(url: "https://x", extra: mcpJob.servers).contains("secret"),
              "mcp perso : noms d'outils, accord pour ce qui écrit, config des tâches sans le jeton")
        let fakePath = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-faux-mcp.py")
        try? """
        import json, sys
        for line in sys.stdin:
            m = json.loads(line)
            if "id" not in m: continue
            r = {"protocolVersion": "2025-06-18", "capabilities": {}, "serverInfo": {"name": "faux", "version": "1"}}
            if m["method"] == "tools/list":
                r = {"tools": [{"name": "echo", "description": "Répète", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": True}},
                               {"name": "efface", "inputSchema": {"type": "object"}}]}
            if m["method"] == "tools/call":
                r = {"content": [{"type": "text", "text": "écho : " + m["params"]["arguments"]["texte"]}]}
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
        """.write(to: fakePath, atomically: true, encoding: .utf8)
        final class MCPProbe: @unchecked Sendable { var tools: [MCPServer.Tool] = []; var echo = "" }
        let probe = MCPProbe(), mcpDone = DispatchSemaphore(value: 0)
        Task.detached {
            let connection = MCPConnection(server: MCPServer(name: "Faux", address: "/usr/bin/python3 '\(fakePath.path)'"), token: nil)
            if let listed = try? await connection.request("tools/list", [:]) { probe.tools = CustomMCP.parseTools(listed["result"] as? [String: Any] ?? [:]) }
            if let called = try? await connection.request("tools/call", ["name": "echo", "arguments": ["texte": "salut"]]) {
                probe.echo = ComposioMCP.toolResult(called, source: "Faux").text
            }
            await connection.close()
            mcpDone.signal()
        }
        _ = mcpDone.wait(timeout: .now() + 20)
        check(probe.tools.map(\.name) == ["echo", "efface"] && probe.tools.map(\.readOnly) == [true, false] && probe.echo == "écho : salut",
              "mcp perso : vrai échange stdio (initialize, tools/list, tools/call)")

        // Surfaces d'encoche et rayon de notes (phase 6, point 10).
        let meetingNow = Date()
        let meetingEvents = [Meetings.Event(id: "a", title: "Visio JSP", start: meetingNow.addingTimeInterval(90), allDay: false, text: ""),
                             Meetings.Event(id: "b", title: "Plus tard", start: meetingNow.addingTimeInterval(600), allDay: false, text: ""),
                             Meetings.Event(id: "c", title: "Férié", start: meetingNow.addingTimeInterval(30), allDay: true, text: "")]
        check(Meetings.next(meetingEvents, now: meetingNow, announced: [])?.id == "a"
              && Meetings.next(meetingEvents, now: meetingNow, announced: ["a"]) == nil
              && Meetings.link("Lieu : https://meet.google.com/abc-defg-hij (Google Meet)")?.absoluteString == "https://meet.google.com/abc-defg-hij"
              && Meetings.link("https://us02web.zoom.us/j/123?pwd=x")?.host == "us02web.zoom.us" && Meetings.link("salle B12") == nil,
              "surfaces : réunion dans les 2 minutes, une seule fois, lien de visio")
        check(ConnectorRegistry.tools(for: .notes).map(\.name) == ["note_ajouter", "notes_lister"] && ConnectorKind.builtIn.contains(.notes)
              && BrainPrompt.toolRules.contains("note_ajouter") && FrontBrain.mustUseTool("note ça : rappeler Paul"),
              "rayon de notes : outils et consignes")

        // Écoute continue au casque (phase 6, point 14) : seulement au casque après une question parlée, fin par le silence.
        let gateStart = Date()
        var talking = ContinuousListening.Gate()
        let talked = [talking.feed(0.02, at: gateStart), talking.feed(0.4, at: gateStart + 0.5), talking.feed(0.02, at: gateStart + 1.0),
                      talking.feed(0.03, at: gateStart + 1.8)]
        var quiet = ContinuousListening.Gate()
        let silent = [quiet.feed(0.02, at: gateStart), quiet.feed(0.05, at: gateStart + 5), quiet.feed(0.02, at: gateStart + 6.1)]
        check(talked == [.listening, .listening, .listening, .finished] && silent == [.listening, .listening, .nobody]
              && ContinuousListening.shouldFollow(enabled: true, headset: true, spokenQuestion: true, busy: false)
              && !ContinuousListening.shouldFollow(enabled: true, headset: false, spokenQuestion: true, busy: false)
              && !ContinuousListening.shouldFollow(enabled: true, headset: true, spokenQuestion: false, busy: false)
              && !ContinuousListening.shouldFollow(enabled: false, headset: true, spokenQuestion: true, busy: false),
              "écoute continue : casque seulement, fin de phrase au silence, personne en 6 s")

        // Personnages (phase 6, point 15) : packs à nous, nuage par défaut, corps et yeux dans la boîte de 240.
        let packIDs = Mascot.all.map(\.id)
        check(Set(packIDs).count == packIDs.count && packIDs.first == "nuage" && Mascot.named("inconnu").id == "nuage"
              && Mascot.named("braise").name == "Braise"
              && Mascot.all.allSatisfy { pack in
                  pack.eyes.count == 3 && pack.circles.allSatisfy { $0.count == 3 && $0[0] - $0[2] >= 0 && $0[0] + $0[2] <= 240 && $0[1] - $0[2] >= 0 && $0[1] + $0[2] <= 205 }
                      && pack.circles.contains { CGRect(x: 96, y: 106, width: 49, height: 31).intersects(CGRect(x: $0[0] - $0[2], y: $0[1] - $0[2], width: 2 * $0[2], height: 2 * $0[2])) }
              },
              "personnages : packs distincts, nuage par défaut, formes dans le cadre et sous les yeux")

        // Accueil guidé (phase 6, point 12) : premier lancement seulement, réponses vides ignorées.
        let interview = Onboarding.facts(["Zo", "  ", "Sam, ma sœur", "court"])
        check(Onboarding.isFirstLaunch(done: false, supportFolderExists: false) && !Onboarding.isFirstLaunch(done: false, supportFolderExists: true)
              && !Onboarding.isFirstLaunch(done: true, supportFolderExists: false)
              && interview == ["Il veut qu'on l'appelle Zo", "Les gens importants pour lui : Sam, ma sœur", "Façon de lui parler : court"],
              "accueil : premier lancement et faits de l'entretien")

        // Composio (phase 5) : session, config MCP sans clé, réponses JSON-RPC, garde des actions qui écrivent.
        let composioSession = Composio.sessionFields(["session_id": "trs_1", "mcp": ["type": "http", "url": "https://backend.composio.dev/tool_router/trs_1/mcp"]])
        check(composioSession?.id == "trs_1" && composioSession?.url.path == "/tool_router/trs_1/mcp"
              && Composio.sessionFields(["session_id": "trs_1"]) == nil, "composio : session lue")
        let mcpConfig = Composio.jobConfig(url: "https://backend.composio.dev/tool_router/trs_1/mcp")
        let mcpServer = ((try? JSONSerialization.jsonObject(with: Data(mcpConfig.utf8)) as? [String: Any])?["mcpServers"] as? [String: Any])?["composio"] as? [String: Any]
        check(mcpServer?["type"] as? String == "http" && mcpServer?["url"] as? String == "https://backend.composio.dev/tool_router/trs_1/mcp"
              && (mcpServer?["headers"] as? [String: String])?["x-api-key"] == "${HEYZO_COMPOSIO_KEY}", "composio : --mcp-config des tâches, clé par l'environnement")
        let codexComposio = CodexEngine.config(model: "m", effort: "low", composioURL: "https://x/mcp")
        check(codexComposio.contains("[mcp_servers.composio]") && codexComposio.contains(#"env_http_headers = { "x-api-key" = "HEYZO_COMPOSIO_KEY" }"#)
              && !codexConfig.contains("mcp_servers"), "composio : serveur MCP de Codex seulement avec une session")
        check(Composio.linkOutcome("ACTIVE") == true && Composio.linkOutcome("failed") == false && Composio.linkOutcome("EXPIRED") == false
              && Composio.linkOutcome("INITIATED") == nil && Composio.linkOutcome(nil) == nil, "composio : suivi de la connexion")
        check(ConnectorKind.shown.first == .composio && !ConnectorKind.shown.contains(where: ConnectorKind.retired.contains)
              && ConnectorKind.retired == [.calendar, .notion], "intégrations : Calendrier et Notion locaux masqués, Composio d'abord")
        let composioAccounts = Composio.activeAccounts(["items": [
            ["id": "ca_2", "toolkit": ["slug": "gmail"], "status": "ACTIVE", "alias": "perso", "state": ["val": ["displayName": "alex@example.com"]]],
            ["id": "ca_3", "toolkit": ["slug": "slack"], "status": "INITIATED", "alias": "Glint"],
            ["id": "ca_1", "toolkit": ["slug": "gmail"], "status": "ACTIVE", "alias": "pro", "word_id": "gmail_red-castle"],
            ["id": "ca_4", "toolkit": ["slug": "notion"], "status": "ACTIVE", "alias": "", "word_id": "notion_blue-sky"]]])
        check(composioAccounts.map(\.id) == ["ca_2", "ca_1", "ca_4"] && composioAccounts[0].label == "alex@example.com"
              && composioAccounts[2].name == "notion_blue-sky" && composioAccounts[2].alias == nil, "composio : plusieurs comptes par app lus")
        check(Composio.accountsLine(composioAccounts) == "gmail : perso, pro ; notion : notion_blue-sky"
              && Composio.accountsLine(composioAccounts, toolkits: ["notion"]) == "notion : notion_blue-sky"
              && Composio.toolkit(of: "GOOGLECALENDAR_EVENTS_LIST") == "googlecalendar", "composio : comptes résumés par app")
        let sse = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\n\n".utf8)
            + Data("data: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"deux\"},{\"type\":\"image\"}]}}\r\n\r\n".utf8)
        let fromSSE = ComposioMCP.rpcResponse(sse, contentType: "text/event-stream", id: 3)
        let fromJSON = ComposioMCP.rpcResponse(Data(#"{"jsonrpc":"2.0","id":"4","error":{"code":-32602,"message":"outil inconnu"}}"#.utf8), contentType: "application/json", id: 4)
        check(fromSSE.map { ComposioMCP.toolResult($0) }?.text == "deux" && fromSSE.map { ComposioMCP.toolResult($0) }?.isError == false
              && fromJSON.map { ComposioMCP.toolResult($0) }?.text == "Échec Composio : outil inconnu" && fromJSON.map { ComposioMCP.toolResult($0) }?.isError == true
              && ComposioMCP.rpcResponse(Data(#"{"id":9}"#.utf8), contentType: "application/json", id: 4) == nil, "composio : réponses JSON-RPC lues (SSE et JSON)")
        check(Composio.isReadOnly("GMAIL_FETCH_EMAILS") && Composio.isReadOnly("GOOGLECALENDAR_EVENTS_LIST")
              && !Composio.isReadOnly("GMAIL_SEND_EMAIL") && !Composio.isReadOnly("GMAIL_REPLY_TO_THREAD") && !Composio.isReadOnly("SLACK_CHAT_POST_MESSAGE")
              && !Composio.isReadOnly("GMAIL_DELETE_MESSAGE") && !Composio.isReadOnly("GMAIL_GET_AND_TRASH") && !Composio.isReadOnly("STRIPE_PAY_INVOICE"),
              "composio : lecture libre, écriture sous accord")
        let searchText = #"{"successful":true,"data":{"results":[{"primary_tool_slugs":["GMAIL_FETCH_EMAILS"],"related_tool_slugs":["GMAIL_FETCH_EMAILS","GMAIL_GET_PROFILE"]}],"tool_schemas":{"GMAIL_FETCH_EMAILS":{"description":"Fetch emails","input_schema":{"properties":{"query":{},"max_results":{},"user_id":{}},"required":["user_id"]}}},"toolkit_connection_statuses":[{"toolkit":"gmail","has_active_connection":false}]}}"#
        let searched = Composio.searchSummary(searchText, accounts: composioAccounts)
        check(searched.contains("- GMAIL_FETCH_EMAILS : Fetch emails. Paramètres : user_id (obligatoire), max_results, query")
              && searched.contains("- GMAIL_GET_PROFILE") && searched.contains("gmail : PAS connecté")
              && searched.contains("gmail a plusieurs comptes : perso, pro") && !searched.contains("notion")
              && Composio.searchSummary("pas du json") == "pas du json",
              "composio : recherche d'outils résumée (\(searched))")
        let executed = Composio.executeResult(["result_type": "completed", "data": ["messages": [["subject": "Devis"]]], "error": NSNull(), "log_id": "l1"])
        let executeFailed = Composio.executeResult(["result_type": "failed", "data": [:], "error": "no connection"])
        let executeBlocked = Composio.executeResult(["result_type": "blocked", "message": "hook", "reason": "refus"])
        check(executed.text == #"{"messages":[{"subject":"Devis"}]}"# && !executed.isError && executeFailed == ("Échec : no connection", true)
              && executeBlocked.isError,
              "composio : résultat d'un outil lu")
        let composioRules = Jobs.protocolRules(URL(fileURLWithPath: "/tmp"), composio: true, accounts: Composio.accountsLine(composioAccounts))
        check(composioRules.contains("passe d'abord par WAIT_FOR") && composioRules.contains("COMPOSIO_SEARCH_TOOLS")
              && composioRules.contains("Comptes connectés : gmail : perso, pro") && composioRules.contains("paramètre account")
              && !Jobs.protocolRules(URL(fileURLWithPath: "/tmp")).contains("COMPOSIO") && Jobs.activity("mcp__composio__COMPOSIO_SEARCH_TOOLS") == "passe par tes apps",
              "composio : consignes des tâches (accord avant d'écrire)")
        check(ConnectorRegistry.tools(for: .composio).map(\.name) == ["composio_chercher", "composio_executer"]
              && BrainPrompt.toolRules.contains("accord: true"), "composio : outils et consignes du cerveau")

        // Dictée : corrections apprises.
        let learned = CorrectionLearner.corrections(inserted: "envoie le devis à glinte demain", now: "Bonjour, envoie le devis à Glint demain")
        check(learned.count == 1 && learned[0].0 == "glinte" && learned[0].1 == "Glint", "dictée : correction proche apprise (\(learned))")
        check(CorrectionLearner.corrections(inserted: "envoie le devis demain", now: "tout autre chose écrite ici maintenant").isEmpty,
              "dictée : texte réécrit = rien appris")
        check(CorrectionLearner.apply("j'ai vu glinte et Glinteur", rules: ["glinte": "Glint"]) == "j'ai vu Glint et Glinteur",
              "dictée : correction sur mot entier seulement")

        // Guide : tolérance du clic.
        let guideTarget = Guide.Target(rect: CGRect(x: 100, y: 100, width: 40, height: 20), label: "x", hover: false)
        check(Guide.hit(CGPoint(x: 90, y: 110), guideTarget) && !Guide.hit(CGPoint(x: 80, y: 110), guideTarget), "guide : clic juste à côté accepté, plus loin refusé")

        // Document actif : fichiers texte, riche, binaire.
        let folder = FileManager.default.temporaryDirectory
        let md = folder.appendingPathComponent("heyzo-selftest.md"), bin = folder.appendingPathComponent("heyzo-selftest.bin"), rtf = folder.appendingPathComponent("heyzo-selftest.rtf")
        try? "# Titre\nCorps".write(to: md, atomically: true, encoding: .utf8)
        try? Data([0, 1, 2, 0]).write(to: bin)
        try? NSAttributedString(string: "Texte riche").rtf(from: NSRange(location: 0, length: 11), documentAttributes: [:])?.write(to: rtf)
        check(ActiveDocument.fileText(md).0 == "# Titre\nCorps" && ActiveDocument.fileText(bin).0 == nil && ActiveDocument.fileText(rtf).0 == "Texte riche",
              "document : md et rtf lus, binaire refusé")

        check(CloudVoice.retryDelay("limit: 100 requests per day on Tier 1). Please retry in 14h12m8s or upgrade") == 51128
              && CloudVoice.retryDelay("Please retry in 37.5s.") == 37.5 && CloudVoice.retryDelay("quota") == nil, "voix : délai de reprise lu dans le refus")

        let starts = Voice.partStarts([10, 30, 60], total: 5)
        check(starts == [0, 0.5, 2] && Voice.partStarts([], total: 3).isEmpty, "voix groupée : début de chaque phrase au prorata (\(starts))")

        // Oreilles Gemini : premier message et raccord du texte.
        let setup = GeminiTranscriber.setup(terms: ["Glint", "Pecora"])["setup"] as? [String: Any]
        check(setup?["model"] as? String == "models/gemini-3.5-transcribe-live", "oreilles : modèle transcribe-live")
        check(((setup?["inputAudioTranscription"] as? [String: Any])?["customVocabulary"] as? [String]) == ["Glint", "Pecora"], "oreilles : vocabulaire envoyé")
        check((((setup?["realtimeInputConfig"] as? [String: Any])?["automaticActivityDetection"] as? [String: Any])?["disabled"] as? Bool) == true, "oreilles : parole marquée à la main")
        check(GeminiTranscriber.joined("Ouvre ", interim: " Notion") == "Ouvre Notion" && GeminiTranscriber.joined("", interim: "a") == "a", "oreilles : raccord du texte")
        check((CloudVoice.geminiBody("x", voice: "Kore")["model"] as? String) == "gemini-3.8-flash-lite-tts", "bouche : Flash-Lite TTS")

        // Prise de main (étape 6) : machine d'accord, garde de l'exécuteur, Échap, tâches.
        MainActor.assumeIsolated {
            var clock = Date(timeIntervalSince1970: 1_000_000)
            var resumed: [(String, Takeover.End)] = []
            @MainActor func fresh() -> Takeover {
                let t = Takeover()
                t.now = { clock }
                t.enabled = { true }
                t.resumeJob = { id, end, _ in resumed.append((id, end)) }
                return t
            }
            var t = fresh()
            check(t.offer(goal: "écrire bonjour", then: nil, say: nil).text.contains("\"offered\"") && t.isOffered && t.model.phase == .consent,
                  "prise de main : offre → carte")
            _ = t.offer(goal: "écrire au revoir", then: nil, say: nil)
            if case .offered(let o) = t.state { check(o.goal == "écrire au revoir", "prise de main : une seconde offre remplace la première") }
            check(!t.allows(member: "left_click") && !t.allows(member: "type") && !t.allows(member: "key") && !t.allows(member: "scroll")
                  && t.allows(member: "screenshot") && t.allows(member: "zoom") && t.allows(member: "cursor_position"),
                  "prise de main : sans oui, seules captures et position passent")
            check(t.start(goal: nil).isError, "prise de main : démarrer dans le tour de l'offre est refusé (pas de oui)")
            check(t.answer(yes: true, consent: .card) && t.isDriving && t.allows(member: "left_click") && t.model.phase == .driving,
                  "prise de main : Approuver → conduite, clics permis")
            check(t.offer(goal: "autre chose", then: nil, say: nil).text.contains("Tu conduis déjà"), "prise de main : pas d'offre pendant une conduite")
            let bound = t.turnBegan()
            t.turnEnded(bound - 1)
            check(t.isDriving, "prise de main : la fin d'un autre tour ne rend pas la main")
            t.turnEnded(bound)
            check(t.isIdle && t.lastEndedAt == clock, "prise de main : fin du tour de conduite → la main revient")

            t = fresh()
            check(t.start(goal: "ouvrir les réglages").isError && t.isOffered, "prise de main : démarrer sans offre lève la carte et refuse")
            _ = t.answer(yes: false)
            check(t.isIdle && t.offer(goal: "Ouvrir les RÉGLAGES !", then: nil, say: nil).text.contains("déjà dit pas maintenant"),
                  "prise de main : un refus bloque la même demande (casse, accents, ponctuation)")
            check(Takeover.goalKey("Ajouter la Ligne de basse") == Takeover.goalKey("ajouter la ligne de bassé"), "prise de main : clé de but stable")

            t = fresh()
            let offeredTurn = t.turnBegan()
            _ = t.offer(goal: "écrire bonjour", then: nil, say: nil)
            _ = t.turnBegan()
            check(offeredTurn > 0 && t.start(goal: nil).text.contains("started") && t.isDriving, "prise de main : oui entendu au tour suivant, sous 30 s → conduite")
            t.finish(.escape)
            check(t.isIdle && t.model.phase == .ended && t.model.banner == "À toi.", "prise de main : Échap → « À toi. »")

            t = fresh()
            _ = t.offer(goal: "écrire bonjour", then: nil, say: nil)
            _ = t.turnBegan()
            clock = clock.addingTimeInterval(31)
            check(t.start(goal: nil).isError, "prise de main : un oui de plus de 30 s ne suffit pas")
            clock = clock.addingTimeInterval(30)
            t.expireIfStale()
            check(t.isIdle && !t.offer(goal: "écrire bonjour", then: nil, say: nil).isError, "prise de main : carte expirée à 60 s, pas comptée comme refus")

            t = fresh()
            resumed = []
            _ = t.offer(goal: "écrire bonjour", then: nil, say: nil)
            t.jobRequest(id: "j1", label: "Rapport", pilot: PilotRequest(step: "Dans Keynote, exporte Deck.key en PDF", label: "exporter le deck", why: "pour Sarah"))
            check(t.isOffered, "prise de main : une demande de tâche attend derrière la carte")
            _ = t.answer(yes: false)
            if case .offered(let o) = t.state {
                check(o.origin == .job(id: "j1", label: "Rapport") && o.title == "Rapport a besoin d'un geste sur ton Mac : exporter le deck"
                      && o.line.contains("pour Sarah"), "prise de main : carte suivante = la tâche, titre de HeyClicky")
            } else { check(false, "prise de main : carte suivante = la tâche") }
            _ = t.answer(yes: false)
            check(resumed.count == 1 && resumed[0].0 == "j1" && resumed[0].1 == .declined, "prise de main : tâche reprise avec le refus")
            t.enabled = { false }
            t.jobRequest(id: "j2", label: "X", pilot: PilotRequest(step: "a", label: "a", why: nil))
            check(t.offer(goal: "x", then: nil, say: nil).text.contains("désactivé") && resumed.last?.1 == .disabled,
                  "prise de main : pilotage coupé dans les réglages → refus, la tâche le sait")

            // Correctifs de relecture : oui d'un tour de l'app, tour en erreur, oui dit pour une autre carte, réglage coupé.
            t = fresh()
            _ = t.turnBegan()
            _ = t.offer(goal: "écrire bonjour", then: nil, say: nil)
            _ = t.turnBegan(byUser: false)
            check(t.start(goal: nil).isError && t.isOffered, "prise de main : une étape de guide ou une relance de l'app ne vaut pas oui")
            check(!t.answer(yes: true, consent: .spoken) && t.isOffered, "prise de main : oui dit sans que Haiku ait vu la carte, ignoré")
            _ = t.noteForFrontBrain()
            check(t.answer(yes: true, consent: .spoken) && t.isDriving, "prise de main : oui dit pour la carte vue → conduite")
            var ended: Takeover.End?
            t.onEnded = { _, end, _ in ended = end }
            let driveTurn = t.turnBegan()
            check(t.awaitsDriveTurn(Takeover.Offer(id: 0, goal: "", then: nil, origin: .voice, title: "", line: "", createdAt: clock, turn: 0)) == false,
                  "prise de main : le tour de conduite a commencé, plus d'attente")
            t.turnEnded(driveTurn, ok: false)
            check(t.isIdle && ended == .failed, "prise de main : tour coupé ou en erreur → échec, pas « fait »")

            t = fresh()
            resumed = []
            t.jobRequest(id: "j3", label: "Rapport", pilot: PilotRequest(step: "a", label: "a", why: nil))
            t.enabled = { false }
            check(t.answer(yes: true) && t.isIdle && resumed.last?.1 == .disabled, "prise de main : réglage coupé entre la carte et le oui → pas de conduite")

            check(Takeover.movesPointer("left_click") && Takeover.movesPointer("scroll") && !Takeover.movesPointer("wait")
                  && !Takeover.movesPointer("type") && !Takeover.movesPointer("key") && !Takeover.movesPointer("screenshot"),
                  "prise de main : le repère du pointeur ne bouge qu'après un geste de souris de Zo")
            check(Takeover.moved(from: .zero, to: CGPoint(x: 23, y: 0)) == false && Takeover.moved(from: .zero, to: CGPoint(x: 24, y: 0)),
                  "prise de main : la souris a bougé à 24 pt, pas à 23")
            let yes = Takeover.yesMessage(goal: "écrire bonjour", job: nil)
            check(yes.contains("écrire bonjour") && yes.contains("dis « la touche Échap », jamais « esc »") && yes.contains("terminer_pilotage"),
                  "prise de main : note du oui (but, touche Échap, jamais esc)")
            check(BrainPrompt.takeoverTools.compactMap { $0["name"] as? String } == ["proposer_pilotage", "demarrer_pilotage", "terminer_pilotage"]
                  && ((BrainPrompt.takeoverTools[2]["input_schema"] as? [String: Any])?["required"] as? [String]) == ["resume"]
                  && ((BrainPrompt.takeoverTools[0]["input_schema"] as? [String: Any])?["required"] as? [String]) == ["but"],
                  "prise de main : schémas des trois outils")
        }
        check(Companion.escapeLayer(handoff: true, driving: true, offered: true, busy: true, ink: true) == .handoff
              && Companion.escapeLayer(handoff: false, driving: true, offered: false, busy: true, ink: true) == .drive
              && Companion.escapeLayer(handoff: false, driving: false, offered: true, busy: true, ink: true) == .card
              && Companion.escapeLayer(handoff: false, driving: false, offered: false, busy: true, ink: true) == .busy
              && Companion.escapeLayer(handoff: false, driving: false, offered: false, busy: false, ink: true) == .ink
              && Companion.escapeLayer(handoff: false, driving: false, offered: false, busy: false, ink: false) == .none,
              "Échap : zone, conduite, carte, Zo occupé, dessin, dans cet ordre")
        let pilotTags = Jobs.parse("Je ne peux pas l'exporter moi-même.\nDEMANDE_PILOTAGE: exporter le morceau | Dans Ableton, exporte le morceau en WAV sur le Bureau. | pour Sarah")
        check(pilotTags.pilot == PilotRequest(step: "Dans Ableton, exporte le morceau en WAV sur le Bureau.", label: "exporter le morceau", why: "pour Sarah"),
              "tâche : DEMANDE_PILOTAGE lue (pas, consigne, raison)")
        check(Jobs.parse("DEMANDE_PILOTAGE: ouvre Keynote").pilot == PilotRequest(step: "ouvre Keynote", label: "ouvre Keynote", why: nil)
              && Jobs.parse("fin < computer_use_request > Dans Keynote, exporte \n</COMPUTER_USE_REQUEST>").pilot?.step == "Dans Keynote, exporte"
              && Jobs.parse("<COMPUTER_USE_REQUEST>  </COMPUTER_USE_REQUEST>").pilot == nil,
              "tâche : une seule partie, bloc COMPUTER_USE_REQUEST, bloc vide ignoré")
        let done = Jobs.pilotResumeText(step: "exporter", outcome: .finished, summary: "Exporté sur /Users/alex/Desktop/Deck.pdf.")
        check(done.contains("/Users/alex/Desktop/Deck.pdf") && done.contains("vérifie le résultat toi-même")
              && Jobs.pilotResumeText(step: "x", outcome: .declined, summary: "").contains("Ne redemande pas"),
              "tâche : reprise avec les chemins complets, refus sans redemande")

        print(failures == 0 ? "selftest : tout passe" : "selftest : \(failures) échec(s)")
        exit(failures == 0 ? 0 : 1)
    }
}
