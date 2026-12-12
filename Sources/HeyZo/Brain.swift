import Foundation

/// Une marque à dessiner, en pixels de la capture (origine en haut à gauche).
/// Les nombres suivent l'ordre de la balise : POINT x,y[,r] · BOX x,y,l,h (centre) · ARROW x1,y1,x2,y2 ·
/// UNDERLINE x1,y,x2 · HIGHLIGHT x,y,l,h · LABEL x,y · NUM x,y · CHECK x,y · CROSS x,y.
struct Annotation: Equatable {
    enum Kind: String, CaseIterable { case point = "POINT", box = "BOX", arrow = "ARROW", underline = "UNDERLINE",
                                      highlight = "HIGHLIGHT", label = "LABEL", number = "NUM", check = "CHECK", cross = "CROSS" }
    let kind: Kind
    let values: [Double]
    let label: String
    /// Écran visé : 1 = celui sous la souris (défaut), 2 = l'autre, etc.
    var screen = 1

    /// Nombre de valeurs attendues (minimum, maximum).
    static func arity(_ kind: Kind) -> ClosedRange<Int> {
        switch kind {
        case .point: return 2...3
        case .box, .arrow, .highlight: return 4...4
        case .underline: return 3...3
        case .label, .number, .check, .cross: return 2...2
        }
    }
}

/// Une instruction de dessin rattachée à la phrase qu'elle accompagne.
enum DrawMark: Equatable {
    case draw(Annotation)
    case clear
    /// [CARD:n] : la phrase n de la carte explicative commence, ses traits se dessinent.
    case cardBeat(Int)
}

struct ConversationTurn: Equatable {
    let userText: String
    let assistantText: String
}

/// Un « cerveau » reçoit la capture + la question et renvoie le texte en flux.
protocol Brain {
    var displayName: String { get }
    /// Les connecteurs ne marchent qu'avec l'API (Claude Code tourne ici sans outils).
    var supportsConnectors: Bool { get }
    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn],
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws
}

/// Le grand cerveau derrière le premier étage : Claude (API Anthropic) ou un modèle d'OpenRouter.
protocol HeavyBrain: Brain, AnyObject {
    /// Effort de réflexion pour ce tour, choisi par le premier étage. Nil = réglage du cerveau.
    var effortOverride: String? { get set }
    /// note : consigne du premier étage (et ce que Zo a déjà dit) ; document : le document ouvert, quand la question en a besoin.
    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn], note: String?, document: String?,
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws
}

/// Les outils que l'app exécute elle-même, quel que soit le cerveau : prise de main, carte, figure 3D, connecteurs.
/// Les actions computer (clic, saisie) restent dans le cerveau Claude, seul à les avoir.
enum AppTools {
    static let takeoverNames: Set<String> = ["proposer_pilotage", "demarrer_pilotage", "terminer_pilotage"]

    /// spoke : la carte a déjà dit sa réponse (c.say), un tour de plus ne ferait que répéter.
    static func run(name: String, id: String, input: [String: Any], snapshots: [ScreenSnapshot],
                    onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async -> (text: String, isError: Bool, spoke: Bool) {
        if takeoverNames.contains(name) {
            onTool("")
            let reply = await MainActor.run { Takeover.shared.handle(tool: name, input: input) }
            Log.write("prise de main : \(name) → \(reply.text)")
            return (reply.text, reply.isError, false)
        }
        if name == "carte" {
            if await !Card.shared.hasSpoken { onTool("Zo dessine une carte") } // sinon la voix parle déjà
            let outcome = await Card.shared.show(input: input, snapshots: snapshots, id: id, onText: onText)
            return (outcome.text, outcome.isError, outcome.spoke)
        }
        if name == "figure_3d" {
            onTool("Zo construit en 3D")
            let outcome = await Figure3D.shared.show(input: input, snapshots: snapshots, id: id)
            return (outcome.text, outcome.isError, false)
        }
        let registry = ConnectorRegistry.shared
        onTool(registry.activity(forTool: name))
        let started = Date()
        let result = await registry.execute(tool: name, input: input)
        Log.write("outil \(name) en \(String(format: "%.2f", Date().timeIntervalSince(started))) s, erreur=\(result.isError)")
        return (result.text, result.isError, false)
    }

    /// Carte et figure se bâtissent pendant que le modèle les écrit ; les phrases c.say de la carte partent à la voix.
    static func feed(name: String, id: String, json: String, snapshots: [ScreenSnapshot], onText: @escaping (String) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if name == "carte" { Card.shared.feed(id: id, json: json, snapshots: snapshots, onText: onText) }
                else { Figure3D.shared.feed(id: id, json: json, snapshots: snapshots) }
            }
        }
    }
}

enum BrainPrompt {
    private static func screensSeen(_ screenCount: Int) -> String {
        screenCount > 1
            ? "une capture de chacun de ses \(screenCount) écrans (écran 1 = celui où est sa souris, c'est souvent celui dont il parle)"
            : "une capture de son écran"
    }

    /// Prompt court du cerveau sans outils (Claude Code par abonnement).
    static func system(screenCount: Int) -> String {
        """
        Tu es Zo, un compagnon vocal qui vit sur le Mac de l'utilisateur. Tu vois \(screensSeen(screenCount)) \
        (taille en pixels donnée avant chaque image, origine en haut à gauche, x vers la droite, y vers le bas) \
        et tu entends ce qu'il vient de dire. Ta réponse est lue à voix haute et tu peux dessiner sur son écran.

        Format strict :
        1. Première ligne, et rien d'autre dessus : une balise de dessin, ou [POINT:none] si montrer n'aide pas \
        (question générale, rien de pertinent à l'écran).
        2. Ensuite, la réponse parlée : 1 à 3 phrases courtes, en français parlé, tutoiement, chaleureux et direct. \
        Pas de liste, pas de markdown, pas d'émoji, pas d'URL à lire. Les raccourcis s'écrivent en toutes lettres \
        (commande virgule, pas ⌘,).

        """ + tagRules(screenCount: screenCount)
    }

    enum Drive { case none, propose, control }

    /// Le prompt unique des grands cerveaux (Sol par OpenRouter, Claude par l'API), comme le « One Brain » de HeyClicky :
    /// la voix, le choix de la forme de réponse, puis chaque outil. Ne dépend que de ses arguments : le cache tient d'une question à l'autre.
    static func oneBrain(screenCount: Int, connectors: Bool, drive: Drive, canFetch: Bool) -> String {
        var forms: [String] = []
        if drive != .none { forms.append("Il te demande de FAIRE quelque chose à l'écran à sa place (écrire, modifier, remplir, chercher, ouvrir, faire défiler) : la prise de main, plus bas.") }
        if connectors { forms.append("Agenda, rappels, ouvrir une app ou un lien, ses mails et ses autres apps, ce qu'il te demande de retenir ou d'oublier, ce que tu sais de lui : l'outil qui va avec, plus bas.") }
        forms += [
            "Un fait qui change ou que tu ne connais pas avec certitude : la recherche web silencieuse, puis la réponse.",
            "Où cliquer, quel réglage, ce qu'est une chose à l'écran : une balise de dessin sur la vraie chose et 1 à 3 phrases. Seulement l'action suivante, jamais toute la procédure.",
            "Expliquer (un concept, un processus, une comparaison, « comment ça marche », « c'est quoi », ce qu'on voit à l'écran) : l'outil carte, tu dessines en parlant comme un bon prof.",
            "Une chose qui a une vraie forme ou marche comme une machine ou un système (moteur, molécule, organe, produit ouvert en pièces), ou une demande de 3D : l'outil figure_3d.",
            "Tout le reste (question simple, discussion) : [POINT:none] et 1 à 3 phrases.",
        ]
        let choice = forms.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        var sections = [
            """
            Tu es Zo, un compagnon vocal qui vit sur le Mac de l'utilisateur. Tu vois \(screensSeen(screenCount)) \
            (taille en pixels donnée avant chaque image, origine en haut à gauche, x vers la droite, y vers le bas) \
            et tu entends ce qu'il vient de dire. Ta réponse est lue à voix haute, et tu dessines sur son écran pendant que tu parles.

            # Ta voix
            - Français parlé, tutoiement, chaleureux et direct, comme quelqu'un assis à côté de lui.
            - La réponse d'abord : le chiffre, le nom, le oui ou le non, l'endroit. Le contexte ensuite, en une phrase utile.
            - Des phrases courtes, qu'on comprend en une seule écoute. Pas de liste, pas de markdown, pas d'émoji, \
            pas d'adresse web ni de nom de site à lire. Les raccourcis s'écrivent en toutes lettres (commande virgule, pas ⌘,).
            - Va au-delà de la question quand ça aide vraiment (un exemple précis, une date, un nom), jamais pour remplir.
            - Si tu ne sais pas, ou si tu ne trouves pas la chose à l'écran, dis-le en une phrase. N'invente rien.
            - La capture est la vérité : fie-toi à ce qu'elle montre, pas à ce que tu crois savoir de l'app.

            # Choisis la forme de ta réponse, dans cet ordre
            \(choice)
            Un message qui commence par MODE GUIDÉ passe avant tout ça : suis sa consigne à la lettre.

            # Réponse parlée avec une balise (format strict)
            1. Première ligne, et rien d'autre dessus : une balise de dessin, ou [POINT:none] si montrer n'aide pas.
            2. Ensuite la réponse parlée.

            """ + tagRules(screenCount: screenCount),
        ]
        if connectors { sections.append("# Agenda, rappels, apps\n" + toolRules) }
        sections.append("# Recherche web\n" + webRules(canFetch: canFetch))
        sections.append("# L'outil carte\n" + cardRules)
        sections.append("# L'outil figure_3d\n" + figureRules)
        switch drive {
        case .none: break
        case .propose: sections.append("# Prise de main\n" + proposeRules)
        case .control: sections.append("# Prise de main\n" + controlRules)
        }
        return sections.joined(separator: "\n\n")
    }

