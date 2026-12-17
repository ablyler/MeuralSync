import AppKit
import Foundation
import MeuralSyncCore
import Observation
import Photos
import ServiceManagement
import SwiftUI

@MainActor
@Observable
final class AppState {
    private enum LogPersistenceOp: Sendable {
        case append(LogEntry)
        case clear
    }

    var config: AppConfig
    var syncingInstanceIDs: Set<UUID> = []
    var instanceProgress: [UUID: SyncProgress] = [:]
    var isMutatingGalleries = false
    var lastSyncDate: Date?
    var lastError: String?
    var logs: [LogEntry] = []

    var photoAuthStatus: PHAuthorizationStatus = .notDetermined
    var isVerifyingPhotoAccess = false
    var hasFullDiskAccess = false
    var launchAtLoginEnabled = false
    var availablePeople: [String] = []
    var availableAlbums: [PhotoAlbumInfo] = []
    var selectedSettingsInstanceID: UUID?
    private(set) var credentialsVersion = 0
    private(set) var pendingPushVersion = 0
    private(set) var syncStateVersion = 0
    var retryingPushInstanceIDs: Set<String> = []
    let updater = UpdaterController()

    private let engine = SyncEngine()
    private let photoLibrary = PhotoKitLibrary()
    private let credentialStore = KeychainCredentialStore()
    private let syncStateStore = FileSyncStateStore()
    private let logStore: any LogPersisting = FileLogStore()
    private var logWriteContinuation: AsyncStream<LogPersistenceOp>.Continuation?
    private var syncTasks: [UUID: Task<Void, Never>] = [:]
    private var wakeDelayTask: Task<Void, Never>?
    private var scheduleTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var instanceLastScheduledFailureDate: [UUID: Date] = [:]
    private var instanceConsecutiveScheduledFailures: [UUID: Int] = [:]

    private static let lastScheduledRunKey = "MeuralSync.lastScheduledRunDate"
    private static let lastSyncDateKey = "MeuralSync.lastSyncDate"
    private static let hadPhotoAccessKey = "MeuralSync.hadPhotoAccess"
    private var hasAttemptedSilentPhotoReverify = false

    var isSyncing: Bool {
        !syncingInstanceIDs.isEmpty
    }

    func isSyncing(_ instance: InstanceConfig) -> Bool {
        syncingInstanceIDs.contains(instance.id)
    }

    func progress(for instance: InstanceConfig) -> SyncProgress? {
        instanceProgress[instance.id]
    }

    func syncRecord(for instance: InstanceConfig) -> InstanceSyncRecord {
        _ = syncStateVersion
        return syncStateStore.syncRecord(for: instance.storageKey)
    }

    func validationIssues(for instance: InstanceConfig) -> [InstanceValidationIssue] {
        _ = credentialsVersion
        return instance.validationIssues(hasCredentials: hasCredentials(for: instance))
    }

    func canSync(_ instance: InstanceConfig) -> Bool {
        instance.enabled
            && isPhotoAccessGranted
            && validationIssues(for: instance).isEmpty
            && !isSyncing(instance)
            && !isMutatingGalleries
            && !retryingPushInstanceIDs.contains(instance.storageKey)
    }

    var readyInstances: [InstanceConfig] {
        config.instances.filter { canSync($0) }
    }

    var hasAttentionNeeded: Bool {
        _ = credentialsVersion
        _ = pendingPushVersion
        _ = syncStateVersion
        if lastError != nil { return true }
        if !isPhotoAccessGranted && !isVerifyingPhotoAccess { return true }
        if needsFullDiskAccessForPeople { return true }
        if !pendingDevicePushes.isEmpty { return true }
        for instance in config.instances where instance.enabled {
            if !validationIssues(for: instance).isEmpty { return true }
            if syncStateStore.syncRecord(for: instance.storageKey).lastError != nil { return true }
        }
        return false
    }

    var isPhotoAccessGranted: Bool {
        photoAuthStatus == .authorized || photoAuthStatus == .limited
    }

    var needsFullDiskAccessForPeople: Bool {
        guard !hasFullDiskAccess else { return false }
        return config.instances
            .filter(\.enabled)
            .contains { $0.photoSelectionMode == .people && (!$0.people.include.isEmpty || !$0.people.exclude.isEmpty) }
    }

