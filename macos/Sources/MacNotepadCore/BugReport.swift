import Foundation

/// Thread-safe ring buffer holding up to `capacity` (default 200) timestamped diagnostic log lines.
public final class DiagnosticLog: @unchecked Sendable {
    public static let shared = DiagnosticLog()

    public let capacity: Int
    private let lock = NSLock()
    private var ring: [String]
    private var writeIndex: Int = 0
    private var count: Int = 0
    private let dateFormatter: DateFormatter

    public init(capacity: Int = 200) {
        let safeCapacity = max(1, capacity)
        self.capacity = safeCapacity
        self.ring = Array(repeating: "", count: safeCapacity)

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.dateFormatter = df
    }

    /// Appends a single timestamped entry to the ring buffer, overwriting the oldest entry when full.
    public func record(_ message: String, date: Date = Date()) {
        let sanitized = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")

        lock.lock()
        let stamp = dateFormatter.string(from: date)
        let entry = "[\(stamp)Z] \(sanitized)"
        ring[writeIndex] = entry
        writeIndex = (writeIndex + 1) % capacity
        if count < capacity {
            count += 1
        }
        lock.unlock()
    }

    /// Returns buffered log lines in chronological order (oldest to newest).
    public func recentLogs() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if count == 0 {
            return []
        }
        var result: [String] = []
        result.reserveCapacity(count)
        let start = (count < capacity) ? 0 : writeIndex
        for i in 0..<count {
            let idx = (start + i) % capacity
            result.append(ring[idx])
        }
        return result
    }

    /// Clears all buffered entries.
    public func clear() {
        lock.lock()
        writeIndex = 0
        count = 0
        for i in 0..<capacity {
            ring[i] = ""
        }
        lock.unlock()
    }
}

/// Categories presented in the Bug Reporter UI and included in formatted reports.
public enum BugReportCategory: String, CaseIterable, Sendable {
    case bug = "Bug"
    case crash = "Crash"
    case ui = "UI / Layout"
    case performance = "Performance"
    case feature = "Feature Request"
}

/// Privacy-safe summary of active editor state (counts and settings only, never file paths or contents).
public struct BugReportStateSummary: Equatable, Sendable {
    public var openTabCount: Int
    public var wordWrap: Bool
    public var zoom: Double
    public var lastCrashReport: String?

    public init(
        openTabCount: Int = 0,
        wordWrap: Bool = false,
        zoom: Double = 1.0,
        lastCrashReport: String? = nil
    ) {
        self.openTabCount = openTabCount
        self.wordWrap = wordWrap
        self.zoom = zoom
        self.lastCrashReport = lastCrashReport
    }
}

/// Collects non-sensitive system/app diagnostics and formats, saves, or opens bug reports.
public enum BugReportBuilder {
    public static let appName = "Mac Notepad"
    public static let appVersion = "0.1.0"
    public static let githubIssuesNewURL = "https://github.com/Kertik-Creative/rust-notepad/issues/new"

