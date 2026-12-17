import CoreLocation
import Foundation

public struct PhotoSearch: Sendable, Equatable {
    public struct Place: Sendable, Equatable {
        public let name: String
        public let latitude: Double
        public let longitude: Double

        public init(name: String, latitude: Double, longitude: Double) {
            self.name = name
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    public enum Order: String, Sendable, CaseIterable {
        case oldest = "Oldest first"
        case newest = "Newest first"
        case lowestScore = "Lowest score first"
        case highestScore = "Highest score first"
        case favorites = "Favorites first"
        case people = "Most named people"
        case resolution = "Lowest resolution first"

        func precedes(_ a: PhotoMetadata, _ b: PhotoMetadata) -> Bool {
            switch self {
            case .lowestScore, .highestScore:
                if a.curationScore.isFinite != b.curationScore.isFinite { return a.curationScore.isFinite }
                if a.curationScore.isFinite && a.curationScore != b.curationScore {
                    return self == .lowestScore ? a.curationScore < b.curationScore : a.curationScore > b.curationScore
                }
            case .favorites:
                if a.isFavorite != b.isFavorite { return a.isFavorite }
            case .people:
                if a.persons.count != b.persons.count { return a.persons.count > b.persons.count }
            case .resolution:
                let left = a.width * a.height
                let right = b.width * b.height
                if left != right { return left < right }
            case .oldest, .newest:
                break
            }
            if a.date != b.date { return self == .newest ? a.date > b.date : a.date < b.date }
            return a.localIdentifier < b.localIdentifier
        }
    }

    public var order: Order = .oldest
    public var text = ""
    public var place: Place?
    public var radiusMiles = 10.0
    public var albumID: String?
    public var favoritesOnly = false
    public var start: Date?
    public var end: Date?

    public init() {}

    public var isActive: Bool {
        !text.isEmpty || place != nil || albumID != nil || favoritesOnly || start != nil || end != nil
    }

    static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

/// Built once off the main thread so typing never requires formatting dates or querying Photos.
public struct PhotoSearchIndex: Sendable {
    private let rows: [(photo: PhotoMetadata, text: String)]
    public let photos: [String: PhotoMetadata]

    public init(_ photos: [PhotoMetadata], aliases: [String: String] = [:], calendar: Calendar = .current) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd MMMM d yyyy EEEE M/d/yyyy HH:mm h:mm a"
        let names = Dictionary(aliases.map { (PhotoSearch.normalized($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.photos = Dictionary(photos.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        rows = photos.sorted(by: PhotoSearch.Order.oldest.precedes).map { photo in
            let hour = calendar.component(.hour, from: photo.date)
            let period = switch hour {
            case 5..<12: "morning"
            case 12..<17: "afternoon"
            case 17..<21: "evening"
            default: "night"
            }
            let orientation = photo.width == photo.height ? "square" : photo.isPortrait ? "portrait" : "landscape"
            var fields = photo.persons + photo.areasOfInterest
            fields += photo.persons.compactMap { names[PhotoSearch.normalized($0)] }
            fields += [photo.placeName ?? "", formatter.string(from: photo.date), period, orientation]
            if photo.isFavorite { fields.append("favorites") }
            return (photo, PhotoSearch.normalized(fields.joined(separator: " ")))
        }
    }

    public func results(for query: PhotoSearch, albumMembers: Set<String>? = nil) throws -> [String] {
        let terms = PhotoSearch.normalized(query.text).split(whereSeparator: \.isWhitespace).map(String.init)
        let center = query.place.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        var indices = try rows.indices.filter { index in
            let (photo, text) = rows[index]
            try Task.checkCancellation()
            if query.favoritesOnly && !photo.isFavorite { return false }
            if let start = query.start, photo.date < start { return false }
            if let end = query.end, photo.date >= end.addingTimeInterval(60) { return false }
            if query.albumID != nil && albumMembers?.contains(photo.localIdentifier) != true { return false }
            guard terms.allSatisfy({ text.contains($0) }) else { return false }
            if let center {
                guard let lat = photo.latitude, let lon = photo.longitude,
                      center.distance(from: CLLocation(latitude: lat, longitude: lon)) <= query.radiusMiles * 1609.344
                else { return false }
            }
            return true
        }
        if query.order != .oldest {
            indices.sort { query.order.precedes(rows[$0].photo, rows[$1].photo) }
        }
        return indices.map { rows[$0].photo.localIdentifier }
    }

    /// Saved exclusions can outlive the filter that originally matched them.
    public func sortedExclusions(_ identifiers: [String], order: PhotoSearch.Order) -> [String] {
        identifiers.sorted { left, right in
            guard let a = photos[left] else { return photos[right] == nil && left < right }
            guard let b = photos[right] else { return true }
            return order.precedes(a, b)
        }
    }
}