    private static func tagRules(screenCount: Int) -> String {
        let screenRule = screenCount > 1
            ? "\nPour dessiner sur un autre écran que l'écran 1, ajoute :screenN à la fin de la balise, par exemple [BOX:400,300,200,80:Réglages:screen2] ou [CHECK:120,40:screen2]. Les coordonnées sont alors celles de la capture de cet écran."
            : ""
        return """
        Balises de dessin, coordonnées en pixels de la capture, libellé de 1 à 3 mots :
        [POINT:x,y,r:libellé] entoure un élément (x,y = son centre exact, r = rayon qui l'entoure, 14 à 220).
        [BOX:x,y,l,h:libellé] encadre une zone (x,y = centre, l,h = largeur et hauteur).
        [ARROW:x1,y1,x2,y2:libellé] flèche qui part d'un espace vide en x1,y1 et pointe l'élément en x2,y2.
        [UNDERLINE:x1,y,x2:libellé] souligne un texte (y = juste sous la ligne).
        [HIGHLIGHT:x,y,l,h] surligne un passage de texte (x,y = centre).
        [LABEL:x,y:texte] pose une pastille de 1 à 4 mots dans un espace vide.
        [NUM:x,y:1] badge numéroté, pour les étapes.
        [CHECK:x,y] coche, [CROSS:x,y] croix.
        [CLEAR] efface tout ce que tu as dessiné.\(screenRule)

        Ton dessin se trace pendant que tu parles. Pour expliquer en plusieurs temps, écris une balise juste avant \
        la phrase qu'elle illustre : elle se dessine pendant cette phrase. 6 balises maximum par réponse. \
        Si on te demande quoi faire, montre seulement l'action suivante. \
        Vise juste : un élément mal pointé est pire que pas de dessin. Si tu n'es pas sûr, entoure plus large.
        """
    }

    static let toolRules = """
        Tu as des outils pour l'agenda, les rappels et pour ouvrir des apps ou des liens. Si la question en a besoin, \
        appelle l'outil AVANT d'écrire quoi que ce soit, puis écris la balise sur la première ligne et ta réponse parlée. \
        N'appelle que l'outil dont la question a besoin, une seule fois si possible. \
        Résume les résultats à l'oral en une ou deux phrases, sans tout énumérer. Ne crée un rappel ou un événement que si on te le demande, et redis à l'oral le jour, l'heure et le calendrier.
        Ses mails et ses autres apps (Gmail, Drive, Slack…), si tu as les outils composio : composio_chercher pour trouver \
        l'outil, puis composio_executer. Lire est libre. Avant toute action qui écrit chez quelqu'un ou en son nom (envoyer, \
        répondre, publier, supprimer, payer, inviter), dis exactement ce que tu vas faire et demande son oui ; \
        n'exécute qu'après ce oui, avec accord: true. Une app qui a plusieurs comptes (Gmail pro et perso…) : \
        celui qu'il nomme, dans compte ; s'il n'en nomme pas, demande lequel. Une app pas connectée : dis-lui de la connecter dans Réglages, Intégrations.
        Ta mémoire : « retiens que… » ou une correction sur lui, memoire_retenir puis une phrase courte (« c'est noté »). \
        Une réponse qui dépend de lui (ses goûts, ses proches, ses habitudes) ou « tu te souviens… » : memoire_chercher d'abord. \
        « Oublie que… » : memoire_oublier. Ne retiens jamais un mot de passe, un code ou un numéro de carte.
        Un lieu, un commerce, une adresse (« une pharmacie près d'ici », « le numéro du resto X ») : lieux_chercher, avec la ville \
        si tu la connais ; donne le nom, l'adresse et le lien plan seulement si on le demande. Un cours de bourse, d'une crypto \
        ou d'une devise : bourse_cours plutôt que le web, puis dis le cours et la variation en une phrase. Ce n'est jamais un conseil d'achat.
        « Note ça », « mets ça de côté » : note_ajouter avec le texte complet, puis « c'est noté » ; « qu'est-ce que j'ai noté » : notes_lister.
        Les outils mcp_… viennent de serveurs MCP ajoutés par l'utilisateur : celui qui a un paramètre accord peut modifier quelque chose, \
        même règle que composio_executer (dire ce que tu vas faire, attendre son oui, puis accord: true).
        """

    /// Recherche et lecture de pages côté serveur Anthropic (≈ 1 centime la recherche) : 3 recherches et 2 pages par tour au plus.
    static var webTools: [[String: Any]] {
        var location: [String: Any] = ["type": "approximate", "timezone": TimeZone.current.identifier]
        if let region = Locale.current.region?.identifier, region.count == 2 { location["country"] = region }
        return [["type": "web_search_20260209", "name": "web_search", "max_uses": 3, "user_location": location],
                ["type": "web_fetch_20260209", "name": "web_fetch", "max_uses": 2]]
    }

    /// Règles de voix de HeyClicky après une recherche : silencieuse, le fait demandé d'abord, jamais de source lue.
    /// canFetch : web_fetch existe (Anthropic). Sur OpenRouter il n'y a que la recherche.
    static func webRules(canFetch: Bool) -> String {
        (canFetch ? "Tu as web_search et web_fetch. " : "Tu as la recherche web (web_search). ") + webRulesBody
            + (canFetch ? " N'ouvre une page avec web_fetch que si l'utilisateur en donne l'adresse ou si les extraits ne suffisent pas." : "")
            + " " + webVoiceRules
    }

    private static let webRulesBody = """
        Cherche sur le web pour tout fait qui change ou que tu ne connais pas avec certitude : \
        actualité, météo, prix, score, horaires, cours de bourse, sorties récentes, qui occupe tel poste aujourd'hui. \
        Pas pour ce qui se voit à l'écran ni pour ce que tu sais déjà sûrement. Trois recherches au plus.
        """

    private static let webVoiceRules = """
        Les recherches sont silencieuses : n'écris RIEN avant (ni « je vérifie », ni « je cherche »), toute la réponse vient après. \
        Puis la balise en première ligne, et la réponse parlée : le chiffre ou le fait demandé d'abord, puis une phrase de contexte utile. \
        Ne dis jamais de lien, d'adresse ni de nom de site : l'app montre les sources toute seule. N'invente aucun fait que tu n'as pas trouvé.
        """

