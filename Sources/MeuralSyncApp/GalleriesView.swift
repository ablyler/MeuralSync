import AppKit
import MeuralSyncCore
import SwiftUI
import PhotosUI

private struct GalleriesLoadKey: Equatable {
    let instanceID: UUID?
    let refreshToken: Int
    let credentialsVersion: Int
}

private struct ItemsLoadKey: Equatable {
    let instanceID: UUID?
    let galleryID: Int?
    let refreshToken: Int
}

private struct PendingGalleryDelete: Identifiable {
    let instance: InstanceConfig
    let gallery: MeuralGallery
    var id: String { "\(instance.id.uuidString)-\(gallery.id)" }
}

private struct GalleryPhoto: Identifiable {
    let instance: InstanceConfig
    let galleryID: Int
    let item: MeuralItem
    var id: String { "\(instance.id.uuidString)-\(galleryID)-\(item.id)" }
}

struct GalleriesView: View {
    @Bindable var appState: AppState

    @State private var selectedInstanceID: UUID?
    @State private var galleries: [MeuralGallery] = []
    @State private var accountGalleryIDs: Set<Int> = []
    @State private var deviceGalleryIDs: Set<Int> = []
    @State private var activeGalleryIDs: Set<Int> = []
    @State private var deviceLookupError: String?
    @State private var detectedOrientation: CanvasOrientation?
    @State private var showAllAccountAlbums = false
    @State private var trackedGalleryIDs: Set<Int> = []
    @State private var selectedGalleryID: Int?
    @State private var items: [MeuralItem] = []

    @State private var galleriesRefreshToken = 0
    @State private var itemsRefreshToken = 0
    @State private var galleriesLoadGeneration = 0
    @State private var itemsLoadGeneration = 0

    @State private var isLoadingGalleries = false
    @State private var isLoadingItems = false
    @State private var preserveErrorOnNextReload = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?

    @State private var galleryPendingDelete: PendingGalleryDelete?
    @State private var itemPendingDelete: GalleryPhoto?
    @State private var showingOrphanCleanupConfirmation = false
    @State private var unassignedSummary: UnassignedItemsSummary?
    @State private var isLoadingUnassignedSummary = false
    @State private var previewTarget: GalleryPhoto?

