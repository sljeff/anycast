import Foundation

/// One podcast record returned by Apple's public Lookup endpoint.
public struct DiscoveryAppleLookupPodcast: Equatable, Sendable {
    public let appleId: Int64
    public let feedUrl: String?
    public let title: String
    public let description: String
    public let imageUrl: String
    public let link: String
    public let author: String
    public let episodeCount: Int?
    public let genres: [String]

    public init(
        appleId: Int64,
        feedUrl: String?,
        title: String,
        description: String,
        imageUrl: String,
        link: String,
        author: String,
        episodeCount: Int? = nil,
        genres: [String] = []
    ) {
        self.appleId = appleId
        self.feedUrl = feedUrl
        self.title = title
        self.description = description
        self.imageUrl = imageUrl
        self.link = link
        self.author = author
        self.episodeCount = episodeCount
        self.genres = genres
    }
}

public enum DiscoveryAppleLookupError: Error, Equatable, Sendable {
    case invalidRequest
    case network
    case httpStatus(Int)
    case invalidResponse
}

/// Device-side public Apple Lookup client used only as a pasted Apple
/// Podcasts link fallback when server resolution is unavailable. It sends no
/// authentication and always uses the exact lookup endpoint below.
public struct DiscoveryAppleLookupClient: Sendable {
    public let client: HTTPClient

    public init(client: HTTPClient = HTTPClient()) {
        self.client = client
    }

    public func lookupPodcast(
        appleID: Int64,
        country: String
    ) async throws -> DiscoveryAppleLookupPodcast? {
        guard appleID > 0 else { throw DiscoveryAppleLookupError.invalidRequest }
        let countryCode = country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard countryCode.range(of: #"^[A-Z]{2}$"#, options: .regularExpression) != nil else {
            throw DiscoveryAppleLookupError.invalidRequest
        }
        guard var components = URLComponents(string: "https://itunes.apple.com/lookup") else {
            throw DiscoveryAppleLookupError.invalidRequest
        }
        components.queryItems = [
            URLQueryItem(name: "id", value: String(appleID)),
            URLQueryItem(name: "country", value: countryCode),
            URLQueryItem(name: "entity", value: "podcast"),
        ]
        guard let url = components.url else { throw DiscoveryAppleLookupError.invalidRequest }
        let request = HTTPClient.Request(
            url: url,
            method: .GET,
            headers: [:],
            body: nil,
            timeout: 10
        )
        let response: HTTPClient.Response
        do {
            response = try await client.sendOnce(request)
        } catch {
            throw DiscoveryAppleLookupError.network
        }
        guard response.status == 200 else {
            throw DiscoveryAppleLookupError.httpStatus(response.status)
        }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let results = object["results"] as? [[String: Any]]
        else { throw DiscoveryAppleLookupError.invalidResponse }

        for record in results {
            let recordID = Self.positiveInt(record["trackId"])
                ?? Self.positiveInt(record["collectionId"])
            guard recordID == appleID else { continue }
            let feedUrl = DiscoveryFeedURLPolicy.validatedFeedURL(record["feedUrl"] as? String)
            let title = (record["trackName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (record["collectionName"] as? String ?? "")
            let artwork600 = record["artworkUrl600"] as? String ?? ""
            let artwork100 = record["artworkUrl100"] as? String ?? ""
            let imageUrl = !artwork600.isEmpty ? artwork600 : artwork100
            let trackView = record["trackViewUrl"] as? String ?? ""
            let collectionView = record["collectionViewUrl"] as? String ?? ""
            let link = !trackView.isEmpty ? trackView : collectionView
            let genres = (record["genres"] as? [Any])?.compactMap { $0 as? String } ?? []
            return DiscoveryAppleLookupPodcast(
                appleId: appleID,
                feedUrl: feedUrl,
                title: title,
                description: record["description"] as? String ?? "",
                imageUrl: imageUrl,
                link: link,
                author: record["artistName"] as? String ?? "",
                episodeCount: Self.nonNegativeInt(record["trackCount"]),
                genres: genres
            )
        }
        return nil
    }

    private static let maxSafeInteger: Int64 = 9_007_199_254_740_991

    private static func positiveInt(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let double = number.doubleValue
            guard double.isFinite, double >= 1, double.rounded() == double,
                  double <= Double(maxSafeInteger),
                  let parsed = Int64(exactly: double),
                  parsed > 0, parsed <= maxSafeInteger
            else { return nil }
            return parsed
        case let string as String:
            guard let parsed = Self.positiveASCIIDigits(string),
                  parsed <= maxSafeInteger else { return nil }
            return parsed
        default:
            return nil
        }
    }

    private static func positiveASCIIDigits(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let parsed = Int64(trimmed),
              parsed > 0
        else { return nil }
        return parsed
    }

    private static func nonNegativeInt(_ value: Any?) -> Int? {
        guard let parsed = positiveInt(value) ?? zeroInt(value),
              parsed <= Int64(Int.max) else { return nil }
        return Int(parsed)
    }

    private static func zeroInt(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let double = number.doubleValue
            guard double == 0 else { return nil }
            return 0
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed == "0" ? 0 : nil
        default:
            return nil
        }
    }

}
