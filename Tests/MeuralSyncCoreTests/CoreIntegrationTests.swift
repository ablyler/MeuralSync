import CoreGraphics
import Foundation
import SQLite3
import Testing
@testable import MeuralSyncCore

private final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    var creds: [String: MeuralCredentials] = [:]
    var tokens: [String: String] = [:]

    func getCredentials(for instanceName: String) throws -> MeuralCredentials {
        guard let c = creds[instanceName] else {
            throw CredentialError.missingCredentials(instanceName: instanceName)
        }
        return c
    }

    func setCredentials(_ credentials: MeuralCredentials, for instanceName: String) throws {
        creds[instanceName] = credentials
    }

    func hasCredentials(for instanceName: String) -> Bool {
        creds[instanceName] != nil
    }

    func deleteCredentials(for instanceName: String) throws {
        creds.removeValue(forKey: instanceName)
        tokens.removeValue(forKey: instanceName)
    }

    func getCachedToken(for instanceName: String) -> String? {
        tokens[instanceName]
    }

    func setCachedToken(_ token: String, for instanceName: String) throws {
        tokens[instanceName] = token
    }

    func clearCachedToken(for instanceName: String) {
        tokens.removeValue(forKey: instanceName)
    }
}

private final class MockTransport: HTTPTransport, @unchecked Sendable {
    var handler: (URLRequest) throws -> (Data, Int)
    var requests: [URLRequest] = []

    init(handler: @escaping (URLRequest) throws -> (Data, Int)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (data, status) = try handler(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.meural.com/v1")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: nil
        )!
        return (data, response)
    }
}

private struct SyntheticExporter: PhotoExporting {
    func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: photo.width,
            height: photo.height,
            bitsPerComponent: 8,
            bytesPerRow: photo.width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
        let image = ctx.makeImage()!
        let outURL = directory.appendingPathComponent("\(photo.uuid).jpg")
        try ImageProcessor.saveJPEG(image, to: outURL)
        return outURL
    }
}

