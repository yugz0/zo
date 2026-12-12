import Foundation

/// Ce que coûte une question : additionne les appels des deux étages et l'écrit en clair au journal,
/// pour qu'une fuite de jetons (cache raté, boucle d'outils) se voie à la première question.
final class Spend: @unchecked Sendable {
    static let shared = Spend()

    /// Tarifs publics Anthropic en dollars par million de jetons (doc de l'API, relevés le 14/11/2026).
    /// Écriture du cache = 1,25 × l'entrée (durée 5 min).
    /// shortcut: Haiku au tarif des prompts de 100 k jetons ou moins (au-delà 0,50 / 2,50) ; le premier étage reste très en dessous.
    struct Rate { let input, output, cacheRead, cacheWrite: Double }
    static let rates: [String: Rate] = [
        "claude-sonnet-5-5": Rate(input: 2, output: 10, cacheRead: 0.10, cacheWrite: 2.50),
        "claude-haiku-5-5": Rate(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125),
        // OpenRouter (catalogue relevé le 15/11/2026), en secours quand la réponse ne donne pas usage.cost.
        // shortcut: tarif des prompts sous 272 k jetons (au-delà Sol et Terra coûtent le double) ; Zo reste très en dessous.
        "openai/gpt-6.1-sol": Rate(input: 2, output: 10, cacheRead: 0.10, cacheWrite: 2.50),
        "openai/gpt-6.1-terra": Rate(input: 1, output: 5, cacheRead: 0.05, cacheWrite: 1.25),
        "deepseek/deepseek-v4.1-flash-1017": Rate(input: 0.038, output: 0.50, cacheRead: 0.01, cacheWrite: 0.038),
    ]
    /// 10 $ les 1 000 recherches ; la lecture de pages (web_fetch) n'est pas facturée en plus des jetons.
    static let perSearch = 0.01
    /// Le cache vit 5 min : une question posée avant doit relire la consigne, sinon on paie 1,25 × au lieu de 0,05 ×.
    static let cacheLife: TimeInterval = 300

    private let lock = NSLock()
    private var dollars = 0.0
    private var cacheRead = 0
    private var cacheWrite = 0
    private var input = 0
    private var output = 0
    private var calls = 0
    private var unknown = false
    private var lastBigCall: Date?

    static func dollars(_ usage: [String: Int], model: String) -> Double? {
        guard let rate = rates[model] else { return nil }
        let tokens = Double(usage["input_tokens"] ?? 0) * rate.input + Double(usage["output_tokens"] ?? 0) * rate.output
            + Double(usage["cache_read_input_tokens"] ?? 0) * rate.cacheRead
            + Double(usage["cache_creation_input_tokens"] ?? 0) * rate.cacheWrite
        return tokens / 1_000_000 + Double(usage["web_search_requests"] ?? 0) * perSearch
    }

    /// Vrai si l'appel aurait dû relire le cache : rien relu alors que le précédent date de moins de 5 min.
    static func missedCache(read: Int, sincePrevious gap: TimeInterval?) -> Bool {
        read == 0 && (gap ?? .infinity) < cacheLife
    }

    /// Ce qu'a coûté une question, gardé dans l'historique (panneau Statistiques).
    struct Totals: Equatable { let dollars: Double; let input, output, cacheRead, cacheWrite, calls: Int; let complete: Bool }

    func begin() { lock.withLock { reset() } }

    private func reset() { dollars = 0; cacheRead = 0; cacheWrite = 0; input = 0; output = 0; calls = 0; unknown = false }

    /// cost : le prix exact facturé quand le fournisseur le donne (OpenRouter, recherche web comprise), sinon calculé.
    func add(_ usage: [String: Int], model: String, cost: Double? = nil) {
        lock.withLock {
            calls += 1
            cacheRead += usage["cache_read_input_tokens"] ?? 0
            cacheWrite += usage["cache_creation_input_tokens"] ?? 0
            input += usage["input_tokens"] ?? 0
            output += usage["output_tokens"] ?? 0
            if let cost = cost ?? Self.dollars(usage, model: model) { dollars += cost } else { unknown = true }
        }
    }

    /// Premier appel du grand cerveau d'une question : prévient au journal si le cache a raté.
    func watchCache(read: Int, written: Int, now: Date = Date()) {
        let gap = lock.withLock { () -> TimeInterval? in
            defer { lastBigCall = now }
            return lastBigCall.map { now.timeIntervalSince($0) }
        }
        guard let gap, Self.missedCache(read: read, sincePrevious: gap) else { return }
        Log.write("ALERTE cache raté : question \(Int(gap)) s après la précédente, rien relu et \(written) jetons réécrits (payés 1,25 ×). Normal seulement si le nombre d'écrans ou le pilotage a changé.")
    }

    /// Ligne de fin de question, puis remise à zéro (rien n'est écrit si aucun appel n'a eu lieu).
    @discardableResult
    func finish() -> Totals? {
        let (line, totals): (String?, Totals?) = lock.withLock {
            defer { reset() }
            guard calls > 0 else { return (nil, nil) }
            let totals = Totals(dollars: dollars, input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
                                calls: calls, complete: !unknown)
            let cents = String(format: "%.1f", dollars * 100).replacingOccurrences(of: ".", with: ",")
            return ("coût de la question : \(cents) centimes de dollar, \(calls) appel\(calls > 1 ? "s" : ""), cache relu \(cacheRead / 1000) k jetons"
                + (unknown ? " (un modèle sans tarif connu n'est pas compté)" : ""), totals)
        }
        if let line { Log.write(line) }
        return totals
    }
}
