import Foundation

/// Top-level configuration matching the existing `config.json` format plus app-level schedule settings.
public struct AppConfig: Codable, Sendable, Equatable {
    public var instances: [InstanceConfig]
    public var schedule: ScheduleConfig?

    public init(instances: [InstanceConfig] = [], schedule: ScheduleConfig? = nil) {
        self.instances = instances
        self.schedule = schedule
    }
}

public enum SyncFrequency: String, Codable, Sendable, CaseIterable, Identifiable {
    case hourly
    case daily
    case weekly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hourly: return "Every N Hours"
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        }
    }
}

public enum DailyTiming: String, Codable, Sendable, CaseIterable, Identifiable {
    case anytime
    case atTime = "at_time"
    case window

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anytime: return "Anytime"
        case .atTime: return "At Time"
        case .window: return "Window"
        }
    }
}

public struct ScheduleConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var frequency: SyncFrequency
    /// Used when `frequency == .hourly` (1...24).
    public var intervalHours: Int
    /// Used when `frequency == .daily` (`dailyTiming == .atTime`) or `.weekly` (0...23).
    public var hour: Int
    /// Used when `frequency == .daily` (`dailyTiming == .atTime`) or `.weekly` (0...59).
    public var minute: Int
    /// Calendar weekday numbers (1 = Sunday ... 7 = Saturday), used when `frequency == .weekly`.
    public var weekdays: [Int]
    /// How daily sync timing is triggered (`anytime`, `atTime`, or `window`).
    public var dailyTiming: DailyTiming
    /// When true on `.daily`, failed syncs retry hourly until one succeeds (or the window closes), and manual syncs count for the day.
    public var retryUntilSynced: Bool
    /// Start of the allowed sync window, used when `frequency == .daily` and `dailyTiming == .window` (0...23 / 0...59).
    public var windowStartHour: Int
    public var windowStartMinute: Int
    /// End of the allowed sync window (exclusive), used when `frequency == .daily` and `dailyTiming == .window`.
    /// An end earlier than the start wraps past midnight; an end equal to the start allows the whole day.
    public var windowEndHour: Int
    public var windowEndMinute: Int

    /// Fixed wait between failed attempts when `retryUntilSynced` is enabled on `.daily`.
    public static let hourlyRetryInterval: TimeInterval = 3600

    public init(
        enabled: Bool = true,
        frequency: SyncFrequency = .daily,
        intervalHours: Int = 6,
        hour: Int = 12,
        minute: Int = 0,
        weekdays: [Int] = [1, 2, 3, 4, 5, 6, 7],
        dailyTiming: DailyTiming = .atTime,
        retryUntilSynced: Bool = true,
        windowStartHour: Int = 8,
        windowStartMinute: Int = 0,
        windowEndHour: Int = 22,
        windowEndMinute: Int = 0
    ) {
        self.enabled = enabled
        self.frequency = frequency
        self.intervalHours = max(1, min(24, intervalHours))
        self.hour = max(0, min(23, hour))
        self.minute = max(0, min(59, minute))
        self.weekdays = weekdays.isEmpty ? [1, 2, 3, 4, 5, 6, 7] : Array(Set(weekdays)).sorted()
        self.dailyTiming = dailyTiming
        self.retryUntilSynced = retryUntilSynced
        self.windowStartHour = max(0, min(23, windowStartHour))
        self.windowStartMinute = max(0, min(59, windowStartMinute))
        self.windowEndHour = max(0, min(23, windowEndHour))
        self.windowEndMinute = max(0, min(59, windowEndMinute))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false

        let rawFreq = try container.decodeIfPresent(String.self, forKey: .frequency) ?? SyncFrequency.daily.rawValue
        let wasLegacyOncePerDay = (rawFreq == "once_per_day")
        self.frequency = wasLegacyOncePerDay ? .daily : (SyncFrequency(rawValue: rawFreq) ?? .daily)

        self.intervalHours = max(1, min(24, try container.decodeIfPresent(Int.self, forKey: .intervalHours) ?? 6))
        self.hour = max(0, min(23, try container.decodeIfPresent(Int.self, forKey: .hour) ?? 12))
        self.minute = max(0, min(59, try container.decodeIfPresent(Int.self, forKey: .minute) ?? 0))
        let decodedDays = try container.decodeIfPresent([Int].self, forKey: .weekdays) ?? [1, 2, 3, 4, 5, 6, 7]
        self.weekdays = decodedDays.isEmpty ? [1, 2, 3, 4, 5, 6, 7] : Array(Set(decodedDays)).sorted()
        self.windowStartHour = max(0, min(23, try container.decodeIfPresent(Int.self, forKey: .windowStartHour) ?? (wasLegacyOncePerDay ? 0 : 8)))
        self.windowStartMinute = max(0, min(59, try container.decodeIfPresent(Int.self, forKey: .windowStartMinute) ?? 0))
        self.windowEndHour = max(0, min(23, try container.decodeIfPresent(Int.self, forKey: .windowEndHour) ?? (wasLegacyOncePerDay ? 0 : 22)))
        self.windowEndMinute = max(0, min(59, try container.decodeIfPresent(Int.self, forKey: .windowEndMinute) ?? 0))

        if let decodedTiming = try container.decodeIfPresent(DailyTiming.self, forKey: .dailyTiming) {
            self.dailyTiming = decodedTiming
        } else if wasLegacyOncePerDay {
            let isAllDay = self.windowStartHour == self.windowEndHour && self.windowStartMinute == self.windowEndMinute
            self.dailyTiming = isAllDay ? .anytime : .window
        } else {
            self.dailyTiming = .atTime
        }

        if let decodedRetry = try container.decodeIfPresent(Bool.self, forKey: .retryUntilSynced) {
            self.retryUntilSynced = decodedRetry
        } else {
            self.retryUntilSynced = wasLegacyOncePerDay
        }
    }

    /// True when the window start equals its end, meaning syncing is allowed at any time of day.
    public var isAllDayWindow: Bool {
        if frequency == .daily && dailyTiming == .anytime {
            return true
        }
        return windowStartHour == windowEndHour && windowStartMinute == windowEndMinute
    }

    /// True when `dailyTiming == .window` and the end time is strictly earlier than the start time (wraps past midnight).
    public var isOvernightWindow: Bool {
        guard frequency == .daily && dailyTiming == .window else { return false }
        let startMins = windowStartHour * 60 + windowStartMinute
        let endMins = windowEndHour * 60 + windowEndMinute
        return endMins < startMins
    }

    /// The allowed sync window that contains `date`, if any. Windows that wrap past midnight
    /// belong to the day they start on.
    public func syncWindow(containing date: Date, calendar: Calendar = .current) -> DateInterval? {
        if frequency == .daily && dailyTiming == .anytime {
            let start = calendar.startOfDay(for: date)
            guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            return DateInterval(start: start, end: end)
        }
        guard let todayStart = windowStart(onDayOf: date, calendar: calendar) else { return nil }
        for dayOffset in [0, -1] {
            guard let start = calendar.date(byAdding: .day, value: dayOffset, to: todayStart),
                  let end = windowEnd(forStart: start, calendar: calendar)
            else { continue }
            if start <= date && date < end {
                return DateInterval(start: start, end: end)
            }
        }
        return nil
    }

    private func windowStart(onDayOf date: Date, calendar: Calendar) -> Date? {
        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        comps.hour = windowStartHour
        comps.minute = windowStartMinute
        comps.second = 0
        return calendar.date(from: comps)
    }

    private func windowEnd(forStart start: Date, calendar: Calendar) -> Date? {
        if windowStartHour == windowEndHour && windowStartMinute == windowEndMinute {
            return calendar.date(byAdding: .day, value: 1, to: start)
        }
        var comps = calendar.dateComponents([.year, .month, .day], from: start)
        comps.hour = windowEndHour
        comps.minute = windowEndMinute
        comps.second = 0
        guard let sameDayEnd = calendar.date(from: comps) else { return nil }
        return sameDayEnd > start ? sameDayEnd : calendar.date(byAdding: .day, value: 1, to: sameDayEnd)
    }

    /// Computes the next scheduled sync date strictly after `referenceDate` (or based on `lastRun` for `.hourly`).
    public func nextRunDate(
        after referenceDate: Date = Date(),
        lastRun: Date? = nil,
        calendar: Calendar = .current
    ) -> Date? {
        guard enabled else { return nil }

        switch frequency {
        case .hourly:
            let interval = TimeInterval(max(1, intervalHours) * 3600)
            if let lastRun {
                let candidate = lastRun.addingTimeInterval(interval)
                return candidate > referenceDate ? candidate : referenceDate
            }
            return referenceDate.addingTimeInterval(interval)

        case .daily:
            switch dailyTiming {
            case .atTime:
                var comps = calendar.dateComponents([.year, .month, .day], from: referenceDate)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                guard let todayCandidate = calendar.date(from: comps) else { return nil }
                if todayCandidate > referenceDate {
                    return todayCandidate
                }
                return calendar.date(byAdding: .day, value: 1, to: todayCandidate)

            case .anytime:
                let startOfToday = calendar.startOfDay(for: referenceDate)
                if lastRun.map({ $0 < startOfToday }) ?? true {
                    return referenceDate
                }
                return calendar.date(byAdding: .day, value: 1, to: startOfToday)

            case .window:
                if let window = syncWindow(containing: referenceDate, calendar: calendar),
                   lastRun.map({ $0 < window.start }) ?? true {
                    return referenceDate
                }
                guard let todayStart = windowStart(onDayOf: referenceDate, calendar: calendar) else { return nil }
                if todayStart > referenceDate {
                    return todayStart
                }
                return calendar.date(byAdding: .day, value: 1, to: todayStart)
            }

        case .weekly:
            let validDays = Set(weekdays.filter { (1...7).contains($0) })
            guard !validDays.isEmpty else { return nil }
            var comps = calendar.dateComponents([.year, .month, .day], from: referenceDate)
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            guard let todayCandidate = calendar.date(from: comps) else { return nil }

            for offset in 0...7 {
                guard let candidate = calendar.date(byAdding: .day, value: offset, to: todayCandidate) else {
                    continue
                }
                let weekday = calendar.component(.weekday, from: candidate)
                if validDays.contains(weekday) && candidate > referenceDate {
                    return candidate
                }
            }
            return nil
        }
    }

    /// Returns true if a scheduled sync should run now, given the last completed/triggered scheduled run time.
    public func isDue(
        at now: Date = Date(),
        lastRun: Date?,
        calendar: Calendar = .current
    ) -> Bool {
        guard enabled else { return false }

        switch frequency {
        case .hourly:
            guard let lastRun else { return true }
            let interval = TimeInterval(max(1, intervalHours) * 3600)
            return now.timeIntervalSince(lastRun) >= interval

        case .daily:
            switch dailyTiming {
            case .anytime, .window:
                guard let window = syncWindow(containing: now, calendar: calendar) else { return false }
                guard let lastRun else { return true }
                return lastRun < window.start

            case .atTime:
                var comps = calendar.dateComponents([.year, .month, .day], from: now)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                guard let todaySlot = calendar.date(from: comps) else { return false }

                guard let lastRun else {
                    return now >= todaySlot
                }
                for offset in 0...7 {
                    guard let candidate = calendar.date(byAdding: .day, value: -offset, to: todaySlot) else {
                        continue
                    }
                    guard candidate <= now else { continue }
                    return lastRun < candidate
                }
                return false
            }

        case .weekly:
            let validDays = Set(weekdays.filter { (1...7).contains($0) })
            guard !validDays.isEmpty else { return false }

            var comps = calendar.dateComponents([.year, .month, .day], from: now)
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            guard let todaySlot = calendar.date(from: comps) else { return false }

            guard let lastRun else {
                let todayWeekday = calendar.component(.weekday, from: now)
                return validDays.contains(todayWeekday) && now >= todaySlot
            }

            for offset in 0...7 {
                guard let candidate = calendar.date(byAdding: .day, value: -offset, to: todaySlot) else {
                    continue
                }
                guard candidate <= now else { continue }
                let weekday = calendar.component(.weekday, from: candidate)
                if validDays.contains(weekday) {
                    return lastRun < candidate
                }
            }
            return false
        }
    }
}

