import Foundation
import Testing
@testable import MeuralSyncCore

@Suite("Photo exclusion search")
struct PhotoSearchTests {
    @Test("Combines names, time, place, album, favorites and orientation within the candidate pool")
    func combinedSearch() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = try #require(calendar.date(from: DateComponents(year: 2025, month: 6, day: 12, hour: 14, minute: 30, second: 59)))
        let photo = PhotoMetadata(uuid: "a", date: date, width: 500, height: 300, isFavorite: true,
                                  persons: ["José"], placeName: "Montréal", latitude: 45.50, longitude: -73.56)
        let other = PhotoMetadata(uuid: "b", date: date.addingTimeInterval(1), width: 100, height: 200)
        let index = PhotoSearchIndex([photo, other], aliases: ["José": "Papa"], calendar: calendar)
        var search = PhotoSearch()
        #expect(try index.results(for: search) == [photo.localIdentifier, other.localIdentifier])
        for term in ["jose Montreal", "2025-06-12 14:30", "2:30 PM", "Papa Thursday afternoon landscape", "favorites"] {
            search.text = term
            #expect(try index.results(for: search) == [photo.localIdentifier])
        }
        search.text = "June 12 2025"
        #expect(try index.results(for: search).count == 2)
        search.text = "portrait"
        #expect(try index.results(for: search) == [other.localIdentifier])
        search.text = ""
        search.start = date.addingTimeInterval(-59)
        search.end = search.start
        #expect(try index.results(for: search) == [photo.localIdentifier])
        search.end = nil
        search.place = .init(name: "Nearby", latitude: 45.53, longitude: -73.56)
        #expect(try index.results(for: search) == [photo.localIdentifier])
        search.radiusMiles = 1
        #expect(try index.results(for: search).isEmpty)
        search.radiusMiles = 10
        search.favoritesOnly = true
        search.text = "Jose"
        search.albumID = "trips"
        #expect(try index.results(for: search, albumMembers: [other.localIdentifier]).isEmpty)
        #expect(try index.results(for: search, albumMembers: [photo.localIdentifier, "outside"]).count == 1)
    }

    @Test("A landmark radius distinguishes nearby photos and skips photos without coordinates")
    func landmarkRadius() throws {
        let date = Date()
        let nearby = PhotoMetadata(uuid: "near", date: date, width: 400, height: 300, latitude: 0.003, longitude: 0)
        let farther = PhotoMetadata(uuid: "far", date: date, width: 400, height: 300, latitude: 0.006, longitude: 0)
        let unknown = PhotoMetadata(uuid: "unknown", date: date, width: 400, height: 300)
        let index = PhotoSearchIndex([nearby, farther, unknown])
        var query = PhotoSearch()
        query.place = .init(name: "Landmark", latitude: 0, longitude: 0)
        query.radiusMiles = 0.25
        #expect(try index.results(for: query) == [nearby.localIdentifier])
        query.radiusMiles = 0.5
        #expect(try index.results(for: query).count == 2)
        query.place = nil
        #expect(try index.results(for: query).count == 3)
    }

    @Test("Picker sorting is stable and respects active filters and previously excluded photos")
    func sorting() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let a = PhotoMetadata(uuid: "a", date: date, width: 500, height: 300, curationScore: 0.8)
        let b = PhotoMetadata(uuid: "b", date: date.addingTimeInterval(60), width: 50, height: 30,
                              curationScore: 0.2, persons: ["Alice", "Bob"])
        let c = PhotoMetadata(uuid: "c", date: date.addingTimeInterval(120), width: 200, height: 100,
                              curationScore: 0.8, isFavorite: true, persons: ["Alice"])
        let index = PhotoSearchIndex([c, b, a])
        var query = PhotoSearch()
        #expect(query.order == .oldest)
        let expected: [PhotoSearch.Order: [PhotoMetadata]] = [
            .oldest: [a, b, c], .newest: [c, b, a],
            .lowestScore: [b, a, c], .highestScore: [a, c, b],
            .favorites: [c, a, b], .people: [b, c, a], .resolution: [b, c, a]
        ]
        for order in PhotoSearch.Order.allCases {
            query.order = order
            let ids = try #require(expected[order]).map(\.localIdentifier)
            #expect(try index.results(for: query) == ids)
            #expect(index.sortedExclusions(["unknown"] + ids.reversed(), order: order) == ids + ["unknown"])
        }
        query.order = .highestScore
        query.text = "Alice"
        #expect(try index.results(for: query) == [c.localIdentifier, b.localIdentifier])
    }
}
