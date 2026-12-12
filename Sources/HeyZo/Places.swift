import Foundation
import MapKit

/// Lieux (outil lieux_chercher) : la recherche de Plans d'Apple (MapKit), gratuite, sans clé ni position du Mac.
/// La ville vient de la question (« près de Tours ») ; sans ville, Plans cherche autour de la région du Mac.
enum Places {
    struct Place: Equatable { let name, address: String; let phone, site: String?; let latitude, longitude: Double }

    static func search(_ query: String, near: String?) async throws -> String {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        // Ville située d'abord, puis région imposée : en simple indice, Plans garde celle du Mac (essai du 15/11).
        if let near = near?.trimmingCharacters(in: .whitespaces), !near.isEmpty {
            let city = MKLocalSearch.Request()
            city.naturalLanguageQuery = near
            city.resultTypes = .address
            guard let center = try? await MKLocalSearch(request: city).start().mapItems.first?.placemark.coordinate else {
                return "Je ne situe pas « \(near) » sur le plan."
            }
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: 10_000, longitudinalMeters: 10_000)
            if #available(macOS 15.0, *) { request.regionPriority = .required }
        }
        let items = try await MKLocalSearch(request: request).start().mapItems.prefix(5)
        return lines(items.map { item in
            let mark = item.placemark
            let address = [mark.subThoroughfare, mark.thoroughfare, mark.postalCode, mark.locality].compactMap { $0 }.joined(separator: " ")
            return Place(name: item.name ?? mark.name ?? "Sans nom", address: address, phone: item.phoneNumber,
                         site: item.url?.absoluteString, latitude: mark.coordinate.latitude, longitude: mark.coordinate.longitude)
        })
    }

    /// Une ligne par lieu, avec le lien Plans à ouvrir (fonction pure, testée).
    static func lines(_ places: [Place]) -> String {
        guard !places.isEmpty else { return "Aucun lieu trouvé. Essaie avec la ville." }
        return places.map { place in
            var parts = ["- \(place.name)"]
            if !place.address.isEmpty { parts.append(place.address) }
            if let phone = place.phone { parts.append("tél. \(phone)") }
            if let site = place.site { parts.append(site) }
            let name = place.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            parts.append("plan : https://maps.apple.com/?q=\(name)&ll=\(place.latitude),\(place.longitude)")
            return parts.joined(separator: ", ")
        }.joined(separator: "\n")
    }
}

/// Bourse (outil bourse_cours) : cours public de Yahoo Finance, sans clé ni compte (validé le 15/11 : MC.PA, AAPL).
/// shortcut: API publique non officielle de Yahoo, elle peut changer ou limiter ; passer à un fournisseur à clé si elle casse.
enum Markets {
    struct Quote: Equatable { let symbol, name, currency, exchange: String; let price, previous: Double; let time: Date }

    private static func get(_ path: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://query1.finance.yahoo.com" + path)!)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent") // sans navigateur déclaré, Yahoo refuse
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.badServerResponse) }
        return json
    }

    static func quote(_ asked: String) async throws -> String {
        let query = asked.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return "Quelle valeur ?" }
        let symbol = symbols(try await get("/v1/finance/search?q=\(encoded)&quotesCount=5&newsCount=0")).first ?? query.uppercased()
        guard let path = symbol.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-="))),
              let found = parseChart(try await get("/v8/finance/chart/\(path)?range=1d&interval=1d")) else {
            return "Je ne trouve pas de cours pour « \(query) »."
        }
        return line(found)
    }

    /// Symboles cotés d'une recherche, dans l'ordre de Yahoo (fonction pure, testée).
    static func symbols(_ json: [String: Any]) -> [String] {
        let kinds: Set = ["EQUITY", "ETF", "INDEX", "MUTUALFUND", "CRYPTOCURRENCY", "CURRENCY", "FUTURE"]
        return (json["quotes"] as? [[String: Any]] ?? []).compactMap { item in
            guard let symbol = item["symbol"] as? String, kinds.contains(item["quoteType"] as? String ?? "") else { return nil }
            return symbol
        }
    }

    /// Cours lu dans la réponse « chart » (fonction pure, testée).
    static func parseChart(_ json: [String: Any]) -> Quote? {
        guard let meta = ((json["chart"] as? [String: Any])?["result"] as? [[String: Any]])?.first?["meta"] as? [String: Any],
              let symbol = meta["symbol"] as? String, let price = meta["regularMarketPrice"] as? Double else { return nil }
        let name = (meta["shortName"] as? String) ?? (meta["longName"] as? String) ?? symbol
        return Quote(symbol: symbol, name: name, currency: meta["currency"] as? String ?? "", exchange: meta["fullExchangeName"] as? String ?? "",
                     price: price, previous: meta["chartPreviousClose"] as? Double ?? price,
                     time: Date(timeIntervalSince1970: meta["regularMarketTime"] as? Double ?? 0))
    }

    /// « LVMH (MC.PA, Paris) : 403,45 EUR, -0,31 % sur la veille, cours du 13/11 à 17:35. » (fonction pure, testée).
    static func line(_ quote: Quote, timeZone: TimeZone = .current) -> String {
        let french = Locale(identifier: "fr_FR")
        let change = quote.previous == 0 ? 0 : (quote.price - quote.previous) / quote.previous * 100
        let price = quote.price.formatted(.number.precision(.fractionLength(2)).locale(french))
        let percent = (change >= 0 ? "+" : "") + change.formatted(.number.precision(.fractionLength(2)).locale(french))
        let formatter = DateFormatter()
        formatter.locale = french
        formatter.timeZone = timeZone
        formatter.dateFormat = "dd/MM 'à' HH:mm"
        let place = quote.exchange.isEmpty ? quote.symbol : "\(quote.symbol), \(quote.exchange)"
        return "\(quote.name) (\(place)) : \(price) \(quote.currency), \(percent) % sur la veille, cours du \(formatter.string(from: quote.time))."
    }
}
