import Foundation

public enum LogLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case info
    case success
    case warning
    case error

    private var rank: Int {
        switch self {
        case .info: return 0
        case .success: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    public var badgeLabel: String {
        switch self {
        case .info: return "INFO"
        case .success: return "OK"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }
}

public struct LogEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let instanceName: String?
    public let message: String
    public let runID: UUID?
    public let isRunStart: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel = .info,
        instanceName: String? = nil,
        message: String,
        runID: UUID? = nil,
        isRunStart: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.instanceName = instanceName
        self.message = message
        self.runID = runID
        self.isRunStart = isRunStart
    }

    public var formattedExportLine: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let stamp = formatter.string(from: timestamp)
        let inst = instanceName ?? "App"
        return "\(stamp) [\(level.badgeLabel)] [\(inst)] \(message)"
    }
}

/// Pure, testable classifier that extracts `[InstanceName]`, severity level, and run-start markers
/// from raw log strings so existing call sites get structured logs automatically.
public enum LogClassifier {
    private static let leadingBracketRegex = try! NSRegularExpression(pattern: #"^\[([^\]]+)\]\s+"#)

    public static func classify(
        _ raw: String,
        timestamp: Date = Date(),
        knownInstances: [String] = [],
        explicitLevel: LogLevel? = nil,
        explicitInstance: String? = nil,
        runID: UUID? = nil
    ) -> LogEntry {
        var body = raw
        var inferredInstance = explicitInstance

        // 1. Extract leading "[InstanceName] " (prefer matching known names longest-first).
        let sortedKnown = knownInstances
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        var matchedKnown = false
        for name in sortedKnown {
            let prefix = "[\(name)] "
            if body.hasPrefix(prefix) {
                if inferredInstance == nil {
                    inferredInstance = name
                }
                body.removeFirst(prefix.count)
                matchedKnown = true
                break
            }
        }

        if !matchedKnown {
            let nsRange = NSRange(body.startIndex..<body.endIndex, in: body)
            if let match = leadingBracketRegex.firstMatch(in: body, range: nsRange),
               let nameRange = Range(match.range(at: 1), in: body),
               let fullRange = Range(match.range(at: 0), in: body)
            {
                if inferredInstance == nil {
                    inferredInstance = String(body[nameRange])
                }
                body.removeSubrange(fullRange)
            }
        }

        // 2. Detect run start before stripping anything else.
        let lowerBody = body.lowercased()
        let isRunStart = lowerBody.hasPrefix("starting sync") || lowerBody.hasPrefix("starting scheduled sync")

        // 3. Classify severity (explicit level wins; otherwise ordered prefix/pattern rules).
        let level: LogLevel
        if let explicitLevel {
            level = explicitLevel
        } else if lowerBody.hasPrefix("warning:") {
            level = .warning
            body = String(body.dropFirst("warning:".count)).trimmingCharacters(in: .whitespaces)
        } else if lowerBody.hasPrefix("sync failed:")
            || lowerBody.hasPrefix("import failed:")
            || lowerBody.hasPrefix("failed ")
            || lowerBody.contains("retry send to frame failed")
            || lowerBody.hasPrefix("launch at login error:")
        {
            level = .error
        } else if lowerBody.hasPrefix("upload failed (")
            || lowerBody.hasPrefix("network upload failure")
            || lowerBody.hasPrefix("transient ")
            || lowerBody.contains("token expired")
            || lowerBody.contains("out of space")
            || lowerBody.hasPrefix("skipping photo")
            || lowerBody.hasPrefix("skipping remaining photo")
            || lowerBody.contains("(safety guard)")
            || lowerBody.contains("aborting")
            || lowerBody.hasPrefix("sync cancelled")
            || lowerBody.contains("will retry in")
            || lowerBody.contains("paused until")
            || lowerBody.contains("maximum retry attempts")
            || lowerBody.contains("will wait until the next scheduled slot")
        {
            level = .warning
        } else if lowerBody.contains("sync complete!")
            || (lowerBody.hasPrefix("synced ") && lowerBody.contains("successfully."))
            || lowerBody.hasPrefix("successfully sent")
        {
            level = .success
        } else {
            level = .info
        }

        return LogEntry(
            timestamp: timestamp,
            level: level,
            instanceName: inferredInstance,
            message: body,
            runID: runID,
            isRunStart: isRunStart
        )
    }
}

public protocol LogPersisting: Sendable {
    func load(limit: Int) async -> [LogEntry]
    func append(_ entry: LogEntry) async
    func clear() async
}

/// Crash-tolerant NDJSON log store in `~/Library/Application Support/MeuralSync/logs.ndjson`.
/// Appends one JSON object per line and compacts periodically to keep disk usage bounded.
public actor FileLogStore: LogPersisting {
    private let fileURL: URL
    private let maxEntries: Int
    private let compactionInterval: Int
    private var appendsSinceCompaction = 0

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("MeuralSync", isDirectory: true)
            .appendingPathComponent("logs.ndjson")
    }

    public init(
        fileURL: URL = FileLogStore.defaultFileURL,
        maxEntries: Int = 2000,
        compactionInterval: Int = 500
    ) {
        self.fileURL = fileURL
        self.maxEntries = max(1, maxEntries)
        self.compactionInterval = max(1, compactionInterval)
    }

    public func load(limit: Int = 2000) async -> [LogEntry] {
        let cap = min(max(1, limit), maxEntries)
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8)
        else {
            return []
        }

        let localDecoder = decoder
        var entries: [LogEntry] = []
        text.enumerateLines { line, _ in
            guard !line.isEmpty, let lineData = line.data(using: .utf8) else { return }
            if let entry = try? localDecoder.decode(LogEntry.self, from: lineData) {
                entries.append(entry)
            }
        }
        if entries.count > cap {
            return Array(entries.suffix(cap))
        }
        return entries
    }

    public func append(_ entry: LogEntry) async {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var data = try encoder.encode(entry)
            data.append(0x0A) // newline

            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: fileURL, options: .atomic)
            }

            appendsSinceCompaction += 1
            if appendsSinceCompaction >= compactionInterval {
                appendsSinceCompaction = 0
                await compact()
            }
        } catch {
            // Best-effort log persistence; never recurse or crash on disk failure.
        }
    }

    public func clear() async {
        appendsSinceCompaction = 0
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func compact() async {
        let retained = await load(limit: maxEntries)
        var out = Data()
        for entry in retained {
            if let line = try? encoder.encode(entry) {
                out.append(line)
                out.append(0x0A)
            }
        }
        try? out.write(to: fileURL, options: .atomic)
    }
}