public struct PeopleFilter: Codable, Sendable, Equatable {
    public var include: [String]
    public var exclude: [String]

    public init(include: [String] = [], exclude: [String] = []) {
        self.include = include
        self.exclude = exclude
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.include = try container.decodeIfPresent([String].self, forKey: .include) ?? []
        self.exclude = try container.decodeIfPresent([String].self, forKey: .exclude) ?? []
    }
}

public enum FrameOrientation: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case portrait
    case landscape

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (from Meural)"
        case .portrait: return "Portrait (1080×1920)"
        case .landscape: return "Landscape (1920×1080)"
        }
    }
}

public enum CanvasOrientation: String, Codable, Sendable, Equatable {
    case portrait
    case landscape

    public var canvasWidth: Int {
        self == .portrait ? 1080 : 1920
    }

    public var canvasHeight: Int {
        self == .portrait ? 1920 : 1080
    }

    /// Orientation string expected by the Meural API (`vertical` or `horizontal`).
    public var meuralAPIOrientation: String {
        self == .portrait ? "vertical" : "horizontal"
    }

    public var displayName: String {
        self == .portrait ? "Portrait" : "Landscape"
    }
}

public enum CaptionDateFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case medium
    case long
    case iso
    case numeric
    case monthYear

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .medium: return "Nov 27, 2026"
        case .long: return "November 27, 2026"
        case .iso: return "2026-11-27 (ISO)"
        case .numeric: return "11/27/2026"
        case .monthYear: return "Nov 2026"
        }
    }

    public func format(_ date: Date, locale: Locale = Locale(identifier: "en_US_POSIX")) -> String {
        let f = DateFormatter()
        f.locale = locale
        switch self {
        case .medium: f.dateFormat = "MMM d, yyyy"
        case .long: f.dateFormat = "MMMM d, yyyy"
        case .iso: f.dateFormat = "yyyy-MM-dd"
        case .numeric: f.dateFormat = "M/d/yyyy"
        case .monthYear: f.dateFormat = "MMM yyyy"
        }
        return f.string(from: date)
    }
}