    private let gridColumns = [
        GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 14),
    ]

    private var selectedInstance: InstanceConfig? {
        if let id = selectedInstanceID,
           let match = appState.config.instances.first(where: { $0.id == id })
        {
            return match
        }
        return appState.config.instances.first(where: { appState.hasCredentials(for: $0) })
            ?? appState.config.instances.first
    }

    private var hasLinkedDevice: Bool {
        selectedInstance?.deviceId != nil
    }

    private var displayedGalleries: [MeuralGallery] {
        if !hasLinkedDevice || showAllAccountAlbums {
            return galleries
        }
        return galleries.filter { deviceGalleryIDs.contains($0.id) }
    }

    private var selectedGallery: MeuralGallery? {
        guard let selectedGalleryID else { return nil }
        return displayedGalleries.first(where: { $0.id == selectedGalleryID })
    }

    private var mutationsDisabled: Bool {
        appState.isMutatingGalleries || appState.isSyncing || appState.isRetryingDevicePush
    }

    private var cleanUpUnusedLabel: String {
        guard let summary = unassignedSummary else {
            return isLoadingUnassignedSummary ? "Clean Up Unused…" : "Clean Up Unused"
        }
        if summary.count == 0 {
            return "Clean Up Unused (0)"
        }
        if let size = summary.formattedSize {
            return "Clean Up Unused (\(summary.count) · \(size))"
        }
        return "Clean Up Unused (\(summary.count))"
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()

            if appState.isSyncing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("A sync is currently in progress. Album and photo deletions are disabled until it finishes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.secondary.opacity(0.08))
                Divider()
            }

            if let errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        self.errorMessage = nil
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.red.opacity(0.08))
                Divider()
            }

            if let statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        self.statusMessage = nil
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.green.opacity(0.08))
                Divider()
            }

            if selectedInstance == nil {
                ContentUnavailableView(
                    "No Accounts Configured",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("Add a Meural instance in Settings to browse albums and photos.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let instance = selectedInstance, !appState.hasCredentials(for: instance) {
                ContentUnavailableView(
                    "No Credentials Configured",
                    systemImage: "key.slash",
                    description: Text("Add Meural credentials for \"\(instance.name)\" in Settings to browse albums and photos.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    galleriesSidebar
                        .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)

                    photosDetailPane
                        .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(
            id: GalleriesLoadKey(
                instanceID: selectedInstance?.id,
                refreshToken: galleriesRefreshToken,
                credentialsVersion: appState.credentialsVersion
            )
        ) {
            await loadGalleries()
        }
        .task(id: ItemsLoadKey(instanceID: selectedInstance?.id, galleryID: selectedGalleryID, refreshToken: itemsRefreshToken)) {
            await loadItems()
        }
        .confirmationDialog(
            "Delete album \"\(galleryPendingDelete?.gallery.name ?? "")\"?",
            isPresented: Binding(
                get: { galleryPendingDelete != nil },
                set: { if !$0 { galleryPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Album & All Photos", role: .destructive) {
                if let pending = galleryPendingDelete {
                    galleryPendingDelete = nil
                    Task { await deleteGallery(pending, deleteAllItems: true) }
                }
            }
            .disabled(mutationsDisabled)
            Button("Delete Album (Keep Shared Photos)", role: .destructive) {
                if let pending = galleryPendingDelete {
                    galleryPendingDelete = nil
                    Task { await deleteGallery(pending, deleteAllItems: false) }
                }
            }
            .disabled(mutationsDisabled)
            Button("Cancel", role: .cancel) {
                galleryPendingDelete = nil
            }
        } message: {
            Text("\"Delete Album & All Photos\" permanently deletes this gallery and every photo in it from your Meural account. \"Keep Shared Photos\" only removes photos not used by other albums.")
        }
        .confirmationDialog(
            "Delete this photo?",
            isPresented: Binding(
                get: { itemPendingDelete != nil },
                set: { if !$0 { itemPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Photo", role: .destructive) {
                if let pending = itemPendingDelete {
                    itemPendingDelete = nil
                    Task { await deleteItem(pending) }
                }
            }
            .disabled(mutationsDisabled)
            Button("Cancel", role: .cancel) {
                itemPendingDelete = nil
            }
        } message: {
            Text("This removes the photo from this album and deletes it from Meural if it is not in any other album.")
        }
        .confirmationDialog(
            "Delete unassigned photos on \"\(selectedInstance?.name ?? "")\"?",
            isPresented: $showingOrphanCleanupConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Unassigned Photos", role: .destructive) {
                if let instance = selectedInstance {
                    Task { await cleanupUnassignedPhotos(for: instance) }
                }
            }
            .disabled(mutationsDisabled)
            Button("Cancel", role: .cancel) {}
        } message: {
            if let summary = unassignedSummary, summary.count > 0 {
                let itemWord = summary.count == 1 ? "1 unassigned photo" : "\(summary.count) unassigned photos"
                if let size = summary.formattedSize {
                    Text("This permanently deletes \(itemWord) (\(size)) on this Meural account that do not belong to any album.")
                } else {
                    Text("This permanently deletes \(itemWord) on this Meural account that do not belong to any album.")
                }
            } else {
                Text("This permanently deletes all photos on this Meural account that do not belong to any album.")
            }
        }
        .sheet(item: $previewTarget) { target in
            PhotoLightboxView(
                item: target.item,
                exclusions: exclusionActions(for: target, showPicker: true),
                mutationsDisabled: mutationsDisabled || !accountGalleryIDs.contains(target.galleryID)
            ) {
                previewTarget = nil
                Task { await deleteItem(target) }
            }
        }
    }

    // MARK: - Subviews

    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                topBarFilters
                Spacer(minLength: 8)
                topBarProgress
                topBarAlbumActions
                topBarAccountActions
                topBarRefreshButton
            }

            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    topBarFilters
                    Spacer(minLength: 8)
                    topBarProgress
                    topBarRefreshButton
                }
                HStack(spacing: 8) {
                    topBarAlbumActions
                    Spacer(minLength: 8)
                    topBarAccountActions
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var topBarFilters: some View {
        if appState.config.instances.count > 1 {
            Picker(
                "Account",
                selection: Binding(
                    get: { selectedInstance?.id },
                    set: { selectedInstanceID = $0 }
                )
            ) {
                ForEach(appState.config.instances) { inst in
                    Text(inst.name).tag(Optional(inst.id))
                }
            }
            .labelsHidden()
            .frame(minWidth: 120, maxWidth: 180)
            .disabled(appState.isMutatingGalleries)
        } else if let inst = selectedInstance {
            Text(inst.name)
                .font(.headline)
                .lineLimit(1)
                .fixedSize()
        }

        if hasLinkedDevice {
            Picker("Filter", selection: $showAllAccountAlbums) {
                Text("On Frame").tag(false)
                Text("All").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Show only albums loaded on your Meural frame, or all albums on the account")
            .onChange(of: showAllAccountAlbums) { _, _ in
                if let current = selectedGalleryID,
                   !displayedGalleries.contains(where: { $0.id == current })
                {
                    selectedGalleryID = displayedGalleries.first?.id
                } else if selectedGalleryID == nil {
                    selectedGalleryID = displayedGalleries.first?.id
                }
            }
        }

        if let orientation = detectedOrientation {
            Label(
                orientation.displayName,
                systemImage: orientation == .landscape ? "rectangle" : "rectangle.portrait"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.secondary.opacity(0.12), in: Capsule())
            .fixedSize()
            .help("Detected Meural frame orientation")
        }
    }

    @ViewBuilder
    private var topBarProgress: some View {
        if isLoadingGalleries || isLoadingItems || appState.isMutatingGalleries {
            ProgressView()
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var topBarAlbumActions: some View {
        if let instance = selectedInstance, let gallery = selectedGallery {
            let hasTargetDevice = instance.deviceId != nil
            Button {
                Task { await sendGalleryToDevice(instance: instance, gallery: gallery) }
            } label: {
                Label("Send to Frame", systemImage: "tv.and.mediabox")
                    .lineLimit(1)
            }
            .fixedSize()
            .disabled(mutationsDisabled || !hasTargetDevice)
            .help(
                hasTargetDevice
                    ? "Push and switch the configured Meural frame to this album"
                    : "Select a Target Meural Frame for this instance in Settings to enable Send to Frame"
            )

            if hasTargetDevice && deviceGalleryIDs.contains(gallery.id) {
                Button {
                    Task { await removeGalleryFromDevice(instance: instance, gallery: gallery) }
                } label: {
                    Label("Remove from Frame", systemImage: "tv.slash")
                        .lineLimit(1)
                }
                .fixedSize()
                .disabled(mutationsDisabled)
                .help("Remove this album from the Meural frame to free up space (keeps the album on your account)")
            }

            Button(role: .destructive) {
                galleryPendingDelete = PendingGalleryDelete(instance: instance, gallery: gallery)
            } label: {
                Label("Delete Album", systemImage: "trash")
                    .lineLimit(1)
            }
            .fixedSize()
            .disabled(mutationsDisabled || !accountGalleryIDs.contains(gallery.id))
            .help(accountGalleryIDs.contains(gallery.id) ? "Delete this album" : "Only account-owned albums can be deleted")
        }
    }

    @ViewBuilder
    private var topBarAccountActions: some View {
        if let instance = selectedInstance, appState.hasCredentials(for: instance) {
            Button {
                showingOrphanCleanupConfirmation = true
            } label: {
                Label(cleanUpUnusedLabel, systemImage: "trash.slash")
                    .lineLimit(1)
            }
            .fixedSize()
            .disabled(mutationsDisabled || (unassignedSummary?.count == 0))
            .help("Delete all photos on this Meural account that do not belong to any album")
        }
    }

    private var topBarRefreshButton: some View {
        Button {
            galleriesRefreshToken += 1
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
                .lineLimit(1)
        }
        .fixedSize()
        .disabled(isLoadingGalleries || isLoadingItems || appState.isMutatingGalleries)
    }

    private var galleriesSidebar: some View {
        let templateRegex = selectedInstance.flatMap { MeuralClient.galleryTemplateRegex(for: $0.destinationAlbumName) }
        return Group {
            if isLoadingGalleries && galleries.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading albums…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayedGalleries.isEmpty {
                if !showAllAccountAlbums, let deviceLookupError {
                    ContentUnavailableView {
                        Label("Could Not Check Frame", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(deviceLookupError)
                    } actions: {
                        Button("Show All Account Albums") {
                            showAllAccountAlbums = true
                        }
                    }
                } else if !showAllAccountAlbums && !galleries.isEmpty {
                    ContentUnavailableView {
                        Label("No Albums on Frame", systemImage: "tv")
                    } description: {
                        Text("None of this account's \(galleries.count) album(s) are currently loaded on the Meural frame.")
                    } actions: {
                        Button("Show All Account Albums") {
                            showAllAccountAlbums = true
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Albums",
                        systemImage: "photo.stack",
                        description: Text("No albums were found on this Meural account.")
                    )
                }
            } else {
                List(displayedGalleries, selection: $selectedGalleryID) { gallery in
                    let managed = trackedGalleryIDs.contains(gallery.id) || {
                        guard let regex = templateRegex else { return false }
                        let range = NSRange(gallery.name.startIndex..<gallery.name.endIndex, in: gallery.name)
                        return regex.firstMatch(in: gallery.name, range: range) != nil
                    }()
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(gallery.name)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text("\(gallery.itemIds.count) \(gallery.itemIds.count == 1 ? "photo" : "photos")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if activeGalleryIDs.contains(gallery.id) {
                                    Text("Showing")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.18), in: Capsule())
                                        .foregroundStyle(.green)
                                }
                                if managed {
                                    Text("MeuralSync")
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        Spacer()
                    }
                    .tag(gallery.id)
                    .contextMenu {
                        if let instance = selectedInstance {
                            Button("Send to Frame") {
                                Task { await sendGalleryToDevice(instance: instance, gallery: gallery) }
                            }
                            .disabled(mutationsDisabled || instance.deviceId == nil)
                            if instance.deviceId != nil && deviceGalleryIDs.contains(gallery.id) {
                                Button("Remove from Frame") {
                                    Task { await removeGalleryFromDevice(instance: instance, gallery: gallery) }
                                }
                                .disabled(mutationsDisabled)
                            }
                            Divider()
                            Button("Delete Album…", role: .destructive) {
                                galleryPendingDelete = PendingGalleryDelete(instance: instance, gallery: gallery)
                            }
                            .disabled(mutationsDisabled || !accountGalleryIDs.contains(gallery.id))
                        }
                    }
                }
            }
        }
    }

    private var photosDetailPane: some View {
        Group {
            if selectedGallery == nil {
                ContentUnavailableView(
                    "Select an Album",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("Choose an album from the sidebar to inspect or delete its photos.")
                )
            } else if isLoadingItems && items.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading photos…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView(
                    "Empty Album",
                    systemImage: "photo",
                    description: Text("This Meural album currently has no photos.")
                )
            } else if let instance = selectedInstance, let galleryID = selectedGalleryID {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 14) {
                        let canDeleteItems = accountGalleryIDs.contains(galleryID)
                        ForEach(items) { item in
                            let target = GalleryPhoto(instance: instance, galleryID: galleryID, item: item)
                            PhotoGridCard(
                                item: item,
                                exclusions: exclusionActions(for: target),
                                aspectRatio: detectedOrientation == .landscape ? (16.0 / 9.0) : (9.0 / 16.0),
                                mutationsDisabled: mutationsDisabled || !canDeleteItems,
                                onPreview: {
                                    previewTarget = target
                                },
                                onDelete: {
                                    itemPendingDelete = target
                                }
                            )
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    // MARK: - Actions

    private func loadGalleries() async {
        galleriesLoadGeneration += 1
        let generation = galleriesLoadGeneration

        let previousGalleryID = selectedGalleryID
        galleries = []
        accountGalleryIDs = []
        deviceGalleryIDs = []
        activeGalleryIDs = []
        unassignedSummary = nil
        isLoadingUnassignedSummary = false
        deviceLookupError = nil
        detectedOrientation = nil
        items = []
        trackedGalleryIDs = []
        selectedGalleryID = nil
        if preserveErrorOnNextReload {
            preserveErrorOnNextReload = false
        } else {
            errorMessage = nil
        }

        guard let instance = selectedInstance, appState.hasCredentials(for: instance) else {
            isLoadingGalleries = false
            return
        }

        isLoadingGalleries = true
        let instanceID = instance.id
        trackedGalleryIDs = appState.trackedGalleryIDs(for: instance)

        do {
            let client = appState.makeMeuralClient(for: instance)
            let fetched = try await client.getGalleries()
            var lookupFailure: String?
            var targetDevices: [MeuralDevice] = []
            if let linkedDeviceID = instance.deviceId {
                do {
                    let devices = try await client.getDevices()
                    targetDevices = devices.filter { $0.id == linkedDeviceID }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as URLError where err.code == .cancelled {
                    throw CancellationError()
                } catch {
                    lookupFailure = "Failed to load frame info: \(error.localizedDescription)"
                }
            }
            var matchedIDs = Set<Int>()
            var activeIDs = Set<Int>()
            var extraGalleriesByID: [Int: MeuralGallery] = [:]
            for device in targetDevices {
                if let ids = device.galleryIds {
                    matchedIDs.formUnion(ids)
                }
                if let activeID = device.activeGalleryId {
                    activeIDs.insert(activeID)
                    matchedIDs.insert(activeID)
                }
                do {
                    let deviceGalleries = try await client.getDeviceGalleries(deviceID: device.id)
                    for g in deviceGalleries {
                        matchedIDs.insert(g.id)
                        if g.isActiveOnDevice == true {
                            activeIDs.insert(g.id)
                        }
                        extraGalleriesByID[g.id] = g
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as URLError where err.code == .cancelled {
                    throw CancellationError()
                } catch {
                    if matchedIDs.isEmpty && lookupFailure == nil {
                        lookupFailure = "Failed to load frame albums: \(error.localizedDescription)"
                    }
                }
            }

            guard !Task.isCancelled, generation == galleriesLoadGeneration, selectedInstance?.id == instanceID else {
                return
            }

            var mergedByID: [Int: MeuralGallery] = extraGalleriesByID
            for g in fetched {
                mergedByID[g.id] = g
            }
            accountGalleryIDs = Set(fetched.map(\.id))
            galleries = mergedByID.values.sorted { lhs, rhs in
                let lhsActive = activeIDs.contains(lhs.id)
                let rhsActive = activeIDs.contains(rhs.id)
                if lhsActive != rhsActive { return lhsActive }
                return lhs.id > rhs.id
            }
            deviceGalleryIDs = matchedIDs
            activeGalleryIDs = activeIDs
            deviceLookupError = lookupFailure
            detectedOrientation = targetDevices.compactMap(\.parsedOrientation).first
            if let prev = previousGalleryID, displayedGalleries.contains(where: { $0.id == prev }) {
                selectedGalleryID = prev
            } else {
                selectedGalleryID = displayedGalleries.first?.id
            }

            // Compute unassigned photo count & size in the background so the album list stays snappy.
            isLoadingUnassignedSummary = true
            Task {
                defer {
                    if generation == galleriesLoadGeneration {
                        isLoadingUnassignedSummary = false
                    }
                }
                if let summary = try? await client.getUnassignedItemsSummary(knownGalleries: fetched),
                   generation == galleriesLoadGeneration,
                   selectedInstance?.id == instanceID
                {
                    unassignedSummary = summary
                }
            }
        } catch is CancellationError {
            // Cancelled due to instance switch or refresh.
        } catch let err as URLError where err.code == .cancelled {
            // Cancelled due to instance switch or refresh.
        } catch {
            if generation == galleriesLoadGeneration {
                errorMessage = error.localizedDescription
            }
        }

        if generation == galleriesLoadGeneration {
            isLoadingGalleries = false
        }
    }

    private func loadItems() async {
        itemsLoadGeneration += 1
        let generation = itemsLoadGeneration
        items = []

        guard let instance = selectedInstance,
              appState.hasCredentials(for: instance),
              let galleryID = selectedGalleryID
        else {
            isLoadingItems = false
            return
        }

        isLoadingItems = true
        let instanceID = instance.id

        do {
            let client = appState.makeMeuralClient(for: instance)
            let fetched = try await client.getGalleryItems(galleryID: galleryID)
            guard !Task.isCancelled,
                  generation == itemsLoadGeneration,
                  selectedInstance?.id == instanceID,
                  selectedGalleryID == galleryID
            else {
                return
            }
            items = fetched
        } catch is CancellationError {
            // Cancelled due to gallery switch or refresh.
        } catch let err as URLError where err.code == .cancelled {
            // Cancelled due to gallery switch or refresh.
        } catch {
            if generation == itemsLoadGeneration {
                errorMessage = error.localizedDescription
            }
        }

        if generation == itemsLoadGeneration {
            isLoadingItems = false
        }
    }

    private func sendGalleryToDevice(instance: InstanceConfig, gallery: MeuralGallery) async {
        guard !mutationsDisabled else { return }
        appState.isMutatingGalleries = true
        errorMessage = nil
        statusMessage = nil
        defer { appState.isMutatingGalleries = false }

        do {
            let client = appState.makeMeuralClient(for: instance)
            let count = try await client.pushGalleryToDevices(
                galleryID: gallery.id,
                targetDeviceID: instance.deviceId,
                destinationAlbumName: instance.destinationAlbumName,
                trackedGalleryIDs: appState.trackedGalleryIDs(for: instance)
            )
            if count == 0 {
                errorMessage = "No Meural frames found on '\(instance.name)'."
            } else {
                let label = count == 1 ? "1 Meural frame" : "\(count) Meural frames"
                statusMessage = "Sent '\(gallery.name)' to \(label)."
                deviceGalleryIDs.insert(gallery.id)
                activeGalleryIDs = [gallery.id]
                appState.clearPendingDevicePush(for: instance)
                appState.appendLog("Manually sent album '\(gallery.name)' (id: \(gallery.id)) to \(label).")
            }
        } catch {
            errorMessage = "Failed to send album to frame: \(error.localizedDescription)"
            appState.recordFailedDevicePush(
                galleryID: gallery.id,
                galleryName: gallery.name,
                errorMessage: error.localizedDescription,
                for: instance
            )
        }
    }

    private func removeGalleryFromDevice(instance: InstanceConfig, gallery: MeuralGallery) async {
        guard !mutationsDisabled, let deviceID = instance.deviceId else { return }
        appState.isMutatingGalleries = true
        errorMessage = nil
        statusMessage = nil
        defer { appState.isMutatingGalleries = false }

        do {
            let client = appState.makeMeuralClient(for: instance)
            try await client.removeGalleryFromDevice(deviceID: deviceID, galleryID: gallery.id)
            deviceGalleryIDs.remove(gallery.id)
            activeGalleryIDs.remove(gallery.id)
            if !showAllAccountAlbums && selectedGalleryID == gallery.id {
                selectedGalleryID = displayedGalleries.first?.id
            }
            statusMessage = "Removed '\(gallery.name)' from frame to free space."
            appState.appendLog("Removed gallery '\(gallery.name)' (id: \(gallery.id)) from frame #\(deviceID).")
        } catch {
            errorMessage = "Failed to remove '\(gallery.name)' from frame: \(error.localizedDescription)"
            appState.appendLog("Failed removing gallery '\(gallery.name)' from frame #\(deviceID): \(error.localizedDescription)")
        }
    }

    private func deleteGallery(_ pending: PendingGalleryDelete, deleteAllItems: Bool) async {
        guard !mutationsDisabled else { return }
        appState.isMutatingGalleries = true
        errorMessage = nil
        statusMessage = nil
        defer { appState.isMutatingGalleries = false }

        do {
            let client = appState.makeMeuralClient(for: pending.instance)
            let result = try await client.deleteGalleryAndOrphanItems(
                galleryID: pending.gallery.id,
                deleteAllItems: deleteAllItems
            )
            if result.galleryDeleted {
                appState.recordManualGalleryDeletion(
                    pending.gallery.id,
                    deletedItemIDs: result.deletedItemIDs,
                    for: pending.instance
                )
                let count = result.deletedItemIDs.count
                let photoLabel = count == 1 ? "1 photo" : "\(count) photos"
                appState.appendLog("Manually deleted album '\(pending.gallery.name)' (id: \(pending.gallery.id)) and \(photoLabel).")
                if selectedInstance?.id == pending.instance.id {
                    trackedGalleryIDs.remove(pending.gallery.id)
                    accountGalleryIDs.remove(pending.gallery.id)
                    deviceGalleryIDs.remove(pending.gallery.id)
                    activeGalleryIDs.remove(pending.gallery.id)
                    galleries.removeAll { $0.id == pending.gallery.id }
                    if selectedGalleryID == pending.gallery.id {
                        selectedGalleryID = displayedGalleries.first?.id
                    }
                }
                if result.skippedOrphanCleanup {
                    errorMessage = "Album deleted (\(photoLabel) removed), but some remaining photos could not be verified or deleted."
                } else {
                    statusMessage = "Deleted '\(pending.gallery.name)' and \(photoLabel)."
                }
            }
        } catch {
            errorMessage = "Failed to delete album: \(error.localizedDescription)"
            preserveErrorOnNextReload = true
            galleriesRefreshToken += 1
        }
    }

    private func cleanupUnassignedPhotos(for instance: InstanceConfig) async {
        guard !mutationsDisabled else { return }
        appState.isMutatingGalleries = true
        errorMessage = nil
        statusMessage = nil
        defer { appState.isMutatingGalleries = false }

        do {
            let client = appState.makeMeuralClient(for: instance)
            let result = try await client.deleteOrphanPhotos(
                trackedItemIDs: nil,
                protectedItemIDs: [],
                allowEmptyGalleries: true
            )
            if !result.prunedItemIDs.isEmpty {
                appState.recordManualItemsDeletion(result.prunedItemIDs, for: instance)
            }
            if result.deletedCount == 0 {
                unassignedSummary = UnassignedItemsSummary(count: 0, totalBytes: 0)
                statusMessage = "No unassigned photos found on '\(instance.name)'."
                appState.appendLog("Unassigned photo cleanup for \(instance.name): 0 photos found.")
            } else {
                unassignedSummary = UnassignedItemsSummary(count: 0, totalBytes: 0)
                let label = result.deletedCount == 1 ? "1 unassigned photo" : "\(result.deletedCount) unassigned photos"
                statusMessage = "Deleted \(label) from '\(instance.name)'."
                appState.appendLog("Manually deleted \(label) from \(instance.name).")
            }
        } catch {
            errorMessage = "Failed to clean up unassigned photos: \(error.localizedDescription)"
        }
    }

    private func exclusionActions(for target: GalleryPhoto, showPicker: Bool = false) -> PhotoExclusionActions {
        let canRemove = accountGalleryIDs.contains(target.galleryID)
        return PhotoExclusionActions(
            appState: appState, instanceID: target.instance.id, item: target.item,
            showPicker: showPicker, canRemove: canRemove, busy: mutationsDisabled
        ) { identifier, exclude, sources in
            guard !mutationsDisabled else { return }
            guard appState.setPhotoExcluded(exclude, identifier: identifier, instanceID: target.instance.id) else {
                previewTarget = nil
                errorMessage = "Couldn’t save photo exclusions. The album is unchanged."
                return
            }
            if exclude && canRemove {
                previewTarget = nil
                Task { await deleteItem(target, exclusionSources: sources) }
            }
        }
    }

    private func deleteItem(_ pending: GalleryPhoto, exclusionSources: [String]? = nil) async {
        guard !mutationsDisabled, selectedInstance?.id == pending.instance.id,
              accountGalleryIDs.contains(pending.galleryID) else {
            if exclusionSources != nil { errorMessage = "Exclusion saved. The album couldn’t be updated. Please retry." }
            return
        }
        statusMessage = nil
        appState.isMutatingGalleries = true
        errorMessage = nil
        defer { appState.isMutatingGalleries = false }

        do {
            let client = appState.makeMeuralClient(for: pending.instance)
            if let exclusionSources {
                guard let instance = appState.config.instances.first(where: { $0.id == pending.instance.id }) else { return }
                let keptPhoto = try await appState.removeExcludedItem(
                    galleryID: pending.galleryID, itemID: pending.item.id, sources: exclusionSources,
                    instance: instance, detectedOrientation: detectedOrientation, client: client
                )
                statusMessage = keptPhoto
                    ? "Excluded the selected photo and kept the other photo in this album."
                    : "Removed from this album and excluded from future syncs."
                galleriesRefreshToken += 1
            } else {
                let result = try await client.removeItemFromGalleryAndDeleteIfOrphan(
                    galleryID: pending.galleryID,
                    itemID: pending.item.id
                )
                if result.deletedAccountItem {
                    appState.recordManualItemDeletion(pending.item.id, for: pending.instance)
                    appState.appendLog("Manually deleted photo \(pending.item.id) from gallery \(pending.galleryID).")
                } else {
                    appState.appendLog("Detached photo \(pending.item.id) from gallery \(pending.galleryID) (kept on account).")
                    if result.skippedOrphanCheck {
                        errorMessage = "Photo removed from album, but account-level orphan deletion was skipped."
                    }
                }
            }
            if selectedInstance?.id == pending.instance.id {
                if selectedGalleryID == pending.galleryID {
                    items.removeAll { $0.id == pending.item.id }
                }
                if let idx = galleries.firstIndex(where: { $0.id == pending.galleryID }) {
                    let updatedIDs = galleries[idx].itemIds.filter { $0 != pending.item.id }
                    galleries[idx] = MeuralGallery(
                        id: galleries[idx].id,
                        name: galleries[idx].name,
                        itemIds: updatedIDs,
                        hasExplicitItemIds: galleries[idx].hasExplicitItemIds,
                        isActiveOnDevice: galleries[idx].isActiveOnDevice
                    )
                }
            }
        } catch {
            errorMessage = exclusionSources != nil
                ? "Exclusion saved, but the album update failed. Retry from the photo menu. \(error.localizedDescription)"
                : "Failed to delete photo: \(error.localizedDescription)"
            itemsRefreshToken += 1
        }
    }
}

private struct PhotoExclusionActions: View {
    let appState: AppState
    let instanceID: UUID
    let item: MeuralItem
    let showPicker: Bool
    let canRemove: Bool
    let busy: Bool
    let onChange: (String, Bool, [String]) -> Void
    @State private var original: PhotosPickerItem?
    @State private var keep: PhotosPickerItem?

    var body: some View {
        if let instance = appState.config.instances.first(where: { $0.id == instanceID }) {
            let sources = appState.photoSources(for: item, instance: instance)
            Group {
                if sources.isEmpty && showPicker {
                    PhotosPicker("Choose Original in Photos…", selection: $original, matching: .images, photoLibrary: .shared())
                    if let identifier = original?.itemIdentifier {
                        if canRemove {
                            PhotosPicker("Paired image? Choose Photo to Keep…", selection: $keep, matching: .images, photoLibrary: .shared())
                            if let other = keep?.itemIdentifier {
                                Button("Exclude Original & Keep Other Photo") {
                                    onChange(identifier, true, [identifier, other])
                                }
                                .disabled(PhotoMetadata.sourceUUID(identifier) == PhotoMetadata.sourceUUID(other)
                                    || instance.excludedPhotoIdentifiers.contains { PhotoMetadata.sourceUUID($0) == PhotoMetadata.sourceUUID(other) })
                            } else if keep == nil {
                                Button("Exclude Original & Remove Entire Item") { onChange(identifier, true, [identifier]) }
                            }
                            if keep != nil { Button("Clear Photo to Keep") { keep = nil } }
                        } else {
                            Button("Exclude Original from Future Syncs") { onChange(identifier, true, [identifier]) }
                        }
                    } else if original != nil {
                        Text("Photos couldn’t identify this original. Choose another photo.")
                    }
                }
                ForEach(sources.indices, id: \.self) { index in
                    let source = sources[index]
                    let excluded = instance.excludedPhotoIdentifiers.contains {
                        PhotoMetadata.sourceUUID($0) == PhotoMetadata.sourceUUID(source)
                    }
                    let photo = sources.count == 1 ? "Photo" : (index == 0 ? "Top/Left Photo" : "Bottom/Right Photo")
                    if excluded {
                        Button("Allow \(photo) Again") { onChange(source, false, sources) }
                    } else if canRemove {
                        Button(sources.count == 1 ? "Exclude & Remove from Album" : "Exclude \(photo) from Album") {
                            onChange(source, true, sources)
                        }
                    } else {
                        Button("Exclude \(photo) from Future Syncs") { onChange(source, true, sources) }
                    }
                }
                if canRemove, let excluded = sources.first(where: { source in
                    instance.excludedPhotoIdentifiers.contains { PhotoMetadata.sourceUUID($0) == PhotoMetadata.sourceUUID(source) }
                }) {
                    Button(sources.count == 1 ? "Remove from Album" : "Apply Exclusions to Pair") {
                        onChange(excluded, true, sources)
                    }
                }
            }
            .disabled(busy)
        }
    }
}

private struct PhotoGridCard: View {
    let item: MeuralItem
    let exclusions: PhotoExclusionActions
    let aspectRatio: CGFloat
    let mutationsDisabled: Bool
    let onPreview: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.85))
                    .aspectRatio(aspectRatio, contentMode: .fit)
                    .overlay {
                        if let url = item.thumbnailURL ?? item.imageURL {
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .empty:
                                    ProgressView().controlSize(.small)
                                case .success(let image):
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                case .failure:
                                    Image(systemName: "photo")
                                        .foregroundStyle(.secondary)
                                @unknown default:
                                    EmptyView()
                                }
                            }
                        } else {
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onPreview)

                if isHovering && !mutationsDisabled {
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .red)
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .help("Delete photo")
                }
            }

            HStack {
                Text(item.name ?? "Item #\(item.id)")
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Inspect Photo", action: onPreview)
            exclusions
            Divider()
            Button("Delete Photo…", role: .destructive, action: onDelete)
                .disabled(mutationsDisabled)
        }
    }
}

private struct PhotoLightboxView: View {
    let item: MeuralItem
    let exclusions: PhotoExclusionActions
    let mutationsDisabled: Bool
    let onConfirmDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingDeleteConfirm = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(item.name ?? "Photo #\(item.id)")
                    .font(.headline)
                Spacer()
                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    Label("Delete Photo", systemImage: "trash")
                }
                .disabled(mutationsDisabled)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.black)
                if let url = item.imageURL ?? item.thumbnailURL {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .empty:
                            ProgressView()
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        case .failure:
                            ContentUnavailableView("Unable to Load Image", systemImage: "photo")
                        @unknown default:
                            EmptyView()
                        }
                    }
                    .padding(8)
                } else {
                    ContentUnavailableView("No Image URL Available", systemImage: "photo")
                }
            }
            .frame(minWidth: 420, minHeight: 540)
            exclusions
        }
        .padding(16)
        .confirmationDialog(
            "Delete this photo?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Photo", role: .destructive) {
                onConfirmDelete()
            }
            .disabled(mutationsDisabled)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the photo from this album and deletes it from Meural if it is not in any other album.")
        }
    }
}
