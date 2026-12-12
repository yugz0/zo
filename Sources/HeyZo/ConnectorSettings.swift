import SwiftUI

/// Intégrations : tes apps passent par Composio (connexion en un clic, plusieurs comptes par app) ;
/// seuls Rappels et Apps et liens restent sur le Mac, faute d'équivalent chez Composio.
struct ConnectorSettings: View {
    @ObservedObject private var registry = ConnectorRegistry.shared
    @ObservedObject private var state = AppState.shared
    @State private var notionToken = ""
    @State private var composioKey = ""
    @State private var composioAccounts: [Composio.Account]?
    /// App dont on demande le nom du compte (deuxième compte et suivants), avant d'ouvrir le navigateur.
    @State private var naming: String?
    @State private var composioAlias = ""
    @State private var otherApp = ""
    /// App en cours de connexion dans le navigateur.
    @State private var waiting: String?
    @State private var composioNote: String?
    @State private var removal: Composio.Account?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connecte tes apps en un clic : Zo ouvre la page de connexion (Google, Notion, Slack…), tu te connectes, c'est tout. Tu peux ajouter plusieurs comptes par app. Tout passe par Composio, qui sert aussi aux tâches de fond. Le résultat part au cerveau avec ta question.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if state.brainName.hasPrefix("Claude Code") {
                Label("Le cerveau actif est Claude Code : les intégrations ne marchent qu'avec l'API (Cerveau et modèle). Les tâches de fond, elles, les ont.",
                      systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            Text("Tes apps").font(.headline)
            if registry.statuses[.composio] == .ready { apps } else { composioSetup }

            Divider().padding(.vertical, 4)
            Text("Sur ton Mac").font(.headline)
            ForEach(ConnectorKind.shown.filter { $0 != .composio }) { kind in row(kind) }

            Divider().padding(.vertical, 4)
            Text("Connecteurs MCP perso").font(.headline)
            CustomMCPSettings { registry.refresh() }
        }
        .onAppear { registry.refresh(); if registry.statuses[.composio] == .ready { loadAccounts() } }
        .confirmationDialog(removal.map { "Déconnecter \(appName($0.toolkit)) « \($0.name) » ?" } ?? "", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button("Déconnecter", role: .destructive) { if let account = removal { remove(account) } }
        } message: { Text("Zo et tes tâches n'y auront plus accès. Tu pourras le reconnecter.") }
    }

    // MARK: Composio

    /// Première fois seulement : la clé du projet Composio, qui relie Zo à ton compte.
    private var composioSetup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Une seule fois, pour relier Zo à ton compte Composio (gratuit, 10 000 appels par mois) :").font(.callout)
            Text("1. Ouvre Composio, va dans les réglages du projet et copie la clé d'API (elle commence souvent par ak_).").font(.callout).foregroundStyle(.secondary)
            Text("2. Colle-la ici. Ensuite, chaque app se connecte en un clic.").font(.callout).foregroundStyle(.secondary)
            HStack {
                SecureField("Clé d'API Composio", text: $composioKey).textFieldStyle(.roundedBorder).frame(width: 240)
                Button("Relier") {
                    let value = composioKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    composioKey = ""
                    guard Secrets.save(value, for: .composioAPIKey) else { composioNote = "Impossible d'écrire dans le trousseau."; return }
                    Composio.forgetSession() // une session Composio par clé
                    registry.refresh()
                    loadAccounts()
                }.disabled(composioKey.trimmingCharacters(in: .whitespaces).count < 12)
                Link("Ouvrir Composio", destination: URL(string: "https://dashboard.composio.dev")!).font(.caption)
            }
            if let composioNote { Text(composioNote).font(.caption).foregroundStyle(.secondary) }
        }
    }

    /// Une ligne par app : ses comptes, et Connecter (premier compte) ou Ajouter un compte.
    private var apps: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Composio.commonApps, id: \.slug) { app in appRow(app.name, app.slug) }
            ForEach(otherConnected, id: \.self) { slug in appRow(slug, slug) }
            HStack {
                TextField("Une autre app (nom chez Composio : linear, github…)", text: $otherApp).textFieldStyle(.roundedBorder).frame(width: 300)
                Button("Connecter") { start(otherApp.trimmingCharacters(in: .whitespaces).lowercased()) }
                    .disabled(otherApp.trimmingCharacters(in: .whitespaces).isEmpty || waiting != nil)
            }
            if let composioNote { Text(composioNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: 14) {
                Button("Actualiser") { loadAccounts() }
                Button("Délier Composio") {
                    Secrets.delete(.composioAPIKey); Composio.forgetSession(); composioAccounts = nil; registry.refresh()
                }
            }.font(.caption).buttonStyle(.link)
        }
    }

    /// Apps connectées hors de la liste courante (connectées par « Une autre app »).
    private var otherConnected: [String] {
        Array(Set((composioAccounts ?? []).map(\.toolkit)).subtracting(Composio.commonApps.map(\.slug))).sorted()
    }

    private func appRow(_ name: String, _ slug: String) -> some View {
        let accounts = (composioAccounts ?? []).filter { $0.toolkit == slug }
        return HStack(alignment: .top, spacing: 12) {
            AppTile(name: name, slug: slug)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body.weight(.medium))
                if accounts.isEmpty {
                    Text(waiting == slug ? "Connexion dans le navigateur…" : "Pas connecté").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(accounts, id: \.id) { account in
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 6, height: 6)
                        Text(account.alias.map { $0 + (account.label.map { " · \($0)" } ?? "") } ?? account.name)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Button("Déconnecter") { removal = account }.font(.caption).buttonStyle(.link)
                    }
                }
                if !accounts.isEmpty, waiting == slug { Text("Connexion dans le navigateur…").font(.caption).foregroundStyle(.secondary) }
                if naming == slug {
                    HStack {
                        TextField("Nom de ce compte (pro, perso…)", text: $composioAlias).textFieldStyle(.roundedBorder).frame(width: 190)
                            .onSubmit { if aliasProblem(slug) == nil { start(slug, alias: composioAlias) } }
                        Button("Continuer") { start(slug, alias: composioAlias) }.disabled(aliasProblem(slug) != nil)
                        Button("Annuler") { naming = nil; composioAlias = "" }.buttonStyle(.link).font(.caption)
                    }
                    Text(aliasProblem(slug) ?? "Pour dire à Zo lequel utiliser (« mon Gmail pro »).").font(.caption).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if naming != slug {
                Button(accounts.isEmpty ? "Connecter" : "Ajouter un compte") {
                    // Deuxième compte : un nom d'abord, sinon Zo ne saurait pas lequel prendre.
                    if accounts.isEmpty { start(slug) } else { naming = slug; composioAlias = "" }
                }.disabled(waiting != nil || accounts.count >= 5)
            }
        }
    }

    /// Nom vide ou déjà pris pour cette app : on bloque avant d'ouvrir le navigateur.
    private func aliasProblem(_ slug: String) -> String? {
        let alias = composioAlias.trimmingCharacters(in: .whitespaces)
        if alias.isEmpty { return "Donne un nom à ce compte (pro, perso…)." }
        let taken = (composioAccounts ?? []).contains { $0.toolkit == slug && $0.alias?.caseInsensitiveCompare(alias) == .orderedSame }
        return taken ? "Ce nom est déjà pris pour \(appName(slug))." : nil
    }

    private func appName(_ slug: String) -> String { Composio.commonApps.first { $0.slug == slug }?.name ?? slug }

    private func loadAccounts() {
        Task { @MainActor in
            do { composioAccounts = try await Composio.connectedAccounts() }
            catch { composioNote = "Échec : \(error.localizedDescription)" }
        }
    }

    /// Ouvre la page de connexion de l'app et suit le compte jusqu'à ce qu'il soit actif.
    private func start(_ slug: String, alias: String = "") {
        naming = nil
        composioAlias = ""
        otherApp = ""
        waiting = slug
        composioNote = nil
        Task { @MainActor in
            defer { waiting = nil }
            do {
                let link = try await Composio.connectLink(slug, alias: alias)
                NSWorkspace.shared.open(link.url)
                let connected = try await Composio.waitForConnection(link.accountID, toolkit: slug)
                composioAccounts = try? await Composio.connectedAccounts()
                composioNote = connected ? "\(appName(slug)) connecté." : "La connexion à \(appName(slug)) n'a pas abouti. Réessaie quand tu veux."
            } catch { composioNote = "Échec : \(error.localizedDescription)" }
        }
    }

    private func remove(_ account: Composio.Account) {
        Task { @MainActor in
            do { try await Composio.remove(account); composioAccounts = try? await Composio.connectedAccounts() }
            catch { composioNote = "Échec : \(error.localizedDescription)" }
        }
    }

    // MARK: Sur le Mac

    private func row(_ kind: ConnectorKind) -> some View {
        let status = registry.statuses[kind] ?? .off
        return HStack(alignment: .top, spacing: 12) {
            ConnectorLogo(kind: kind, size: 26)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(kind.name).font(.body.weight(.medium))
                    Text(ExpandedPanel.statusText(status)).font(.caption)
                        .foregroundStyle(ExpandedPanel.color(status) == .white.opacity(0.25) ? .secondary : ExpandedPanel.color(status))
                }
                Text(kind.summary).font(.callout).foregroundStyle(.secondary)
                Text(kind.method).font(.caption).foregroundStyle(.tertiary)
                if let result = registry.lastTestResult[kind] {
                    Text(result).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                switch status {
                case .off:
                    Button("Activer") { registry.enable(kind) }
                case .needsPermission where kind == .notion:
                    SecureField("Jeton secret_… ou ntn_…", text: $notionToken).textFieldStyle(.roundedBorder).frame(width: 220)
                    HStack {
                        Link("Créer le jeton", destination: URL(string: "https://www.notion.so/profile/integrations")!).font(.caption)
                        Button("Enregistrer") {
                            let token = notionToken.trimmingCharacters(in: .whitespacesAndNewlines)
                            registry.lastTestResult[.notion] = Secrets.save(token, for: .notionToken) ? nil : "Impossible d'écrire dans le trousseau."
                            notionToken = ""
                            registry.refresh()
                        }.disabled(notionToken.trimmingCharacters(in: .whitespaces).count < 20)
                    }
                    Button("Désactiver") { registry.disable(kind) }.font(.caption)
                case .needsPermission:
                    Button("Autoriser") { registry.enable(kind) }
                case .denied:
                    Button("Ouvrir Réglages Système") {
                        let pane = kind == .calendar ? "Privacy_Calendars" : "Privacy_Reminders"
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                    }
                case .ready:
                    Button("Tester") { test(kind) }
                    if kind == .notion { Button("Retirer le jeton") { Secrets.delete(.notionToken); registry.refresh() } }
                    Button("Désactiver") { registry.disable(kind) }
                }
            }
        }
    }

    /// Test en lecture seule, sans passer par Claude ni dépenser de crédits.
    private func test(_ kind: ConnectorKind) {
        Task { @MainActor in
            let today = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
            let result: (text: String, isError: Bool)
            switch kind {
            case .calendar: result = await registry.execute(tool: "calendrier_evenements", input: ["debut": today, "jours": 1])
            case .reminders: result = await registry.execute(tool: "rappels_lister", input: [:])
            case .launcher, .composio: result = ("Prêt : aucune permission nécessaire.", false)
            case .memory: result = (Memory.recallTool(""), false)
            case .places: result = await registry.execute(tool: "lieux_chercher", input: ["requete": "boulangerie", "pres_de": "Tours"])
            case .markets: result = await registry.execute(tool: "bourse_cours", input: ["valeur": "CAC 40"])
            case .notes: result = (Notes.listTool(), false)
            case .custom: result = ("\(CustomMCP.toolSpecs.count) outil(s) prêts.", false)
            case .notion: result = await registry.execute(tool: "notion_chercher", input: ["requete": ""])
            }
            let lines = result.text.split(separator: "\n")
            registry.lastTestResult[kind] = (result.isError ? "Échec : " : "OK : ") + "\(lines.count) ligne(s). " + (lines.first.map(String.init) ?? "")
        }
    }
}

