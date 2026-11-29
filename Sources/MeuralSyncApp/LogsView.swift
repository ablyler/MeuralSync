import AppKit
import MeuralSyncCore
import SwiftUI
import UniformTypeIdentifiers

private enum LogSeverityFilter: String, CaseIterable, Identifiable {
    case all
    case warningsAndErrors
    case errors

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .warningsAndErrors: return "Warnings & Errors"
        case .errors: return "Errors"
        }
    }

    func matches(_ level: LogLevel) -> Bool {
        switch self {
        case .all: return true
        case .warningsAndErrors: return level == .warning || level == .error
        case .errors: return level == .error
        }
    }
}

private enum LogInstanceFilter: Hashable {
    case all
    case app
    case instance(String)
}

private struct LogDaySection: Identifiable {
    let id: Date
    let title: String
    let entries: [LogEntry]
}

private struct LogExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String

    init(text: String = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents,
           let str = String(data: data, encoding: .utf8)
        {
            text = str
        } else {
            text = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct LogsView: View {
    @Bindable var appState: AppState

    @State private var searchText = ""
    @State private var severityFilter: LogSeverityFilter = .all
    @State private var instanceFilter: LogInstanceFilter = .all
    @State private var runFilter: UUID?
    @State private var followLogs = true
    @State private var isBottomVisible = true
    @State private var unseenWhilePaused = 0
    @State private var selectedIDs = Set<UUID>()
    @State private var showingClearConfirmation = false
    @State private var showingExporter = false
    @State private var exportDocument = LogExportDocument()

    private static let bottomSentinelID = "logs-bottom-sentinel"

    private static let instancePalette: [Color] = [
        .blue, .purple, .teal, .indigo, .pink, .mint, .brown,
    ]

    private var availableInstanceNames: [String] {
        var names = Set(appState.config.instances.map(\.name).filter { !$0.isEmpty })
        for entry in appState.logs {
            if let name = entry.instanceName, !name.isEmpty {
                names.insert(name)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func computeFilteredEntries() -> [LogEntry] {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.logs.filter { entry in
            guard severityFilter.matches(entry.level) else { return false }
            if let runFilter, entry.runID != runFilter { return false }
            switch instanceFilter {
            case .all:
                break
            case .app:
                guard entry.instanceName == nil else { return false }
            case .instance(let target):
                guard entry.instanceName == target else { return false }
            }
            if !trimmedQuery.isEmpty {
                let inMsg = entry.message.localizedCaseInsensitiveContains(trimmedQuery)
                let inInst = entry.instanceName?.localizedCaseInsensitiveContains(trimmedQuery) ?? false
                if !inMsg && !inInst { return false }
            }
            return true
        }
    }

    private func groupByDay(_ entries: [LogEntry]) -> [LogDaySection] {
        guard !entries.isEmpty else { return [] }
        let cal = Calendar.current
        var sections: [LogDaySection] = []
        var currentDayStart: Date?
        var currentEntries: [LogEntry] = []

        for entry in entries {
            let dayStart = cal.startOfDay(for: entry.timestamp)
            if currentDayStart != dayStart {
                if let prevStart = currentDayStart, !currentEntries.isEmpty {
                    sections.append(LogDaySection(id: prevStart, title: dayTitle(for: prevStart, calendar: cal), entries: currentEntries))
                }
                currentDayStart = dayStart
                currentEntries = [entry]
            } else {
                currentEntries.append(entry)
            }
        }
        if let lastStart = currentDayStart, !currentEntries.isEmpty {
            sections.append(LogDaySection(id: lastStart, title: dayTitle(for: lastStart, calendar: cal), entries: currentEntries))
        }
        return sections
    }

    private func dayTitle(for dayStart: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(dayStart) { return "Today" }
        if calendar.isDateInYesterday(dayStart) { return "Yesterday" }
        return dayStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    private func badgeColor(for instanceName: String?) -> Color {
        guard let name = instanceName, !name.isEmpty else {
            return .secondary
        }
        if let idx = appState.config.instances.firstIndex(where: { $0.name == name }) {
            return Self.instancePalette[idx % Self.instancePalette.count]
        }
        let stableIndex = name.unicodeScalars.reduce(0) { ($0 &+ Int($1.value)) }
        return Self.instancePalette[abs(stableIndex) % Self.instancePalette.count]
    }

    private var hasActiveFilters: Bool {
        severityFilter != .all
            || instanceFilter != .all
            || runFilter != nil
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let filtered = computeFilteredEntries()
        let sections = groupByDay(filtered)
        let errorCount = filtered.filter { $0.level == .error }.count
        let warningCount = filtered.filter { $0.level == .warning }.count

        VStack(spacing: 0) {
            filterBar(
                visibleCount: filtered.count,
                totalCount: appState.logs.count,
                errorCount: errorCount,
                warningCount: warningCount
            )
            Divider()

            if appState.logs.isEmpty {
                ContentUnavailableView(
                    "No Logs Yet",
                    systemImage: "doc.text",
                    description: Text("Sync activity, warnings, and errors will appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Logs", systemImage: "magnifyingglass")
                } description: {
                    Text("Try broadening your search or clearing the active filters.")
                } actions: {
                    Button("Clear Filters") {
                        resetFilters()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        List(selection: $selectedIDs) {
                            ForEach(sections) { section in
                                Section {
                                    ForEach(section.entries) { entry in
                                        logRow(entry)
                                            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 10))
                                            .contextMenu {
                                                Button("Copy Message") {
                                                    copyToPasteboard(entry.message)
                                                }
                                                Button("Copy Row") {
                                                    copyToPasteboard(entry.formattedExportLine)
                                                }
                                                if let name = entry.instanceName {
                                                    Divider()
                                                    Button("Show Only \"\(name)\"") {
                                                        instanceFilter = .instance(name)
                                                    }
                                                }
                                                if let runID = entry.runID {
                                                    Button("Show This Sync Run") {
                                                        runFilter = runID
                                                    }
                                                }
                                            }
                                    }
                                } header: {
                                    Text(section.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Color.clear
                                .frame(height: 1)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets())
                                .id(Self.bottomSentinelID)
                                .onAppear {
                                    isBottomVisible = true
                                    if !followLogs {
                                        unseenWhilePaused = 0
                                    }
                                }
                                .onDisappear {
                                    isBottomVisible = false
                                }
                        }
                        .listStyle(.plain)
                        .onCopyCommand {
                            let selected = filtered.filter { selectedIDs.contains($0.id) }
                            guard !selected.isEmpty else { return [] }
                            let text = selected.map(\.formattedExportLine).joined(separator: "\n")
                            return [NSItemProvider(object: text as NSString)]
                        }
                        .onAppear {
                            if followLogs {
                                proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                            }
                        }
                        .onChange(of: filtered.last?.id) { _, _ in
                            if followLogs {
                                proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                            } else {
                                unseenWhilePaused += 1
                            }
                        }
                        .onChange(of: followLogs) { _, isFollowing in
                            if isFollowing {
                                unseenWhilePaused = 0
                                proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                            }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { note in
                            guard let scrollView = note.object as? NSScrollView,
                                  scrollView.window?.title == "MeuralSync Logs",
                                  followLogs
                            else { return }
                            // User initiated a scroll; we'll check if they left the bottom once scrolling ends.
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { note in
                            guard let scrollView = note.object as? NSScrollView,
                                  scrollView.window?.title == "MeuralSync Logs"
                            else { return }
                            if followLogs && !isBottomVisible {
                                followLogs = false
                            } else if !followLogs && isBottomVisible {
                                followLogs = true
                                unseenWhilePaused = 0
                            }
                        }

                        if !followLogs && unseenWhilePaused > 0 {
                            Button {
                                followLogs = true
                                unseenWhilePaused = 0
                                proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                            } label: {
                                Label(
                                    unseenWhilePaused == 1 ? "1 new entry" : "\(unseenWhilePaused) new entries",
                                    systemImage: "arrow.down"
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .padding(.bottom, 12)
                            .shadow(radius: 4, y: 2)
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "Search logs")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $followLogs) {
                    Label("Follow", systemImage: "arrow.down.to.line")
                }
                .toggleStyle(.button)
                .help("Automatically scroll to new log entries")

                Menu {
                    if !selectedIDs.isEmpty {
                        Button("Copy Selected (\(selectedIDs.count))") {
                            let text = filtered
                                .filter { selectedIDs.contains($0.id) }
                                .map(\.formattedExportLine)
                                .joined(separator: "\n")
                            copyToPasteboard(text)
                        }
                    }
                    Button("Copy Visible Logs") {
                        copyToPasteboard(filtered.map(\.formattedExportLine).joined(separator: "\n"))
                    }
                    .disabled(filtered.isEmpty)

                    Button("Copy All Logs") {
                        copyToPasteboard(appState.logs.map(\.formattedExportLine).joined(separator: "\n"))
                    }
                    .disabled(appState.logs.isEmpty)

                    Divider()

                    Button("Export Visible Logs…") {
                        exportDocument = LogExportDocument(
                            text: filtered.map(\.formattedExportLine).joined(separator: "\n") + "\n"
                        )
                        showingExporter = true
                    }
                    .disabled(filtered.isEmpty)

                    Button("Export All Logs…") {
                        exportDocument = LogExportDocument(
                            text: appState.logs.map(\.formattedExportLine).joined(separator: "\n") + "\n"
                        )
                        showingExporter = true
                    }
                    .disabled(appState.logs.isEmpty)
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(appState.logs.isEmpty)
                .help("Copy or export logs")

                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(appState.logs.isEmpty)
                .help("Clear all saved logs")
            }
        }
        .confirmationDialog(
            "Clear all sync logs?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear All Logs", role: .destructive) {
                selectedIDs.removeAll()
                unseenWhilePaused = 0
                appState.clearLogs()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes all saved log history from disk and cannot be undone.")
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .plainText,
            defaultFilename: defaultExportFilename()
        ) { _ in }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func filterBar(
        visibleCount: Int,
        totalCount: Int,
        errorCount: Int,
        warningCount: Int
    ) -> some View {
        HStack(spacing: 10) {
            Picker("Severity", selection: $severityFilter) {
                ForEach(LogSeverityFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            if availableInstanceNames.count > 1 {
                Picker("Instance", selection: $instanceFilter) {
                    Text("All Instances").tag(LogInstanceFilter.all)
                    Text("App").tag(LogInstanceFilter.app)
                    Divider()
                    ForEach(availableInstanceNames, id: \.self) { name in
                        Text(name).tag(LogInstanceFilter.instance(name))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 170)
            }

            if runFilter != nil {
                Button {
                    runFilter = nil
                } label: {
                    Label("Single Run", systemImage: "xmark.circle.fill")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Clear sync run filter")
            }

            Spacer(minLength: 8)

            Text(summaryText(visible: visibleCount, total: totalCount, errors: errorCount, warnings: warningCount))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private func logRow(_ entry: LogEntry) -> some View {
        let accent = rowAccentColor(for: entry.level)
        let tint = rowTintColor(for: entry.level)
        let badgeHue = badgeColor(for: entry.instanceName)
        let showInstanceBadge = availableInstanceNames.count > 1 || entry.instanceName != nil

        HStack(alignment: .firstTextBaseline, spacing: 8) {
            severityIcon(for: entry)
                .frame(width: 14, alignment: .center)

            Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)

            if showInstanceBadge {
                Text(entry.instanceName ?? "App")
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .foregroundStyle(badgeHue)
                    .background(badgeHue.opacity(0.15), in: Capsule())
                    .frame(minWidth: 52, maxWidth: 112, alignment: .leading)
            }

            Text(entry.message)
                .font(.system(size: 12, weight: entry.level == .error || entry.isRunStart ? .semibold : .regular))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .background(tint, in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .leading) {
            if let accent {
                RoundedRectangle(cornerRadius: 2)
                    .fill(accent)
                    .frame(width: 3)
                    .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private func severityIcon(for entry: LogEntry) -> some View {
        switch entry.level {
        case .error:
            Image(systemName: "xmark.octagon.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityLabel("Error")
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityLabel("Warning")
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .accessibilityLabel("Success")
        case .info:
            if entry.isRunStart {
                Image(systemName: "play.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Sync started")
            } else {
                Color.clear
            }
        }
    }

    private func rowAccentColor(for level: LogLevel) -> Color? {
        switch level {
        case .error: return .red
        case .warning: return .orange
        case .success: return .green
        case .info: return nil
        }
    }

    private func rowTintColor(for level: LogLevel) -> Color {
        switch level {
        case .error: return Color.red.opacity(0.11)
        case .warning: return Color.orange.opacity(0.09)
        case .success, .info: return .clear
        }
    }

    private func summaryText(visible: Int, total: Int, errors: Int, warnings: Int) -> String {
        var parts = [hasActiveFilters ? "\(visible) of \(total)" : "\(total) \(total == 1 ? "entry" : "entries")"]
        if errors > 0 {
            parts.append(errors == 1 ? "1 error" : "\(errors) errors")
        }
        if warnings > 0 {
            parts.append(warnings == 1 ? "1 warning" : "\(warnings) warnings")
        }
        return parts.joined(separator: " · ")
    }

    private func resetFilters() {
        searchText = ""
        severityFilter = .all
        instanceFilter = .all
        runFilter = nil
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func defaultExportFilename() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return "MeuralSync-Logs-\(f.string(from: Date())).log"
    }
}