public enum GallerySyncMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case createAndDelete = "create_and_delete"
    case updateExisting = "update_existing"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .createAndDelete: return "Create & Delete Gallery"
        case .updateExisting: return "Update Existing Gallery"
        }
    }
}

public enum PhotoSelectionMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case people
    case album

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .people: return "People"
        case .album: return "Album"
        }
    }
}

public struct InstanceValidationIssue: Sendable, Equatable, Identifiable {
    public let id: String
    /// Short summary suitable for compact badges or menu bar rows (e.g. "Pick orientation").
    public let shortLabel: String
    /// Full explanation suitable for Settings validation banners.
    public let detail: String

    public init(id: String, shortLabel: String, detail: String) {
        self.id = id
        self.shortLabel = shortLabel
        self.detail = detail
    }
}

public struct InstanceConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID

    public var name: String
    public var enabled: Bool
    public var sendToDevices: Bool
    /// Optional Meural device ID to target for orientation auto-detection, frame pushes, and Albums filtering.
    /// `nil` targets all Meural frames on the account.
    public var deviceId: Int?
    public var frameOrientation: FrameOrientation
    public var gallerySyncMode: GallerySyncMode
    /// Target Meural gallery ID used when `gallerySyncMode == .updateExisting`.
    public var targetGalleryId: Int?
    public var photoSelectionMode: PhotoSelectionMode
    /// Apple Photos album `localIdentifier` used when `photoSelectionMode == .album`.
    public var sourceAlbumIdentifier: String?
    /// Human-readable Apple Photos album name fallback used when `photoSelectionMode == .album`.
    public var sourceAlbumName: String?
    public var excludedPhotoIdentifiers: [String]
    public var photoCount: Int
    public var photoScoreCurationMin: Double?
    /// Keep only the best of several similar photos taken moments apart.
    public var bestShotPerMoment: Bool
    public var onThisDayPercent: Int?
    public var onThisDayCount: Int?
    public var onThisDayWindowDays: Int
    public var people: PeopleFilter
    public var destinationAlbumName: String
    public var randomizeGalleryName: Bool
    public var captionDateFormat: CaptionDateFormat
    public var captionLocationAliases: [String: String]
    public var captionPersonAliases: [String: String]
    public var maxConsecutiveUploadFailures: Int
    public var uploadIntervalSeconds: Double
    /// Independent per-instance sync schedule.
    public var schedule: ScheduleConfig?

    /// Stable key for Keychain & sync state storage.
    public var storageKey: String { id.uuidString }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case enabled
        case sendToDevices = "send_to_devices"
        case deviceId = "device_id"
        case frameOrientation = "frame_orientation"
        case gallerySyncMode = "gallery_sync_mode"
        case targetGalleryId = "target_gallery_id"
        case photoSelectionMode = "photo_selection_mode"
        case sourceAlbumIdentifier = "source_album_identifier"
        case sourceAlbumName = "source_album_name"
        case excludedPhotoIdentifiers = "excluded_photo_identifiers"
        case photoCount = "photo_count"
        case photoScoreCurationMin = "photo_score_curation_min"
        case bestShotPerMoment = "best_shot_per_moment"
        case onThisDayPercent = "on_this_day_percent"
        case onThisDayCount = "on_this_day_count"
        case onThisDayWindowDays = "on_this_day_window_days"
        case people
        case destinationAlbumName = "destination_album_name"
        case randomizeGalleryName = "randomize_gallery_name"
        case captionDateFormat = "caption_date_format"
        case captionLocationAliases = "caption_location_aliases"
        case captionPersonAliases = "caption_person_aliases"
        case maxConsecutiveUploadFailures = "max_consecutive_upload_failures"
        case uploadIntervalSeconds = "upload_interval_seconds"
        case schedule
    }

    public init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        sendToDevices: Bool = true,
        deviceId: Int? = nil,
        frameOrientation: FrameOrientation = .auto,
        gallerySyncMode: GallerySyncMode = .createAndDelete,
        targetGalleryId: Int? = nil,
        photoSelectionMode: PhotoSelectionMode = .people,
        sourceAlbumIdentifier: String? = nil,
        sourceAlbumName: String? = nil,
        excludedPhotoIdentifiers: [String] = [],
        photoCount: Int = 100,
        photoScoreCurationMin: Double? = 0.5,
        bestShotPerMoment: Bool = true,
        onThisDayPercent: Int? = 20,
        onThisDayCount: Int? = nil,
        onThisDayWindowDays: Int = 3,
        people: PeopleFilter = PeopleFilter(),
        destinationAlbumName: String = "Family Photos - :date:",
        randomizeGalleryName: Bool = true,
        captionDateFormat: CaptionDateFormat = .medium,
        captionLocationAliases: [String: String] = [:],
        captionPersonAliases: [String: String] = [:],
        maxConsecutiveUploadFailures: Int = 3,
        uploadIntervalSeconds: Double = 10,
        schedule: ScheduleConfig? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.sendToDevices = sendToDevices
        self.deviceId = deviceId
        self.frameOrientation = frameOrientation
        self.gallerySyncMode = gallerySyncMode
        self.targetGalleryId = targetGalleryId
        self.photoSelectionMode = photoSelectionMode
        self.sourceAlbumIdentifier = sourceAlbumIdentifier
        self.sourceAlbumName = sourceAlbumName
        self.excludedPhotoIdentifiers = excludedPhotoIdentifiers
        self.photoCount = max(1, min(1000, photoCount))
        self.photoScoreCurationMin = photoScoreCurationMin.map { max(0.0, min(1.0, $0)) }
        self.bestShotPerMoment = bestShotPerMoment
        self.onThisDayPercent = onThisDayPercent.map { max(0, min(100, $0)) }
        self.onThisDayCount = onThisDayCount.map { max(0, $0) }
        self.onThisDayWindowDays = max(0, min(30, onThisDayWindowDays))
        self.people = people
        self.destinationAlbumName = destinationAlbumName
        self.randomizeGalleryName = randomizeGalleryName
        self.captionDateFormat = captionDateFormat
        self.captionLocationAliases = captionLocationAliases
        self.captionPersonAliases = captionPersonAliases
        self.maxConsecutiveUploadFailures = max(1, min(50, maxConsecutiveUploadFailures))
        self.uploadIntervalSeconds = max(0, min(300, uploadIntervalSeconds))
        self.schedule = schedule
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try container.decode(String.self, forKey: .name)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.sendToDevices = try container.decodeIfPresent(Bool.self, forKey: .sendToDevices) ?? false
        self.deviceId = try container.decodeIfPresent(Int.self, forKey: .deviceId)
        self.frameOrientation = try container.decodeIfPresent(FrameOrientation.self, forKey: .frameOrientation) ?? .auto
        self.gallerySyncMode = try container.decodeIfPresent(GallerySyncMode.self, forKey: .gallerySyncMode) ?? .createAndDelete
        self.targetGalleryId = try container.decodeIfPresent(Int.self, forKey: .targetGalleryId)
        self.photoSelectionMode = try container.decodeIfPresent(PhotoSelectionMode.self, forKey: .photoSelectionMode) ?? .people
        self.sourceAlbumIdentifier = try container.decodeIfPresent(String.self, forKey: .sourceAlbumIdentifier)
        self.sourceAlbumName = try container.decodeIfPresent(String.self, forKey: .sourceAlbumName)
        self.excludedPhotoIdentifiers = try container.decodeIfPresent([String].self, forKey: .excludedPhotoIdentifiers) ?? []
        let rawPhotoCount = try container.decodeIfPresent(Int.self, forKey: .photoCount) ?? 100
        self.photoCount = max(1, min(1000, rawPhotoCount))
        self.photoScoreCurationMin = (try container.decodeIfPresent(Double.self, forKey: .photoScoreCurationMin))
            .map { max(0.0, min(1.0, $0)) }
        self.bestShotPerMoment = try container.decodeIfPresent(Bool.self, forKey: .bestShotPerMoment) ?? true
        self.onThisDayPercent = (try container.decodeIfPresent(Int.self, forKey: .onThisDayPercent))
            .map { max(0, min(100, $0)) }
        self.onThisDayCount = (try container.decodeIfPresent(Int.self, forKey: .onThisDayCount))
            .map { max(0, $0) }
        let rawWindow = try container.decodeIfPresent(Int.self, forKey: .onThisDayWindowDays) ?? 3
        self.onThisDayWindowDays = max(0, min(30, rawWindow))
        self.people = try container.decodeIfPresent(PeopleFilter.self, forKey: .people) ?? PeopleFilter()
        self.destinationAlbumName = try container.decodeIfPresent(String.self, forKey: .destinationAlbumName) ?? "Family Photos - :date:"
        self.randomizeGalleryName = try container.decodeIfPresent(Bool.self, forKey: .randomizeGalleryName) ?? false
        self.captionDateFormat = try container.decodeIfPresent(CaptionDateFormat.self, forKey: .captionDateFormat) ?? .medium
        self.captionLocationAliases = try container.decodeIfPresent([String: String].self, forKey: .captionLocationAliases) ?? [:]
        self.captionPersonAliases = try container.decodeIfPresent([String: String].self, forKey: .captionPersonAliases) ?? [:]
        let rawMaxFailures = try container.decodeIfPresent(Int.self, forKey: .maxConsecutiveUploadFailures) ?? 3
        self.maxConsecutiveUploadFailures = max(1, min(50, rawMaxFailures))
        let rawInterval = try container.decodeIfPresent(Double.self, forKey: .uploadIntervalSeconds) ?? 10
        self.uploadIntervalSeconds = rawInterval.isFinite ? max(0, min(300, rawInterval)) : 10
        self.schedule = try container.decodeIfPresent(ScheduleConfig.self, forKey: .schedule)
    }

    /// Returns all blocking configuration issues that must be resolved before this instance can sync.
    public func validationIssues(hasCredentials: Bool) -> [InstanceValidationIssue] {
        var issues: [InstanceValidationIssue] = []

        if !hasCredentials {
            issues.append(
                InstanceValidationIssue(
                    id: "credentials",
                    shortLabel: "Add Meural login",
                    detail: "Meural email and password must be saved in Keychain."
                )
            )
        }

        let hasLinkedDevice = sendToDevices && deviceId != nil

        if !hasLinkedDevice && frameOrientation == .auto {
            issues.append(
                InstanceValidationIssue(
                    id: "orientation",
                    shortLabel: "Pick orientation",
                    detail: "Choose Portrait or Landscape when no Meural frame is selected."
                )
            )
        }

        switch gallerySyncMode {
        case .createAndDelete:
            if MeuralClient.galleryTemplateRegex(for: destinationAlbumName) == nil {
                issues.append(
                    InstanceValidationIssue(
                        id: "gallery_template",
                        shortLabel: "Fix gallery template",
                        detail: "Gallery Name Template needs at least 3 static characters so old galleries can be identified safely."
                    )
                )
            }
        case .updateExisting:
            if targetGalleryId == nil {
                issues.append(
                    InstanceValidationIssue(
                        id: "target_gallery",
                        shortLabel: "Pick a gallery",
                        detail: "Select a Target Meural Gallery to update."
                    )
                )
            }
        }

        if photoSelectionMode == .album && !hasSourceAlbum {
            issues.append(
                InstanceValidationIssue(
                    id: "source_album",
                    shortLabel: "Pick a Photos album",
                    detail: "Select an Apple Photos album to sync from."
                )
            )
        }

        return issues
    }

    /// The candidate pool shared by sync and the exclusion picker, before exclusions or sampling.
    public func photoQueryOptions() throws -> PhotosQueryOptions {
        switch photoSelectionMode {
        case .people:
            return PhotosQueryOptions(
                includePeople: people.include, excludePeople: people.exclude,
                curationScoreMin: photoScoreCurationMin
            )
        case .album:
            guard hasSourceAlbum else { throw SyncError.missingSourceAlbum(name) }
            return PhotosQueryOptions(
                albumIdentifier: sourceAlbumIdentifier, albumName: sourceAlbumName,
                curationScoreMin: photoScoreCurationMin
            )
        }
    }

    private var hasSourceAlbum: Bool {
        [sourceAlbumIdentifier, sourceAlbumName].contains {
            !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }

    /// Computes how many slots to reserve for "On This Day" photos.
    public var resolvedOnThisDayCount: Int {
        if let count = onThisDayCount {
            return max(0, count)
        }
        if let percent = onThisDayPercent {
            return max(0, Int(Double(photoCount * percent) / 100.0))
        }
        return 0
    }
}