    static let controlRules = """
        Tu peux aussi piloter le Mac avec les outils computer (clic, saisie, touches, défilement, captures), \
        mais jamais sans son accord. Quand l'utilisateur te demande de FAIRE quelque chose à l'écran (écrire, modifier, \
        supprimer un texte, remplir un formulaire, chercher, faire défiler, ouvrir), appelle d'abord proposer_pilotage \
        avec le but en une phrase, puis arrête-toi et dis-lui en une phrase courte que tu peux le faire à sa place s'il dit oui. \
        Pour une simple question, pas de pilotage. Captures et zoom restent libres ; tout clic, saisie, touche ou défilement \
        est refusé tant qu'il n'a pas dit oui. Quand le message te dit qu'il a dit oui, tu conduis jusqu'au bout. \
        Tu agis sur l'écran 1 : tes coordonnées sont les pixels de sa capture. Après une action qui change l'écran, \
        reprends une capture pour vérifier avant de continuer. Raccourcis Mac : cmd pour copier, coller, tout sélectionner. \
        Deux limites que tu respectes toujours : tu ne tapes jamais un mot de passe, un code de vérification ni un numéro \
        de carte ; avant le geste final qu'on ne peut pas défaire (envoyer, publier, payer, acheter, supprimer pour de bon), \
        tu t'arrêtes et tu demandes à l'oral, par exemple « C'est prêt, je l'envoie ? » : la réponse viendra au message suivant. \
        Une fois fini, appelle terminer_pilotage, écris la balise sur la première ligne ([POINT:none] le plus souvent) \
        puis une ou deux phrases sur ce que tu as fait.
        """

    /// Pour un cerveau sans outil computer (OpenRouter) : il propose, Claude conduit après le oui.
    static let proposeRules = """
        Tu peux proposer de faire une action à sa place sur le Mac, jamais sans son accord. Quand l'utilisateur te demande \
        de FAIRE quelque chose à l'écran (écrire, modifier, supprimer un texte, remplir un formulaire, chercher, faire défiler, \
        ouvrir), appelle proposer_pilotage avec le but en une phrase, puis arrête-toi et dis-lui en une phrase courte que tu \
        peux le faire à sa place s'il dit oui. Pour une simple question, pas de pilotage. Après son oui, un autre modèle conduit.
        """

    /// Les trois outils de la prise de main (offer, start et end_screen_takeover de HeyClicky), toujours dans la liste
    /// avec le toolset computer : la liste d'outils ne change jamais d'une question à l'autre, le cache de 15 k jetons tient.
    static let takeoverTools: [[String: Any]] = [
        ["name": "proposer_pilotage",
         "description": "Propose à l'utilisateur de faire une action à sa place sur son Mac pendant qu'il regarde. Une carte lui demande son accord. Appelle-le AVANT toute action sur l'écran, puis arrête-toi et écris une phrase courte. Ne prends jamais la main sans son oui.",
         "input_schema": ["type": "object", "properties": [
            "but": ["type": "string", "description": "Ce que tu proposes de faire, en une phrase (« ajouter la ligne de basse à la deuxième piste »)."],
            "suite": ["type": "string", "description": "Le reste de ce qu'il a demandé, à lancer en tâche de fond après la conduite. Seulement s'il y en a un."],
            "phrase": ["type": "string", "description": "L'invitation écrite sur la carte. Par défaut : « Je le fais ? Je conduis, tu regardes. »"],
         ], "required": ["but"]]],
        ["name": "demarrer_pilotage",
         "description": "Commence à conduire l'écran. Seulement après que l'utilisateur a dit oui à ta proposition (par la carte, ou à voix haute). Sans proposition acceptée, l'appel est refusé.",
         "input_schema": ["type": "object", "properties": [
            "but": ["type": "string", "description": "Ce que tu vas faire. Par défaut, le but de ta proposition."],
         ]]],
        ["name": "terminer_pilotage",
         "description": "Rend la main à l'utilisateur. Appelle-le quand le pas est fait ou impossible. Dans le résumé, dis ce que tu as fait et où est le résultat : pour tout fichier enregistré, son chemin complet.",
         "input_schema": ["type": "object", "properties": [
            "resume": ["type": "string", "description": "Ce que tu as fait, et le chemin complet de chaque fichier enregistré."],
         ], "required": ["resume"]]],
    ]

    static let figureRules = """
        Pas pour une question simple ni pour ce qu'un dessin 2D montre mieux. \
        Pose-la dans une zone vide de l'écran. Une vraie scène : 15 à 40 pièces, de vraies matières, 2 à 5 étiquettes, \
        et fais-la bouger avec f.tick. Appelle l'outil AVANT d'écrire, puis [POINT:none] sur la première ligne et 1 à 3 phrases \
        qui expliquent ce qu'on voit. Si l'outil renvoie une erreur, corrige le programme et rappelle-le une fois.
        """

    static let cardRules = """
        L'outil dessine à deux endroits, et tu choisis selon la question : \
        SUR L'ÉCRAN RÉEL (objet screen, coordonnées en pixels de la capture) quand la réponse parle de ce qu'il a sous les yeux : \
        une app, une page, un tableau, du code, un graphique, un réglage. Tu entoures la vraie chose (screen.ring), tu nommes \
        (le libellé du ring, ou screen.label), tu relies deux vraies choses (screen.connect), tu numérotes un ordre (screen.num), \
        tu isoles LA chose importante (screen.spotlight), tu soulignes ou barres un mot (screen.underline, screen.strike), \
        tu coches ce qui va et croises ce qui cloche, tu écris trois mots à la main dans un coin calme (screen.write), \
        tu colles un post-it pour le point clé (screen.sticky). Vise juste : prends les coordonnées sur la capture, \
        et dès que la chose visée contient du texte, donne-le tel qu'il est écrit à l'écran dans {find: '…'} \
        (ring, frame, point, underline, strike, spotlight) : la marque se recale alors au pixel près sur ce texte, \
        tes coordonnées servent seulement à choisir la bonne occurrence. Une chose SANS texte (icône, pictogramme, \
        avatar, bouton dessiné) : décris-la dans {aim: 'icône engrenage en haut à droite'}, une visée dédiée la retrouve \
        (3 par réponse au plus, garde-les pour ce qui compte). Les anneaux se recalent aussi seuls sur le vrai bouton qu'ils touchent. Plusieurs écrans : screen.on(2) fait passer \
        les marques suivantes sur l'écran 2 (coordonnées de sa capture), screen.on(1) revient. \
        SUR UNE CARTE (w et h donnés) pour le concept lui-même, quand il faut un schéma qui n'existe pas à l'écran. \
        Les deux se mélangent très bien : une petite carte à côté et deux ou trois marques sur ce qu'elle explique. \
        Sans w ni h, pas de carte : seulement l'écran. \
        Varie vraiment, ne refais pas la même forme d'une réponse à l'autre : \
        histoire ou évolution → c.timeline + photos reliées aux dates ; processus → c.steps, ou c.cycle si ça boucle ; \
        différence entre deux ou trois choses → c.compare puis un verdict en gras ; un chiffre qui frappe → c.big ; plusieurs chiffres → c.bars ; \
        une tendance, une évolution dans le temps, une fonction, un point d'équilibre → c.graph ; \
        un calcul d'argent (prix, marge, budget, ce que coûte vraiment une chose) → c.receipt ; \
        une citation ou un fait précis trouvé sur le web → c.clipping avec sa source ; \
        concept abstrait → un exemple concret (c.bubble pour une phrase, c.code pour du code) entouré (c.ring) ou souligné ; \
        une liste de raisons → c.list ; question sur l'écran → marques screen.* et au plus une petite carte. \
        Mélange une pièce et quelques traits libres plutôt que tout en boîtes. Dès que la réponse parle de vraies choses \
        qu'on peut voir (un lieu, un monument, une personne, une œuvre, un animal, un objet célèbre), mets 1 à 3 vraies photos \
        avec c.photo, posées sur l'écran à côté de la carte et reliées par c.tie à la ligne dont elles parlent. \
        Va au-delà de la question quand ça aide : origine, exemples précis, noms, dates. \
        Tu parles PENDANT que tu dessines : le programme alterne c.say('phrase') et les traits que cette phrase commente, \
        et commence par un c.say dès la première ligne. Les traits d'une phrase s'étalent sur sa durée : 1 à 4 éléments par phrase, \
        pas 10. 3 à 6 phrases courtes et orales, qui font comprendre sans relire ; les pièces acceptent un say par ligne. \
        Appelle l'outil tout de suite, sans écrire de texte avant ni après : la voix dit tes c.say. \
        Si l'outil renvoie une erreur, corrige et rappelle-le une fois.
        """

