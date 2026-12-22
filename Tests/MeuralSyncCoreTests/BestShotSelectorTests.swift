import CoreGraphics
import Foundation
import Testing
@testable import MeuralSyncCore

/// Photos sharing a scene are similar. Scenes come from the uuid prefix before "-".
private struct FakeAnalyzer: ShotAnalyzing {
    var qualities: [String: ShotQuality] = [:]

    func areSimilar(_ first: PhotoMetadata, _ second: PhotoMetadata) async -> Bool {
        first.uuid.split(separator: "-").first == second.uuid.split(separator: "-").first
    }

    func quality(of photo: PhotoMetadata) async -> ShotQuality {
        qualities[photo.uuid] ?? ShotQuality()
    }
}

@Suite("BestShotSelector")
struct BestShotSelectorTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func photo(
        _ uuid: String, at seconds: TimeInterval, score: Double = 0.5,
        favorite: Bool = false, persons: [String] = []
    ) -> PhotoMetadata {
        PhotoMetadata(
            uuid: uuid, date: start.addingTimeInterval(seconds), width: 400, height: 300,
            curationScore: score, isFavorite: favorite, persons: persons
        )
    }

    private func select(
        _ photos: [PhotoMetadata], onThisDay: [PhotoMetadata] = [], count: Int = 100,
        onThisDayCount: Int = 0, analyzer: FakeAnalyzer = FakeAnalyzer()
    ) async throws -> BestShotSelector.Selection {
        try await BestShotSelector(analyzer: analyzer).select(
            from: photos, onThisDayPhotos: onThisDay, photoCount: count, onThisDayCount: onThisDayCount
        )
    }

    @Test("Keeps one shot per moment without repeating photos to reach the count")
    func onePerMoment() async throws {
        let photos = [
            photo("beach-1", at: 0, score: 0.4), photo("beach-2", at: 5, score: 0.9), photo("beach-3", at: 10, score: 0.6),
            photo("cake-1", at: 7),
        ]
        let result = try await select(photos)
        #expect(Set(result.photos.map(\.uuid)) == ["beach-2", "cake-1"])
        #expect(result.photos.count == 2)
        #expect(result.skippedCount == 2)
    }

    @Test("Moments follow chains of nearby shots, and the same scene later is a new moment")
    func timeGaps() async throws {
        let gap = BestShotSelector.maxGap
        let photos = [
            photo("park-1", at: 0), photo("park-2", at: gap, score: 0.9), photo("park-3", at: gap * 2),
            photo("park-later", at: gap * 3 + 1),
        ]
        // Repeat because sampling order is random.
        for _ in 0..<20 {
            let result = try await select(photos)
            #expect(Set(result.photos.map(\.uuid)) == ["park-2", "park-later"])
        }
    }

    @Test("Fills the requested count with other moments")
    func backfills() async throws {
        let photos = (0..<10).flatMap { scene in
            (0..<5).map { photo("s\(scene)-\($0)", at: Double(scene * 1000 + $0)) }
        }
        let result = try await select(photos, count: 8)
        #expect(result.photos.count == 8)
        #expect(Set(result.photos.map { $0.uuid.prefix(2) }).count == 8)
        #expect(try await select(photos, count: 0).photos.isEmpty)
        #expect(try await select([]).photos.isEmpty)
    }

    @Test("Favorites win, then faces and image quality; a missing face lowers the score")
    func ranking() async throws {
        let analyzer = FakeAnalyzer(qualities: [
            "a-blink": ShotQuality(faceQualityTotal: 0.8, faceCount: 2, overall: 0.7),
            "a-good": ShotQuality(faceQualityTotal: 1.4, faceCount: 2, overall: 0.6),
            "a-turned": ShotQuality(faceQualityTotal: 0.9, faceCount: 1, overall: 0.7),
        ])
        let shots = [photo("a-blink", at: 0), photo("a-good", at: 1), photo("a-turned", at: 2)]
        #expect(try await select(shots, analyzer: analyzer).photos.map(\.uuid) == ["a-good"])

        let withFavorite = shots + [photo("a-favorite", at: 3, score: 0, favorite: true)]
        #expect(try await select(withFavorite, analyzer: analyzer).photos.map(\.uuid) == ["a-favorite"])
    }

    @Test("Different named people in the same spot, and undated photos, are separate moments")
    func separateMoments() async throws {
        let people = [
            photo("tree-1", at: 0, persons: ["Alice"]), photo("tree-2", at: 5, persons: ["Bob"]),
        ]
        #expect(try await select(people).photos.count == 2)

        let undated = (0..<3).map { PhotoMetadata(uuid: "scan-\($0)", date: .distantPast, width: 4, height: 3) }
        #expect(try await select(undated).photos.count == 3)
    }

    @Test("On This Day slots are reserved and their moments aren't picked again")
    func onThisDay() async throws {
        let anniversary = [photo("old-1", at: 0), photo("old-2", at: 5, score: 0.9)]
        let recent = (0..<5).map { photo("r\($0)-1", at: Double(100_000 + $0 * 1000)) }
        let result = try await select(anniversary + recent, onThisDay: anniversary, count: 4, onThisDayCount: 2)
        #expect(result.photos.first?.uuid == "old-2")
        #expect(result.photos.count == 4)
        #expect(result.photos.filter { $0.uuid.hasPrefix("old") }.count == 1)
    }

    @Test("Photos without a thumbnail are never treated as similar")
    func unavailableThumbnails() async throws {
        let analyzer = VisionShotAnalyzer(loadThumbnail: { _ in nil })
        let photos = [photo("x-1", at: 0), photo("x-2", at: 1)]
        let result = try await BestShotSelector(analyzer: analyzer).select(
            from: photos, onThisDayPhotos: [], photoCount: 10, onThisDayCount: 0
        )
        #expect(result.photos.count == 2)
    }

    @Test("Setting defaults to on for existing configs and round-trips")
    func configSetting() throws {
        let existing = try JSONDecoder().decode(InstanceConfig.self, from: Data(#"{"name":"Frame"}"#.utf8))
        #expect(existing.bestShotPerMoment)
        let off = try JSONDecoder().decode(
            InstanceConfig.self, from: JSONEncoder().encode(InstanceConfig(name: "Frame", bestShotPerMoment: false))
        )
        #expect(!off.bestShotPerMoment)
    }
}