/// Metadata for a single photo from the macOS Photos library.
public struct PhotoMetadata: Sendable, Equatable, Identifiable {
    public var id: String { uuid }

    /// Legacy upload names contain only the UUID portion of a PhotoKit identifier.
    public static func sourceUUID(_ identifier: String) -> String {
        String(identifier.prefix { $0 != "/" }).uppercased()
    }

    public let uuid: String
    public let localIdentifier: String
    public let date: Date
    public let width: Int
    public let height: Int
    public let curationScore: Double
    public let isFavorite: Bool
    public let persons: [String]
    public let placeName: String?
    public let areasOfInterest: [String]
    public let latitude: Double?
    public let longitude: Double?
    public let directory: String?
    public let filename: String?

    public init(
        uuid: String,
        localIdentifier: String? = nil,
        date: Date,
        width: Int,
        height: Int,
        curationScore: Double = 0.0,
        isFavorite: Bool = false,
        persons: [String] = [],
        placeName: String? = nil,
        areasOfInterest: [String] = [],
        latitude: Double? = nil,
        longitude: Double? = nil,
        directory: String? = nil,
        filename: String? = nil
    ) {
        self.uuid = uuid
        self.localIdentifier = localIdentifier ?? "\(uuid)/L0/001"
        self.date = date
        self.width = width
        self.height = height
        self.curationScore = curationScore
        self.isFavorite = isFavorite
        self.persons = persons
        self.placeName = placeName
        self.areasOfInterest = areasOfInterest
        self.latitude = latitude
        self.longitude = longitude
        self.directory = directory
        self.filename = filename
    }

    public func withLocation(placeName: String?, areasOfInterest: [String]) -> PhotoMetadata {
        PhotoMetadata(
            uuid: uuid,
            localIdentifier: localIdentifier,
            date: date,
            width: width,
            height: height,
            curationScore: curationScore,
            isFavorite: isFavorite,
            persons: persons,
            placeName: placeName,
            areasOfInterest: areasOfInterest,
            latitude: latitude,
            longitude: longitude,
            directory: directory,
            filename: filename
        )
    }

    public var isPortrait: Bool {
        height > width
    }
}