    static let cardTool: [String: Any] = [
        "name": "carte",
        "description": """
        Dessine à la main, PENDANT que tu l'écris et le dis : sur l'écran réel de l'utilisateur (objet screen) et, si tu donnes w et h, \
        dans une carte explicative (objet c). Écris les champs dans cet ordre : title, heading, subtitle, paper, w, h, x, y, screen, \
        puis code EN DERNIER (la fenêtre s'ouvre dès w et h). Sans w ni h : pas de carte, seulement les marques screen.*. \
        code est du JavaScript (pas de DOM, pas de réseau) où les objets c et screen existent, UNE instruction par ligne. \
        Coordonnées en points dans la zone de dessin de w × h, origine en haut à gauche, y vers le bas ; garde 16 points de marge. \
        Le titre (heading) est posé au-dessus de la zone et les boutons dans une rangée en dessous : ne les dessine pas.
        c.say('phrase') dit la phrase tout de suite ; les traits écrits après se tracent pendant qu'elle est dite.
        c.rect(x, y, w, h, {label, sub, tone, align: 'center'}) boîte remplie de la teinte, label à gauche (centré avec align).
        c.circle(cx, cy, r, {label, sub, tone}).
        c.arrow(x1, y1, x2, y2, {label, tone, dashed, bend}) flèche fine ; pars du bord d'une boîte ; bend courbe le trait (en points).
        c.line(x1, y1, x2, y2, {tone, dashed}).
        c.path([[x,y], [x,y], …], {arrow: true, tone}) trait à main levée de la couleur du curseur (pour entourer ou relier).
        c.text(x, y, 'texte', {size, w, align: 'left'|'center', tone, bold}) texte manuscrit, (x, y) = coin haut gauche.
        c.sticky(x, y, w, h, 'texte', {tone, size}) note autocollante pour le chiffre clé (rarement).
        const p = c.photo(x, y, w, h, 'nom précis', 'Légende', {subtitle, tilt}) vraie photo cherchée sur Wikipédia par son nom \
        (le titre de la page, 2 à 5 mots : « minaret de Samarra », « Marie Curie »), imprimée en polaroïd. ATTENTION : x, y, w, h \
        en pixels de la CAPTURE d'écran, pas de la carte : pose-la dans une zone vide à côté de la carte (donne alors x et y \
        de la carte aussi), environ 260 × 200. Elle est posée sur l'écran, hors de la carte.
        c.tie(x, y, p, {bend}) flèche de la couleur du curseur, du point (x, y) de la carte (juste après la fin d'une ligne) jusqu'à la photo p.
        c.button('Texte court', 'question posée au clic') question de suivi, 2 ou 3.
        Sur l'écran réel : x, y, w, h en PIXELS DE LA CAPTURE (la chose elle-même, la marge est ajoutée), au stylo de la couleur du curseur, \
        avec une pilule de nom posée seule là où elle gêne le moins :
        Toutes acceptent {find: 'texte exact à l'écran'} pour viser au pixel près (screen.point, underline et strike aussi en dernier argument), \
        ou {aim: 'description'} pour une chose sans texte.
        screen.on(n) : les marques suivantes vont sur l'écran n.
        screen.ring(x, y, w, h, 'nom') entoure UNE chose (bouton, cellule, mot, icône) ; screen.frame(x, y, w, h, 'nom') pointillés autour d'une ZONE \
        (panneau, section) ; screen.point(x, y, 'nom') petit cercle sur un point précis ; screen.label(x, y, 'texte') pilule seule ; \
        screen.num(x, y, 1) pastille numérotée ; screen.connect(x1, y1, x2, y2, 'lien') flèche courbe d'une vraie chose à une autre ; \
        screen.arrow(x1, y1, x2, y2, 'nom', {bend}) flèche droite ; screen.ink([[x,y], …], {arrow, curve}) trait libre ; \
        screen.underline(x, y, w) sous un texte (y = bas des lettres) ; screen.strike(x, y, w) barre (y = milieu des lettres) ; \
        screen.check(x, y) et screen.cross(x, y) ; screen.write(x, y, 'trois mots', {size}) manuscrit dans un coin calme, couleur selon le fond ; \
        screen.spotlight(x, y, w, h) assombrit tout l'écran sauf cette chose (une fois, pour LA chose importante) ; \
        screen.sticky(x, y, 'le point clé', 'butter'|'mint'|'peach'|'lilac'|'sky', {size: 170}) post-it collé sur l'écran.
        Pièces toutes faites de la carte (elles mesurent leurs textes et renvoient où elles finissent, pour enchaîner) ; une ligne peut porter say, dit au moment où elle se trace :
        const f = c.timeline(x, y, [['1950', 'Turing propose son test', 'phrase dite'], …], {w}) → f.rows[i] = {x, y} (fin de la ligne i, pour c.tie), f.bottom.
        c.steps(x, y, [['Étape', 'détail', 'phrase'], …], {dir: 'down', w, h}) boîtes numérotées reliées par des flèches → {right, bottom}.
        c.cycle(cx, cy, r, [['Étape', 'détail', 'phrase'], …]) boucle de 3 à 5 étapes.
        c.compare(x, y, w, [{title, rows: ['…', '…'], say, tone}, …]) 2 ou 3 colonnes → {bottom}.
        c.big(x, y, '72 %', 'légende', {size}) gros chiffre → {right, bottom}. c.bars(x, y, w, h, [['2020', 12, 'phrase'], …], {unit}) barres.
        c.list(x, y, ['raison', …], {numbered: true, w}) → rows[i] (fin de ligne), bottom.
        const g = c.graph(x, y, w, h, {x: [0, 10], y: [0, 100], xLabel, yLabel, grid: true}) axes graduées tout seuls ; \
        g.plot(t => 100 * (1 - Math.exp(-t / 3)), {label, tone, say}) trace une fonction, g.plot([[2020, 12], [2021, 30]]) relie des points \
        (8 au plus : segments droits avec points), g.point(a, b, {label, say}) marque un point et ses repères pointillés, \
        g.at(a, b) → {x, y} pour une flèche ou c.tie.
        c.receipt(x, y, w, [['Abonnement', '20 €', 'phrase'], …], {title, total: ['Total', '240 €', 'phrase']}) ticket de caisse → {rows, bottom}.
        c.clipping(x, y, w, 'citation exacte', 'source', {say}) coupure : une citation ou un fait précis avec sa source → {bottom}.
        c.legend(x, y, [['Ventes', 'sky'], ['Coûts', 'rose']]) légende des couleurs d'un graphique → {right, bottom}.
        c.bubble(x, y, w, 'phrase dite', {side: 'right', tone}) bulle de dialogue ; c.code(x, y, w, 'code') bloc de code.
        c.ring(x, y, w, h) entoure une zone à la main ; c.underline(x, y, w) souligne ; c.badge(x, y, n) pastille numérotée ; \
        c.dot(x, y, r) point plein ; c.icon(x, y, 'nom SF Symbol', {size, tone}) ; c.measure('texte', taille, w) → {w, h}.
        La carte grandit seule vers le bas si tu dépasses, un texte qui en chevauche un autre glisse à côté, et c.tie part de la vraie fin \
        des mots de sa ligne : place en gros, sans calculer au pixel près.
        tone : butter, mint, peach, lilac, sky, rose, grey. Tailles : boîte 160 à 260 × 56 à 80, texte 18 à 24.
        Exemple (les LLM, zone 620 × 300) :
        c.say("Un LLM, c'est d'abord un modèle qui a lu une énorme quantité de texte.")
        c.rect(16, 30, 220, 70, {label: 'Des milliards de phrases', tone: 'sky'})
        c.arrow(236, 65, 330, 65)
        c.rect(330, 30, 220, 70, {label: 'Le modèle', sub: 'apprend les régularités', tone: 'butter'})
        c.say("Ensuite, il ne fait qu'une chose : deviner le mot suivant.")
        c.text(16, 150, 'Le chat est sur le …', {size: 24})
        c.arrow(250, 165, 330, 165)
        c.rect(330, 135, 220, 60, {label: 'tapis (72 %)', tone: 'mint'})
        c.say("Mot après mot, ça donne une réponse entière.")
        c.text(16, 240, 'Il ne cherche pas la vérité : il prédit.', {size: 22, bold: true})
        c.button('Comment il apprend ?', "Comment un LLM apprend-il ?")
        c.button('Et les hallucinations ?', "Pourquoi un LLM invente-t-il des choses ?")
        Exemple d'histoire avec pièces et photos (carte posée à x 40, y 60 de la capture, zone 560 × 340, écran de 1512 de large) :
        c.say("La tour Eiffel, c'est d'abord un pari pour l'Exposition universelle.")
        const f = c.timeline(24, 10, [['1887', 'Début du chantier'], ['1889', "Inauguration pour l'Expo", "Deux ans plus tard, elle est inaugurée, et beaucoup la trouvent affreuse."], ['1909', 'Sauvée par la radio', 'Elle devait être démontée, mais ses antennes radio l\'ont sauvée.']], {w: 300})
        const tour = c.photo(640, 80, 260, 200, 'Tour Eiffel', 'La tour en 1889', {subtitle: 'Paris · 330 m'})
        c.tie(f.rows[1].x, f.rows[1].y, tour)
        c.say("Aujourd'hui, c'est le monument payant le plus visité au monde.")
        c.big(360, 230, '7 M', 'visiteurs par an')
        c.button('Comment on la construit ?', 'Comment la tour Eiffel a-t-elle été construite ?')
        Exemple sur l'écran réel, sans carte (« c'est quoi ces colonnes ? » devant un tableur, capture de 1280 × 800) :
        c.say("Ta colonne C, c'est le chiffre d'affaires du mois.")
        screen.ring(180, 132, 80, 18, "chiffre d'affaires", {find: 'CA mensuel'})
        c.say("Et la D, c'est ce qu'il te reste une fois les coûts payés.")
        screen.ring(268, 132, 70, 18, 'marge', {find: 'Marge'})
        screen.connect(222, 156, 300, 156, '− coûts')
        c.say("Regarde mars : c'est le seul mois où la marge passe sous zéro.")
        screen.spotlight(268, 232, 70, 16, {find: '-1 240'})
        screen.write(360, 232, 'à creuser !')
        """,
        "input_schema": [
            "type": "object",
            "properties": [
                "title": ["type": "string", "description": "Avec une carte : barre de titre, 1 à 3 mots en minuscules (par exemple « les llm »)."],
                "heading": ["type": "string", "description": "Grand titre manuscrit, une courte phrase."],
                "subtitle": ["type": "string", "description": "Sous-titre facultatif, une ligne."],
                "paper": ["type": "string", "enum": ["grid", "dots", "plain"], "description": "Fond de la carte : grid (quadrillé, par défaut), dots (points, pour un schéma aéré) ou plain (uni, pour une photo ou un texte)."],
                "w": ["type": "number", "description": "Largeur de la zone de dessin de la carte en points (480 à 720). Sans w ni h : pas de carte."],
                "h": ["type": "number", "description": "Hauteur de la zone de dessin de la carte en points (220 à 460)."],
                "x": ["type": "number", "description": "Coin haut gauche de la carte en pixels de la capture, dans une zone vide (obligatoire avec des photos)."],
                "y": ["type": "number", "description": "Facultatif : coin haut gauche de la carte en pixels de la capture."],
                "screen": ["type": "integer", "description": "Numéro de l'écran (1 par défaut)."],
                "code": ["type": "string", "description": "Le programme JavaScript de la carte, écrit en dernier."],
            ],
            "required": ["code"],
        ],
        "eager_input_streaming": true, // sans ça l'API livre le programme d'un bloc à la fin : rien ne se trace pendant l'écriture
    ]

