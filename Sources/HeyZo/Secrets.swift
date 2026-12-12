import Foundation
import Security

/// Secrets dans le trousseau macOS (jamais dans un fichier ni dans le journal).
/// Le certificat local n'a pas d'identifiant d'équipe Apple, donc le trousseau lie l'accès à l'empreinte exacte du
/// binaire qui le lit (liste de partition « cdhash »), qui change à chaque compilation. D'où l'assistant heyzo-keys,
/// rangé dans l'app mais compilé une seule fois (Helpers/heyzo-keys) : c'est lui qui lit et écrit, son empreinte ne
/// bouge pas, donc « Toujours autoriser » tient même quand l'app est recompilée. Sans lui (swift run), accès direct.
enum Secrets {
    private static let service = "com.enzo.heyzo"

    /// Nom du compte dans le trousseau. Une structure plutôt qu'une énumération : chaque connecteur MCP perso a le sien.
    struct Key: Hashable {
        let rawValue: String
        static let anthropicAPIKey = Key(rawValue: "anthropic-api-key")
        static let notionToken = Key(rawValue: "notion-token")
        static let azureSpeechKey = Key(rawValue: "azure-speech-key")
        static let geminiAPIKey = Key(rawValue: "gemini-api-key")
        static let openRouterAPIKey = Key(rawValue: "openrouter-api-key")
        static let composioAPIKey = Key(rawValue: "composio-api-key")
        /// Jeton d'un connecteur MCP perso (Réglages, Intégrations).
        static func mcp(_ id: String) -> Key { Key(rawValue: "mcp-" + id) }
    }

    /// Une seule lecture du trousseau par lancement (chaque lecture peut afficher une demande macOS).
    private static var cache: [Key: String?] = [:]
    private static let lock = NSRecursiveLock()
    private static let helper: URL? = {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/heyzo-keys")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    /// Lance l'assistant (qui peut afficher la demande macOS et attendre la réponse) ; nil s'il échoue.
    private static func runHelper(_ command: String, _ key: Key, input: Data? = nil) -> (status: Int32, output: Data)? {
        guard let helper else { return nil }
        let process = Process()
        process.executableURL = helper
        process.arguments = [command, key.rawValue]
        let out = Pipe(), inPipe = Pipe()
        process.standardOutput = out
        process.standardInput = inPipe
        do { try process.run() } catch { return nil }
        if let input { inPipe.fileHandleForWriting.write(input) }
        try? inPipe.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    /// Lecture au démarrage hors du fil principal : si macOS affiche la demande du trousseau,
    /// l'app (raccourci, menu, encoche) reste utilisable pendant ce temps.
    static func preload(completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = read(.anthropicAPIKey)
            _ = read(.azureSpeechKey)
            _ = read(.geminiAPIKey)
            _ = read(.notionToken)
            _ = read(.openRouterAPIKey)
            _ = read(.composioAPIKey)
            DispatchQueue.main.async(execute: completion)
        }
    }

    static func read(_ key: Key) -> String? {
        // Pendant qu'une demande du trousseau attend une réponse, le reste de l'app ne doit pas geler : on répond « pas de clé ».
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        let value = readFromKeychain(key)
        // .some : un échec (refus, pas de clé) est mémorisé aussi, sinon chaque écran relance la demande macOS en boucle.
        cache[key] = .some(value)
        // Migration : les éléments créés avant la v2 redemandaient l'accès à chaque lancement.
        if let value, helper == nil, !UserDefaults.standard.bool(forKey: "keychainAccessV2-\(key.rawValue)") {
            save(value, for: key)
        }
        return value
    }

    /// Pourquoi une ACL « toutes les apps » : l'app est signée avec un certificat local non reconnu par macOS,
    /// donc « Toujours autoriser » ne tient pas et le trousseau redemanderait à chaque lancement.
    /// L'élément reste chiffré dans le trousseau de session ; en contrepartie, un autre programme de ta
    /// session pourrait le lire sans demande (même niveau qu'un fichier privé). Le vrai correctif est une
    /// signature Developer ID d'Apple.
    private static func openAccess() -> SecAccess? {
        var access: SecAccess?
        guard SecAccessCreate("Hey Zo" as CFString, nil, &access) == errSecSuccess, let access else { return nil }
        if let aclList = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL] {
            for acl in aclList {
                SecACLSetContents(acl, nil, "Hey Zo" as CFString, SecKeychainPromptSelector())
            }
        }
        return access
    }

    private static func readFromKeychain(_ key: Key) -> String? {
        if let run = runHelper("read", key) {
            guard run.status == 0, let value = String(data: run.output, encoding: .utf8), !value.isEmpty else {
                if run.status != 1 { Log.write("trousseau : lecture \(key.rawValue) par l'assistant, code \(run.status)") }
                return nil
            }
            return value
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    static func save(_ value: String, for key: Key) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let run = runHelper("save", key, input: Data(value.utf8)) {
            if run.status == 0 { cache[key] = value }
            Log.write("trousseau : enregistrement \(key.rawValue) par l'assistant, code \(run.status)")
            return run.status == 0
        }
        delete(key)
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecValueData as String: Data(value.utf8),
        ]
        if let access = openAccess() { attributes[kSecAttrAccess as String] = access }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecSuccess {
            cache[key] = value
            UserDefaults.standard.set(true, forKey: "keychainAccessV2-\(key.rawValue)")
        }
        Log.write("trousseau : enregistrement \(key.rawValue) statut \(status)")
        return status == errSecSuccess
    }

    static func delete(_ key: Key) {
        lock.lock(); defer { lock.unlock() }
        if runHelper("delete", key) != nil { cache[key] = .some(nil); return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
        ]
        SecItemDelete(query as CFDictionary)
        cache[key] = .some(nil)
    }

    /// Pour l'affichage seulement : « sk-ant-…a1b2 ». Jamais la clé entière.
    static func masked(_ value: String) -> String {
        guard value.count > 12 else { return "••••" }
        return "\(value.prefix(7))…\(value.suffix(4))"
    }
}