/// Tuile d'une app Composio : symbole dessiné à la main, à remplacer par les logos officiels.
private struct AppTile: View {
    let name: String
    let slug: String

    var body: some View {
        let symbol = [
            "gmail": "envelope.fill", "googlecalendar": "calendar", "googledrive": "externaldrive.fill", "googledocs": "doc.text.fill",
            "googlesheets": "tablecells.fill", "slack": "number", "outlook": "envelope.badge.fill",
        ][slug]
        ZStack {
            Color(white: 0.16)
            if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white) }
            else { Text(String(name.prefix(1)).uppercased()).font(.system(size: 14, weight: .bold, design: .serif)).foregroundStyle(.white) }
        }
        .frame(width: 26, height: 26)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Connecteurs MCP perso : ajouter par adresse ou commande, jeton au trousseau, Actualiser la liste des outils.
struct CustomMCPSettings: View {
    let onChange: () -> Void
    @State private var servers = CustomMCP.servers
    @State private var name = ""
    @State private var address = ""
    @State private var token = ""
    @State private var variable = ""
    @State private var busy: String?
    @State private var notes: [String: String] = [:]

    private var isCommand: Bool { !address.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Un serveur MCP à toi : son adresse (https://…) ou la commande qui le lance (par exemple npx -y @modelcontextprotocol/server-filesystem ~/Documents). Le jeton, s'il en faut un, va au trousseau. Zo et tes tâches de fond voient ses outils ; un outil qui peut modifier quelque chose attend ton oui.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(servers) { server in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Toggle(server.name, isOn: Binding(get: { server.enabled }, set: { value in
                            update { list in if let i = list.firstIndex(where: { $0.id == server.id }) { list[i].enabled = value } }
                        }))
                        Spacer()
                        if busy == server.id { ProgressView().controlSize(.small) }
                        Button("Actualiser") { refresh(server.id) }.buttonStyle(.link).font(.caption).disabled(busy != nil)
                        Button("Supprimer") { Task { await CustomMCP.remove(server.id); reload() } }.buttonStyle(.link).font(.caption)
                    }
                    Text(server.address).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Text(notes[server.id] ?? (server.tools.isEmpty ? "Aucun outil listé : Actualiser." : "\(server.tools.count) outil(s), \(server.tools.filter { !$0.readOnly }.count) qui peuvent modifier."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField("Nom (ex. : Fichiers)", text: $name).textFieldStyle(.roundedBorder)
                TextField("Adresse https://… ou commande", text: $address).textFieldStyle(.roundedBorder)
                HStack {
                    SecureField("Jeton (facultatif)", text: $token).textFieldStyle(.roundedBorder)
                    if isCommand && !token.isEmpty {
                        TextField("Variable du jeton", text: $variable).textFieldStyle(.roundedBorder).frame(width: 200)
                    }
                }
                Button("Ajouter et lister ses outils", action: add)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || address.trimmingCharacters(in: .whitespaces).isEmpty
                              || (isCommand && !token.isEmpty && variable.trimmingCharacters(in: .whitespaces).isEmpty) || busy != nil)
            }
        }
    }

    private func reload() { servers = CustomMCP.servers; onChange() }

    private func update(_ change: (inout [MCPServer]) -> Void) {
        var list = CustomMCP.servers
        change(&list)
        CustomMCP.servers = list
        reload()
    }

    private func add() {
        let clean = variable.trimmingCharacters(in: .whitespaces)
        let server = MCPServer(name: name.trimmingCharacters(in: .whitespaces), address: address.trimmingCharacters(in: .whitespaces),
                               tokenVariable: clean.isEmpty ? nil : clean)
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !secret.isEmpty, !Secrets.save(secret, for: .mcp(server.id)) { notes[server.id] = "Impossible d'écrire le jeton dans le trousseau." }
        token = ""
        update { $0.append(server) }
        name = ""; address = ""; variable = ""
        refresh(server.id)
    }

    private func refresh(_ id: String) {
        busy = id
        Task { @MainActor in
            do { notes[id] = "\(try await CustomMCP.refresh(id)) outil(s) listé(s)." }
            catch { notes[id] = "Échec : \(error.localizedDescription)" }
            busy = nil
            reload()
        }
    }
}