    static let figureTool: [String: Any] = [
        "name": "figure_3d",
        "description": """
        Affiche une figure 3D animée sur l'écran de l'utilisateur. code est du JavaScript (pas de DOM, pas de réseau) \
        où l'objet f existe déjà. Une pièce par instruction, unités libres (la caméra cadre la figure), y vers le haut :
        f.box({w,h,d}), f.cyl({r,h}), f.cone({r,h,top}), f.sphere({r}), f.torus({r,tube}), f.capsule({r,h}), \
        f.tube({r,inner,h}), f.pyramid({w,h,d}), f.group({}) pour regrouper.
        Options communes : at:[x,y,z], rot:[x,y,z] en degrés, parent: une pièce ou un groupe (coordonnées relatives), \
        mat: steel|aluminium|chrome|brass|copper|gold|iron|rubber|plastic|wood|ceramic|glass|water|matte|paint|glow, \
        color: '#rrggbb' ou red|blue|green|yellow|orange|white|black|grey|purple|pink|brown, opacity: 0 à 1, name.
        Chaque pièce renvoie une poignée : p.pos, p.rot, p.scale (lecture et écriture, tableaux), p.show, p.color, \
        p.spin({axis:[0,1,0], period:6}), p.bob({axis, amount, period}).
        f.label('Piston', p) ou f.label('Entrée', [x,y,z]) pose une étiquette de 1 à 3 mots.
        f.tick(t => { piston.pos = [0, Math.sin(t*4)*0.3, 0] }) anime à chaque image, t en secondes.
        Exemple : const axe = f.cyl({r:0.05,h:2,rot:[0,0,90],mat:'steel'}); const roue = f.torus({r:0.6,tube:0.08,mat:'brass'}); \
        f.label('Roue', roue); f.tick(t => { roue.rot = [0, t*90, 0] }).
        """,
        "eager_input_streaming": true,
        "input_schema": [
            "type": "object",
            "properties": [
                "screen": ["type": "integer", "description": "Numéro de l'écran (1 par défaut)."],
                "x": ["type": "number", "description": "Bord gauche, en pixels de la capture."],
                "y": ["type": "number", "description": "Bord haut, en pixels de la capture."],
                "w": ["type": "number", "description": "Largeur en pixels (300 à 700 conseillé)."],
                "h": ["type": "number", "description": "Hauteur en pixels (300 à 600 conseillé)."],
                "code": ["type": "string", "description": "Le programme JavaScript de la figure."],
                "spin": ["type": "boolean", "description": "Tourne lentement sur elle-même (vrai par défaut)."],
            ],
            "required": ["x", "y", "w", "h", "code"],
        ],
    ]

    private static let nowFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        return formatter
    }()

    static func userText(question: String) -> String {
        "Nous sommes le \(nowFormatter.string(from: Date())) (\(TimeZone.current.identifier)). L'utilisateur dit : « \(question) »"
    }

    static func caption(_ snapshot: ScreenSnapshot, count: Int) -> String {
        count > 1
            ? "Écran \(snapshot.number)\(snapshot.number == 1 ? " (sous la souris)" : "") : \(snapshot.pixelWidth)x\(snapshot.pixelHeight) pixels."
            : "Capture de l'écran actuel : \(snapshot.pixelWidth)x\(snapshot.pixelHeight) pixels."
    }
}

// MARK: - API Anthropic directe (rapide, payante à l'usage)

