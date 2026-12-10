import AppKit
import MeuralSyncCore
import Photos
import SwiftUI

struct MenuBarView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MeuralSync")
                        .font(.headline)
                    headerSubtitle
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let updateVer = appState.updater.availableUpdateVersion, appState.updater.isConfigured {
                    Button {
                        appState.updater.checkForUpdates()
                    } label: {
                        Label("v\(updateVer)", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(!appState.updater.canCheckForUpdates)
                    .help("MeuralSync \(updateVer) is available — click to review and install")
                }
                Menu {
                    if appState.updater.isConfigured {
                        Button(
                            appState.updater.availableUpdateVersion.map { "Install Update v\($0)…" }
                                ?? "Check for Updates…"
                        ) {
                            appState.updater.checkForUpdates()
                        }
                        .disabled(!appState.updater.canCheckForUpdates)
                        Divider()
                    }
                    Button("Quit MeuralSync") {
                        NSApplication.shared.terminate(nil)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Updates and Quit")
            }

            // Global permission banners
            let needsPhotos = !appState.isPhotoAccessGranted && !appState.isVerifyingPhotoAccess
            let needsFDA = appState.needsFullDiskAccessForPeople

            if needsPhotos && needsFDA {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(.orange)
                    Text("Photos & Full Disk Access needed.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Set Up…") {
                        DockVisibilityManager.shared.showInDockAndActivate()
                        openWindow(id: "permissions")
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            } else if needsPhotos {
                HStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(
                        appState.photoAuthStatus == .notDetermined
                            ? "Photos Library access is required to sync."
                            : "Photos Library access is off."
                    )
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if appState.photoAuthStatus == .notDetermined {
                        Button("Grant") {
                            appState.requestPhotoAccess()
                        }
                        .controlSize(.small)
                    } else {
                        Button("Set Up…") {
                            DockVisibilityManager.shared.showInDockAndActivate()
                            openWindow(id: "permissions")
                        }
                        .controlSize(.small)
                    }
                }
                .padding(8)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            } else if appState.photoAuthStatus == .limited {
                HStack(spacing: 8) {
                    Image(systemName: "photo.badge.checkmark")
                        .foregroundStyle(.yellow)
                    Text("Limited Photos access; only selected photos can sync.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Set Up…") {
                        DockVisibilityManager.shared.showInDockAndActivate()
                        openWindow(id: "permissions")
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            if !needsPhotos && needsFDA {
                HStack(spacing: 8) {
                    Image(systemName: "person.2.slash")
                        .foregroundStyle(.orange)
                    Text("Full Disk Access needed for People.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Set Up…") {
                        DockVisibilityManager.shared.showInDockAndActivate()
                        openWindow(id: "permissions")
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = appState.lastError {
                HStack(alignment: .top, spacing: 6) {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                    Spacer(minLength: 4)
                    Button {
                        appState.lastError = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss error")
                }
                .padding(8)
                .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            // Per-instance rows
            if appState.config.instances.isEmpty {
                VStack(spacing: 8) {
                    Text("No frames configured yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Open Settings…") {
                        DockVisibilityManager.shared.showInDockAndActivate()
                        openSettings()
                    }
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                VStack(spacing: 7) {
                    ForEach(appState.config.instances) { instance in
                        instanceRow(for: instance)
                    }
                }
            }

            Divider()

            // Bottom action bar
            HStack(spacing: 6) {
                let readyCount = appState.readyInstances.count
                if appState.isSyncing && readyCount == 0 {
                    Button {
                        appState.cancelAllSyncs()
                    } label: {
                        Text(appState.syncingInstanceIDs.count > 1 ? "Cancel All" : "Cancel Sync")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        appState.startSyncAllReady()
                    } label: {
                        Text(readyCount > 0 ? "Sync All Ready (\(readyCount))" : "Sync All")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(readyCount == 0)
                }

                Button {
                    DockVisibilityManager.shared.showInDockAndActivate()
                    openWindow(id: "galleries")
                } label: {
                    Image(systemName: "photo.on.rectangle.angled")
                }
                .help("Open Meural Galleries")

                Button {
                    DockVisibilityManager.shared.showInDockAndActivate()
                    openWindow(id: "logs")
                } label: {
                    Image(systemName: "doc.text")
                }
                .help("Open Sync Logs")

                Button {
                    DockVisibilityManager.shared.showInDockAndActivate()
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("Open Settings…")
            }
        }
        .padding(14)
        .frame(width: 380)
        .onAppear {
            appState.refreshPermissions()
        }
    }

    @ViewBuilder
    private var headerSubtitle: some View {
        let activeCount = appState.syncingInstanceIDs.count
        if activeCount > 0 {
            Text(activeCount == 1 ? "Syncing 1 instance…" : "Syncing \(activeCount) instances…")
        } else if let next = appState.nextScheduledSyncSummary {
            Text("Next auto-sync: \(next.date.formatted(date: .abbreviated, time: .shortened)) (\(next.instanceName))")
                .lineLimit(1)
        } else if let last = appState.lastSyncDate {
            Text("Last synced \(last.formatted(date: .abbreviated, time: .shortened))")
        } else {
            Text("Ready")
        }
    }

    @ViewBuilder
    private func instanceRow(for instance: InstanceConfig) -> some View {
        let isRunning = appState.isSyncing(instance)
        let progress = appState.progress(for: instance)
        let record = appState.syncRecord(for: instance)
        let issues = appState.validationIssues(for: instance)
        let pendingPush = appState.pendingDevicePushes.first(where: { $0.instance.id == instance.id })
        let isRetryingPush = appState.retryingPushInstanceIDs.contains(instance.storageKey)
        let hasWarning = instance.enabled && (!issues.isEmpty || pendingPush != nil)
        let hasError = instance.enabled && record.lastError != nil && !isRunning

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                statusIndicator(
                    enabled: instance.enabled,
                    isRunning: isRunning,
                    hasError: hasError,
                    hasWarning: hasWarning
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(instance.name.isEmpty ? "Untitled" : instance.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if !instance.enabled {
                            Text("Disabled")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if isRunning, let progress {
                        Text(progress.phase)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if instance.enabled, let firstIssue = issues.first {
                        let extra = issues.count > 1 ? " (+\(issues.count - 1) more)" : ""
                        Text("Setup needed: \(firstIssue.shortLabel)\(extra)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else if hasError, let err = record.lastError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    } else if let pending = pendingPush {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text("Push failed for '\(pending.push.galleryName)'")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    } else {
                        Text(idleSubtitle(for: instance, record: record))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if isRunning {
                    Button {
                        appState.cancelSync(instanceID: instance.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .controlSize(.small)
                    .help("Cancel sync for \(instance.name)")
                } else if instance.enabled && !issues.isEmpty {
                    Button("Fix") {
                        appState.selectedSettingsInstanceID = instance.id
                        DockVisibilityManager.shared.showInDockAndActivate()
                        openSettings()
                    }
                    .controlSize(.small)
                } else if hasError {
                    HStack(spacing: 4) {
                        Button("Logs") {
                            DockVisibilityManager.shared.showInDockAndActivate()
                            openWindow(id: "logs")
                        }
                        .controlSize(.small)

                        Button {
                            appState.startSync(instance: instance)
                        } label: {
                            Image(systemName: "play.fill")
                        }
                        .controlSize(.small)
                        .disabled(!appState.canSync(instance))
                        .help("Sync \(instance.name) now")
                    }
                } else if let pending = pendingPush {
                    if isRetryingPush {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Menu("Retry") {
                            Button {
                                appState.startSync(instance: instance)
                            } label: {
                                Label("Run Full Sync", systemImage: "play.fill")
                            }
                            .disabled(!appState.canSync(instance))

                            Button {
                                appState.clearPendingDevicePush(for: instance)
                            } label: {
                                Label("Dismiss Failed Push", systemImage: "xmark.circle")
                            }
                        } primaryAction: {
                            appState.retryDevicePush(for: instance)
                        }
                        .menuStyle(.button)
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(isRunning || appState.isMutatingGalleries)
                        .help("Retry sending '\(pending.push.galleryName)' to frame")
                    }
                } else {
                    Button {
                        appState.startSync(instance: instance)
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .controlSize(.small)
                    .disabled(!appState.canSync(instance))
                    .help("Sync \(instance.name) now")
                }
            }

            if isRunning, let progress, progress.total > 0 {
                ProgressView(value: progress.fractionCompleted)
                    .progressViewStyle(.linear)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            rowBackground(hasError: hasError, hasWarning: hasWarning),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(rowBorder(hasError: hasError, hasWarning: hasWarning), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func statusIndicator(enabled: Bool, isRunning: Bool, hasError: Bool, hasWarning: Bool) -> some View {
        if isRunning {
            ProgressView()
                .controlSize(.small)
                .frame(width: 12, height: 12)
        } else if !enabled {
            Circle()
                .fill(Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
        } else if hasError {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
        } else if hasWarning {
            Circle()
                .fill(Color.orange)
                .frame(width: 8, height: 8)
        } else {
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
        }
    }

    private func rowBackground(hasError: Bool, hasWarning: Bool) -> Color {
        if hasError { return Color.red.opacity(0.08) }
        if hasWarning { return Color.orange.opacity(0.08) }
        return Color.secondary.opacity(0.07)
    }

    private func rowBorder(hasError: Bool, hasWarning: Bool) -> Color {
        if hasError { return Color.red.opacity(0.28) }
        if hasWarning { return Color.orange.opacity(0.28) }
        return Color.secondary.opacity(0.14)
    }

    private func idleSubtitle(for instance: InstanceConfig, record: InstanceSyncRecord) -> String {
        var parts: [String] = []
        if let lastSync = record.lastSyncDate {
            let rel = RelativeDateTimeFormatter()
            rel.unitsStyle = .abbreviated
            let timeStr = rel.localizedString(for: lastSync, relativeTo: Date())
            if let count = record.lastSyncedPhotoCount {
                parts.append("Synced \(timeStr) · \(count) photos")
            } else {
                parts.append("Synced \(timeStr)")
            }
        } else {
            parts.append("Not synced yet")
        }

        if let next = appState.nextScheduledSyncDate(for: instance) {
            parts.append("Next \(next.formatted(date: .omitted, time: .shortened))")
        } else if instance.enabled {
            parts.append("Manual")
        }

        return parts.joined(separator: " · ")
    }
}