    struct PendingPushItem: Identifiable {
        let instance: InstanceConfig
        let push: PendingDevicePush
        var id: String { instance.storageKey }
    }

    var isRetryingDevicePush: Bool {
        !retryingPushInstanceIDs.isEmpty
    }

    var pendingDevicePushes: [PendingPushItem] {
        _ = pendingPushVersion
        return config.instances.compactMap { instance in
            guard let push = syncStateStore.pendingDevicePush(for: instance.storageKey) else {
                return nil
            }
            return PendingPushItem(instance: instance, push: push)
        }
    }

    var missingCredentialsInstanceNames: [String] {
        _ = credentialsVersion
        return config.instances
            .filter(\.enabled)
            .filter { !hasCredentials(for: $0) }
            .map(\.name)
    }

    func nextScheduledSyncDate(for instance: InstanceConfig) -> Date? {
        _ = syncStateVersion
        guard instance.enabled, let schedule = instance.schedule, schedule.enabled else { return nil }
        let now = Date()
        let lastRun = scheduleLastRun(for: instance, schedule: schedule)
        guard let next = schedule.nextRunDate(after: now, lastRun: lastRun) else { return nil }

        // Reflect the pending retry backoff (5m -> 15m -> hourly) instead of showing "now".
        if schedule.frequency == .daily,
           let lastFailure = instanceLastScheduledFailureDate[instance.id],
           let failures = instanceConsecutiveScheduledFailures[instance.id],
           failures > 0
        {
            let retryDelay = Self.dailyRetryDelay(attempt: failures)
            let retryAt = lastFailure.addingTimeInterval(retryDelay)
            if next < retryAt {
                return schedule.isDue(at: retryAt, lastRun: lastRun)
                    ? retryAt
                    : schedule.nextRunDate(after: retryAt, lastRun: lastRun)
            }
        }
        return next
    }

    var nextScheduledSyncDate: Date? {
        config.instances.compactMap { nextScheduledSyncDate(for: $0) }.min()
    }

    var nextScheduledSyncSummary: (instanceName: String, date: Date)? {
        config.instances
            .compactMap { inst -> (String, Date)? in
                guard let date = nextScheduledSyncDate(for: inst) else { return nil }
                return (inst.name, date)
            }
            .min(by: { $0.1 < $1.1 })
    }

    /// Daily schedules count any successful sync (manual or scheduled) toward the day's window;
    /// other frequencies track the last scheduled run slot.
    private func scheduleLastRun(for instance: InstanceConfig, schedule: ScheduleConfig) -> Date? {
        let record = syncStateStore.syncRecord(for: instance.storageKey)
        return schedule.frequency == .daily ? record.lastSyncDate : record.lastScheduledRunDate
    }