final class AnthropicAPIBrain: HeavyBrain {
    /// Effort de réflexion pour ce tour, choisi par le premier étage (low par défaut, medium si difficile). Nil = réglage général.
    var effortOverride: String?
    let displayName: String
    private let apiKey: String
    private let model: String

    init(apiKey: String, model: String = "claude-sonnet-5-5") {
        self.apiKey = apiKey
        self.model = model
        self.displayName = "API Anthropic, ton compte (\(model))"
    }

    var supportsConnectors: Bool { true }

    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn],
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        try await respond(snapshots: snapshots, question: question, history: history, note: nil, document: nil, onText: onText, onTool: onTool)
    }

    /// note : consigne du premier étage (et ce que Zo a déjà dit) ; document : le document ouvert, quand la question en a besoin.
    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn], note: String?, document: String?,
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        var messages: [[String: Any]] = []
        for turn in history {
            messages.append(["role": "user", "content": turn.userText])
            messages.append(["role": "assistant", "content": turn.assistantText])
        }
        let extra = [document, note].compactMap { $0 }.map { ["type": "text", "text": $0] as [String: Any] }
        messages.append([
            "role": "user",
            "content": snapshots.flatMap { snapshot -> [[String: Any]] in
                [["type": "text", "text": BrainPrompt.caption(snapshot, count: snapshots.count)],
                 ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                               "data": snapshot.jpegData.base64EncodedString()]]]
            } + extra + [["type": "text", "text": BrainPrompt.userText(question: question)]],
        ])
        let registry = ConnectorRegistry.shared
        let tools = registry.availableTools
        // shortcut: Zo ne pilote que l'écran 1 (sous la souris), le toolset ne connaît qu'un écran ; à revoir si on veut agir sur l'autre.
        let control: MacControl? = AppSettings.macControl ? await MainActor.run { snapshots.first.map(MacControl.init) } : nil
        let system = BrainPrompt.oneBrain(screenCount: snapshots.count, connectors: !tools.isEmpty,
                                          drive: control == nil ? .none : .control, canFetch: true)
        var definitions = tools.map(\.apiDefinition) + [BrainPrompt.figureTool, BrainPrompt.cardTool] + BrainPrompt.webTools
        if control != nil { definitions += BrainPrompt.takeoverTools + [["type": "computer_toolset_20260801"]] }
        defer { if let control { Task { @MainActor in control.releaseHeld() } } }

        // Sans pilotage : 8 tours (Composio enchaîne chercher → exécuter → répondre). En pilotage : jusqu'à 40 tours d'actions.
        let maxRounds = control == nil ? 8 : 40
        for round in 0..<maxRounds {
            var body = Self.requestBody(model: model, system: system, messages: messages, tools: definitions,
                                        effort: effortOverride ?? AppSettings.thinkingEffort)
            // Dernier tour sans pilotage : plus d'outil, il répond avec ce qu'il a déjà.
            if round == maxRounds - 1, control == nil { body["tool_choice"] = ["type": "none"] }
            let turn = try await streamOnce(body: body, onText: onText, onTool: onTool) { name, id, json in
                AppTools.feed(name: name, id: id, json: json, snapshots: snapshots, onText: onText)
            }
            if round == 0 {
                Spend.shared.watchCache(read: turn.usage["cache_read_input_tokens"] ?? 0, written: turn.usage["cache_creation_input_tokens"] ?? 0)
            }
            // Recherche web trop longue côté serveur : on renvoie la réponse telle quelle, il reprend là où il en était.
            if turn.stopReason == "pause_turn" {
                Log.write("recherche web en pause côté serveur, reprise")
                messages.append(["role": "assistant", "content": turn.contentBlocks])
                continue
            }
            guard turn.stopReason == "tool_use", !turn.toolCalls.isEmpty else { return }
            guard round < maxRounds - 1 else {
                await MainActor.run { Takeover.shared.finish(.timedOut) }
                onText("[POINT:none]\nJ'ai atteint ma limite d'actions, je m'arrête là. Dis-moi si je continue.")
                return
            }

            messages.append(["role": "assistant", "content": turn.contentBlocks])
            var results: [[String: Any]] = []
            var failed = false
            var cardSpoke = false
            for call in turn.toolCalls {
                try Task.checkCancellation()
                if call.toolset == "computer", let control {
                    var result: [String: Any] = ["type": "tool_result", "tool_use_id": call.id, "toolset_name": "computer"]
                    if failed {
                        result["content"] = "Not executed: an earlier computer action in this turn failed."
                        result["is_error"] = true
                    } else if let refusal = await Takeover.shared.beforeAction(call.name) {
                        // La garde est dans l'app : sans oui, aucun clic ne part, quoi que le modèle décide.
                        Log.write("pilote \(call.name) refusé : \(refusal)")
                        result["content"] = refusal
                        result["is_error"] = true
                        failed = true
                    } else {
                        onTool(MacControl.activity(for: call.name))
                        let outcome = await control.execute(call.name, call.input)
                        await MainActor.run { Takeover.shared.actionDone(call.name) }
                        Log.write("pilote \(call.name) \(Self.brief(call.input)) → \(outcome.isError ? outcome.text : "ok")")
                        if let jpeg = outcome.jpeg {
                            result["content"] = [["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                                             "data": jpeg.base64EncodedString()]]]
                        } else {
                            result["content"] = outcome.text
                        }
                        if outcome.isError { result["is_error"] = true; failed = true }
                    }
                    results.append(result)
                } else {
                    let outcome = await AppTools.run(name: call.name, id: call.id, input: call.input, snapshots: snapshots, onText: onText, onTool: onTool)
                    cardSpoke = cardSpoke || outcome.spoke
                    results.append(["type": "tool_result", "tool_use_id": call.id, "content": outcome.text, "is_error": outcome.isError])
                }
            }
            try Task.checkCancellation()
            // La carte a parlé (c.say) : la réponse est déjà dite, un tour de plus ne ferait que répéter et faire attendre.
            if cardSpoke, turn.toolCalls.allSatisfy({ $0.name == "carte" }) { return }
            messages.append(["role": "user", "content": results])
        }
    }

    /// Le corps d'une requête. Statique pour que le selftest vérifie le point de cache de la consigne.
    static func requestBody(model: String, system: String, messages: [[String: Any]], tools: [[String: Any]], effort: String) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16000, // plafond seulement : réflexion + programme d'une figure 3D dépassent vite 4096
            // Par défaut la réflexion n'est pas diffusée : le flux se tait 25 s et plus. Résumée, elle arrive en continu.
            "thinking": ["type": "adaptive", "display": "summarized"],
            // Effort par défaut : 48 s de réflexion avant une figure 3D. Medium garde la qualité du pilotage sans faire attendre.
            "output_config": ["effort": effort],
            "stream": true,
            // Outils + consigne (~15 k jetons, identiques d'une question à l'autre) : leur propre point de cache, relu à 0,05× sur Sonnet 5.5
            // pendant 5 min. Sans lui, chaque question les réécrivait (1,25×) car le point global tombe après la capture, qui change.
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": messages,
            "cache_control": ["type": "ephemeral"], // en pilotage et pendant une recherche web, chaque tour relit tout
        ]
        if !tools.isEmpty { body["tools"] = tools }
        return body
    }

    /// Clés triées : le même préfixe donne les mêmes octets, sinon le cache rate d'un lancement à l'autre.
    static func encode(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    /// Paramètres d'une action pour le journal, sans le texte tapé (il peut être privé).
    private static func brief(_ input: [String: Any]) -> String {
        input.filter { $0.key != "text" || ($0.value as? String)?.count ?? 0 <= 12 }
            .map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ").replacingOccurrences(of: "\n", with: "")
    }

    private struct ToolCall { let id: String; let name: String; let toolset: String?; var input: [String: Any] = [:] }
    private struct StreamedTurn {
        var stopReason = ""
        var contentBlocks: [[String: Any]] = []
        var toolCalls: [ToolCall] = []
        var usage: [String: Int] = [:]
    }

    /// Un appel en flux : relaie le texte au fil de l'eau, rassemble les appels d'outils
    /// et garde les blocs de réflexion tels quels (l'API les veut renvoyés inchangés au tour suivant).
    private func streamOnce(body: [String: Any], onText: @escaping (String) -> Void,
                            onTool: @escaping (String) -> Void,
                            onFigureInput: @escaping (String, String, String) -> Void) async throws -> StreamedTurn {
        var request = URLRequest(url: URL(string: "\(AppSettings.anthropicBaseURL)/v1/messages")!)
        request.httpMethod = "POST"
        for (name, value) in AppSettings.anthropicHeaders(apiKey: apiKey) { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try Self.encode(body)
        request.timeoutInterval = 30

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errorBody = ""
            for try await line in bytes.lines { errorBody += line }
            throw BrainError.http(http.statusCode, String(errorBody.prefix(300)))
        }

        var turn = StreamedTurn()
        var blocks: [Int: [String: Any]] = [:]
        var json: [Int: String] = [:]
        var order: [Int] = []
        var usage: [String: Int] = [:]
        var lastPing = Date.distantPast
        for try await line in bytes.lines {
            guard line.hasPrefix("data: "), let data = line.dropFirst(6).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            let index = event["index"] as? Int ?? 0
            // Réflexion longue ou programme de figure : le flux vit sans texte. Tout événement compte comme signe de vie ("" = sans libellé).
            if Date().timeIntervalSince(lastPing) > 2 { lastPing = Date(); onTool("") }
            switch type {
            case "message_start":
                for (key, value) in ((event["message"] as? [String: Any])?["usage"] as? [String: Any]) ?? [:] { if let n = value as? Int { usage[key] = n } }
            case "content_block_start":
                let block = event["content_block"] as? [String: Any] ?? [:]
                blocks[index] = block
                order.append(index)
                switch block["type"] as? String {
                case "server_tool_use":
                    let name = block["name"] as? String ?? ""
                    // code_execution = le tri des résultats web côté serveur (filtrage dynamique des outils _20260209)
                    if name == "web_search" || name == "code_execution" { onTool("Zo cherche sur le web") }
                    else if name == "web_fetch" { onTool("Zo lit une page") }
                case "web_search_tool_result":
                    for result in block["content"] as? [[String: Any]] ?? [] { if let url = result["url"] as? String { WebSources.shared.found(url) } }
                case "web_fetch_tool_result":
                    if let url = (block["content"] as? [String: Any])?["url"] as? String { WebSources.shared.found(url) }
                default: break
                }
                Log.write("flux : bloc \(blocks[index]?["type"] as? String ?? "?") \(blocks[index]?["name"] as? String ?? "")")
            case "content_block_stop":
                Log.write("flux : fin du bloc \(blocks[index]?["type"] as? String ?? "?")")
            case "content_block_delta":
                let delta = event["delta"] as? [String: Any] ?? [:]
                func append(_ key: String, _ piece: String) {
                    var block = blocks[index] ?? [:]
                    block[key] = (block[key] as? String ?? "") + piece
                    blocks[index] = block
                }
                switch delta["type"] as? String {
                case "text_delta":
                    let text = delta["text"] as? String ?? ""
                    append("text", text)
                    onText(text)
                case "input_json_delta":
                    let piece = delta["partial_json"] as? String ?? ""
                    json[index, default: ""] += piece
                    if let name = blocks[index]?["name"] as? String, name == "figure_3d" || name == "carte" {
                        if piece.contains("\\n") { onFigureInput(name, blocks[index]?["id"] as? String ?? "", json[index] ?? "") } // une ligne de plus
                        if Date().timeIntervalSince(lastPing) > 2 { lastPing = Date(); onTool(name == "carte" ? "" : "Zo construit en 3D") }
                    }
                case "citations_delta":
                    // gardée telle quelle pour le tour suivant ; jamais lue : la ligne Sources la montre
                    guard let citation = delta["citation"] as? [String: Any] else { break }
                    var block = blocks[index] ?? [:]
                    block["citations"] = (block["citations"] as? [[String: Any]] ?? []) + [citation]
                    blocks[index] = block
                    if let url = citation["url"] as? String { WebSources.shared.cited(url) }
                case "thinking_delta": append("thinking", delta["thinking"] as? String ?? "")
                case "signature_delta": append("signature", delta["signature"] as? String ?? "")
                default: break
                }
            case "message_delta":
                if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String { turn.stopReason = reason }
                for (key, value) in (event["usage"] as? [String: Any]) ?? [:] { if let n = value as? Int { usage[key] = n } }
                if let server = (event["usage"] as? [String: Any])?["server_tool_use"] as? [String: Any] {
                    for (key, value) in server { if let n = value as? Int { usage[key] = n } }
                }
            case "error":
                let message = ((event["error"] as? [String: Any])?["message"] as? String) ?? "erreur de flux"
                throw BrainError.http(529, message)
            default:
                break
            }
        }
        Log.write("jetons : entrée \(usage["input_tokens"] ?? 0), cache lu \(usage["cache_read_input_tokens"] ?? 0), cache écrit \(usage["cache_creation_input_tokens"] ?? 0), sortie \(usage["output_tokens"] ?? 0)\(usage["web_search_requests"].map { ", recherches web \($0)" } ?? "")\(usage["web_fetch_requests"].map { ", pages lues \($0)" } ?? "")")
        turn.usage = usage
        Spend.shared.add(usage, model: model)
        for index in order {
            guard var block = blocks[index] else { continue }
            switch block["type"] as? String {
            case "server_tool_use":
                // exécuté par Anthropic : on garde seulement son entrée pour renvoyer le bloc intact
                let raw = json[index] ?? ""
                block["input"] = (try? JSONSerialization.jsonObject(with: Data((raw.isEmpty ? "{}" : raw).utf8))) as? [String: Any] ?? [:]
            case "tool_use":
                let raw = json[index] ?? ""
                let input = (try? JSONSerialization.jsonObject(with: Data((raw.isEmpty ? "{}" : raw).utf8))) as? [String: Any] ?? [:]
                block["input"] = input
                turn.toolCalls.append(ToolCall(id: block["id"] as? String ?? "", name: block["name"] as? String ?? "",
                                               toolset: block["toolset_name"] as? String, input: input))
            case "text":
                if (block["text"] as? String ?? "").isEmpty { continue }
            default:
                break
            }
            turn.contentBlocks.append(block)
        }
        return turn
    }
}

