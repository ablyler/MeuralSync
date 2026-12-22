import CoreGraphics
import Foundation
import OSLog
import Vision

/// Compares and scores photos on this Mac using Apple's Vision framework.
/// Results are kept in memory for the life of the analyzer (one sync run).
public actor VisionShotAnalyzer: ShotAnalyzing {
    public typealias ThumbnailLoader = @Sendable (PhotoMetadata) async -> CGImage?

    /// Largest revision 2 feature print distance treated as the same scene. Measured on public-domain
    /// video frames: 78% of frames up to 2 seconds apart fall below it, versus 2% of other shots
    /// from the same event and 0.1% of unrelated scenes.
    static let similarityThreshold: Float = 0.5
    /// Ignores bystanders whose faces are much smaller than the main subject's.
    static let minRelativeFaceHeight: CGFloat = 1.0 / 3.0

    private let logger = Logger(subsystem: "com.ablyler.MeuralSync", category: "VisionShotAnalyzer")
    private let loadThumbnail: ThumbnailLoader
    private var featurePrints: [String: VNFeaturePrintObservation] = [:]
    private var unavailable: Set<String> = []

    public init(loadThumbnail: @escaping ThumbnailLoader = { await PhotoKitExporter.localThumbnail(for: $0) }) {
        self.loadThumbnail = loadThumbnail
    }

    public func areSimilar(_ first: PhotoMetadata, _ second: PhotoMetadata) async -> Bool {
        guard let firstPrint = await featurePrint(for: first),
              let secondPrint = await featurePrint(for: second)
        else { return false }

        var distance: Float = 0
        do {
            try firstPrint.computeDistance(&distance, to: secondPrint)
        } catch {
            logger.error("Photo comparison failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        return distance <= Self.similarityThreshold
    }

    public func quality(of photo: PhotoMetadata) async -> ShotQuality {
        guard let image = await loadThumbnail(photo) else { return ShotQuality() }

        let faceRequest = VNDetectFaceCaptureQualityRequest()
        perform(faceRequest, on: image)
        let faces = faceRequest.results ?? []
        let tallest = faces.map(\.boundingBox.height).max() ?? 0
        let prominent = faces.filter { $0.boundingBox.height >= tallest * Self.minRelativeFaceHeight }

        var overall: Double?
        if #available(macOS 15.0, *) {
            let aestheticsRequest = VNCalculateImageAestheticsScoresRequest()
            perform(aestheticsRequest, on: image)
            // Vision reports -1...1.
            overall = aestheticsRequest.results?.first.map { (Double($0.overallScore) + 1) / 2 }
        }
        return ShotQuality(
            faceQualityTotal: prominent.reduce(0) { $0 + Double($1.faceCaptureQuality ?? 0) },
            faceCount: prominent.count,
            overall: overall
        )
    }

    private func featurePrint(for photo: PhotoMetadata) async -> VNFeaturePrintObservation? {
        if let cached = featurePrints[photo.uuid] { return cached }
        guard !unavailable.contains(photo.uuid) else { return nil }

        if let image = await loadThumbnail(photo) {
            let request = VNGenerateImageFeaturePrintRequest()
            request.revision = VNGenerateImageFeaturePrintRequestRevision2
            perform(request, on: image)
            if let result = request.results?.first {
                featurePrints[photo.uuid] = result
                return result
            }
        }
        logger.info("No comparison available for \(photo.uuid, privacy: .private)")
        unavailable.insert(photo.uuid)
        return nil
    }

    private func perform(_ request: VNRequest, on image: CGImage) {
        do {
            try autoreleasepool {
                try VNImageRequestHandler(cgImage: image).perform([request])
            }
        } catch {
            logger.error("Vision analysis failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
