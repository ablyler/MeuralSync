import AppKit
import MeuralSyncCore
import SwiftUI

/// Guided setup window for granting macOS Photos Library access and optional
/// Full Disk Access (needed for Apple Photos People filtering/captions).
///
/// Stays open alongside System Settings so users can drag `MeuralSync.app`
/// directly into the Full Disk Access list, and auto-polls permission status
/// so checkmarks update live without manual refreshes.
struct PermissionsSetupView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private var allRequiredGranted: Bool {
        appState.photoAuthStatus == .authorized
            && (!appState.needsFullDiskAccessForPeople || appState.hasFullDiskAccess)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions Setup")
                        .font(.title3.weight(.semibold))
                    Text("Grant access once—signed updates will keep these permissions automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Step 1: Photos Library
            photosCard

            // Step 2: Full Disk Access (People)
            fullDiskAccessCard

            Spacer(minLength: 0)

            // Footer
            HStack {
                if allRequiredGranted {
                    Label("All required permissions granted!", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.green)
                } else {
                    Text("Status updates automatically as you change System Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(allRequiredGranted ? "Done" : "Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            appState.refreshPermissions()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { break }
                appState.refreshPermissions()
            }
        }
    }

    // MARK: - Photos Library Card

    private var photosCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: photosIcon)
                    .foregroundStyle(photosColor)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 1) {
                    Text("1. Photos Library")
                        .font(.headline)
                    Text(photosSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                statusBadge(granted: appState.photoAuthStatus == .authorized, label: photosBadgeText)
            }

            if appState.photoAuthStatus != .authorized {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if appState.photoAuthStatus == .notDetermined {
                            Button("Grant Photos Access") {
                                appState.requestPhotoAccess()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Button("Open Photos Settings") {
                                appState.openPhotosPrivacySettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Reset & Prompt Again") {
                                appState.resetAndRequestPhotoAccess()
                            }
                            .controlSize(.small)
                        }
                    }

                    if appState.photoAuthStatus != .notDetermined {
                        Text("Turn on **MeuralSync.app** in Photos, or click **Reset & Prompt Again** if it's missing or already on.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(12)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var photosIcon: String {
        switch appState.photoAuthStatus {
        case .authorized: "checkmark.circle.fill"
        case .limited: "exclamationmark.circle.fill"
        default: "photo.badge.exclamationmark"
        }
    }

    private var photosColor: Color {
        switch appState.photoAuthStatus {
        case .authorized: .green
        case .limited: .yellow
        default: .orange
        }
    }

    private var photosBadgeText: String {
        switch appState.photoAuthStatus {
        case .authorized: "Granted"
        case .limited: "Limited"
        case .denied, .restricted: "Off"
        default: "Required"
        }
    }

    private var photosSubtitle: String {
        switch appState.photoAuthStatus {
        case .authorized:
            "Full access to your Photos library is enabled."
        case .limited:
            "Only selected photos can sync. Switch MeuralSync.app to Full Access in Photos settings."
        case .denied, .restricted:
            "Photos access is currently off in System Settings."
        default:
            "Required to read and export photos to your Meural frames."
        }
    }

    // MARK: - Full Disk Access Card

    private var fullDiskAccessCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: appState.hasFullDiskAccess ? "checkmark.circle.fill" : "person.2.crop.square.stack")
                    .foregroundStyle(appState.hasFullDiskAccess ? .green : (appState.needsFullDiskAccessForPeople ? .orange : .secondary))
                    .font(.title3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(appState.needsFullDiskAccessForPeople ? "2. Full Disk Access" : "2. Full Disk Access (Optional)")
                        .font(.headline)
                    Text(
                        appState.hasFullDiskAccess
                            ? "Enabled — People filters and People captions are ready."
                            : "macOS requires Full Disk Access to read Apple Photos People names."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                statusBadge(
                    granted: appState.hasFullDiskAccess,
                    label: appState.hasFullDiskAccess
                        ? "Granted"
                        : (appState.needsFullDiskAccessForPeople ? "Needed" : "Optional")
                )
            }

            if !appState.hasFullDiskAccess {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Button("Open Full Disk Access") {
                            appState.openFullDiskAccessSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("Reveal App in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                        .controlSize(.small)
                    }

                    // Draggable app pill so users can drop MeuralSync.app straight into System Settings
                    HStack(spacing: 10) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Bundle.main.bundleURL.lastPathComponent)
                                .font(.callout.weight(.medium))
                            Text("Click + in Full Disk Access and pick MeuralSync.app (or drag this icon into the picker/list).")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "hand.draw")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .foregroundStyle(.secondary.opacity(0.45))
                    )
                    .onDrag {
                        NSItemProvider(object: Bundle.main.bundleURL as NSURL)
                    }
                    .help("Drag MeuralSync.app directly into System Settings → Full Disk Access")

                    Text("If macOS prompts you after enabling it, click **Quit & Reopen**.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func statusBadge(granted: Bool, label: String) -> some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (granted ? Color.green : Color.orange).opacity(0.15),
                in: Capsule()
            )
            .foregroundStyle(granted ? .green : .orange)
    }
}