@Suite("MeuralClient & SyncEngine & PhotosDatabase")
struct CoreIntegrationTests {
    @Test("MeuralClient authenticates via Cognito, handles 401 refresh, and retries transient upload errors")
    func meuralAuthAndRetries() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "secret"), for: "frame")
        try store.setCachedToken("stale-token", for: "frame")

        var authCount = 0
        var uploadAttempts = 0
        actor DelayRecorder {
            var delays: [TimeInterval] = []
            func record(_ delay: TimeInterval) { delays.append(delay) }
        }
        let recorder = DelayRecorder()

        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            if url.contains("cognito-idp") {
                authCount += 1
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok-\#(authCount)"}}"#.utf8), 200)
            }
            // Validate stale token passes initially, then expires on /v1/items -> triggers real 401 refresh!
            if url.hasSuffix("/v1/user/devices") && auth == "Token stale-token" {
                return (Data(#"{"data":[]}"#.utf8), 200)
            }
            if url.hasSuffix("/v1/items") {
                if auth == "Token stale-token" {
                    return (Data("unauthorized".utf8), 401)
                }
                uploadAttempts += 1
                if uploadAttempts < 3 {
                    return (Data("server error".utf8), 503)
                }
                return (Data(#"{"data":{"id":999}}"#.utf8), 201)
            }
            if url.hasSuffix("/v1/galleries/42/items/999") {
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(
            instanceName: "frame",
            credentialStore: store,
            transport: transport,
            sleepHandler: { delay in
                await recorder.record(delay)
            },
            randomUnit: { 0.5 }
        )

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("meural-test-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let itemID = try await client.uploadItem(galleryID: 42, fileURL: tmp)
        #expect(itemID == 999)
        #expect(authCount == 1)
        #expect(uploadAttempts == 3)
        // Upload retry: baseDelay=5, maxJitter=10, randomUnit=0.5 -> attempt 1: 5+5=10, attempt 2: 10+5=15
        let sleepDelays = await recorder.delays
        #expect(sleepDelays == [10, 15])
        #expect(store.getCachedToken(for: "frame") == "tok-1")
    }

    @Test("Gallery cleanup refuses unsafe templates, uses tracked IDs, and protects user-owned items")
    func galleryAndOrphanCleanupSafety() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "secret"), for: "frame")
        try store.setCachedToken("valid-tok", for: "frame")

        var deletedItemIDs: [Int] = []
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "DELETE", url.contains("/v1/items/"),
               let idStr = url.split(separator: "/").last, let id = Int(idStr)
            {
                deletedItemIDs.append(id)
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if url.contains("/v1/user/galleries") {
                let json = """
                {"data":[
                    {"id":1,"name":"Family Photos - 2026-11-26 - a1b2c3d","itemIds":[10]},
                    {"id":2,"name":"Family Photos - 2026-11-27 - f00ba12","itemIds":[20]},
                    {"id":3,"name":"Family Vacation 2019","itemIds":[30]},
                    {"id":4,"name":"Custom Tracked Gallery","itemIds":[40]},
                    {"id":5,"name":"2026-11-25 - Family","itemIds":[50]}
                ]}
                """
                return (Data(json.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(
            instanceName: "frame",
            credentialStore: store,
            transport: transport,
            sleepHandler: { _ in }
        )

        // Empty or :date:-only template must NOT match unrelated galleries
        let emptyMatches = try await client.listOldGalleries(currentGalleryID: 2, destinationAlbumName: "")
        #expect(emptyMatches.isEmpty)
        let dateOnlyMatches = try await client.listOldGalleries(currentGalleryID: 2, destinationAlbumName: ":date:")
        #expect(dateOnlyMatches.isEmpty)

        // Valid template + tracked IDs matches only old template galleries & tracked IDs, never "Family Vacation 2019"
        let matched = try await client.listOldGalleries(
            currentGalleryID: 2,
            destinationAlbumName: "Family Photos - :date:",
            trackedGalleryIDs: [2, 4]
        )
        #expect(Set(matched) == Set([1, 4]))

        // Leading :date: template works too
        let leadingDateMatched = try await client.listOldGalleries(
            currentGalleryID: 2,
            destinationAlbumName: ":date: - Family"
        )
        #expect(leadingDateMatched == [5])

        // Orphan cleanup with trackedItemIDs only deletes tracked orphans (99), never user-owned items,
        // active items (20), or protected freshly-uploaded items (101)
        let orphanResult = try await client.deleteOrphanPhotos(
            trackedItemIDs: [20, 99, 101],
            protectedItemIDs: [101]
        )
        #expect(orphanResult.deletedCount == 1)
        #expect(orphanResult.prunedItemIDs == [99])
        #expect(deletedItemIDs == [99])
    }

    @Test("SyncEngine end-to-end runSync uploads, flushes odd landscape, protects new uploads, and prunes tracked state")
    func syncEngineEndToEndAndStatePruning() async throws {
        struct SyntheticLibrary: PhotoLibraryProviding {
            let photos: [PhotoMetadata]
            func fetchAllPersonNames() async throws -> [String] { ["Alice"] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] { photos }
            func enrichLocations(for photos: [PhotoMetadata]) async -> [PhotoMetadata] {
                photos.map { $0.withLocation(placeName: "Orlando, FL", areasOfInterest: []) }
            }
        }

        let store = InMemoryCredentialStore()
        let instance = InstanceConfig(
            name: "Living Room",
            enabled: true,
            sendToDevices: false,
            frameOrientation: .portrait,
            photoCount: 4,
            destinationAlbumName: "Family Photos - :date:",
            randomizeGalleryName: false,
            uploadIntervalSeconds: 0
        )
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: instance.storageKey)

        let stateStore = InMemorySyncStateStore()
        // Pre-seed an old gallery (id 10) with items 100 & 103 (where 103 is also in user gallery 30),
        // plus a stale orphan item 101 and a 404-already-gone item 102
        stateStore.recordGalleryID(10, for: instance.storageKey)
        stateStore.recordItemID(100, for: instance.storageKey)
        stateStore.recordItemID(101, for: instance.storageKey)
        stateStore.recordItemID(102, for: instance.storageKey)
        stateStore.recordItemID(103, for: instance.storageKey)

        var nextItemID = 200
        var deletedItems: [Int] = []
        var deletedGalleries: [Int] = []
        var gallery10Deleted = false
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/v1/user/galleries") {
                // Intentionally return stale itemIds for gallery 20 (missing 200/201) to prove protectedItemIDs protects them,
                // and include user gallery 30 referencing shared item 103 to prove shared items are never deleted account-wide!
                var galleriesJSON: [String] = []
                if !gallery10Deleted {
                    galleriesJSON.append(#"{"id":10,"name":"Family Photos - 2026-11-01","itemIds":[100,103]}"#)
                }
                galleriesJSON.append(#"{"id":20,"name":"Family Photos - 2026-11-27","itemIds":[]}"#)
                galleriesJSON.append(#"{"id":30,"name":"My Favorites","itemIds":[103]}"#)
                let json = "{\"data\":[\(galleriesJSON.joined(separator: ","))]}"
                return (Data(json.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/v1/galleries") {
                return (Data(#"{"data":{"id":20,"name":"Family Photos - 2026-11-27","itemIds":[]}}"#.utf8), 201)
            }
            if method == "GET" && url.hasSuffix("/v1/galleries/10") {
                return (Data(#"{"data":{"id":10,"name":"Family Photos - 2026-11-01","itemIds":[100,103]}}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/v1/items") {
                let assigned = nextItemID
                nextItemID += 1
                return (Data(#"{"data":{"id":\#(assigned)}}"#.utf8), 201)
            }
            if method == "POST" && url.contains("/items/") {
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/v1/galleries/10/items/") {
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if method == "DELETE" && url.hasSuffix("/v1/galleries/10") {
                gallery10Deleted = true
                deletedGalleries.append(10)
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/v1/items/"),
               let idStr = url.split(separator: "/").last, let id = Int(idStr)
            {
                if id == 102 {
                    return (Data("not found".utf8), 404)
                }
                deletedItems.append(id)
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let photos = [
            PhotoMetadata(uuid: "portrait-1", date: Date(), width: 300, height: 400, persons: ["Alice"]),
            PhotoMetadata(uuid: "landscape-2", date: Date(), width: 400, height: 300),
            PhotoMetadata(uuid: "landscape-3", date: Date(), width: 400, height: 300),
            PhotoMetadata(uuid: "landscape-1", date: Date(), width: 400, height: 300, persons: ["Alice"]),
        ]

        let engine = SyncEngine()
        try await engine.runSync(
            config: AppConfig(instances: [instance]),
            credentialStore: store,
            photoLibrary: SyntheticLibrary(photos: photos),
            exporter: SyntheticExporter(),
            stateStore: stateStore,
            clientFactory: { key, credStore, logHandler in
                MeuralClient(instanceName: key, credentialStore: credStore, transport: transport, sleepHandler: { _ in }, logHandler: logHandler)
            }
        )

        // Full-size, paired, and leftover uploads all retain their exact source identifiers.
        #expect(nextItemID == 203)
        let sources = (200...202).map { stateStore.sourceIdentifiers(for: $0, instanceKey: instance.storageKey) }
        #expect(sources.map(\.count).sorted() == [1, 1, 2])
        #expect(Set(sources.joined()) == Set(photos.map(\.localIdentifier)))
        // Old gallery 10 deleted and pruned from stateStore
        #expect(deletedGalleries == [10])
        #expect(stateStore.trackedGalleryIDs(for: instance.storageKey) == [20])
        // Old gallery item 100 and orphan 101 deleted; 404 item 102 pruned; shared item 103 & fresh uploads 200–202 preserved!
        #expect(Set(deletedItems) == Set([100, 101]))
        #expect(stateStore.trackedItemIDs(for: instance.storageKey) == Set([103, 200, 201, 202]))
    }

    @Test("runSync exports only the best shot of a moment, or every photo when the setting is off", arguments: [true, false])
    func syncUsesBestShotSetting(enabled: Bool) async throws {
        struct Library: PhotoLibraryProviding {
            let photos: [PhotoMetadata]
            func fetchAllPersonNames() async throws -> [String] { [] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] { photos }
        }
        struct AllSimilar: ShotAnalyzing {
            func areSimilar(_ first: PhotoMetadata, _ second: PhotoMetadata) async -> Bool { true }
            func quality(of photo: PhotoMetadata) async -> ShotQuality { ShotQuality() }
        }

        let store = InMemoryCredentialStore()
        let instance = InstanceConfig(
            name: "Frame", sendToDevices: false, frameOrientation: .portrait, photoCount: 2,
            bestShotPerMoment: enabled, onThisDayPercent: 0, uploadIntervalSeconds: 0
        )
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: instance.storageKey)
        var nextItemID = 200
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if request.httpMethod == "POST" && url.hasSuffix("/v1/galleries") {
                return (Data(#"{"data":{"id":20,"name":"New","itemIds":[]}}"#.utf8), 201)
            }
            if request.httpMethod == "POST" && url.hasSuffix("/v1/items") {
                nextItemID += 1
                return (Data(#"{"data":{"id":\#(nextItemID)}}"#.utf8), 201)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let now = Date()
        let photos = [
            PhotoMetadata(uuid: "good", date: now, width: 300, height: 400, curationScore: 0.9),
            PhotoMetadata(uuid: "ok", date: now, width: 300, height: 400, curationScore: 0.6),
        ]
        let stateStore = InMemorySyncStateStore()
        try await SyncEngine().runSync(
            instance: instance,
            credentialStore: store,
            photoLibrary: Library(photos: photos),
            exporter: SyntheticExporter(),
            shotAnalyzer: AllSimilar(),
            stateStore: stateStore,
            clientFactory: { key, credStore, logHandler in
                MeuralClient(instanceName: key, credentialStore: credStore, transport: transport, sleepHandler: { _ in }, logHandler: logHandler)
            }
        )
        let uploaded = stateStore.trackedItemIDs(for: instance.storageKey)
            .flatMap { stateStore.sourceIdentifiers(for: $0, instanceKey: instance.storageKey) }
        #expect(Set(uploaded.map(PhotoMetadata.sourceUUID)) == (enabled ? ["GOOD"] : ["GOOD", "OK"]))
    }

    @Test("Exclusion picker and sync use the same unsampled People and Album criteria")
    func exclusionPickerCriteria() throws {
        var instance = InstanceConfig(
            name: "Frame", sourceAlbumIdentifier: "album", sourceAlbumName: "Trips",
            excludedPhotoIdentifiers: ["already-excluded"], photoCount: 1,
            photoScoreCurationMin: 0.7, onThisDayPercent: 100,
            people: PeopleFilter(include: ["Alice"], exclude: ["Bob"])
        )
        let people = try instance.photoQueryOptions()
        #expect(people.includePeople == ["Alice"])
        #expect(people.excludePeople == ["Bob"])
        #expect(people.albumIdentifier == nil && people.albumName == nil)
        #expect(people.curationScoreMin == 0.7)
        #expect(people.excludeScreenshots && people.excludeMovies && people.excludeHidden)

        instance.photoSelectionMode = .album
        let album = try instance.photoQueryOptions()
        #expect(album.albumIdentifier == "album" && album.albumName == "Trips")
        #expect(album.includePeople.isEmpty && album.excludePeople.isEmpty)
        #expect(album.curationScoreMin == 0.7)
        #expect(album.excludeScreenshots && album.excludeMovies && album.excludeHidden)
        instance.sourceAlbumIdentifier = nil
        instance.sourceAlbumName = " "
        #expect(throws: SyncError.self) { try instance.photoQueryOptions() }
    }

    @Test("Gallery sources survive restart, preserve pair order, and follow item cleanup")
    func galleryPhotoSources() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"itemIDsByInstance":{"frame":[7]}}"#.utf8).write(to: url)
        let store = FileSyncStateStore(fileURL: url)
        #expect(store.trackedItemIDs(for: "frame") == [7])
        let pair = ["A/L0/002", "B/L0/001"]
        store.recordItemID(8, sources: pair, for: "frame")
        let restored = FileSyncStateStore(fileURL: url)
        #expect(restored.sourceIdentifiers(for: 8, instanceKey: "frame") == pair)
        #expect(restored.sourceIdentifiers(for: 8, instanceKey: "other").isEmpty)
        restored.removeItemIDs([8], for: "frame")
        #expect(FileSyncStateStore(fileURL: url).sourceIdentifiers(for: 8, instanceKey: "frame").isEmpty)
    }

    @Test("Older MeuralSync filenames identify individual and paired originals")
    func olderGalleryPhotos() {
        let a = UUID().uuidString
        let b = UUID().uuidString
        let pair = MeuralItem(id: 1, name: "combined-\(a)-\(b).jpg")
        #expect(pair.legacyPhotoIdentifiers == [a + "/L0/001", b + "/L0/001"])
        #expect(MeuralItem(id: 2, name: "\(a)-single").legacyPhotoIdentifiers == [a + "/L0/001"])
        let url = URL(string: "https://example.com/\(b)-fullsize.jpg")
        #expect(MeuralItem(id: 3, name: "Sunset", imageURL: url).legacyPhotoIdentifiers == [b + "/L0/001"])
        #expect(MeuralItem(id: 4, name: "combined-\(a)-invalid.jpg").legacyPhotoIdentifiers.isEmpty)
    }

    enum PairScenario: CaseIterable, Sendable {
        case excludeFirst, excludeSecond, bothExcluded, staleExclusion, missingOriginal, uploadFailure, attachFailure, retry
    }

    @Test("Pair exclusion keeps the other source before detaching and avoids duplicate replacements",
          arguments: PairScenario.allCases)
    func excludeFromPair(scenario: PairScenario) async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "frame")
        try store.setCachedToken("tok", for: "frame")
        let sources = ["A/L0/001", "B/L0/002"]
        let keep = scenario == .excludeSecond ? 0 : 1
        let exclusions: [String] = switch scenario {
        case .bothExcluded: sources
        case .staleExclusion: []
        default: [sources[1 - keep]]
        }
        let instance = InstanceConfig(name: "Frame", excludedPhotoIdentifiers: exclusions)
        let state = InMemorySyncStateStore()
        if scenario == .retry {
            state.recordItemID(77, sources: [sources[keep]], for: instance.storageKey)
        }
        let transport = MockTransport { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/v1/user/devices"):
                return (Data("{}".utf8), 200)
            case ("GET", "/v1/galleries/10/items"):
                let json = scenario == .retry ? #"{"data":[{"id":50},{"id":77}]}"# : #"{"data":[{"id":50}]}"#
                return (Data(json.utf8), 200)
            case ("POST", "/v1/items"):
                return (Data(#"{"data":{"id":77}}"#.utf8), scenario == .uploadFailure ? 400 : 201)
            case ("POST", "/v1/galleries/10/items/77"):
                return (Data("{}".utf8), scenario == .attachFailure ? 400 : 200)
            case ("DELETE", "/v1/galleries/10/items/50"):
                return (Data("{}".utf8), 200)
            default:
                Issue.record("Unexpected request: \(request)")
                return (Data(), 400)
            }
        }
        let client = MeuralClient(instanceName: "frame", credentialStore: store, transport: transport, sleepHandler: { _ in })
        let shouldFail = [.staleExclusion, .missingOriginal, .uploadFailure, .attachFailure].contains(scenario)
        do {
            let retained = try await SyncEngine.removeExcludedItem(
                galleryID: 10, itemID: 50, sources: sources, instance: instance,
                detectedOrientation: .portrait, client: client, stateStore: state, exporter: SyntheticExporter()
            ) { identifier in
                #expect(identifier == sources[keep])
                if scenario == .missingOriginal { throw PhotoExportError.assetNotFound(identifier) }
                return PhotoMetadata(uuid: PhotoMetadata.sourceUUID(identifier), localIdentifier: identifier,
                                     date: Date(), width: 400, height: 300)
            }
            #expect(!shouldFail)
            #expect(retained == (scenario != .bothExcluded))
        } catch {
            if !shouldFail { throw error }
        }
        let changes = transport.requests.filter { $0.httpMethod != "GET" }.compactMap { $0.url?.path }
        let detach = "/v1/galleries/10/items/50"
        let upload = "/v1/items"
        let attach = "/v1/galleries/10/items/77"
        switch scenario {
        case .staleExclusion, .missingOriginal: #expect(changes.isEmpty)
        case .uploadFailure: #expect(changes == [upload])
        case .attachFailure: #expect(changes == [upload, attach])
        case .bothExcluded, .retry: #expect(changes == [detach])
        case .excludeFirst, .excludeSecond:
            #expect(changes == [upload, attach, detach])
            #expect(state.sourceIdentifiers(for: 77, instanceKey: instance.storageKey) == [sources[keep]])
        }
    }

    @Test("Excluding a gallery item only detaches it and surfaces removal failures", arguments: [200, 404, 400])
    func detachExcludedItem(status: Int) async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "frame")
        try store.setCachedToken("tok", for: "frame")
        let transport = MockTransport { request in
            if request.url?.path == "/v1/user/devices" { return (Data("{}".utf8), 200) }
            return (Data("{}".utf8), status)
        }
        let client = MeuralClient(instanceName: "frame", credentialStore: store, transport: transport, sleepHandler: { _ in })

        if status == 400 {
            await #expect(throws: MeuralAPIError.self) {
                try await client.detachItem(galleryID: 10, itemID: 500)
            }
        } else {
            try await client.detachItem(galleryID: 10, itemID: 500)
        }
        #expect(transport.requests.map(\.httpMethod) == ["GET", "DELETE"])
        #expect(transport.requests.last?.url?.path == "/v1/galleries/10/items/500")
    }

    @Test("Manual gallery and item browsing & deletion protect shared items and guard empty itemIds")
    func manualGalleryAndItemManagement() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "frame")
        try store.setCachedToken("tok", for: "frame")

        var deletedItemIDs: [Int] = []
        var detachedPairs: [(Int, Int)] = []
        var deletedGalleryIDs: [Int] = []
        var omitItemIDsInGalleryList = false

        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if method == "GET" && url.contains("/v1/galleries/10/items") {
                if url.contains("page=1") {
                    let json = """
                    {"data":[
                        {"id":500,"name":"","title":"Sunset","image":"","originalImage":"https://example.com/500.jpg","thumbnail":"https://example.com/500-thumb.jpg"}
                    ]}
                    """
                    return (Data(json.utf8), 200)
                } else if url.contains("page=2") {
                    let json = """
                    {"data":[
                        {"id":501,"name":"Shared Photo","image":"https://example.com/501.jpg"}
                    ]}
                    """
                    return (Data(json.utf8), 200)
                }
                return (Data(#"{"data":[]}"#.utf8), 200)
            }
            if method == "GET" && url.hasSuffix("/v1/galleries/10") {
                return (Data(#"{"data":{"id":10,"name":"Album A","itemIds":[500,501]}}"#.utf8), 200)
            }
            if method == "GET" && url.hasSuffix("/v1/galleries/99") {
                return (Data("not found".utf8), 404)
            }
            if method == "GET" && url.contains("/v1/user/galleries") {
                let json = omitItemIDsInGalleryList
                    ? #"{"data":[{"id":20,"name":"Favorites"}]}"#
                    : #"{"data":[{"id":20,"name":"Favorites","itemIds":[501]}]}"#
                return (Data(json.utf8), 200)
            }
            if method == "DELETE" && url.contains("/v1/galleries/10/items/"),
               let idStr = url.split(separator: "/").last, let id = Int(idStr)
            {
                detachedPairs.append((10, id))
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if method == "DELETE" && url.hasSuffix("/v1/galleries/10") {
                deletedGalleryIDs.append(10)
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/v1/items/"),
               let idStr = url.split(separator: "/").last, let id = Int(idStr)
            {
                deletedItemIDs.append(id)
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(instanceName: "frame", credentialStore: store, transport: transport, sleepHandler: { _ in })

        // Multi-page getGalleryItems + empty-string fallback decoding
        let items = try await client.getGalleryItems(galleryID: 10)
        #expect(items.count == 2)
        #expect(items[0].name == "Sunset")
        #expect(items[0].imageURL?.absoluteString == "https://example.com/500.jpg")
        #expect(items[0].thumbnailURL?.absoluteString == "https://example.com/500-thumb.jpg")
        #expect(items[1].thumbnailURL?.absoluteString == "https://example.com/501.jpg")

        // Single-item remove: shared item 501 is detached but NOT deleted account-wide
        let sharedRes = try await client.removeItemFromGalleryAndDeleteIfOrphan(galleryID: 10, itemID: 501)
        #expect(sharedRes == ManualItemDeleteResult(detached: true, deletedAccountItem: false))
        #expect(deletedItemIDs.isEmpty)

        // Single-item remove: unshared item 500 IS deleted account-wide
        let orphanRes = try await client.removeItemFromGalleryAndDeleteIfOrphan(galleryID: 10, itemID: 500)
        #expect(orphanRes == ManualItemDeleteResult(detached: true, deletedAccountItem: true))
        #expect(deletedItemIDs == [500])

        // Empty-itemIds safety guard prevents account-wide deletion when /user/galleries omits itemIds
        deletedItemIDs.removeAll()
        omitItemIDsInGalleryList = true
        let guardedRes = try await client.removeItemFromGalleryAndDeleteIfOrphan(galleryID: 10, itemID: 500)
        #expect(guardedRes == ManualItemDeleteResult(detached: true, deletedAccountItem: false, skippedOrphanCheck: true))
        #expect(deletedItemIDs.isEmpty)

        // Deleting gallery 10 with empty-itemIds safety guard deletes gallery but skips orphan item deletion
        let guardedGalleryRes = try await client.deleteGalleryAndOrphanItems(galleryID: 10)
        #expect(guardedGalleryRes == ManualGalleryDeleteResult(galleryDeleted: true, deletedItemIDs: [], skippedOrphanCleanup: true))
        #expect(deletedGalleryIDs == [10])
        #expect(deletedItemIDs.isEmpty)

        // Deleting already-gone gallery (404 on getGallery) succeeds cleanly
        let goneRes = try await client.deleteGalleryAndOrphanItems(galleryID: 99)
        #expect(goneRes == ManualGalleryDeleteResult(galleryDeleted: true, deletedItemIDs: []))

        // Deleting gallery 10 with normal itemIds deletes unshared 500 and preserves shared 501
        omitItemIDsInGalleryList = false
        let normalGalleryRes = try await client.deleteGalleryAndOrphanItems(galleryID: 10)
        #expect(normalGalleryRes == ManualGalleryDeleteResult(galleryDeleted: true, deletedItemIDs: [500]))
        #expect(deletedItemIDs == [500])
        #expect(detachedPairs.contains(where: { $0.0 == 10 && $0.1 == 500 }))
    }

    @Test("pushGalleryToDevices sends missing gallery and switches all devices")
    func pushGalleryToDevices() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "frame")
        try store.setCachedToken("tok", for: "frame")

        var sentTo: [Int] = []
        var switched: [Int] = []
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if method == "GET" && url.hasSuffix("/v1/user/devices") {
                let json = """
                {"data":[
                    {"id":1,"alias":"Living Room","galleryIds":[10]},
                    {"id":2,"alias":"Office","galleryIds":[]}
                ]}
                """
                return (Data(json.utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/10") {
                if url.contains("/devices/1/") { sentTo.append(1) }
                if url.contains("/devices/2/") { sentTo.append(2) }
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/control/") {
                if url.contains("/devices/1/") { switched.append(1) }
                if url.contains("/devices/2/") { switched.append(2) }
                return (Data(#"{"data":{}}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(instanceName: "frame", credentialStore: store, transport: transport, sleepHandler: { _ in })
        let count = try await client.pushGalleryToDevices(galleryID: 10)
        #expect(count == 2)
        #expect(sentTo == [2]) // Device 1 already had gallery 10
        #expect(switched == [1, 2])
    }

    @Test("SyncEngine leaves galleries untouched when no photos match or all are excluded",
          arguments: [nil, PhotoSelectionMode.people, .album])
    func syncEngineZeroUploadGuard(mode: PhotoSelectionMode?) async throws {
        struct TestPhotoLibrary: PhotoLibraryProviding {
            let photos: [PhotoMetadata]
            func fetchAllPersonNames() async throws -> [String] { [] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] { photos }
        }
        struct UnusedExporter: PhotoExporting {
            func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
                throw PhotoExportError.assetNotFound(photo.uuid)
            }
        }

        let store = InMemoryCredentialStore()
        let photo = PhotoMetadata(
            uuid: "skip", localIdentifier: "skip/L0/002",
            date: Calendar.current.date(byAdding: .year, value: -1, to: Date())!,
            width: 400, height: 600
        )
        let config = InstanceConfig(
            name: "Frame", photoSelectionMode: mode ?? .people,
            sourceAlbumIdentifier: mode == .album ? "album" : nil,
            excludedPhotoIdentifiers: mode == nil ? [] : [mode == .album ? "SKIP/L0/001" : photo.localIdentifier],
            onThisDayPercent: 100
        )
        let instance = try JSONDecoder().decode(InstanceConfig.self, from: JSONEncoder().encode(config))
        #expect(instance.excludedPhotoIdentifiers == config.excludedPhotoIdentifiers)
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: instance.storageKey)

        let transport = MockTransport { _ in
            Issue.record("Network should not be called when zero photos match")
            return (Data("{}".utf8), 200)
        }

        let engine = SyncEngine()
        await #expect(throws: SyncError.self) {
            try await engine.runSync(
                config: AppConfig(instances: [instance]),
                credentialStore: store,
                photoLibrary: TestPhotoLibrary(photos: mode == nil ? [] : [photo]),
                exporter: UnusedExporter(),
                stateStore: InMemorySyncStateStore(),
                clientFactory: { key, credStore, logHandler in
                    MeuralClient(instanceName: key, credentialStore: credStore, transport: transport, logHandler: logHandler)
                }
            )
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("Config clamping and case-colliding aliases do not crash")
    func configClampingAndAliases() throws {
        let json = Data("""
        {
            "name": "Test",
            "photo_count": -10,
            "on_this_day_window_days": -5,
            "max_consecutive_upload_failures": 0,
            "upload_interval_seconds": 999999,
            "caption_location_aliases": {"Home": "My House", "home": "Our House"}
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(InstanceConfig.self, from: json)
        #expect(decoded.excludedPhotoIdentifiers.isEmpty)
        #expect(decoded.photoCount == 1)
        #expect(decoded.onThisDayWindowDays == 0)
        #expect(decoded.maxConsecutiveUploadFailures == 1)
        #expect(decoded.uploadIntervalSeconds == 300)

        let loc = Captions.formatLocation("Home", aliases: decoded.captionLocationAliases)
        #expect(!loc.label.isEmpty)
    }

    @Test("On This Day window wraps across year boundary and excludes current year")
    func onThisDayFiltering() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let ref = cal.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let dec31Prev = cal.date(from: DateComponents(year: 2024, month: 12, day: 31))!
        let jan2Prev = cal.date(from: DateComponents(year: 2025, month: 1, day: 2))!
        let sameYear = cal.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let farAway = cal.date(from: DateComponents(year: 2024, month: 6, day: 15))!

        #expect(SyncEngine.isOnThisDay(photoDate: dec31Prev, referenceDate: ref, windowDays: 1, calendar: cal))
        #expect(SyncEngine.isOnThisDay(photoDate: jan2Prev, referenceDate: ref, windowDays: 1, calendar: cal))
        #expect(!SyncEngine.isOnThisDay(photoDate: sameYear, referenceDate: ref, windowDays: 1, calendar: cal))
        #expect(!SyncEngine.isOnThisDay(photoDate: farAway, referenceDate: ref, windowDays: 1, calendar: cal))
    }

    @Test("Photo selection reserves On This Day slots and avoids duplicates")
    func photoSelection() {
        let now = Date()
        let photos = (0..<6).map { PhotoMetadata(uuid: "p-\($0)", date: now, width: 1000, height: 800) }
        let selected = SyncEngine.selectPhotos(
            from: photos,
            onThisDayPhotos: Array(photos.prefix(2)),
            photoCount: 5,
            onThisDayCount: 2
        )
        #expect(selected.count == 5)
        let uuids = Set(selected.map(\.uuid))
        #expect(uuids.count == 5)
        #expect(uuids.contains("p-0"))
        #expect(uuids.contains("p-1"))
    }

    @Test("PhotosDatabase queries synthetic Photos.sqlite with people and curation score")
    func syntheticPhotosDatabaseQuery() throws {
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-photos-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE ZASSET (
            Z_PK INTEGER PRIMARY KEY,
            ZUUID TEXT,
            ZDATECREATED REAL,
            ZWIDTH INTEGER,
            ZHEIGHT INTEGER,
            ZCURATIONSCORE REAL,
            ZKIND INTEGER,
            ZKINDSUBTYPE INTEGER,
            ZHIDDEN INTEGER,
            ZTRASHEDSTATE INTEGER,
            ZVISIBILITYSTATE INTEGER,
            ZDIRECTORY TEXT,
            ZFILENAME TEXT,
            ZADDITIONALATTRIBUTES INTEGER
        );
        CREATE TABLE ZADDITIONALASSETATTRIBUTES (
            Z_PK INTEGER PRIMARY KEY,
            ZREVERSELOCATIONDATA BLOB
        );
        CREATE TABLE ZPERSON (
            Z_PK INTEGER PRIMARY KEY,
            ZFULLNAME TEXT,
            ZDISPLAYNAME TEXT
        );
        CREATE TABLE ZDETECTEDFACE (
            Z_PK INTEGER PRIMARY KEY,
            ZASSETFORFACE INTEGER,
            ZPERSONFORFACE INTEGER
        );
        INSERT INTO ZPERSON VALUES (1, 'Alice Smith', 'Alice'), (2, 'Excluded Person', 'Excluded');
        INSERT INTO ZASSET VALUES (1, 'UUID-GOOD', 700000000.0, 4000, 3000, 0.85, 0, 0, 0, 0, 0, '0', 'good.jpg', NULL);
        INSERT INTO ZASSET VALUES (2, 'UUID-LOWSCORE', 700000000.0, 4000, 3000, 0.20, 0, 0, 0, 0, 0, '0', 'low.jpg', NULL);
        INSERT INTO ZASSET VALUES (3, 'UUID-SCREENSHOT', 700000000.0, 1170, 2532, 0.90, 0, 10, 0, 0, 0, '0', 'ss.png', NULL);
        INSERT INTO ZASSET VALUES (4, 'UUID-EXCLUDED', 700000000.0, 4000, 3000, 0.90, 0, 0, 0, 0, 0, '0', 'ex.jpg', NULL);
        INSERT INTO ZDETECTEDFACE VALUES (1, 1, 1), (2, 2, 1), (3, 3, 1), (4, 4, 1), (5, 4, 2);
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)

        let reader = PhotosDatabase(databaseURL: dbURL)
        let people = try reader.fetchAllPersonNames()
        #expect(people == ["Alice Smith", "Excluded Person"])

        let matches = try reader.queryPhotos(
            options: PhotosQueryOptions(
                includePeople: ["Alice Smith"],
                excludePeople: ["Excluded Person"],
                curationScoreMin: 0.5
            )
        )
        #expect(matches.count == 1)
        #expect(matches.first?.uuid == "UUID-GOOD")
        #expect(matches.first?.persons == ["Alice Smith"])
    }

    @Test("ScheduleConfig computes next runs and due status for hourly, daily, and weekly frequencies")
    func scheduleFrequencies() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        // 2026-11-27 is a Friday (weekday 6)
        let friday10am = cal.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 10, minute: 0))!
        let friday2pm = cal.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 14, minute: 0))!

        // Daily at 12:00
        let daily = ScheduleConfig(enabled: true, frequency: .daily, hour: 12, minute: 0)
        let nextDailyBefore = daily.nextRunDate(after: friday10am, calendar: cal)
        #expect(nextDailyBefore == cal.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 12, minute: 0)))
        let nextDailyAfter = daily.nextRunDate(after: friday2pm, calendar: cal)
        #expect(nextDailyAfter == cal.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 12, minute: 0)))
        #expect(!daily.isDue(at: friday10am, lastRun: nil, calendar: cal))
        #expect(daily.isDue(at: friday2pm, lastRun: nil, calendar: cal))
        #expect(!daily.isDue(at: friday2pm, lastRun: friday2pm, calendar: cal))

        // Weekly on Sundays (1) and Wednesdays (4) at 09:30
        let weekly = ScheduleConfig(enabled: true, frequency: .weekly, hour: 9, minute: 30, weekdays: [1, 4])
        let nextWeekly = weekly.nextRunDate(after: friday10am, calendar: cal)
        #expect(nextWeekly == cal.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 9, minute: 30)))
        #expect(!weekly.isDue(at: friday2pm, lastRun: nil, calendar: cal))

        // Hourly every 4 hours
        let hourly = ScheduleConfig(enabled: true, frequency: .hourly, intervalHours: 4)
        #expect(hourly.isDue(at: friday10am, lastRun: nil, calendar: cal))
        #expect(!hourly.isDue(at: friday2pm, lastRun: friday10am.addingTimeInterval(3600), calendar: cal))
        #expect(hourly.isDue(at: friday2pm, lastRun: friday10am, calendar: cal))

        // Multi-day wake catch-up: last ran Wednesday, now Friday 10am (before Friday's 12pm slot, missed Thursday 12pm)
        let wednesday2pm = cal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 14, minute: 0))!
        #expect(daily.isDue(at: friday10am, lastRun: wednesday2pm, calendar: cal))

        // Hourly nextRunDate never returns a date in the past
        let longAgo = cal.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 10, minute: 0))!
        #expect(hourly.nextRunDate(after: friday10am, lastRun: longAgo, calendar: cal) == friday10am)

        // Backward-compatible decoding of legacy daily-only JSON
        let legacyJSON = Data(#"{"enabled":true,"hour":8,"minute":30}"#.utf8)
        let decoded = try JSONDecoder().decode(ScheduleConfig.self, from: legacyJSON)
        #expect(decoded.enabled == true)
        #expect(decoded.frequency == .daily)
        #expect(decoded.hour == 8)
        #expect(decoded.minute == 30)
    }

    @Test("Unified Daily schedule supports Anytime, At Time, and Window (daytime & overnight) plus legacy once_per_day migration")
    func onceADayScheduleWindows() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
        }

        // Anytime mode: due at any time until a sync succeeds that calendar day.
        let allDay = ScheduleConfig(enabled: true, frequency: .daily, dailyTiming: .anytime)
        #expect(allDay.isAllDayWindow)
        #expect(allDay.isDue(at: at(27, 0, 1), lastRun: nil, calendar: cal))
        #expect(allDay.isDue(at: at(27, 10), lastRun: at(26, 23), calendar: cal))
        #expect(!allDay.isDue(at: at(27, 23, 59), lastRun: at(27, 0, 5), calendar: cal))
        #expect(allDay.nextRunDate(after: at(27, 10), lastRun: at(26, 9), calendar: cal) == at(27, 10))
        #expect(allDay.nextRunDate(after: at(27, 10), lastRun: at(27, 9), calendar: cal) == at(28, 0))

        // Daytime window 09:00–17:00.
        let daytime = ScheduleConfig(
            enabled: true, frequency: .daily, dailyTiming: .window,
            windowStartHour: 9, windowStartMinute: 0, windowEndHour: 17, windowEndMinute: 0
        )
        #expect(!daytime.isOvernightWindow)
        #expect(!daytime.isDue(at: at(27, 8, 59), lastRun: nil, calendar: cal))
        #expect(daytime.isDue(at: at(27, 9), lastRun: nil, calendar: cal))
        #expect(!daytime.isDue(at: at(27, 17), lastRun: nil, calendar: cal))
        // A sync before the window opened does not satisfy today's window.
        #expect(daytime.isDue(at: at(27, 12), lastRun: at(27, 8), calendar: cal))
        #expect(!daytime.isDue(at: at(27, 12), lastRun: at(27, 10), calendar: cal))
        #expect(daytime.nextRunDate(after: at(27, 8), lastRun: nil, calendar: cal) == at(27, 9))
        #expect(daytime.nextRunDate(after: at(27, 12), lastRun: at(27, 10), calendar: cal) == at(28, 9))
        #expect(daytime.nextRunDate(after: at(27, 18), lastRun: nil, calendar: cal) == at(28, 9))

        // Overnight window 22:00–06:00 belongs to the day it starts on.
        let overnight = ScheduleConfig(
            enabled: true, frequency: .daily, dailyTiming: .window,
            windowStartHour: 22, windowStartMinute: 0, windowEndHour: 6, windowEndMinute: 0
        )
        #expect(overnight.isOvernightWindow)
        #expect(overnight.syncWindow(containing: at(28, 2), calendar: cal) == DateInterval(start: at(27, 22), end: at(28, 6)))
        #expect(overnight.isDue(at: at(28, 2), lastRun: at(27, 12), calendar: cal))
        #expect(!overnight.isDue(at: at(28, 2), lastRun: at(27, 23), calendar: cal))
        #expect(!overnight.isDue(at: at(28, 12), lastRun: nil, calendar: cal))
        #expect(overnight.nextRunDate(after: at(28, 2), lastRun: at(27, 23), calendar: cal) == at(28, 22))

        // Round-trips through JSON; legacy once_per_day configs migrate seamlessly to Daily + Anytime/Window.
        let decoded = try JSONDecoder().decode(ScheduleConfig.self, from: JSONEncoder().encode(daytime))
        #expect(decoded == daytime)
        let legacyAllDay = try JSONDecoder().decode(
            ScheduleConfig.self,
            from: Data(#"{"enabled":true,"frequency":"once_per_day"}"#.utf8)
        )
        #expect(legacyAllDay.frequency == .daily)
        #expect(legacyAllDay.dailyTiming == .anytime)
        #expect(legacyAllDay.isAllDayWindow)

        let legacyWindow = try JSONDecoder().decode(
            ScheduleConfig.self,
            from: Data(#"{"enabled":true,"frequency":"once_per_day","windowStartHour":8,"windowEndHour":22}"#.utf8)
        )
        #expect(legacyWindow.frequency == .daily)
        #expect(legacyWindow.dailyTiming == .window)
        #expect(legacyWindow.windowStartHour == 8)
        #expect(legacyWindow.windowEndHour == 22)
    }

    @Test("SyncEngine records failed device pushes in SyncStateStore and clears them on success")
    func failedDevicePushTrackingAndClearing() async throws {
        // 1. Verify FileSyncStateStore backward-compatible decode + persistence of PendingDevicePush
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeuralSyncStateTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateURL = tempDir.appendingPathComponent("sync_state.json")
        let legacyStateJSON = Data(#"{"galleryIDsByInstance":{"inst-1":[42]},"itemIDsByInstance":{"inst-1":[100]}}"#.utf8)
        try legacyStateJSON.write(to: stateURL)

        let fileStore = FileSyncStateStore(fileURL: stateURL)
        #expect(fileStore.trackedGalleryIDs(for: "inst-1") == [42])
        #expect(fileStore.pendingDevicePush(for: "inst-1") == nil)

        let samplePush = PendingDevicePush(galleryID: 99, galleryName: "Test Album", errorMessage: "Canvas is offline")
        fileStore.setPendingDevicePush(samplePush, for: "inst-1")

        let reloaded = FileSyncStateStore(fileURL: stateURL)
        #expect(reloaded.pendingDevicePush(for: "inst-1")?.galleryID == 99)
        #expect(reloaded.pendingDevicePush(for: "inst-1")?.errorMessage == "Canvas is offline")

        reloaded.setPendingDevicePush(nil, for: "inst-1")
        #expect(FileSyncStateStore(fileURL: stateURL).pendingDevicePush(for: "inst-1") == nil)

        // 2. Verify SyncEngine records failure when device push fails, then clears when subsequent push succeeds
        struct SinglePhotoLibrary: PhotoLibraryProviding {
            let photos: [PhotoMetadata]
            func fetchAllPersonNames() async throws -> [String] { [] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] { photos }
            func enrichLocations(for photos: [PhotoMetadata]) async -> [PhotoMetadata] { photos }
        }
        struct SinglePhotoExporter: PhotoExporting {
            func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(
                    data: nil,
                    width: photo.width,
                    height: photo.height,
                    bitsPerComponent: 8,
                    bytesPerRow: photo.width * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                )!
                ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.5, blue: 0.7, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
                let outURL = directory.appendingPathComponent("\(photo.uuid).jpg")
                try ImageProcessor.saveJPEG(ctx.makeImage()!, to: outURL)
                return outURL
            }
        }

        let credStore = InMemoryCredentialStore()
        let instance = InstanceConfig(
            name: "Grandparents Frame",
            enabled: true,
            sendToDevices: true,
            deviceId: 38086,
            photoCount: 1,
            destinationAlbumName: "Family Sync",
            randomizeGalleryName: false,
            uploadIntervalSeconds: 0
        )
        try credStore.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: instance.storageKey)

        let stateStore = InMemorySyncStateStore()
        // Pre-seed an old tracked gallery (id: 44) that must survive when frame push fails!
        stateStore.recordGalleryID(44, for: instance.storageKey)
        var failDeviceControl = true
        var deletedGalleryIDs: [Int] = []
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/galleries") {
                return (Data(#"{"data":[{"id":44,"name":"Family Sync Old","items":[]},{"id":55,"name":"Family Sync","items":[]}]}"#.utf8), 200)
            }
            if method == "GET" && url.hasSuffix("/galleries/44") {
                return (Data(#"{"data":{"id":44,"name":"Family Sync Old","items":[]}}"#.utf8), 200)
            }
            if method == "DELETE" && url.hasSuffix("/galleries/44") {
                deletedGalleryIDs.append(44)
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/items") {
                return (Data(#"{"data":{"id":701}}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/55/items/701") {
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/devices") {
                // Already on device so sendGalleryToDevice sleep is skipped; switchDeviceToGallery is exercised directly.
                return (Data(#"{"data":[{"id":38086,"alias":"Nana Frame","galleries":[55]}]}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/devices/38086/control/") {
                if failDeviceControl {
                    return (Data(#"{"errors":"Canvas is offline"}"#.utf8), 400)
                }
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let engine = SyncEngine()
        let library = SinglePhotoLibrary(photos: [
            PhotoMetadata(uuid: "P1", date: Date(), width: 1080, height: 1920, curationScore: 0.9),
        ])
        let exporter = SinglePhotoExporter()
        let clientFactory: @Sendable (String, any CredentialStoring, @escaping @Sendable (String) -> Void) -> MeuralClient = { key, store, logHandler in
            MeuralClient(
                instanceName: key,
                credentialStore: store,
                transport: transport,
                sleepHandler: { _ in },
                logHandler: logHandler
            )
        }

        // Run 1: device offline -> sync still succeeds, pending push is recorded, AND old gallery 44 is preserved!
        try await engine.runSync(
            config: AppConfig(instances: [instance]),
            credentialStore: credStore,
            photoLibrary: library,
            exporter: exporter,
            stateStore: stateStore,
            clientFactory: clientFactory
        )
        let recorded = stateStore.pendingDevicePush(for: instance.storageKey)
        #expect(recorded?.galleryID == 55)
        #expect(recorded?.galleryName == "Family Sync")
        #expect(recorded?.errorMessage.contains("Nana Frame") == true)
        #expect(recorded?.errorMessage.contains("Canvas is offline") == true)
        #expect(deletedGalleryIDs.isEmpty)
        #expect(stateStore.trackedGalleryIDs(for: instance.storageKey).contains(44))

        // Run 2: device back online -> pending push is cleared AND old gallery 44 is now cleaned up!
        failDeviceControl = false
        try await engine.runSync(
            config: AppConfig(instances: [instance]),
            credentialStore: credStore,
            photoLibrary: library,
            exporter: exporter,
            stateStore: stateStore,
            clientFactory: clientFactory
        )
        #expect(stateStore.pendingDevicePush(for: instance.storageKey) == nil)
        #expect(deletedGalleryIDs == [44])
        #expect(!stateStore.trackedGalleryIDs(for: instance.storageKey).contains(44))
    }

    @Test("MeuralDevice decodes orientation and gallery variants; SyncEngine auto-detects landscape frame")
    func deviceOrientationAndLandscapeSync() async throws {
        let json = Data(#"""
        {
            "id": 42,
            "name": "Living Room Horizontal",
            "orientation": "Horizontal",
            "galleries": [{"id": 101}, {"id": 102}],
            "active_gallery": {"id": 103}
        }
        """#.utf8)
        let device = try JSONDecoder().decode(MeuralDevice.self, from: json)
        #expect(device.alias == "Living Room Horizontal")
        #expect(device.parsedOrientation == .landscape)
        #expect(device.activeGalleryId == 103)
        #expect(Set(device.galleryIds ?? []) == Set([101, 102, 103]))

        let frameStatusJSON = Data(#"{"id":44,"frame_status":{"current_gallery":305}}"#.utf8)
        let frameStatusDevice = try JSONDecoder().decode(MeuralDevice.self, from: frameStatusJSON)
        #expect(frameStatusDevice.activeGalleryId == 305)
        #expect(frameStatusDevice.galleryIds == [305])

        let activeGalleryJSON = Data(#"{"id":305,"name":"Now Showing","active":true,"itemIds":[1,2]}"#.utf8)
        let activeGallery = try JSONDecoder().decode(MeuralGallery.self, from: activeGalleryJSON)
        #expect(activeGallery.isActiveOnDevice == true)

        let verticalJSON = Data(#"{"id":43,"alias":"Hallway","orientation":"vertical","galleryIds":[201]}"#.utf8)
        let verticalDevice = try JSONDecoder().decode(MeuralDevice.self, from: verticalJSON)
        #expect(verticalDevice.parsedOrientation == .portrait)
        #expect(verticalDevice.galleryIds == [201])

        // Verify SyncEngine auto-detects horizontal orientation and creates gallery with orientation=horizontal
        struct LandscapeLib: PhotoLibraryProviding {
            let photos: [PhotoMetadata]
            func fetchAllPersonNames() async throws -> [String] { [] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] { photos }
            func enrichLocations(for photos: [PhotoMetadata]) async -> [PhotoMetadata] { photos }
        }
        struct LandscapeExp: PhotoExporting {
            func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(
                    data: nil,
                    width: photo.width,
                    height: photo.height,
                    bitsPerComponent: 8,
                    bytesPerRow: photo.width * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                )!
                ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.7, blue: 0.4, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
                let outURL = directory.appendingPathComponent("\(photo.uuid).jpg")
                try ImageProcessor.saveJPEG(ctx.makeImage()!, to: outURL)
                return outURL
            }
        }

        let credStore = InMemoryCredentialStore()
        let instance = InstanceConfig(
            name: "Horizontal Frame",
            enabled: true,
            sendToDevices: true,
            deviceId: 42,
            frameOrientation: .auto,
            photoCount: 3,
            destinationAlbumName: "Landscape Sync",
            randomizeGalleryName: false,
            uploadIntervalSeconds: 0
        )
        try credStore.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: instance.storageKey)

        var createdGalleryBody: String?
        var uploadCount = 0
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/devices") {
                return (Data(#"{"data":[{"id":42,"alias":"Horizontal","orientation":"horizontal","galleryIds":[88]}]}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/galleries") {
                return (Data(#"{"data":[]}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/galleries") {
                createdGalleryBody = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                return (Data(#"{"data":{"id":88,"name":"Landscape Sync","items":[]}}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/items") {
                uploadCount += 1
                return (Data("{\"data\":{\"id\":\(800 + uploadCount)}}".utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/88/items/") {
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        // 1 landscape (fullsize) + 2 portraits (paired side-by-side into 1 upload) => 2 uploads total!
        let photos = [
            PhotoMetadata(uuid: "L1", date: Date(), width: 1600, height: 1000, curationScore: 0.9),
            PhotoMetadata(uuid: "P1", date: Date(), width: 800, height: 1200, curationScore: 0.9),
            PhotoMetadata(uuid: "P2", date: Date(), width: 800, height: 1200, curationScore: 0.9),
        ]

        let engine = SyncEngine()
        try await engine.runSync(
            config: AppConfig(instances: [instance]),
            credentialStore: credStore,
            photoLibrary: LandscapeLib(photos: photos),
            exporter: LandscapeExp(),
            stateStore: InMemorySyncStateStore(),
            clientFactory: { key, store, logHandler in
                MeuralClient(instanceName: key, credentialStore: store, transport: transport, sleepHandler: { _ in }, logHandler: logHandler)
            }
        )

        #expect(createdGalleryBody?.contains("orientation=horizontal") == true)
        #expect(uploadCount == 2)
    }

    @Test("Orphan cleanup skips deletion when any gallery omits itemIds; multi-instance sync continues after first failure")
    func partialItemIdsSafetyAndMultiInstanceIsolation() async throws {
        // 1. Partial itemIds guard: gallery 1 has explicit itemIds, gallery 2 omits itemIds -> must skip orphan delete
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "inst-partial")
        var deletedItemIDs: [Int] = []
        let partialTransport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/galleries") {
                return (Data(#"{"data":[{"id":1,"name":"Explicit","itemIds":[10]},{"id":2,"name":"Omitted"}]}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/items/") {
                if let id = Int(url.split(separator: "/").last ?? "") {
                    deletedItemIDs.append(id)
                }
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }
        let client = MeuralClient(instanceName: "inst-partial", credentialStore: store, transport: partialTransport, sleepHandler: { _ in })
        let cleanup = try await client.deleteOrphanPhotos(trackedItemIDs: [99], protectedItemIDs: [])
        #expect(cleanup.deletedCount == 0)
        #expect(deletedItemIDs.isEmpty)

        // 2. Multi-instance sync: Instance 1 fails (no matching photos), Instance 2 still runs and uploads!
        struct MultiLib: PhotoLibraryProviding {
            func fetchAllPersonNames() async throws -> [String] { ["Bob"] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] {
                if options.includePeople.contains("Nobody") { return [] }
                return [PhotoMetadata(uuid: "OK-1", date: Date(), width: 1080, height: 1920, curationScore: 0.9)]
            }
            func enrichLocations(for photos: [PhotoMetadata]) async -> [PhotoMetadata] { photos }
        }
        struct SimpleExp: PhotoExporting {
            func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(
                    data: nil, width: photo.width, height: photo.height, bitsPerComponent: 8, bytesPerRow: photo.width * 4,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                )!
                ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
                let outURL = directory.appendingPathComponent("\(photo.uuid).jpg")
                try ImageProcessor.saveJPEG(ctx.makeImage()!, to: outURL)
                return outURL
            }
        }

        let inst1 = InstanceConfig(
            name: "Failing Frame",
            enabled: true,
            sendToDevices: false,
            frameOrientation: .portrait,
            photoCount: 1,
            people: PeopleFilter(include: ["Nobody"]),
            destinationAlbumName: "Fail Sync",
            randomizeGalleryName: false,
            uploadIntervalSeconds: 0
        )
        let inst2 = InstanceConfig(
            name: "Healthy Frame",
            enabled: true,
            sendToDevices: false,
            frameOrientation: .portrait,
            photoCount: 1,
            people: PeopleFilter(include: ["Bob"]),
            destinationAlbumName: "Healthy Sync",
            randomizeGalleryName: false,
            uploadIntervalSeconds: 0
        )
        try store.setCredentials(MeuralCredentials(email: "u1@example.com", password: "pw"), for: inst1.storageKey)
        try store.setCredentials(MeuralCredentials(email: "u2@example.com", password: "pw"), for: inst2.storageKey)

        var inst2Uploaded = 0
        let multiTransport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/galleries") {
                return (Data(#"{"data":[{"id":77,"name":"Healthy Sync","itemIds":[]}]}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/items") {
                inst2Uploaded += 1
                return (Data(#"{"data":{"id":901}}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/77/items/901") {
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let engine = SyncEngine()
        await #expect(throws: SyncError.self) {
            try await engine.runSync(
                config: AppConfig(instances: [inst1, inst2]),
                credentialStore: store,
                photoLibrary: MultiLib(),
                exporter: SimpleExp(),
                stateStore: InMemorySyncStateStore(),
                clientFactory: { key, credStore, logHandler in
                    MeuralClient(instanceName: key, credentialStore: credStore, transport: multiTransport, sleepHandler: { _ in }, logHandler: logHandler)
                }
            )
        }
        // Instance 2 still completed its upload even though Instance 1 failed!
        #expect(inst2Uploaded == 1)
    }

    @Test("deleteGalleryAndOrphanItems with deleteAllItems deletes album and all its photos including fallback lookup")
    func deleteAlbumAndAllItems() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "inst-delall")

        var detached: [Int] = []
        var deletedItems: [Int] = []
        var galleryDeleted = false
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.hasSuffix("/galleries/50") {
                // Simulate /galleries/{id} omitting itemIds so fallback /galleries/{id}/items is exercised
                return (Data(#"{"data":{"id":50,"name":"Old Album"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/galleries/50/items") {
                return (Data(#"{"data":[{"id":501},{"id":502}]}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/galleries/50/items/") {
                if let id = Int(url.split(separator: "/").last ?? "") { detached.append(id) }
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "DELETE" && url.hasSuffix("/galleries/50") {
                galleryDeleted = true
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/items/") {
                if let id = Int(url.split(separator: "/").last ?? "") { deletedItems.append(id) }
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(instanceName: "inst-delall", credentialStore: store, transport: transport, sleepHandler: { _ in })
        let result = try await client.deleteGalleryAndOrphanItems(galleryID: 50, deleteAllItems: true)
        #expect(result.galleryDeleted == true)
        #expect(galleryDeleted == true)
        #expect(Set(detached) == Set([501, 502]))
        #expect(result.deletedItemIDs == Set([501, 502]))
        #expect(Set(deletedItems) == Set([501, 502]))
        #expect(result.skippedOrphanCleanup == false)
    }

    @Test("Manual unassigned-photo cleanup resolves omitted gallery itemIds and deletes only unassigned account photos")
    func manualUnassignedPhotoCleanup() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "inst-unassigned")

        var deletedItems: [Int] = []
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/galleries") {
                // Gallery 10 has explicit itemIds [100]; Gallery 20 omits itemIds (resolved via /galleries/20/items -> [200])
                return (Data(#"{"data":[{"id":10,"name":"Album A","itemIds":[100]},{"id":20,"name":"Album B"}]}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/galleries/20/items") {
                return (Data(#"{"data":[{"id":200}]}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/items") {
                return (Data(#"{"data":[{"id":100,"fileSize":1000000},{"id":200,"fileSize":2000000},{"id":300,"fileSize":1500000},{"id":400,"fileSize":2500000}]}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/items/") {
                if let id = Int(url.split(separator: "/").last ?? "") { deletedItems.append(id) }
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(instanceName: "inst-unassigned", credentialStore: store, transport: transport, sleepHandler: { _ in })
        let summary = try await client.getUnassignedItemsSummary()
        #expect(summary.count == 2)
        #expect(summary.totalBytes == 4_000_000)
        #expect(summary.isEstimated == false)
        #expect(summary.formattedSize != nil)

        let result = try await client.deleteOrphanPhotos(trackedItemIDs: nil, protectedItemIDs: [], allowEmptyGalleries: true)
        #expect(result.deletedCount == 2)
        #expect(Set(deletedItems) == Set([300, 400]))
        #expect(result.prunedItemIDs == Set([300, 400]))
    }

    @Test("pushGalleryToDevices respects targetDeviceID and InstanceConfig persists device_id")
    func targetDeviceSelection() async throws {
        let cfg = InstanceConfig(name: "Hallway", sendToDevices: true, deviceId: 202)
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(InstanceConfig.self, from: encoded)
        #expect(decoded.deviceId == 202)

        let legacy = try JSONDecoder().decode(InstanceConfig.self, from: Data(#"{"name":"Legacy"}"#.utf8))
        #expect(legacy.deviceId == nil)

        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "inst-target")

        var sentToDevices: [Int] = []
        var switchedDevices: [Int] = []
        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/devices") {
                return (Data(#"{"data":[{"id":101,"alias":"Portrait Frame","galleryIds":[]},{"id":202,"alias":"Landscape Frame","galleryIds":[]}]}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/99") {
                if let devPart = url.components(separatedBy: "/devices/").last?.components(separatedBy: "/").first,
                   let id = Int(devPart) {
                    sentToDevices.append(id)
                }
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/control/") {
                if let devPart = url.components(separatedBy: "/devices/").last?.components(separatedBy: "/").first,
                   let id = Int(devPart) {
                    switchedDevices.append(id)
                }
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(instanceName: "inst-target", credentialStore: store, transport: transport, sleepHandler: { _ in })
        let updated = try await client.pushGalleryToDevices(galleryID: 99, targetDeviceID: 202)
        #expect(updated == 1)
        #expect(sentToDevices == [202])
        #expect(switchedDevices == [202])

        await #expect(throws: MeuralAPIError.self) {
            try await client.pushGalleryToDevices(galleryID: 99, targetDeviceID: 999)
        }
    }

    @Test("Update Existing Gallery mode and Album photo selection mode persist and run safely")
    func updateExistingGalleryAndAlbumSelectionMode() async throws {
        // 1. Config persistence & legacy defaults
        let cfg = InstanceConfig(
            name: "Grandparents",
            sendToDevices: false,
            frameOrientation: .portrait,
            gallerySyncMode: .updateExisting,
            targetGalleryId: 77,
            photoSelectionMode: .album,
            sourceAlbumIdentifier: "ALBUM-UUID/L0/040",
            sourceAlbumName: "Favorites 2026",
            photoCount: 1,
            onThisDayPercent: 0,
            people: PeopleFilter(include: ["ShouldBeIgnoredInAlbumMode"]),
            uploadIntervalSeconds: 0
        )
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(InstanceConfig.self, from: encoded)
        #expect(decoded.gallerySyncMode == .updateExisting)
        #expect(decoded.targetGalleryId == 77)
        #expect(decoded.photoSelectionMode == .album)
        #expect(decoded.sourceAlbumIdentifier == "ALBUM-UUID/L0/040")
        #expect(decoded.sourceAlbumName == "Favorites 2026")

        let legacy = try JSONDecoder().decode(InstanceConfig.self, from: Data(#"{"name":"Legacy"}"#.utf8))
        #expect(legacy.gallerySyncMode == .createAndDelete)
        #expect(legacy.targetGalleryId == nil)
        #expect(legacy.photoSelectionMode == .people)
        #expect(legacy.sourceAlbumIdentifier == nil)

        // 2. End-to-end SyncEngine run in .updateExisting + .album mode
        final class CapturingPhotoLibrary: PhotoLibraryProviding, @unchecked Sendable {
            var lastOptions: PhotosQueryOptions?
            let photos: [PhotoMetadata]
            init(photos: [PhotoMetadata]) { self.photos = photos }
            func fetchAllPersonNames() async throws -> [String] { [] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] {
                lastOptions = options
                return photos
            }
        }
        final class StubExporter: PhotoExporting, @unchecked Sendable {
            func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
                let url = directory.appendingPathComponent("\(photo.uuid).jpg")
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                let ctx = CGContext(
                    data: nil,
                    width: 400,
                    height: 600,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                )!
                let img = ctx.makeImage()!
                try ImageProcessor.saveJPEG(img, to: url)
                return url
            }
        }

        let photo = PhotoMetadata(uuid: "ALBUM-P1", date: Date(timeIntervalSince1970: 1_700_000_000), width: 400, height: 600, curationScore: 0.9)
        let library = CapturingPhotoLibrary(photos: [photo])
        let exporter = StubExporter()
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: cfg.storageKey)
        let stateStore = FileSyncStateStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("state-\(UUID().uuidString).json"))

        var createdGalleryCalls = 0
        var deletedGalleryCalls = 0
        var attachedItems: [(Int, Int)] = []
        var detachedItems: [(Int, Int)] = []

        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/devices") {
                return (Data(#"{"data":[{"id":10,"orientation":"vertical"}]}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/galleries") {
                return (Data(#"{"data":[{"id":77,"name":"Existing Shared Album","itemIds":[501,502]},{"id":88,"name":"Other Album","itemIds":[601]}]}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/galleries") {
                createdGalleryCalls += 1
                return (Data(#"{"data":{"id":99,"name":"Unexpected"}}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/items") {
                return (Data(#"{"data":{"id":701}}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/77/items/701") {
                attachedItems.append((77, 701))
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/galleries/77/items/") {
                if let idStr = url.components(separatedBy: "/items/").last, let id = Int(idStr) {
                    detachedItems.append((77, id))
                }
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/galleries/") {
                deletedGalleryCalls += 1
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/items") {
                return (Data(#"{"data":[{"id":701}]}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let engine = SyncEngine()
        try await engine.runSync(
            config: AppConfig(instances: [cfg]),
            credentialStore: store,
            photoLibrary: library,
            exporter: exporter,
            stateStore: stateStore,
            clientFactory: { name, credStore, log in
                MeuralClient(instanceName: name, credentialStore: credStore, transport: transport, sleepHandler: { _ in }, logHandler: log)
            }
        )

        #expect(library.lastOptions?.albumIdentifier == "ALBUM-UUID/L0/040")
        #expect(library.lastOptions?.albumName == "Favorites 2026")
        #expect(library.lastOptions?.includePeople.isEmpty == true)
        #expect(createdGalleryCalls == 0)
        #expect(deletedGalleryCalls == 0)
        #expect(attachedItems.map { "\($0.0):\($0.1)" } == ["77:701"])
        #expect(Set(detachedItems.map(\.1)) == Set([501, 502]))
        #expect(stateStore.trackedGalleryIDs(for: cfg.storageKey).isEmpty)

        // 3. Guard errors when required album or target gallery is missing
        var missingAlbumCfg = cfg
        missingAlbumCfg.sourceAlbumIdentifier = nil
        missingAlbumCfg.sourceAlbumName = nil
        await #expect(throws: SyncError.self) {
            try await engine.runSync(
                config: AppConfig(instances: [missingAlbumCfg]),
                credentialStore: store,
                photoLibrary: library,
                exporter: exporter,
                stateStore: stateStore,
                clientFactory: { name, credStore, log in
                    MeuralClient(instanceName: name, credentialStore: credStore, transport: transport, sleepHandler: { _ in }, logHandler: log)
                }
            )
        }

        var missingTargetGalleryCfg = cfg
        missingTargetGalleryCfg.targetGalleryId = nil
        await #expect(throws: SyncError.self) {
            try await engine.runSync(
                config: AppConfig(instances: [missingTargetGalleryCfg]),
                credentialStore: store,
                photoLibrary: library,
                exporter: exporter,
                stateStore: stateStore,
                clientFactory: { name, credStore, log in
                    MeuralClient(instanceName: name, credentialStore: credStore, transport: transport, sleepHandler: { _ in }, logHandler: log)
                }
            )
        }

        var missingOrientationCfg = cfg
        missingOrientationCfg.frameOrientation = .auto
        missingOrientationCfg.deviceId = nil
        await #expect(throws: SyncError.self) {
            try await engine.runSync(
                config: AppConfig(instances: [missingOrientationCfg]),
                credentialStore: store,
                photoLibrary: library,
                exporter: exporter,
                stateStore: stateStore,
                clientFactory: { name, credStore, log in
                    MeuralClient(instanceName: name, credentialStore: credStore, transport: transport, sleepHandler: { _ in }, logHandler: log)
                }
            )
        }
    }

    @Test("Per-instance schedules, validationIssues, sync records, and concurrent instance syncs work independently")
    func perInstanceValidationScheduleAndConcurrency() async throws {
        // 1. Validation issues catch every blocking config state
        let incomplete = InstanceConfig(
            name: "Broken",
            sendToDevices: true,
            deviceId: nil,
            frameOrientation: .auto,
            gallerySyncMode: .updateExisting,
            targetGalleryId: nil,
            photoSelectionMode: .album,
            sourceAlbumIdentifier: nil,
            sourceAlbumName: nil
        )
        let issues = incomplete.validationIssues(hasCredentials: false)
        let issueIDs = Set(issues.map(\.id))
        #expect(issueIDs == Set(["credentials", "orientation", "target_gallery", "source_album"]))

        // Gallery-only sync without a selected frame is valid as long as orientation is set explicitly.
        let galleryOnly = InstanceConfig(
            name: "Gallery Only",
            sendToDevices: true,
            deviceId: nil,
            frameOrientation: .landscape,
            gallerySyncMode: .createAndDelete,
            photoSelectionMode: .people,
            destinationAlbumName: "Farm Meural - :date:"
        )
        #expect(galleryOnly.validationIssues(hasCredentials: true).isEmpty)

        let valid = InstanceConfig(
            name: "Ready",
            sendToDevices: true,
            deviceId: 10,
            frameOrientation: .auto,
            gallerySyncMode: .createAndDelete,
            photoSelectionMode: .people,
            destinationAlbumName: "Living Room - :date:",
            schedule: ScheduleConfig(enabled: true, frequency: .daily, dailyTiming: .window, windowStartHour: 8, windowEndHour: 22)
        )
        #expect(valid.validationIssues(hasCredentials: true).isEmpty)

        // 2. Per-instance schedule persists cleanly in JSON
        let decoded = try JSONDecoder().decode(InstanceConfig.self, from: JSONEncoder().encode(valid))
        #expect(decoded.schedule?.enabled == true)
        #expect(decoded.schedule?.frequency == .daily)
        #expect(decoded.schedule?.dailyTiming == .window)
        #expect(decoded.schedule?.windowStartHour == 8)

        // 3. Per-instance sync record persists in FileSyncStateStore
        let stateURL = FileManager.default.temporaryDirectory.appendingPathComponent("sync-rec-\(UUID().uuidString).json")
        let store1 = FileSyncStateStore(fileURL: stateURL)
        let now = Date(timeIntervalSince1970: 1_764_300_000)
        store1.setSyncRecord(
            InstanceSyncRecord(lastSyncDate: now, lastScheduledRunDate: now, lastSyncedPhotoCount: 42, lastError: nil),
            for: valid.storageKey
        )
        let store2 = FileSyncStateStore(fileURL: stateURL)
        let loadedRec = store2.syncRecord(for: valid.storageKey)
        #expect(loadedRec.lastSyncedPhotoCount == 42)
        #expect(loadedRec.lastSyncDate == now)
        #expect(loadedRec.lastError == nil)

        // 4. Two distinct instances run concurrently via SyncEngine.runSync(instance:)
        final class StaticLib: PhotoLibraryProviding, @unchecked Sendable {
            let photos: [PhotoMetadata]
            init(photos: [PhotoMetadata]) { self.photos = photos }
            func fetchAllPersonNames() async throws -> [String] { [] }
            func queryPhotos(options: PhotosQueryOptions) async throws -> [PhotoMetadata] { photos }
        }
        final class FastExporter: PhotoExporting, @unchecked Sendable {
            func exportPhoto(_ photo: PhotoMetadata, toDirectory directory: URL) async throws -> URL {
                let url = directory.appendingPathComponent("\(photo.uuid).jpg")
                let cs = CGColorSpaceCreateDeviceRGB()
                let ctx = CGContext(data: nil, width: 300, height: 450, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                try ImageProcessor.saveJPEG(ctx.makeImage()!, to: url)
                return url
            }
        }

        let instA = InstanceConfig(name: "Frame A", sendToDevices: false, frameOrientation: .portrait, photoCount: 1, destinationAlbumName: "Frame A - :date:", randomizeGalleryName: false, uploadIntervalSeconds: 0)
        let instB = InstanceConfig(name: "Frame B", sendToDevices: false, frameOrientation: .portrait, photoCount: 1, destinationAlbumName: "Frame B - :date:", randomizeGalleryName: false, uploadIntervalSeconds: 0)
        let credStore = InMemoryCredentialStore()
        try credStore.setCredentials(MeuralCredentials(email: "a@example.com", password: "pw"), for: instA.storageKey)
        try credStore.setCredentials(MeuralCredentials(email: "b@example.com", password: "pw"), for: instB.storageKey)

        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/galleries") {
                return (Data(#"{"data":{"id":500,"name":"Gallery","items":[]}}"#.utf8), 200)
            }
            if method == "POST" && url.hasSuffix("/items") {
                return (Data(#"{"data":{"id":900}}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/galleries/500/items/") {
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let lib = StaticLib(photos: [PhotoMetadata(uuid: "CONC-1", date: now, width: 300, height: 450, curationScore: 0.9)])
        let exp = FastExporter()
        let memState = InMemorySyncStateStore()
        let engine = SyncEngine()

        async let countA = engine.runSync(
            instance: instA,
            credentialStore: credStore,
            photoLibrary: lib,
            exporter: exp,
            stateStore: memState,
            clientFactory: { name, cs, log in MeuralClient(instanceName: name, credentialStore: cs, transport: transport, sleepHandler: { _ in }, logHandler: log) }
        )
        async let countB = engine.runSync(
            instance: instB,
            credentialStore: credStore,
            photoLibrary: lib,
            exporter: exp,
            stateStore: memState,
            clientFactory: { name, cs, log in MeuralClient(instanceName: name, credentialStore: cs, transport: transport, sleepHandler: { _ in }, logHandler: log) }
        )
        let (resA, resB) = try await (countA, countB)
        #expect(resA == 1)
        #expect(resB == 1)
    }

    @Test("pushGalleryToDevices auto-frees old MeuralSync galleries when Canvas reports out of space")
    func canvasOutOfSpaceAutoRecovery() async throws {
        let store = InMemoryCredentialStore()
        try store.setCredentials(MeuralCredentials(email: "u@example.com", password: "pw"), for: "inst-oos")

        var sendAttempts = 0
        var removedFromDevice: [Int] = []
        var switchedTo: [Int] = []

        let transport = MockTransport { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.contains("cognito-idp") {
                return (Data(#"{"AuthenticationResult":{"AccessToken":"tok"}}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/user/devices") {
                return (Data(#"{"data":[{"id":38086,"alias":"miro-283","galleryIds":[100,200]}]}"#.utf8), 200)
            }
            if method == "GET" && url.contains("/devices/38086/galleries") {
                return (Data(#"{"data":[{"id":100,"name":"A2A2 Meural - 2026-11-28 - abc1234"},{"id":200,"name":"Meural Sampler"}]}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/devices/38086/galleries/642299") {
                sendAttempts += 1
                if sendAttempts == 1 {
                    return (Data(#"{"errors": "Your Canvas is out of space"}"#.utf8), 400)
                }
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "DELETE" && url.contains("/devices/38086/galleries/") {
                if let idStr = url.components(separatedBy: "/galleries/").last, let id = Int(idStr) {
                    removedFromDevice.append(id)
                }
                return (Data(#"{}"#.utf8), 200)
            }
            if method == "POST" && url.contains("/devices/38086/control/") {
                switchedTo.append(642299)
                return (Data(#"{}"#.utf8), 200)
            }
            return (Data(#"{"data":[]}"#.utf8), 200)
        }

        let client = MeuralClient(instanceName: "inst-oos", credentialStore: store, transport: transport, sleepHandler: { _ in })
        let updated = try await client.pushGalleryToDevices(
            galleryID: 642299,
            targetDeviceID: 38086,
            destinationAlbumName: "A2A2 Meural - :date:",
            trackedGalleryIDs: []
        )

        #expect(updated == 1)
        #expect(sendAttempts == 2)
        // Only the old MeuralSync gallery (100) was removed — Meural Sampler (200) was preserved!
        #expect(removedFromDevice == [100])
        #expect(switchedTo == [642299])
    }

    @Test("LogClassifier categorizes severity, extracts instance tags, and FileLogStore persists NDJSON")
    func logClassifierAndFileLogStore() async throws {
        let known = ["A2A2 Meural", "Nana + Pap Meural"]

        let warnEntry = LogClassifier.classify(
            "[A2A2 Meural] Warning: failed sending gallery 642299 to miro-283: out of space",
            knownInstances: known
        )
        #expect(warnEntry.level == .warning)
        #expect(warnEntry.instanceName == "A2A2 Meural")
        #expect(!warnEntry.message.hasPrefix("Warning:"))

        let errEntry = LogClassifier.classify(
            "[A2A2 Meural] Sync failed: Target Meural gallery #642299 was not found.",
            knownInstances: known
        )
        #expect(errEntry.level == .error)
        #expect(errEntry.instanceName == "A2A2 Meural")

        let retryWarn = LogClassifier.classify(
            "[A2A2 Meural] Upload failed (1/3): HTTP 502",
            knownInstances: known
        )
        #expect(retryWarn.level == .warning)

        let okEntry = LogClassifier.classify(
            "[Nana + Pap Meural] Synced 100 photo(s) successfully.",
            knownInstances: known
        )
        #expect(okEntry.level == .success)
        #expect(okEntry.instanceName == "Nana + Pap Meural")

        let startEntry = LogClassifier.classify(
            "[A2A2 Meural] Starting scheduled sync (Daily).",
            knownInstances: known
        )
        #expect(startEntry.level == .info)
        #expect(startEntry.isRunStart == true)

        let benignInfo = LogClassifier.classify(
            "Completed check with 0 errors.",
            knownInstances: known
        )
        #expect(benignInfo.level == .info)
        #expect(benignInfo.instanceName == nil)

        // FileLogStore NDJSON persistence, malformed-line tolerance, compaction, and clear
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("meural-logs-\(UUID().uuidString).ndjson")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let store = FileLogStore(fileURL: logURL, maxEntries: 3, compactionInterval: 2)
        await store.append(startEntry)
        await store.append(warnEntry)
        await store.append(errEntry)
        await store.append(okEntry)

        // Inject a malformed line to ensure loader skips it safely
        if let handle = try? FileHandle(forWritingTo: logURL) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{not valid json\n".utf8))
            try? handle.close()
        }

        let loaded = await store.load(limit: 10)
        #expect(loaded.count == 3)
        #expect(loaded.map(\.id) == [warnEntry.id, errEntry.id, okEntry.id])

        await store.clear()
        let afterClear = await store.load(limit: 10)
        #expect(afterClear.isEmpty)
    }
}