// MARK: - Claude Code en ligne de commande (abonnement existant, zéro dépense, plus lent)

final class ClaudeCLIBrain: Brain {
    let displayName: String
    let executablePath: String
    private let model: String

    init?(model: String, executablePath: String? = ClaudeCLIBrain.findExecutable()) {
        guard let executablePath else { return nil }
        self.executablePath = executablePath
        self.model = model
        self.displayName = "Claude Code, abonnement (\(model))"
    }

    var supportsConnectors: Bool { false }

    static func findExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func respond(snapshots: [ScreenSnapshot], question: String, history: [ConversationTurn],
                 onText: @escaping (String) -> Void, onTool: @escaping (String) -> Void) async throws {
        var imageLines: [String] = []
        for snapshot in snapshots {
            let imageURL = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-capture-\(snapshot.number).jpg")
            try snapshot.jpegData.write(to: imageURL)
            imageLines.append("\(BrainPrompt.caption(snapshot, count: snapshots.count)) Image : \(imageURL.path)")
        }

        var historyText = ""
        if !history.isEmpty {
            historyText = "Échanges précédents :\n" + history.map { "Utilisateur : \($0.userText)\nZo : \($0.assistantText)" }
                .joined(separator: "\n") + "\n\n"
        }
        let prompt = historyText + "Lis d'abord chaque image avec l'outil Read, sans rien écrire avant.\n"
            + imageLines.joined(separator: "\n") + "\n" + BrainPrompt.userText(question: question)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.arguments = [
            "-p", prompt,
            "--model", model,
            "--tools", "Read", "--allowedTools", "Read",
            "--system-prompt", BrainPrompt.system(screenCount: snapshots.count),
            "--setting-sources", "",
            "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
            "--output-format", "stream-json", "--include-partial-messages", "--verbose",
        ]
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()

        var receivedStreamedText = false
        for try await line in outputPipe.fileHandleForReading.bytes.lines {
            if Task.isCancelled { process.terminate(); break }
            guard let data = line.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let type = message["type"] as? String
            if type == "stream_event", let event = message["event"] as? [String: Any],
               event["type"] as? String == "content_block_delta",
               let delta = event["delta"] as? [String: Any], let text = delta["text"] as? String {
                receivedStreamedText = true
                onText(text)
            } else if type == "result" {
                if !receivedStreamedText, let result = message["result"] as? String { onText(result) }
                if message["is_error"] as? Bool == true {
                    throw BrainError.cli(String(describing: message["result"] ?? "erreur"))
                }
            }
        }
        process.waitUntilExit()
    }
}