    static var configFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("MeuralSync", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    init() {
        var (loadedConfig, loadWarning, needsSave) = Self.loadConfig()
        let legacyLastSync = UserDefaults.standard.object(forKey: Self.lastSyncDateKey) as? Date
        let legacyLastScheduled = UserDefaults.standard.object(forKey: Self.lastScheduledRunKey) as? Date

        // One-time migration: copy any legacy global schedule onto each instance and clear the global field.
        if let legacySchedule = loadedConfig.schedule {
            for idx in loadedConfig.instances.indices where loadedConfig.instances[idx].schedule == nil {
                loadedConfig.instances[idx].schedule = legacySchedule
            }
            loadedConfig.schedule = nil
            needsSave = true
        }

        self.config = loadedConfig
        self.lastSyncDate = legacyLastSync

        // Seed per-instance sync records from legacy global timestamps if not yet recorded.
        if legacyLastSync != nil || legacyLastScheduled != nil {
            for instance in loadedConfig.instances {
                var record = syncStateStore.syncRecord(for: instance.storageKey)
                if record.lastSyncDate == nil && record.lastScheduledRunDate == nil {
                    record.lastSyncDate = legacyLastSync
                    record.lastScheduledRunDate = legacyLastScheduled
                    syncStateStore.setSyncRecord(record, for: instance.storageKey)
                }
            }
        }

        if let loadWarning {
            self.lastError = loadWarning
        }
        if needsSave {
            saveConfig()
        }
        refreshPermissions()
        refreshLaunchAtLogin()
        startSchedulerTimer()
        startLogPersistence()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleCheckAfterWake()
            }
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
            }
        }
    }

    // MARK: - Config Persistence

    private static func loadConfig() -> (AppConfig, String?, Bool) {
        let url = configFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (
                AppConfig(
                    instances: [InstanceConfig(name: "Family Meural")],
                    schedule: ScheduleConfig(enabled: false, hour: 12, minute: 0)
                ),
                nil,
                true
            )
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
            // Detect legacy configs where any instance lacked a persisted UUID "id" field.
            var missingInstanceID = false
            if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rawInstances = raw["instances"] as? [[String: Any]]
            {
                missingInstanceID = rawInstances.contains { $0["id"] == nil }
            }
            return (decoded, nil, missingInstanceID)
        } catch {
            // Back up the unreadable config so subsequent edits do not destroy it.
            let backupURL = url.deletingLastPathComponent()
                .appendingPathComponent("config.backup-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: url, to: backupURL)
            let warning = "Config file could not be decoded (backed up to \(backupURL.lastPathComponent)): \(error.localizedDescription)"
            return (
                AppConfig(
                    instances: [InstanceConfig(name: "Family Meural")],
                    schedule: ScheduleConfig(enabled: false, hour: 12, minute: 0)
                ),
                warning,
                false
            )
        }
    }

    @discardableResult
    func saveConfig() -> Bool {
        let url = Self.configFileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            appendLog("Failed to save config: \(error.localizedDescription)")
            return false
        }
    }

    func importConfigJSON(from url: URL) {
        do {
            let data = try Data(contentsOf: url)
            let imported = try JSONDecoder().decode(AppConfig.self, from: data)
            var merged = imported
            if let importedSchedule = merged.schedule {
                for idx in merged.instances.indices where merged.instances[idx].schedule == nil {
                    merged.instances[idx].schedule = importedSchedule
                }
                merged.schedule = nil
            }
            config = merged
            saveConfig()
            appendLog("Imported \(merged.instances.count) instance(s) from \(url.lastPathComponent)")
        } catch {
            lastError = "Import failed: \(error.localizedDescription)"
            appendLog("Import failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Permissions & Login Item

    func refreshPermissions() {
        let status = PhotoKitLibrary.authorizationStatus()
        photoAuthStatus = status
        if isPhotoAccessGranted {
            UserDefaults.standard.set(true, forKey: Self.hadPhotoAccessKey)
            isVerifyingPhotoAccess = false
        } else if status == .notDetermined,
                  !hasAttemptedSilentPhotoReverify,
                  UserDefaults.standard.bool(forKey: Self.hadPhotoAccessKey) || lastSyncDate != nil
        {
            // After an app update, PhotoKit can transiently report `.notDetermined` until
            // `requestAuthorization` re-checks TCC (which resolves silently when already granted).
            hasAttemptedSilentPhotoReverify = true
            isVerifyingPhotoAccess = true
            Task { @MainActor [weak self] in
                let resolved = await PhotoKitLibrary.requestAuthorization()
                guard let self else { return }
                self.photoAuthStatus = resolved
                self.isVerifyingPhotoAccess = false
                if self.isPhotoAccessGranted {
                    UserDefaults.standard.set(true, forKey: Self.hadPhotoAccessKey)
                    self.refreshPermissions()
                }
            }
            return
        }

        let library = photoLibrary
        let photoOK = isPhotoAccessGranted
        Task.detached(priority: .utility) {
            let fda = PhotosDatabase.hasFullDiskAccess()
            let names: [String]
            if photoOK {
                names = (try? await library.fetchAllPersonNames()) ?? []
            } else if fda {
                names = (try? PhotosDatabase().fetchAllPersonNames()) ?? []
            } else {
                names = []
            }
            let albums: [PhotoAlbumInfo]
            if photoOK {
                albums = (try? await library.fetchAllAlbums()) ?? []
            } else {
                albums = []
            }
            await MainActor.run {
                self.hasFullDiskAccess = fda
                self.availablePeople = names
                self.availableAlbums = albums
            }
        }
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestPhotoAccess() {
        Task {
            DockVisibilityManager.shared.showInDockAndActivate()
            let status = await PhotoKitLibrary.requestAuthorization()
            photoAuthStatus = status
            if isPhotoAccessGranted {
                refreshPermissions()
            }
        }
    }

    /// Resets any stale TCC Photos entry (e.g., from an earlier ad-hoc build) and
    /// immediately triggers the native macOS Photos permission dialog.
    func resetAndRequestPhotoAccess() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.ablyler.MeuralSync"
        Task {
            await Task.detached(priority: .userInitiated) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                proc.arguments = ["reset", "Photos", bundleID]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                try? proc.run()
                proc.waitUntilExit()
            }.value
            DockVisibilityManager.shared.showInDockAndActivate()
            let status = await PhotoKitLibrary.requestAuthorization()
            photoAuthStatus = status
            refreshPermissions()
        }
    }

    func openPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLogin()
        } catch {
            appendLog("Launch at Login error: \(error.localizedDescription)")
            refreshLaunchAtLogin()
        }
    }

    // MARK: - Credentials (Keyed by Stable UUID with Legacy Name Fallback)

    private func resolvedCredentialKey(for instance: InstanceConfig) -> String {
        if credentialStore.hasCredentials(for: instance.storageKey) {
            return instance.storageKey
        }
        if credentialStore.hasCredentials(for: instance.name) {
            return instance.name
        }
        return instance.storageKey
    }

    func hasCredentials(for instance: InstanceConfig) -> Bool {
        _ = credentialsVersion
        return credentialStore.hasCredentials(for: instance.storageKey)
            || credentialStore.hasCredentials(for: instance.name)
    }

    func loadEmail(for instance: InstanceConfig) -> String {
        let key = resolvedCredentialKey(for: instance)
        return (try? credentialStore.getCredentials(for: key).email) ?? ""
    }

    func saveCredentials(for instance: InstanceConfig, email: String, password: String) throws {
        try credentialStore.setCredentials(
            MeuralCredentials(email: email, password: password),
            for: instance.storageKey
        )
        // Ensure the instance UUID is persisted on disk before removing any legacy name-keyed entry.
        saveConfig()
        if instance.name != instance.storageKey {
            try? credentialStore.deleteCredentials(for: instance.name)
        }
        credentialsVersion += 1
    }

    func deleteCredentials(for instance: InstanceConfig) {
        try? credentialStore.deleteCredentials(for: instance.storageKey)
        try? credentialStore.deleteCredentials(for: instance.name)
        syncStateStore.clearInstanceState(for: instance.storageKey)
        credentialsVersion += 1
        pendingPushVersion += 1
    }

    func fetchDevices(for instance: InstanceConfig) async throws -> [MeuralDevice] {
        let client = makeMeuralClient(for: instance)
        return try await client.getDevices()
    }

    func fetchGalleries(for instance: InstanceConfig) async throws -> [MeuralGallery] {
        let client = makeMeuralClient(for: instance)
        return try await client.getGalleries()
    }

    func testConnection(for instance: InstanceConfig) async -> Result<Int, Error> {
        do {
            let client = makeMeuralClient(for: instance)
            try await client.reauthenticate()
            let devices = try await client.getDevices()
            return .success(devices.count)
        } catch {
            return .failure(error)
        }
    }

    func makeMeuralClient(for instance: InstanceConfig) -> MeuralClient {
        let key = resolvedCredentialKey(for: instance)
        return MeuralClient(instanceName: key, credentialStore: credentialStore)
    }

    func trackedGalleryIDs(for instance: InstanceConfig) -> Set<Int> {
        syncStateStore.trackedGalleryIDs(for: instance.storageKey)
    }

    func photoSources(for item: MeuralItem, instance: InstanceConfig) -> [String] {
        _ = syncStateVersion
        let saved = syncStateStore.sourceIdentifiers(for: item.id, instanceKey: instance.storageKey)
        return saved.isEmpty ? item.legacyPhotoIdentifiers : saved
    }

    func setPhotoExcluded(_ excluded: Bool, identifier: String, instanceID: UUID) -> Bool {
        guard let index = config.instances.firstIndex(where: { $0.id == instanceID }) else { return false }
        let uuid = PhotoMetadata.sourceUUID(identifier)
        let previous = config.instances[index].excludedPhotoIdentifiers
        if excluded {
            guard !previous.contains(where: { PhotoMetadata.sourceUUID($0) == uuid }) else { return true }
            config.instances[index].excludedPhotoIdentifiers.append(identifier)
        } else {
            config.instances[index].excludedPhotoIdentifiers.removeAll { PhotoMetadata.sourceUUID($0) == uuid }
        }
        guard saveConfig() else {
            config.instances[index].excludedPhotoIdentifiers = previous
            return false
        }
        return true
    }

    func removeExcludedItem(
        galleryID: Int, itemID: Int, sources: [String], instance: InstanceConfig,
        detectedOrientation: CanvasOrientation?, client: MeuralClient
    ) async throws -> Bool {
        try await SyncEngine.removeExcludedItem(
            galleryID: galleryID, itemID: itemID, sources: sources, instance: instance,
            detectedOrientation: detectedOrientation, client: client, stateStore: syncStateStore
        ) { [photoLibrary] identifier in
            try await photoLibrary.galleryPhoto(identifier: identifier)
        }
    }

    func recordManualGalleryDeletion(_ galleryID: Int, deletedItemIDs: Set<Int>, for instance: InstanceConfig) {
        syncStateStore.removeGalleryID(galleryID, for: instance.storageKey)
        syncStateStore.removeItemIDs(deletedItemIDs, for: instance.storageKey)
        if syncStateStore.pendingDevicePush(for: instance.storageKey)?.galleryID == galleryID {
            syncStateStore.setPendingDevicePush(nil, for: instance.storageKey)
            pendingPushVersion += 1
        }
    }

    func recordManualItemDeletion(_ itemID: Int, for instance: InstanceConfig) {
        syncStateStore.removeItemIDs([itemID], for: instance.storageKey)
    }

    func recordManualItemsDeletion(_ itemIDs: Set<Int>, for instance: InstanceConfig) {
        syncStateStore.removeItemIDs(itemIDs, for: instance.storageKey)
    }

    func recordFailedDevicePush(galleryID: Int, galleryName: String, errorMessage: String, for instance: InstanceConfig) {
        syncStateStore.setPendingDevicePush(
            PendingDevicePush(galleryID: galleryID, galleryName: galleryName, errorMessage: errorMessage),
            for: instance.storageKey
        )
        pendingPushVersion += 1
    }

    func clearPendingDevicePush(for instance: InstanceConfig) {
        syncStateStore.setPendingDevicePush(nil, for: instance.storageKey)
        pendingPushVersion += 1
    }

    func retryDevicePush(for instance: InstanceConfig) {
        let key = instance.storageKey
        guard !isSyncing(instance), !isMutatingGalleries, !retryingPushInstanceIDs.contains(key) else { return }
        guard let pending = syncStateStore.pendingDevicePush(for: key) else { return }

        retryingPushInstanceIDs.insert(key)
        appendLog("Retrying send of '\(pending.galleryName)' (id: \(pending.galleryID)) to \(instance.name) frame(s)...")

        Task {
            defer {
                self.retryingPushInstanceIDs.remove(key)
            }
            do {
                let client = self.makeMeuralClient(for: instance)
                let count = try await client.pushGalleryToDevices(
                    galleryID: pending.galleryID,
                    targetDeviceID: instance.deviceId,
                    destinationAlbumName: instance.destinationAlbumName,
                    trackedGalleryIDs: self.trackedGalleryIDs(for: instance)
                )
                guard count > 0 else {
                    throw MeuralAPIError.httpError(
                        statusCode: 0,
                        method: "PUSH",
                        url: "devices",
                        body: "No Meural frames found on account"
                    )
                }
                if self.syncStateStore.pendingDevicePush(for: key)?.galleryID == pending.galleryID {
                    self.syncStateStore.setPendingDevicePush(nil, for: key)
                    self.pendingPushVersion += 1
                }
                let label = count == 1 ? "1 Meural frame" : "\(count) Meural frames"
                self.appendLog("Successfully sent '\(pending.galleryName)' to \(label) for \(instance.name).")
            } catch {
                if self.syncStateStore.pendingDevicePush(for: key)?.galleryID == pending.galleryID {
                    self.syncStateStore.setPendingDevicePush(
                        PendingDevicePush(
                            galleryID: pending.galleryID,
                            galleryName: pending.galleryName,
                            errorMessage: error.localizedDescription
                        ),
                        for: key
                    )
                    self.pendingPushVersion += 1
                }
                self.appendLog("Retry send to frame failed for \(instance.name): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Sync & Scheduling

    func startSyncAllReady(isScheduled: Bool = false) {
        guard isPhotoAccessGranted, !isMutatingGalleries else { return }
        for instance in readyInstances {
            startSync(instance: instance, isScheduled: isScheduled)
        }
    }

    func startSync(instance: InstanceConfig, isScheduled: Bool = false) {
        let instanceID = instance.id
        let stateKey = instance.storageKey
        guard !syncingInstanceIDs.contains(instanceID),
              !isMutatingGalleries,
              !retryingPushInstanceIDs.contains(stateKey),
              isPhotoAccessGranted,
              validationIssues(for: instance).isEmpty
        else { return }

        syncingInstanceIDs.insert(instanceID)
        instanceProgress[instanceID] = SyncProgress(instanceName: instance.name, phase: "Starting sync...")
        var initialRecord = syncStateStore.syncRecord(for: stateKey)
        initialRecord.lastError = nil
        syncStateStore.setSyncRecord(initialRecord, for: stateKey)
        syncStateVersion += 1

        let snapshot = instance
        let library = photoLibrary
        let runID = UUID()

        enum SyncEvent: Sendable {
            case progress(SyncProgress)
            case log(String)
        }

        let (stream, continuation) = AsyncStream<SyncEvent>.makeStream()
        let eventConsumer = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                switch event {
                case .progress(let progress):
                    if self.syncingInstanceIDs.contains(instanceID) {
                        self.instanceProgress[instanceID] = progress
                    }
                case .log(let message):
                    self.appendLog(message, instance: snapshot.name, runID: runID)
                }
            }
        }

        syncTasks[instanceID] = Task {
            do {
                let syncedCount = try await engine.runSync(
                    instance: snapshot,
                    credentialStore: credentialStore,
                    photoLibrary: library,
                    stateStore: syncStateStore,
                    onProgress: { progress in
                        continuation.yield(.progress(progress))
                    },
                    onLog: { message in
                        continuation.yield(.log(message))
                    }
                )
                continuation.finish()
                await eventConsumer.value

                let completedAt = Date()
                self.lastSyncDate = completedAt
                UserDefaults.standard.set(completedAt, forKey: Self.lastSyncDateKey)

                var updated = self.syncStateStore.syncRecord(for: stateKey)
                updated.lastSyncDate = completedAt
                updated.lastSyncedPhotoCount = syncedCount
                updated.lastError = nil
                if isScheduled {
                    updated.lastScheduledRunDate = completedAt
                }
                self.syncStateStore.setSyncRecord(updated, for: stateKey)
                self.instanceConsecutiveScheduledFailures[instanceID] = 0
                self.instanceLastScheduledFailureDate[instanceID] = nil
                self.appendLog("[\(snapshot.name)] Synced \(syncedCount) photo(s) successfully.")
            } catch is CancellationError {
                continuation.finish()
                await eventConsumer.value
                self.handleCancellation(for: snapshot, isScheduled: isScheduled)
            } catch let error as URLError where error.code == .cancelled {
                continuation.finish()
                await eventConsumer.value
                self.handleCancellation(for: snapshot, isScheduled: isScheduled)
            } catch {
                continuation.finish()
                await eventConsumer.value
                if isScheduled {
                    self.handleScheduledFailure(error, for: snapshot)
                }
                var updated = self.syncStateStore.syncRecord(for: stateKey)
                updated.lastError = error.localizedDescription
                self.syncStateStore.setSyncRecord(updated, for: stateKey)
                self.appendLog("[\(snapshot.name)] Sync failed: \(error.localizedDescription)")
            }
            self.pendingPushVersion += 1
            self.syncStateVersion += 1
            self.syncingInstanceIDs.remove(instanceID)
            self.instanceProgress.removeValue(forKey: instanceID)
            self.syncTasks.removeValue(forKey: instanceID)
        }
    }

    func cancelSync(instanceID: UUID) {
        syncTasks[instanceID]?.cancel()
    }

    func cancelAllSyncs() {
        for task in syncTasks.values {
            task.cancel()
        }
    }

    func clearError(for instance: InstanceConfig) {
        var record = syncStateStore.syncRecord(for: instance.storageKey)
        if record.lastError != nil {
            record.lastError = nil
            syncStateStore.setSyncRecord(record, for: instance.storageKey)
            syncStateVersion += 1
        }
    }

    func appendLog(
        _ raw: String,
        level: LogLevel? = nil,
        instance: String? = nil,
        runID: UUID? = nil
    ) {
        let entry = LogClassifier.classify(
            raw,
            knownInstances: config.instances.map(\.name),
            explicitLevel: level,
            explicitInstance: instance,
            runID: runID
        )
        logs.append(entry)
        if logs.count > 2000 {
            logs.removeFirst(logs.count - 2000)
        }
        logWriteContinuation?.yield(.append(entry))
    }

    func clearLogs() {
        logs.removeAll()
        logWriteContinuation?.yield(.clear)
    }

    private func startLogPersistence() {
        let store = logStore
        let (stream, continuation) = AsyncStream<LogPersistenceOp>.makeStream()
        logWriteContinuation = continuation

        Task.detached(priority: .utility) {
            for await op in stream {
                switch op {
                case .append(let entry):
                    await store.append(entry)
                case .clear:
                    await store.clear()
                }
            }
        }

        let version = updater.appVersionString
        Task { @MainActor [weak self] in
            let persisted = await store.load(limit: 2000)
            guard let self else { return }
            if !persisted.isEmpty {
                let existingIDs = Set(self.logs.map(\.id))
                let toPrepend = persisted.filter { !existingIDs.contains($0.id) }
                self.logs.insert(contentsOf: toPrepend, at: 0)
                if self.logs.count > 2000 {
                    self.logs.removeFirst(self.logs.count - 2000)
                }
            }
            self.appendLog("MeuralSync \(version) launched", level: .info, instance: nil)
        }
    }

    /// Seeds `lastScheduledRunDate` when the user enables or edits an instance's schedule so
    /// adjusting the time picker doesn't immediately ambush them with a sync 30s later.
    func seedScheduleAfterEdit(for instance: InstanceConfig) {
        var record = syncStateStore.syncRecord(for: instance.storageKey)
        record.lastScheduledRunDate = Date()
        syncStateStore.setSyncRecord(record, for: instance.storageKey)
        instanceLastScheduledFailureDate[instance.id] = nil
        instanceConsecutiveScheduledFailures[instance.id] = 0
        syncStateVersion += 1
    }

    /// Unified Daily retry progression: 5 min -> 15 min -> hourly until synced or window closes.
    private static func dailyRetryDelay(attempt: Int) -> TimeInterval {
        switch attempt {
        case ...1: return 5 * 60
        case 2: return 15 * 60
        default: return ScheduleConfig.hourlyRetryInterval
        }
    }

    private func handleCancellation(for instance: InstanceConfig, isScheduled: Bool) {
        if isScheduled, instance.schedule?.frequency == .daily {
            // Daily schedules must still sync today, so treat a cancel as a failed attempt and retry.
            let count = (instanceConsecutiveScheduledFailures[instance.id] ?? 0) + 1
            instanceConsecutiveScheduledFailures[instance.id] = count
            instanceLastScheduledFailureDate[instance.id] = Date()
            let mins = Int(Self.dailyRetryDelay(attempt: count) / 60)
            appendLog("[\(instance.name)] Sync cancelled. Scheduled sync will retry in \(mins) min.")
            return
        }
        if isScheduled {
            // Do not immediately re-trigger the cancelled scheduled slot on the next 30s timer tick.
            var record = syncStateStore.syncRecord(for: instance.storageKey)
            record.lastScheduledRunDate = Date()
            syncStateStore.setSyncRecord(record, for: instance.storageKey)
            instanceConsecutiveScheduledFailures[instance.id] = 0
            instanceLastScheduledFailureDate[instance.id] = nil
        }
        appendLog("[\(instance.name)] Sync cancelled.")
    }

    private func handleScheduledFailure(_ error: Error, for instance: InstanceConfig) {
        let now = Date()
        let instanceID = instance.id
        if instance.schedule?.frequency == .daily {
            if Self.isNonRetryableScheduledError(error) {
                var record = syncStateStore.syncRecord(for: instance.storageKey)
                record.lastScheduledRunDate = now
                syncStateStore.setSyncRecord(record, for: instance.storageKey)
                instanceConsecutiveScheduledFailures[instanceID] = 0
                instanceLastScheduledFailureDate[instanceID] = nil
                appendLog("[\(instance.name)] Scheduled sync paused until next day due to a configuration or auth error.")
                return
            }
            // Unified Daily smart retry: 5m -> 15m -> hourly until one succeeds or the window closes.
            let count = (instanceConsecutiveScheduledFailures[instanceID] ?? 0) + 1
            instanceConsecutiveScheduledFailures[instanceID] = count
            instanceLastScheduledFailureDate[instanceID] = now
            let mins = Int(Self.dailyRetryDelay(attempt: count) / 60)
            appendLog("[\(instance.name)] Scheduled sync will retry in \(mins) min (attempt \(count) failed).")
            return
        }
        if Self.isNonRetryableScheduledError(error) {
            var record = syncStateStore.syncRecord(for: instance.storageKey)
            record.lastScheduledRunDate = now
            syncStateStore.setSyncRecord(record, for: instance.storageKey)
            instanceConsecutiveScheduledFailures[instanceID] = 0
            instanceLastScheduledFailureDate[instanceID] = nil
            appendLog("[\(instance.name)] Scheduled sync will wait until the next scheduled slot due to a non-transient error.")
            return
        }

        let count = (instanceConsecutiveScheduledFailures[instanceID] ?? 0) + 1
        instanceConsecutiveScheduledFailures[instanceID] = count
        instanceLastScheduledFailureDate[instanceID] = now
        if count >= 3 {
            var record = syncStateStore.syncRecord(for: instance.storageKey)
            record.lastScheduledRunDate = now
            syncStateStore.setSyncRecord(record, for: instance.storageKey)
            instanceConsecutiveScheduledFailures[instanceID] = 0
            instanceLastScheduledFailureDate[instanceID] = nil
            appendLog("[\(instance.name)] Scheduled sync reached maximum retry attempts; waiting until the next scheduled slot.")
        }
    }

    private static func isNonRetryableScheduledError(_ error: Error) -> Bool {
        if error is CredentialError || error is PhotoLibraryMetadataError {
            return true
        }
        if case PhotoExportError.photoLibraryUnauthorized = error {
            return true
        }
        if case SyncError.missingCredentials = error {
            return true
        }
        if case SyncError.missingTargetGallery = error {
            return true
        }
        if case SyncError.missingSourceAlbum = error {
            return true
        }
        if case SyncError.missingFrameOrientation = error {
            return true
        }
        if case SyncError.noPhotosUploaded = error {
            return true
        }
        if case MeuralAPIError.authenticationFailed = error {
            return true
        }
        return false
    }

    private func startSchedulerTimer() {
        scheduleTimer?.invalidate()
        scheduleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkSchedule()
            }
        }
    }

    private func scheduleCheckAfterWake() {
        wakeDelayTask?.cancel()
        wakeDelayTask = Task { @MainActor [weak self] in
            // Give Wi-Fi / DHCP a few seconds to reconnect after wake before triggering a sync.
            try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.checkSchedule()
        }
    }

    private func checkSchedule() {
        guard isPhotoAccessGranted, !isMutatingGalleries else { return }
        let now = Date()

        for instance in config.instances {
            guard instance.enabled,
                  let schedule = instance.schedule,
                  schedule.enabled,
                  canSync(instance)
            else { continue }

            // Daily schedules retry with 5m -> 15m -> hourly progression until synced or window closes.
            // Other frequencies use exponential backoff: 5m, 15m (capped at 3 attempts per slot).
            if let lastFailure = instanceLastScheduledFailureDate[instance.id],
               let failures = instanceConsecutiveScheduledFailures[instance.id],
               failures > 0
            {
                let backoffSeconds = schedule.frequency == .daily
                    ? Self.dailyRetryDelay(attempt: failures)
                    : 300.0 * pow(3.0, Double(failures - 1))
                if now.timeIntervalSince(lastFailure) < backoffSeconds {
                    continue
                }
            }

            let lastRun = scheduleLastRun(for: instance, schedule: schedule)
            guard schedule.isDue(at: now, lastRun: lastRun) else { continue }
            appendLog("[\(instance.name)] Starting scheduled sync (\(schedule.frequency.displayName)).")
            startSync(instance: instance, isScheduled: true)
        }
    }
}
