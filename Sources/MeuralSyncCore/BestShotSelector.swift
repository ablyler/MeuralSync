import Foundation

/// How good a photo is compared with other shots of the same moment.
public struct ShotQuality: Sendable, Equatable {
    /// Sum of the 0–1 capture quality of each prominent face, so a missing face lowers the total.
    public let faceQualityTotal: Double
    public let faceCount: Int
    /// 0–1 image quality, or nil when only the Apple Photos curation score is available.
    public let overall: Double?

    public init(faceQualityTotal: Double = 0, faceCount: Int = 0, overall: Double? = nil) {
        self.faceQualityTotal = faceQualityTotal
        self.faceCount = faceCount
        self.overall = overall
    }
}

/// Compares and scores photos. Photos that can't be analyzed must be reported as not similar,
/// so a failure never hides a photo.
public protocol ShotAnalyzing: Sendable {
    func areSimilar(_ first: PhotoMetadata, _ second: PhotoMetadata) async -> Bool
    func quality(of photo: PhotoMetadata) async -> ShotQuality
}

/// Randomly samples photos while keeping only the best shot of each moment.
///
/// A moment is a run of similar-looking photos in which each shot was taken within `maxGap` of another.
/// Only the neighbors of sampled photos are analyzed, never the whole library.
public struct BestShotSelector: Sendable {
    public struct Selection: Sendable {
        public let photos: [PhotoMetadata]
        public let skippedCount: Int
    }

    static let maxGap: TimeInterval = 120
    /// Bounds the work when many photos share a timestamp, such as a batch of scanned prints.
    static let maxNeighborsPerSide = 50

    private let analyzer: any ShotAnalyzing

    public init(analyzer: any ShotAnalyzing) {
        self.analyzer = analyzer
    }

    /// Reserves up to `onThisDayCount` slots for anniversary photos. Returns fewer than `photoCount`
    /// photos, rather than repeating any, when there aren't enough distinct moments.
    public func select(
        from photos: [PhotoMetadata],
        onThisDayPhotos: [PhotoMetadata],
        photoCount: Int,
        onThisDayCount: Int
    ) async throws -> Selection {
        let timeline = photos.sorted { $0.date < $1.date }
        let onThisDayIDs = Set(onThisDayPhotos.map(\.uuid))
        let onThisDayIndices = timeline.indices.filter { onThisDayIDs.contains(timeline[$0].uuid) }

        var used = Set<Int>()
        var selected: [PhotoMetadata] = []

        func fill(from candidates: [Int], upTo limit: Int) async throws {
            let eligible = Set(candidates)
            for seed in candidates.shuffled() {
                guard selected.count < limit else { return }
                guard !used.contains(seed) else { continue }
                let moment = try await momentIndices(around: seed, in: timeline, used: used)
                used.formUnion(moment)
                let shots = moment.filter(eligible.contains).sorted().map { timeline[$0] }
                selected.append(try await bestShot(of: shots))
            }
        }

        try await fill(from: onThisDayIndices, upTo: min(onThisDayCount, photoCount))
        try await fill(from: Array(timeline.indices), upTo: photoCount)
        return Selection(photos: selected, skippedCount: used.count - selected.count)
    }

    private func momentIndices(around seed: Int, in timeline: [PhotoMetadata], used: Set<Int>) async throws -> Set<Int> {
        var moment: Set<Int> = [seed]
        var pending = [seed]
        while let current = pending.popLast() {
            for neighbor in neighbors(of: current, in: timeline)
            where !used.contains(neighbor) && !moment.contains(neighbor) {
                try Task.checkCancellation()
                if await isSameMoment(timeline[current], timeline[neighbor]) {
                    moment.insert(neighbor)
                    pending.append(neighbor)
                }
            }
        }
        return moment
    }

    private func neighbors(of index: Int, in timeline: [PhotoMetadata]) -> [Int] {
        let date = timeline[index].date
        // PhotoKitLibrary uses distantPast when a photo has no capture date.
        guard date != .distantPast else { return [] }
        let earlier = (max(0, index - Self.maxNeighborsPerSide)..<index)
            .filter { date.timeIntervalSince(timeline[$0].date) <= Self.maxGap }
        let later = (index + 1..<max(index + 1, min(timeline.count, index + 1 + Self.maxNeighborsPerSide)))
            .filter { timeline[$0].date.timeIntervalSince(date) <= Self.maxGap }
        return earlier + later
    }

    private func isSameMoment(_ first: PhotoMetadata, _ second: PhotoMetadata) async -> Bool {
        // Different people posing in the same spot look alike but are separate moments.
        if !first.persons.isEmpty, !second.persons.isEmpty,
           Set(first.persons).isDisjoint(with: second.persons)
        {
            return false
        }
        return await analyzer.areSimilar(first, second)
    }

    /// Prefers favorites, then faces and overall image quality equally.
    private func bestShot(of shots: [PhotoMetadata]) async throws -> PhotoMetadata {
        let favorites = shots.filter(\.isFavorite)
        let contenders = favorites.isEmpty ? shots : favorites
        guard contenders.count > 1 else { return contenders[0] }

        var qualities: [ShotQuality] = []
        for shot in contenders {
            try Task.checkCancellation()
            qualities.append(await analyzer.quality(of: shot))
        }
        let mostFaces = Double(max(1, qualities.map(\.faceCount).max() ?? 1))
        let scores = zip(contenders, qualities).map { shot, quality in
            quality.faceQualityTotal / mostFaces + (quality.overall ?? shot.curationScore)
        }
        let best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
        return contenders[best]
    }
}