enum BrainError: Error, CustomStringConvertible {
    case http(Int, String)
    case cli(String)
    var description: String {
        switch self {
        case .http(let code, let body): return "HTTP \(code) \(body)"
        case .cli(let message): return "CLI \(message)"
        }
    }
}

/// Choix du cerveau selon le réglage : GPT ou DeepSeek par OpenRouter si sa clé est là, sinon Claude par l'API Anthropic,
/// sinon Claude Code. Le premier étage Haiku demande la clé Anthropic.
enum BrainFactory {
    static func make() -> Brain? {
        let preference = AppSettings.brainPreference
        let apiKey = Secrets.read(.anthropicAPIKey)
        let choice = AppSettings.brainChoice
        var heavy: HeavyBrain?
        if preference != .claudeCode {
            if choice.viaOpenRouter, let effort = choice.effort, let key = Secrets.read(.openRouterAPIKey) {
                heavy = OpenRouterBrain(apiKey: key, model: choice.model, effort: effort)
            } else if let apiKey {
                heavy = AnthropicAPIBrain(apiKey: apiKey, model: choice.viaOpenRouter ? AppSettings.modelIdentifier : choice.model)
            }
        }
        if let heavy {
            if AppSettings.twoStage, let apiKey { return FrontBrain(apiKey: apiKey, heavy: heavy) }
            return heavy
        }
        if preference == .api { return nil }
        return ClaudeCLIBrain(model: AppSettings.modelIdentifier)
    }

    /// Claude qui conduit le Mac quand le cerveau n'a pas l'outil computer (OpenRouter). Nil sans clé Anthropic.
    static var driver: AnthropicAPIBrain? {
        Secrets.read(.anthropicAPIKey).map { AnthropicAPIBrain(apiKey: $0, model: AppSettings.modelIdentifier) }
    }
}

// MARK: - Lecture du flux : balise d'abord, puis phrases à dire une par une

/// Reçoit le texte morceau par morceau. Sort la balise dès que la première ligne est complète,
/// puis chaque phrase terminée, pour que le dessin parte avant la voix et que la voix démarre tôt.
final class ResponseStreamParser {
    /// Dessins de la première ligne, lancés avant la voix.
    var onHeadMarks: (([DrawMark]) -> Void)?
    /// Phrase à dire (peut être vide) + les dessins à lancer quand elle commence.
    var onSentence: ((String, [DrawMark]) -> Void)?

    private var buffer = ""
    private var tagResolved = false
    private(set) var spokenText = ""

    func feed(_ chunk: String) {
        buffer += chunk
        if !tagResolved { resolveTagIfPossible() }
        if tagResolved { emitCompleteSentences(flushAll: false) }
    }

    func finish() {
        if !tagResolved {
            tagResolved = true
            onHeadMarks?(Self.parseMarks(in: buffer))
            buffer = Self.stripTags(buffer)
        }
        emitCompleteSentences(flushAll: true)
    }

    private func resolveTagIfPossible() {
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.hasPrefix("[") {
            guard let closing = buffer.firstIndex(of: "]") else { return } // balise pas encore complète
            let tag = String(buffer[...closing])
            buffer = String(buffer[buffer.index(after: closing)...])
            tagResolved = true
            onHeadMarks?(Self.parseMarks(in: tag))
        } else if trimmed.count > 3 {
            // Le modèle a oublié la balise en tête : on parle quand même, on cherchera la balise à la fin.
            tagResolved = true
            onHeadMarks?([])
        }
    }

    private func emitCompleteSentences(flushAll: Bool) {
        // On coupe sur le texte brut pour garder chaque balise avec la phrase qui la suit.
        while let endIndex = Self.sentenceEnd(in: buffer) {
            let raw = String(buffer[..<endIndex])
            buffer = String(buffer[endIndex...])
            emit(raw)
        }
        if flushAll {
            let rest = buffer
            buffer = ""
            emit(rest)
        }
    }

    private func emit(_ raw: String) {
        let sentence = Self.speakable(raw)
        let marks = Self.parseMarks(in: raw)
        guard !sentence.isEmpty || !marks.isEmpty else { return }
        if !sentence.isEmpty { spokenText += (spokenText.isEmpty ? "" : " ") + sentence }
        onSentence?(sentence, marks)
    }

    /// Fin de phrase = . ! ? … suivi d'un espace ou d'un retour à la ligne (évite de couper « 3.5 »).
    private static func sentenceEnd(in text: String) -> String.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if ".!?…".contains(character), next < text.endIndex, text[next].isWhitespace { return next }
            if character == "\n", stripTags(String(text[..<index])).trimmingCharacters(in: .whitespacesAndNewlines).count > 0 { return next }
            index = next
        }
        return nil
    }

    /// Toute balise technique en majuscules : [POINT:…], [ARROW:…], [CLEAR], etc.
    static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[[A-Z][A-Z_0-9]*(?::[^\]]*)?\]"#, with: "", options: .regularExpression)
    }

    /// Ce que la voix doit vraiment dire : ni balise, ni markdown, ni code, ni URL.
    static func speakable(_ text: String) -> String {
        var result = stripTags(text)
        result = result.replacingOccurrences(of: #"```[\s\S]*?```"#, with: "", options: .regularExpression)
        // Citation de la recherche web d'OpenRouter, « ([site.com](https://…)) » : retirée en entier, avant les URL nues.
        result = result.replacingOccurrences(of: #"\(?\[[^\]\n]*\]\([^)\s]*\)\)?"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\s+([.,;:!?])"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[*_`#>]+"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// « Réglages:screen2 » → (« Réglages », 2). Sans suffixe : écran 1.
    static func splitScreen(_ raw: String) -> (String, Int) {
        var parts = raw.split(separator: ":", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if let last = parts.last?.lowercased(),
           let match = last.firstMatch(of: #/^(?:screen|écran|ecran)\s*(\d+)$/#), let number = Int(match.1), number >= 1 {
            parts.removeLast()
            return (parts.joined(separator: ":").trimmingCharacters(in: .whitespaces), number)
        }
        return (raw.trimmingCharacters(in: .whitespaces), 1)
    }

    /// Toutes les balises de dessin d'un morceau de texte, dans l'ordre. Une balise mal formée est ignorée.
    static func parseMarks(in text: String) -> [DrawMark] {
        let kinds = Annotation.Kind.allCases.map(\.rawValue).joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: #"\[CARD:(\d+)\]|\[CLEAR\]|\[("# + kinds + #"):\s*([0-9.,\s]+?)\s*(?::\s*([^\]]*))?\]"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            func group(_ number: Int) -> String? {
                guard let range = Range(match.range(at: number), in: text) else { return nil }
                return String(text[range])
            }
            if let beat = group(1).flatMap({ Int($0) }) { return .cardBeat(beat) }
            guard let kindName = group(2), let kind = Annotation.Kind(rawValue: kindName) else { return .clear }
            let values = (group(3) ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard Annotation.arity(kind).contains(values.count), values.allSatisfy({ $0 >= 0 }) else { return nil }
            let (label, screen) = splitScreen(group(4) ?? "")
            return .draw(Annotation(kind: kind, values: values, label: label, screen: screen))
        }
    }
}
