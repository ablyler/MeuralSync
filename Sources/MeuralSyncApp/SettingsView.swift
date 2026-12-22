import AppKit
import MeuralSyncCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
        TabView {
            InstancesSettingsTab(appState: appState)
                .tabItem { Label("Instances", systemImage: "photo.stack") }

            ScheduleAndPermissionsTab(appState: appState)
                .tabItem { Label("General", systemImage: "gearshape") }

            CaptionPreviewTab()
                .tabItem { Label("Caption Preview", systemImage: "text.below.photo") }
        }
        .frame(minWidth: 720, minHeight: 540)
        .padding()
    }
}

private struct InstancesSettingsTab: View {
    @Bindable var appState: AppState
    @State private var showingImporter = false
    @State private var pendingImportURL: URL?
    @State private var showingImportConfirmation = false
    @State private var showingDeleteConfirmation = false

    private var selectedIDBinding: Binding<UUID?> {
        Binding(
            get: { appState.selectedSettingsInstanceID },
            set: { appState.selectedSettingsInstanceID = $0 }
        )
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(selection: selectedIDBinding) {
                    ForEach(appState.config.instances) { inst in
                        let issues = appState.validationIssues(for: inst)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(sidebarDotColor(for: inst, issueCount: issues.count))
                                .frame(width: 8, height: 8)
                                .accessibilityLabel(inst.enabled ? "Enabled" : "Disabled")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(inst.name.isEmpty ? "Untitled" : inst.name)
                                    .lineLimit(1)
                                if inst.enabled && !issues.isEmpty {
                                    Text(issues.count == 1 ? "1 issue" : "\(issues.count) issues")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                } else if inst.schedule?.enabled == true {
                                    Text(inst.schedule?.frequency.displayName ?? "")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .tag(inst.id)
                    }
                }

                Divider()

                HStack(spacing: 6) {
                    Button {
                        let newInstance = InstanceConfig(
                            name: "Meural \(appState.config.instances.count + 1)",
                            enabled: false
                        )
                        appState.config.instances.append(newInstance)
                        appState.selectedSettingsInstanceID = newInstance.id
                        appState.saveConfig()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Instance")
                    .help("Add Instance")

                    Button {
                        showingDeleteConfirmation = true
                    } label: {
                        Image(systemName: "minus")
                    }
                    .disabled(appState.selectedSettingsInstanceID == nil || appState.isSyncing || appState.isMutatingGalleries || appState.isRetryingDevicePush)
                    .accessibilityLabel("Delete Instance")
                    .help("Delete Selected Instance")

                    Spacer()

                    Button("Import config.json…") {
                        showingImporter = true
                    }
                    .disabled(appState.isSyncing || appState.isMutatingGalleries || appState.isRetryingDevicePush)
                    .controlSize(.small)
                }
                .padding(8)
            }
            .frame(minWidth: 190, maxWidth: 230)

            if let idx = selectedIndex {
                InstanceEditorView(
                    instance: $appState.config.instances[idx],
                    appState: appState
                )
            } else {
                ContentUnavailableView("No Instance Selected", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if appState.selectedSettingsInstanceID == nil {
                appState.selectedSettingsInstanceID = appState.config.instances.first?.id
            }
        }
        .confirmationDialog(
            "Delete this instance?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let idx = selectedIndex {
                    let removed = appState.config.instances.remove(at: idx)
                    appState.deleteCredentials(for: removed)
                    appState.selectedSettingsInstanceID = appState.config.instances.isEmpty
                        ? nil
                        : appState.config.instances[min(idx, appState.config.instances.count - 1)].id
                    appState.saveConfig()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the instance configuration and its saved Meural credentials from Keychain.")
        }
        .confirmationDialog(
            "Replace existing instances with imported config?",
            isPresented: $showingImportConfirmation,
            titleVisibility: .visible
        ) {
            Button("Replace", role: .destructive) {
                if let url = pendingImportURL {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    appState.importConfigJSON(from: url)
                    appState.selectedSettingsInstanceID = appState.config.instances.first?.id
                    pendingImportURL = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingImportURL = nil
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json]
        ) { result in
            if case .success(let url) = result {
                pendingImportURL = url
                showingImportConfirmation = true
            }
        }
    }

    private func sidebarDotColor(for inst: InstanceConfig, issueCount: Int) -> Color {
        if !inst.enabled { return Color.secondary.opacity(0.4) }
        if issueCount > 0 { return .orange }
        return .green
    }

    private var selectedIndex: Int? {
        guard let id = appState.selectedSettingsInstanceID else { return nil }
        return appState.config.instances.firstIndex(where: { $0.id == id })
    }
}

private enum InstanceEditorTab: String, CaseIterable, Identifiable {
    case frame
    case photos
    case schedule

    var id: String { rawValue }

    var title: String {
        switch self {
        case .frame: return "Frame & Gallery"
        case .photos: return "Photos"
        case .schedule: return "Schedule"
        }
    }

    static func tab(for issueID: String) -> InstanceEditorTab {
        switch issueID {
        case "source_album":
            return .photos
        default:
            return .frame
        }
    }
}

private struct InstanceEditorView: View {
    @Binding var instance: InstanceConfig
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow

    @State private var selectedTab: InstanceEditorTab = .frame
    @State private var showingAccountSheet = false
    @State private var showValidationDetails = false
    @State private var showFineTuning = false
    @State private var exclusionTab: PhotoExclusionPicker.Tab?

    @State private var email = ""
    @State private var availableDevices: [MeuralDevice] = []
    @State private var isLoadingDevices = false
    @State private var devicesLoadError: String?
    @State private var availableGalleries: [MeuralGallery] = []
    @State private var isLoadingGalleries = false
    @State private var galleriesLoadError: String?

    private var hasSavedCredentials: Bool {
        appState.hasCredentials(for: instance)
    }

    private var hasSelectedDevice: Bool {
        instance.sendToDevices && instance.deviceId != nil
    }

    private func scheduleTimeBinding(
        hour hourPath: WritableKeyPath<ScheduleConfig, Int>,
        minute minutePath: WritableKeyPath<ScheduleConfig, Int>
    ) -> Binding<Date> {
        Binding(
            get: {
                let schedule = instance.schedule ?? ScheduleConfig()
                var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                comps.hour = schedule[keyPath: hourPath]
                comps.minute = schedule[keyPath: minutePath]
                return Calendar.current.date(from: comps) ?? Date()
            },
            set: { date in
                var s = instance.schedule ?? ScheduleConfig()
                s[keyPath: hourPath] = Calendar.current.component(.hour, from: date)
                s[keyPath: minutePath] = Calendar.current.component(.minute, from: date)
                instance.schedule = s
                appState.seedScheduleAfterEdit(for: instance)
                appState.saveConfig()
            }
        )
    }

    var body: some View {
        let issues = appState.validationIssues(for: instance)
        let issueTabs = Set(issues.map { InstanceEditorTab.tab(for: $0.id) })

        VStack(spacing: 0) {
            pinnedHeader(issues: issues, issueTabs: issueTabs)
            Divider()

            switch selectedTab {
            case .frame:
                frameAndGalleryTab
            case .photos:
                photosTab
            case .schedule:
                scheduleTab
            }
        }
        .sheet(isPresented: $showingAccountSheet) {
            AccountCredentialsSheet(
                instance: instance,
                appState: appState,
                email: $email,
                onCredentialsUpdated: {
                    if instance.sendToDevices {
                        loadDevices()
                    }
                    if instance.gallerySyncMode == .updateExisting {
                        loadGalleries()
                    }
                }
            )
        }
        .onAppear(perform: syncLocalFields)
        .onChange(of: instance.id) { _, _ in syncLocalFields() }
        .onChange(of: instance) { _, _ in
            appState.saveConfig()
        }
    }

    // MARK: - Pinned Header

    @ViewBuilder
    private func pinnedHeader(issues: [InstanceValidationIssue], issueTabs: Set<InstanceEditorTab>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Instance Name", text: $instance.name)
                        .font(.title3.weight(.semibold))
                        .textFieldStyle(.plain)
                    Text(headerSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Toggle("Enabled", isOn: $instance.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showValidationDetails.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(
                                issues.count == 1
                                    ? "1 item needed before this instance can sync"
                                    : "\(issues.count) items needed before this instance can sync"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            Spacer()
                            Image(systemName: showValidationDetails ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showValidationDetails {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(issues) { issue in
                                Button {
                                    let targetTab = InstanceEditorTab.tab(for: issue.id)
                                    selectedTab = targetTab
                                    if issue.id == "credentials" {
                                        showingAccountSheet = true
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Text("• \(issue.detail)")
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                        Spacer()
                                        Text("Go →")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.orange)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
                )
            }

            Picker("Section", selection: $selectedTab) {
                ForEach(InstanceEditorTab.allCases) { tab in
                    Text(issueTabs.contains(tab) ? "\(tab.title) ⚠" : tab.title)
                        .tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.background.opacity(0.6))
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        if let next = appState.nextScheduledSyncDate(for: instance) {
            parts.append("Next sync: \(next.formatted(date: .abbreviated, time: .shortened))")
        } else {
            parts.append("Schedule off")
        }
        if hasSelectedDevice, let devID = instance.deviceId {
            if let dev = availableDevices.first(where: { $0.id == devID }),
               let alias = dev.alias, !alias.isEmpty
            {
                parts.append(alias)
            } else {
                parts.append("Frame #\(devID)")
            }
        } else if instance.frameOrientation != .auto {
            parts.append(instance.frameOrientation == .landscape ? "Landscape" : "Portrait")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Tab 1: Frame & Gallery

    private var frameAndGalleryTab: some View {
        Form {
            Section("Meural Account") {
                if hasSavedCredentials {
                    LabeledContent("Account") {
                        HStack(spacing: 8) {
                            Text(email.isEmpty ? "Saved in Keychain" : email)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Label("Saved", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14), in: Capsule())
                                .fixedSize()
                            Button("Edit…") {
                                showingAccountSheet = true
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    LabeledContent("Account") {
                        Button("Set Up Account…") {
                            showingAccountSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Text("Save your Meural email and password in Keychain to load frames and galleries.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Frame") {
                Toggle("Show on Frame After Sync", isOn: $instance.sendToDevices)
                    .onChange(of: instance.sendToDevices) { _, enabled in
                        if enabled && availableDevices.isEmpty && hasSavedCredentials {
                            loadDevices()
                        }
                    }

                if instance.sendToDevices {
                    LabeledContent("Target Meural Frame") {
                        HStack(spacing: 6) {
                            Picker("Target Meural Frame", selection: $instance.deviceId) {
                                Text("None (Gallery Only)").tag(Int?.none)
                                ForEach(availableDevices) { device in
                                    Text(deviceDisplayLabel(device)).tag(Optional(device.id))
                                }
                                if let savedID = instance.deviceId,
                                   !availableDevices.contains(where: { $0.id == savedID })
                                {
                                    Text("Frame #\(savedID)").tag(Optional(savedID))
                                }
                            }
                            .labelsHidden()

                            if isLoadingDevices {
                                ProgressView().controlSize(.small)
                            } else {
                                Button {
                                    loadDevices()
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.borderless)
                                .disabled(!hasSavedCredentials)
                                .help("Load Meural frames from this account")
                            }
                        }
                    }
                    if let devicesLoadError {
                        Text(devicesLoadError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if instance.deviceId == nil && !isLoadingDevices {
                        Text(
                            availableDevices.isEmpty
                                ? "No frame selected — sync will update your Meural gallery only. Click refresh to pick a frame to display it automatically."
                                : "No frame selected — sync will update your Meural gallery only. Pick a frame to display it automatically."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Picker("Frame Orientation", selection: $instance.frameOrientation) {
                    if hasSelectedDevice {
                        ForEach(FrameOrientation.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    } else {
                        if instance.frameOrientation == .auto {
                            Text("Select Orientation (Required)").tag(FrameOrientation.auto)
                        }
                        Text(FrameOrientation.portrait.displayName).tag(FrameOrientation.portrait)
                        Text(FrameOrientation.landscape.displayName).tag(FrameOrientation.landscape)
                    }
                }
                if !hasSelectedDevice && instance.frameOrientation == .auto {
                    Text("Frame orientation is required when no Meural frame is selected. Choose Portrait or Landscape.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Gallery") {
                Picker("Gallery Mode", selection: $instance.gallerySyncMode) {
                    ForEach(GallerySyncMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: instance.gallerySyncMode) { _, mode in
                    if mode == .updateExisting && availableGalleries.isEmpty && hasSavedCredentials {
                        loadGalleries()
                    }
                }

                if instance.gallerySyncMode == .createAndDelete {
                    TextField("Gallery Name Template (:date:)", text: $instance.destinationAlbumName)
                        .multilineTextAlignment(.trailing)
                    if MeuralClient.galleryTemplateRegex(for: instance.destinationAlbumName) == nil {
                        Text("Template should include at least 3 static characters (e.g. \"Family Photos - :date:\") so old galleries can be identified safely.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Toggle("Randomize Gallery Name Suffix", isOn: $instance.randomizeGalleryName)
                } else {
                    LabeledContent("Target Meural Gallery") {
                        HStack(spacing: 6) {
                            Picker("Target Meural Gallery", selection: $instance.targetGalleryId) {
                                Text("None (Select a Gallery)").tag(Int?.none)
                                ForEach(availableGalleries) { gallery in
                                    Text("\(gallery.name) (#\(gallery.id))").tag(Optional(gallery.id))
                                }
                                if let savedID = instance.targetGalleryId,
                                   !availableGalleries.contains(where: { $0.id == savedID })
                                {
                                    Text("Gallery #\(savedID)").tag(Optional(savedID))
                                }
                            }
                            .labelsHidden()

                            if isLoadingGalleries {
                                ProgressView().controlSize(.small)
                            } else {
                                Button {
                                    loadGalleries()
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.borderless)
                                .disabled(!hasSavedCredentials)
                                .help("Load Meural galleries from this account")
                            }
                        }
                    }
                    if let galleriesLoadError {
                        Text(galleriesLoadError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if instance.targetGalleryId == nil && !isLoadingGalleries {
                        Text(
                            availableGalleries.isEmpty
                                ? "Click refresh to load your Meural galleries and choose which gallery to update."
                                : "Select an existing Meural gallery to replace its photos on each sync."
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Photos

    private var photosTab: some View {
        Form {
            Section("Photo Source") {
                Picker("Selection Mode", selection: $instance.photoSelectionMode) {
                    ForEach(PhotoSelectionMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                LabeledContent("Photo Count") {
                    HStack(spacing: 6) {
                        Text("\(instance.photoCount)")
                            .monospacedDigit()
                        Stepper("", value: $instance.photoCount, in: 1...500, step: 5)
                            .labelsHidden()
                    }
                }

                if instance.photoSelectionMode == .people {
                    PeopleChipsEditor(
                        title: "Include People",
                        emptyPlaceholder: "Any person",
                        tint: .accentColor,
                        selectedPeople: Binding(
                            get: { instance.people.include },
                            set: { newList in
                                instance.people.include = newList
                                let included = Set(newList.map { $0.lowercased() })
                                instance.people.exclude.removeAll { included.contains($0.lowercased()) }
                            }
                        ),
                        availablePeople: appState.availablePeople
                    )

                    PeopleChipsEditor(
                        title: "Exclude People",
                        emptyPlaceholder: "None",
                        tint: .orange,
                        selectedPeople: Binding(
                            get: { instance.people.exclude },
                            set: { newList in
                                instance.people.exclude = newList
                                let excluded = Set(newList.map { $0.lowercased() })
                                instance.people.include.removeAll { excluded.contains($0.lowercased()) }
                            }
                        ),
                        availablePeople: appState.availablePeople
                    )

                    if appState.availablePeople.isEmpty && !appState.hasFullDiskAccess {
                        HStack(spacing: 8) {
                            Image(systemName: "person.2.slash")
                                .foregroundStyle(.orange)
                            Text("Grant Full Disk Access to pick from your Apple Photos People list.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Set Up…") {
                                DockVisibilityManager.shared.showInDockAndActivate()
                                openWindow(id: "permissions")
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    LabeledContent("Photos Album") {
                        HStack(spacing: 6) {
                            Picker(
                                "Photos Album",
                                selection: Binding<String?>(
                                    get: { instance.sourceAlbumIdentifier },
                                    set: { newID in
                                        instance.sourceAlbumIdentifier = newID
                                        if let newID,
                                           let album = appState.availableAlbums.first(where: { $0.id == newID })
                                        {
                                            instance.sourceAlbumName = album.title
                                        } else if newID == nil {
                                            instance.sourceAlbumName = nil
                                        }
                                    }
                                )
                            ) {
                                Text("None (Select an Album)").tag(String?.none)
                                ForEach(appState.availableAlbums) { album in
                                    Text("\(album.title) (\(album.estimatedCount))").tag(Optional(album.id))
                                }
                                if let savedID = instance.sourceAlbumIdentifier,
                                   !appState.availableAlbums.contains(where: { $0.id == savedID })
                                {
                                    Text(instance.sourceAlbumName ?? savedID).tag(Optional(savedID))
                                }
                            }
                            .labelsHidden()

                            Button {
                                appState.refreshPermissions()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .help("Reload albums from Apple Photos")
                        }
                    }
                    if instance.sourceAlbumIdentifier == nil && (instance.sourceAlbumName?.isEmpty ?? true) {
                        Text(
                            appState.availableAlbums.isEmpty
                                ? "Grant Photos access or click refresh to load your Apple Photos albums."
                                : "Select an Apple Photos album to sync photos from."
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }

            Section("Excluded Photos") {
                HStack {
                    Button("Choose Photos to Exclude…") { exclusionTab = .matches }
                    Button("Show Excluded (\(instance.excludedPhotoIdentifiers.count))") { exclusionTab = .excluded }
                }
                .sheet(item: $exclusionTab) { tab in
                    PhotoExclusionPicker(instance: $instance, albums: appState.availableAlbums, initialTab: tab)
                }
                Text("Browse photos matching this instance’s filters. Exclusions apply to future syncs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Similar Photos") {
                Toggle("One Best Shot per Moment", isOn: $instance.bestShotPerMoment)
                Text("When several similar photos were taken moments apart, sync only the best one. Favorites come first, then clear faces and image quality. If there aren’t enough different moments, the gallery has fewer photos.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Captions & Fine-Tuning") {
                Picker("Caption Date Format", selection: $instance.captionDateFormat) {
                    ForEach(CaptionDateFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }

                DisclosureGroup(isExpanded: $showFineTuning) {
                    LabeledContent("Min Curation Score") {
                        HStack(spacing: 8) {
                            Slider(
                                value: Binding(
                                    get: { instance.photoScoreCurationMin ?? 0.5 },
                                    set: { instance.photoScoreCurationMin = $0 }
                                ),
                                in: 0...1,
                                step: 0.05
                            )
                            .frame(maxWidth: 170)
                            Text(String(format: "%.2f", instance.photoScoreCurationMin ?? 0.5))
                                .monospacedDigit()
                                .frame(width: 38, alignment: .trailing)
                        }
                    }

                    LabeledContent("On This Day Percent") {
                        HStack(spacing: 6) {
                            Text("\(instance.onThisDayPercent ?? 0)%")
                                .monospacedDigit()
                            Stepper(
                                "",
                                value: Binding(
                                    get: { instance.onThisDayPercent ?? 0 },
                                    set: {
                                        instance.onThisDayPercent = $0
                                        instance.onThisDayCount = nil
                                    }
                                ),
                                in: 0...100,
                                step: 5
                            )
                            .labelsHidden()
                        }
                    }

                    LabeledContent("On This Day Window") {
                        HStack(spacing: 6) {
                            Text("±\(instance.onThisDayWindowDays) day(s)")
                                .monospacedDigit()
                            Stepper("", value: $instance.onThisDayWindowDays, in: 0...14)
                                .labelsHidden()
                        }
                    }
                } label: {
                    HStack {
                        Text("Fine-Tuning")
                        Spacer()
                        Text(fineTuningSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var fineTuningSummary: String {
        let score = String(format: "%.2f", instance.photoScoreCurationMin ?? 0.5)
        let otd = instance.onThisDayPercent ?? 0
        if otd > 0 {
            return "Score ≥ \(score) · On This Day \(otd)% ±\(instance.onThisDayWindowDays)d"
        }
        return "Score ≥ \(score) · On This Day off"
    }

    // MARK: - Tab 3: Schedule

    private var scheduleTab: some View {
        Form {
            Section("Sync Schedule") {
                Toggle(
                    "Enable Scheduled Sync",
                    isOn: Binding(
                        get: { instance.schedule?.enabled ?? false },
                        set: { enabled in
                            var s = instance.schedule ?? ScheduleConfig(enabled: enabled)
                            s.enabled = enabled
                            instance.schedule = s
                            if enabled {
                                appState.seedScheduleAfterEdit(for: instance)
                            }
                            appState.saveConfig()
                        }
                    )
                )

                if instance.schedule?.enabled == true {
                    let schedule = instance.schedule ?? ScheduleConfig()

                    Picker(
                        "Frequency",
                        selection: Binding(
                            get: { schedule.frequency },
                            set: { newFreq in
                                var s = instance.schedule ?? ScheduleConfig()
                                s.frequency = newFreq
                                instance.schedule = s
                                appState.seedScheduleAfterEdit(for: instance)
                                appState.saveConfig()
                            }
                        )
                    ) {
                        ForEach(SyncFrequency.allCases) { freq in
                            Text(freq.displayName).tag(freq)
                        }
                    }

                    if schedule.frequency == .hourly {
                        LabeledContent("Interval") {
                            HStack(spacing: 6) {
                                Text("Every \(schedule.intervalHours) \(schedule.intervalHours == 1 ? "hour" : "hours")")
                                    .monospacedDigit()
                                Stepper(
                                    "",
                                    value: Binding(
                                        get: { schedule.intervalHours },
                                        set: { newVal in
                                            var s = instance.schedule ?? ScheduleConfig()
                                            s.intervalHours = newVal
                                            instance.schedule = s
                                            appState.seedScheduleAfterEdit(for: instance)
                                            appState.saveConfig()
                                        }
                                    ),
                                    in: 1...24
                                )
                                .labelsHidden()
                            }
                        }
                    } else if schedule.frequency == .daily {
                        LabeledContent("Timing") {
                            Picker(
                                "Timing",
                                selection: Binding(
                                    get: { schedule.dailyTiming },
                                    set: { newTiming in
                                        var s = instance.schedule ?? ScheduleConfig()
                                        s.dailyTiming = newTiming
                                        instance.schedule = s
                                        appState.seedScheduleAfterEdit(for: instance)
                                        appState.saveConfig()
                                    }
                                )
                            ) {
                                ForEach(DailyTiming.allCases) { timing in
                                    Text(timing.displayName).tag(timing)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }

                        if schedule.dailyTiming == .atTime {
                            DatePicker(
                                "Sync Time",
                                selection: scheduleTimeBinding(
                                    hour: \.hour,
                                    minute: \.minute
                                ),
                                displayedComponents: .hourAndMinute
                            )
                        } else if schedule.dailyTiming == .window {
                            LabeledContent("Allowed Hours") {
                                HStack(spacing: 6) {
                                    DatePicker(
                                        "From",
                                        selection: scheduleTimeBinding(
                                            hour: \.windowStartHour,
                                            minute: \.windowStartMinute
                                        ),
                                        displayedComponents: .hourAndMinute
                                    )
                                    .labelsHidden()

                                    Text("to")
                                        .foregroundStyle(.secondary)

                                    DatePicker(
                                        "Until",
                                        selection: scheduleTimeBinding(
                                            hour: \.windowEndHour,
                                            minute: \.windowEndMinute
                                        ),
                                        displayedComponents: .hourAndMinute
                                    )
                                    .labelsHidden()

                                    if schedule.isOvernightWindow {
                                        Text("next day")
                                            .font(.caption2)
                                            .foregroundStyle(.blue)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.blue.opacity(0.14), in: Capsule())
                                    }
                                }
                            }
                        }

                        Text(dailyScheduleCaption(for: schedule))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        DatePicker(
                            "Sync Time",
                            selection: scheduleTimeBinding(
                                hour: \.hour,
                                minute: \.minute
                            ),
                            displayedComponents: .hourAndMinute
                        )

                        LabeledContent("Days") {
                            WeekdayPicker(
                                selectedWeekdays: Binding(
                                    get: { Set(schedule.weekdays) },
                                    set: { newSet in
                                        var s = instance.schedule ?? ScheduleConfig()
                                        let sorted = Array(newSet).sorted()
                                        s.weekdays = sorted.isEmpty ? [Calendar.current.component(.weekday, from: Date())] : sorted
                                        instance.schedule = s
                                        appState.seedScheduleAfterEdit(for: instance)
                                        appState.saveConfig()
                                    }
                                )
                            )
                        }
                    }

                    if let next = appState.nextScheduledSyncDate(for: instance) {
                        LabeledContent("Next Scheduled Sync") {
                            Text(next.formatted(date: .abbreviated, time: .shortened))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private func syncLocalFields() {
        email = appState.loadEmail(for: instance)
        availableDevices = []
        devicesLoadError = nil
        availableGalleries = []
        galleriesLoadError = nil
        showValidationDetails = false
        if instance.sendToDevices && hasSavedCredentials {
            loadDevices()
        }
        if instance.gallerySyncMode == .updateExisting && hasSavedCredentials {
            loadGalleries()
        }
    }

    private func loadDevices() {
        guard hasSavedCredentials, !isLoadingDevices else { return }
        let targetInstance = instance
        isLoadingDevices = true
        devicesLoadError = nil
        Task {
            do {
                let fetched = try await appState.fetchDevices(for: targetInstance)
                if instance.id == targetInstance.id {
                    availableDevices = fetched
                    if instance.deviceId == nil, fetched.count == 1 {
                        instance.deviceId = fetched[0].id
                    }
                }
            } catch {
                if instance.id == targetInstance.id {
                    devicesLoadError = "Could not load frames: \(error.localizedDescription)"
                }
            }
            if instance.id == targetInstance.id {
                isLoadingDevices = false
            }
        }
    }

    private func loadGalleries() {
        guard hasSavedCredentials, !isLoadingGalleries else { return }
        let targetInstance = instance
        isLoadingGalleries = true
        galleriesLoadError = nil
        Task {
            do {
                let fetched = try await appState.fetchGalleries(for: targetInstance)
                if instance.id == targetInstance.id {
                    availableGalleries = fetched.sorted { $0.id > $1.id }
                }
            } catch {
                if instance.id == targetInstance.id {
                    galleriesLoadError = "Could not load galleries: \(error.localizedDescription)"
                }
            }
            if instance.id == targetInstance.id {
                isLoadingGalleries = false
            }
        }
    }

    private func dailyScheduleCaption(for schedule: ScheduleConfig) -> String {
        switch schedule.dailyTiming {
        case .anytime:
            return "Syncs once a day at the first chance (launch, wake, or midnight). If a sync fails, it retries after 5 min, 15 min, then hourly until one succeeds. Manual syncs also count."
        case .atTime:
            let timeStr = formattedTime(hour: schedule.hour, minute: schedule.minute)
            return "Syncs once a day starting at \(timeStr), or when your Mac next wakes. If a sync fails, it retries after 5 min, 15 min, then hourly until one succeeds. Manual syncs also count."
        case .window:
            if schedule.isAllDayWindow {
                return "Start and end times match, so syncing is allowed all day. Retries after 5 min, 15 min, then hourly until one succeeds."
            }
            let fromStr = formattedTime(hour: schedule.windowStartHour, minute: schedule.windowStartMinute)
            let untilStr = formattedTime(hour: schedule.windowEndHour, minute: schedule.windowEndMinute)
            let range = schedule.isOvernightWindow
                ? "\(fromStr) to \(untilStr) the next day"
                : "\(fromStr) to \(untilStr)"
            return "Syncs once a day between \(range). If a sync fails, it retries after 5 min, 15 min, then hourly until one succeeds or the window closes. Manual syncs inside the window also count."
        }
    }

    private func formattedTime(hour: Int, minute: Int) -> String {
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour
        comps.minute = minute
        let date = Calendar.current.date(from: comps) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func deviceDisplayLabel(_ device: MeuralDevice) -> String {
        let name = device.alias?.isEmpty == false ? device.alias! : "Frame #\(device.id)"
        if let orientation = device.parsedOrientation {
            return "\(name) (\(orientation.displayName) · #\(device.id))"
        }
        return "\(name) (#\(device.id))"
    }
}

// MARK: - Account Credentials Sheet

private struct AccountCredentialsSheet: View {
    let instance: InstanceConfig
    @Bindable var appState: AppState
    @Binding var email: String
    let onCredentialsUpdated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var isTesting = false
    @State private var testStatus: (message: String, isError: Bool, isSuccess: Bool)?

    private var hasSavedCredentials: Bool {
        appState.hasCredentials(for: instance)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Meural Account — \(instance.name)")
                    .font(.headline)
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            Form {
                Section("Keychain Credentials") {
                    TextField("Email", text: $email)
                        .multilineTextAlignment(.trailing)

                    LabeledContent("Password") {
                        HStack(spacing: 8) {
                            SecureField(
                                "",
                                text: $password,
                                prompt: Text(hasSavedCredentials ? "Enter new password to replace" : "Enter password")
                            )
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)

                            if hasSavedCredentials && password.isEmpty {
                                Label("Saved", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.14), in: Capsule())
                                    .fixedSize()
                            }
                        }
                    }

                    HStack {
                        Button("Save Credentials") {
                            do {
                                try appState.saveCredentials(for: instance, email: email, password: password)
                                password = ""
                                testStatus = ("Saved to macOS Keychain.", false, true)
                                onCredentialsUpdated()
                            } catch {
                                testStatus = (error.localizedDescription, true, false)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(email.isEmpty || password.isEmpty)

                        Button("Test Connection") {
                            isTesting = true
                            testStatus = nil
                            Task {
                                let res = await appState.testConnection(for: instance)
                                switch res {
                                case .success(let count):
                                    testStatus = ("Connected! Found \(count) device(s).", false, true)
                                    onCredentialsUpdated()
                                case .failure(let err):
                                    testStatus = ("Failed: \(err.localizedDescription)", true, false)
                                }
                                isTesting = false
                            }
                        }
                        .disabled(isTesting || !hasSavedCredentials)

                        if isTesting {
                            ProgressView().controlSize(.small)
                        }
                    }

                    if let status = testStatus {
                        Text(status.message)
                            .font(.caption)
                            .foregroundStyle(status.isError ? Color.red : (status.isSuccess ? Color.green : Color.secondary))
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 440, height: 270)
    }
}

// MARK: - People Chips Editor

private struct PeopleChipsEditor: View {
    let title: String
    let emptyPlaceholder: String
    let tint: Color
    @Binding var selectedPeople: [String]
    let availablePeople: [String]

    @State private var showingAddPopover = false
    @State private var searchText = ""

    private var knownLowercased: Set<String> {
        Set(availablePeople.map { $0.lowercased() })
    }

    private var filteredSuggestions: [String] {
        let selectedLower = Set(selectedPeople.map { $0.lowercased() })
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return availablePeople.filter { person in
            guard !selectedLower.contains(person.lowercased()) else { return false }
            if query.isEmpty { return true }
            return person.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                if selectedPeople.isEmpty {
                    Text(emptyPlaceholder)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    searchText = ""
                    showingAddPopover = true
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(.caption)
                }
                .controlSize(.small)
                .popover(isPresented: $showingAddPopover, arrowEdge: .bottom) {
                    addPersonPopover
                }
            }

            if !selectedPeople.isEmpty {
                ChipFlowLayout(spacing: 6) {
                    ForEach(selectedPeople, id: \.self) { person in
                        let isUnknown = !availablePeople.isEmpty && !knownLowercased.contains(person.lowercased())
                        let chipColor: Color = isUnknown ? .orange : tint
                        HStack(spacing: 4) {
                            if isUnknown {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                            }
                            Text(person)
                                .font(.caption)
                                .lineLimit(1)
                            Button {
                                selectedPeople.removeAll { $0 == person }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .help("Remove \(person)")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(chipColor)
                        .background(chipColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(chipColor.opacity(0.3), lineWidth: 1))
                        .help(isUnknown ? "'\(person)' was not found in your Apple Photos People list" : person)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var addPersonPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search or type a name…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    addCustomIfNeeded()
                }

            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !filteredSuggestions.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredSuggestions, id: \.self) { person in
                            Button {
                                addPerson(person)
                            } label: {
                                HStack {
                                    Text(person)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 180)
            } else if trimmed.isEmpty {
                Text(
                    availablePeople.isEmpty
                        ? "Type a person's full name and press Return."
                        : "All people from Photos are already added."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
            }

            if !trimmed.isEmpty && !selectedPeople.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                Divider()
                Button {
                    addPerson(trimmed)
                } label: {
                    Label("Add \"\(trimmed)\"", systemImage: "plus.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(width: 240)
    }

    private func addCustomIfNeeded() {
        if let exact = filteredSuggestions.first(where: { $0.caseInsensitiveCompare(searchText.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame }) {
            addPerson(exact)
        } else if filteredSuggestions.count == 1 {
            addPerson(filteredSuggestions[0])
        } else {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                addPerson(trimmed)
            }
        }
    }

    private func addPerson(_ person: String) {
        let trimmed = person.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !selectedPeople.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            selectedPeople.append(trimmed)
        }
        searchText = ""
    }
}

private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, x), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct ScheduleAndPermissionsTab: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("Permissions") {
                LabeledContent("Photos Library (PhotoKit)") {
                    HStack {
                        Image(systemName: photoStatusIcon)
                            .foregroundStyle(photoStatusColor)
                        Text(photoStatusText)
                        if appState.photoAuthStatus == .notDetermined {
                            Button("Request Access") {
                                appState.requestPhotoAccess()
                            }
                        } else {
                            Button("Open Settings") {
                                appState.openPhotosPrivacySettings()
                            }
                        }
                    }
                }

                LabeledContent("Full Disk Access (Optional — People)") {
                    HStack {
                        Image(systemName: appState.hasFullDiskAccess ? "checkmark.circle.fill" : "info.circle")
                            .foregroundStyle(appState.hasFullDiskAccess ? .green : .secondary)
                        Text(appState.hasFullDiskAccess ? "Granted" : "Not Granted (only needed for People filters/captions)")
                            .font(.caption)
                            .foregroundStyle(appState.hasFullDiskAccess ? .primary : .secondary)
                        Button("Open Settings") {
                            appState.openFullDiskAccessSettings()
                        }
                    }
                }

                HStack {
                    Button("Guided Permissions Setup…") {
                        DockVisibilityManager.shared.showInDockAndActivate()
                        openWindow(id: "permissions")
                    }
                    Button("Refresh Status") {
                        appState.refreshPermissions()
                    }
                }
            }

            Section("Startup") {
                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { appState.launchAtLoginEnabled },
                        set: { appState.setLaunchAtLogin($0) }
                    )
                )
                Text("Sync schedules are configured per instance in the Instances tab.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Updates") {
                LabeledContent("Version") {
                    Text(appState.updater.appVersionString)
                        .foregroundStyle(.secondary)
                }

                if appState.updater.isConfigured {
                    Toggle(
                        "Automatically Check for Updates",
                        isOn: Binding(
                            get: { appState.updater.automaticallyChecksForUpdates },
                            set: { appState.updater.automaticallyChecksForUpdates = $0 }
                        )
                    )

                    Button("Check for Updates…") {
                        appState.updater.checkForUpdates()
                    }
                    .disabled(!appState.updater.canCheckForUpdates)
                } else {
                    Text("Automatic updates are enabled in signed GitHub Release builds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            appState.refreshPermissions()
            appState.refreshLaunchAtLogin()
        }
    }

    private var photoStatusIcon: String {
        switch appState.photoAuthStatus {
        case .authorized: return "checkmark.circle.fill"
        case .limited: return "exclamationmark.circle.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var photoStatusColor: Color {
        switch appState.photoAuthStatus {
        case .authorized: return .green
        case .limited: return .yellow
        default: return .orange
        }
    }

    private var photoStatusText: String {
        switch appState.photoAuthStatus {
        case .authorized: return "Authorized"
        case .limited: return "Limited Access"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        case .notDetermined: return "Not Requested"
        @unknown default: return "Unknown"
        }
    }
}

private struct WeekdayPicker: View {
    @Binding var selectedWeekdays: Set<Int>

    private let days: [(id: Int, label: String, fullName: String)] = [
        (1, "S", "Sunday"),
        (2, "M", "Monday"),
        (3, "T", "Tuesday"),
        (4, "W", "Wednesday"),
        (5, "T", "Thursday"),
        (6, "F", "Friday"),
        (7, "S", "Saturday"),
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(days, id: \.id) { day in
                let isSelected = selectedWeekdays.contains(day.id)
                Button {
                    var updated = selectedWeekdays
                    if isSelected {
                        if updated.count > 1 {
                            updated.remove(day.id)
                        }
                    } else {
                        updated.insert(day.id)
                    }
                    selectedWeekdays = updated
                } label: {
                    Text(day.label)
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 24)
                        .background(
                            isSelected ? Color.accentColor : Color.secondary.opacity(0.18),
                            in: Circle()
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(day.fullName)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

private struct CaptionPreviewTab: View {
    @State private var peopleText = "Alice Smith, Bob Jones, Jane Doe"
    @State private var placeText = "Space Mountain, Magic Kingdom Park"
    @State private var dateFormat: CaptionDateFormat = .medium
    @State private var previewImage: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("People (comma-separated)", text: $peopleText)
                TextField("Location", text: $placeText)
                Picker("Date", selection: $dateFormat) {
                    ForEach(CaptionDateFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 160)
            }
            .textFieldStyle(.roundedBorder)

            if let previewImage {
                Image(nsImage: previewImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
            } else {
                Spacer()
            }
        }
        .padding()
        .onAppear(perform: renderPreview)
        .onChange(of: peopleText) { _, _ in renderPreview() }
        .onChange(of: placeText) { _, _ in renderPreview() }
        .onChange(of: dateFormat) { _, _ in renderPreview() }
    }

    private func renderPreview() {
        let width = 1080
        let height = 540
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return }

        // Soft gradient backdrop so the translucent caption panel is easy to inspect
        let colors = [
            CGColor(srgbRed: 0.16, green: 0.32, blue: 0.56, alpha: 1),
            CGColor(srgbRed: 0.34, green: 0.54, blue: 0.72, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        }
        guard let base = ctx.makeImage() else { return }

        let persons = peopleText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let photo = PhotoMetadata(
            uuid: "preview",
            date: Date(),
            width: width,
            height: height,
            persons: persons,
            placeName: placeText
        )
        if let (rendered, _) = try? ImageProcessor.addCaption(to: base, photo: photo, dateFormat: dateFormat) {
            previewImage = NSImage(cgImage: rendered, size: NSSize(width: width, height: height))
        }
    }
}