    public static var osVersionString: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }

    public static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    /// Default log directory: `~/Library/Logs/MacNotepad`.
    public static func logsDirectory() -> URL {
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return libraryURL
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("MacNotepad", isDirectory: true)
    }

    /// Default crash log location: `~/Library/Logs/MacNotepad/last-crash.txt`.
    public static func lastCrashURL(in directory: URL = logsDirectory()) -> URL {
        directory.appendingPathComponent("last-crash.txt")
    }

    /// Redacts the current user's home directory and `/Users/<username>` paths from diagnostic text.
    public static func redactPaths(_ text: String) -> String {
        var result = text
        let home = NSHomeDirectory()
        if !home.isEmpty && home != "/" {
            result = result.replacingOccurrences(of: home, with: "~")
        }
        if let regex = try? NSRegularExpression(pattern: #"/Users/[^/\s]+"#, options: []) {
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "/Users/<redacted>")
        }
        return result
    }

    /// Records an uncaught exception summary to `last-crash.txt`.
    public static func recordUncaughtCrashReport(_ report: String, in directory: URL = logsDirectory()) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = lastCrashURL(in: directory)
            let redacted = redactPaths(report)
            try Data(redacted.utf8).write(to: url, options: .atomic)
        } catch {
            // Best-effort during uncaught exception handling.
        }
    }

    /// Loads the previous uncaught exception report if present and non-empty.
    public static func loadLastCrashReport(from directory: URL = logsDirectory()) -> String? {
        let url = lastCrashURL(in: directory)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : redactPaths(trimmed)
    }

    /// Formats the diagnostics and recent-logs preview sections shared by the UI and Markdown report.
    public static func formatDiagnosticsSection(
        includeDiagnostics: Bool,
        includeLogs: Bool,
        stateSummary: BugReportStateSummary,
        logs: [String]
    ) -> String {
        var sections: [String] = []

        if includeDiagnostics {
            let zoomPercent = Int((stateSummary.zoom * 100).rounded())
            var diagLines = [
                "### System & App Diagnostics",
                "- **App:** \(appName) \(appVersion)",
                "- **macOS:** \(osVersionString)",
                "- **Architecture:** \(architecture)",
                "- **Open Tabs:** \(stateSummary.openTabCount)",
                "- **Word Wrap:** \(stateSummary.wordWrap ? "On" : "Off")",
                "- **Zoom:** \(zoomPercent)%"
            ]
            if let crash = stateSummary.lastCrashReport, !crash.isEmpty {
                diagLines.append("")
                diagLines.append("### Last Uncaught Exception")
                diagLines.append("```")
                diagLines.append(redactPaths(crash))
                diagLines.append("```")
            }
            sections.append(diagLines.joined(separator: "\n"))
        }

        if includeLogs {
            let redactedLogs = logs.map { redactPaths($0) }
            let logBody = redactedLogs.isEmpty ? "(no recent logs)" : redactedLogs.joined(separator: "\n")
            let logSection = [
                "### Recent Logs",
                "```",
                logBody,
                "```"
            ].joined(separator: "\n")
            sections.append(logSection)
        }

        return sections.joined(separator: "\n\n")
    }

    /// Builds a complete Markdown bug report containing user input and optional diagnostics/logs.
    public static func formatMarkdownReport(
        title: String,
        category: BugReportCategory,
        description: String,
        includeDiagnostics: Bool,
        includeLogs: Bool,
        stateSummary: BugReportStateSummary = BugReportStateSummary(),
        logs: [String] = DiagnosticLog.shared.recentLogs()
    ) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = trimmedTitle.isEmpty ? "Untitled Report" : trimmedTitle
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayDescription = trimmedDescription.isEmpty ? "_No description provided._" : trimmedDescription

        var parts: [String] = [
            "## [\(category.rawValue)] \(displayTitle)",
            "**Category:** \(category.rawValue)",
            "### Description / Steps to Reproduce\n\(displayDescription)"
        ]

        let diagnostics = formatDiagnosticsSection(
            includeDiagnostics: includeDiagnostics,
            includeLogs: includeLogs,
            stateSummary: stateSummary,
            logs: logs
        )
        if !diagnostics.isEmpty {
            parts.append(diagnostics)
        }

        return redactPaths(parts.joined(separator: "\n\n") + "\n")
    }

    /// Saves a Markdown report to `bug-report-<timestamp>.md` in the specified directory (default `~/Library/Logs/MacNotepad`).
    public static func saveReportToDisk(
        _ markdown: String,
        in directory: URL = logsDirectory(),
        date: Date = Date()
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = df.string(from: date)

        var candidate = directory.appendingPathComponent("bug-report-\(stamp).md")
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("bug-report-\(stamp)-\(counter).md")
            counter += 1
        }

        try Data(markdown.utf8).write(to: candidate, options: .atomic)
        return candidate
    }

    /// Builds a GitHub new-issue URL with URL-encoded `title` and truncated `body` to stay within URL length limits.
    public static func githubIssueURL(
        title: String,
        body: String,
        maxBodyLength: Int = 4000
    ) -> URL? {
        guard var components = URLComponents(string: githubIssuesNewURL) else {
            return nil
        }

        let safeTitle = redactPaths(title)
        let safeBody = redactPaths(body)
        let safeLimit = max(0, maxBodyLength)
        let truncationNote = "\n\n...(truncated — full report copied to clipboard)"
        let finalBody: String
        if safeBody.count > safeLimit {
            if safeLimit > truncationNote.count {
                let prefixLen = safeLimit - truncationNote.count
                finalBody = String(safeBody.prefix(prefixLen)) + truncationNote
            } else {
                finalBody = String(safeBody.prefix(safeLimit))
            }
        } else {
            finalBody = safeBody
        }

        components.queryItems = [
            URLQueryItem(name: "title", value: safeTitle),
            URLQueryItem(name: "body", value: finalBody)
        ]
        return components.url
    }
}
