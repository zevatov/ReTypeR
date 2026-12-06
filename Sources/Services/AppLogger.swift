import Foundation

/// Privacy-safe rotating diagnostic logger for ReTypeR (adapted from M-tovik / SingAR).
/// Records structural pipeline events (AX role, editability, autoSelectAll guards,
/// Secure Input, layout mapping, latency) — NEVER user text or clipboard contents.
final class AppLogger {
    static let shared = AppLogger()

    static let defaultMaxLogBytes: UInt64 = 1_000_000 // 1 MB
    static let maxArchivedFiles = 1
    static let logTTLSeconds: TimeInterval = 7 * 24 * 3600 // 7 days

    private static let urlRegex = try? NSRegularExpression(
        pattern: "(https?|wss?)://\\S+",
        options: .caseInsensitive
    )
    private static let queryKeyRegex = try? NSRegularExpression(
        pattern: "([?&](key|api_key|apiKey|access_token|token)=)[^\\s&]+",
        options: .caseInsensitive
    )

    private let logFile: URL
    private let maxLogBytes: UInt64
    private var fileHandle: FileHandle?
    private let queue = DispatchQueue(label: "com.retyper.applogger", qos: .utility)
    private let dateFormatter: DateFormatter

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    static var appSupportDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("ReTypeR", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var logFileURL: URL {
        if isRunningTests {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ReTypeR-Tests", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("retyper-test.log")
        }
        return appSupportDirectory.appendingPathComponent("retyper.log")
    }

    private convenience init() {
        self.init(logFileURL: Self.logFileURL, logStartup: !Self.isRunningTests)
    }

    init(logFileURL: URL, logStartup: Bool = false, maxLogBytes: UInt64 = AppLogger.defaultMaxLogBytes) {
        self.logFile = logFileURL
        self.maxLogBytes = maxLogBytes

        let fm = FileManager.default
        try? fm.createDirectory(at: logFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        Self.enforceOwnerOnlyPermissions(at: logFileURL)

        self.fileHandle = try? FileHandle(forWritingTo: logFileURL)
        _ = try? self.fileHandle?.seekToEnd()

        self.dateFormatter = DateFormatter()
        self.dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"

        if logStartup {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.2"
            log("🚀 ReTypeR initialized v\(version)")
        }
    }

    deinit {
        try? fileHandle?.close()
    }

    static func enforceOwnerOnlyPermissions(at url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func sanitize(_ message: String) -> String {
        var out = message
        if let urlRegex {
            out = urlRegex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "<url-redacted>"
            )
        }
        if let queryKeyRegex {
            out = queryKeyRegex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "$1<redacted>"
            )
        }
        return out
    }

    func log(_ message: String) {
        let safe = Self.sanitize(message)
        let now = Date()
        NSLog("[ReTypeR] %@", safe)

        queue.async { [weak self] in
            guard let self else { return }
            let timestamp = self.dateFormatter.string(from: now)
            let line = "[\(timestamp)] \(safe)\n"
            guard let data = line.data(using: .utf8) else { return }

            self.rotateIfNeeded()
            if self.fileHandle == nil {
                self.fileHandle = try? FileHandle(forWritingTo: self.logFile)
                _ = try? self.fileHandle?.seekToEnd()
            }
            do {
                try self.fileHandle?.write(contentsOf: data)
            } catch {
                try? self.fileHandle?.close()
                self.fileHandle = try? FileHandle(forWritingTo: self.logFile)
                _ = try? self.fileHandle?.seekToEnd()
                try? self.fileHandle?.write(contentsOf: data)
            }
        }
    }

    func logPipeline(stage: String, code: String? = nil, action: String? = nil, reason: String) {
        var parts = ["stage=\(stage)"]
        if let code, !code.isEmpty {
            parts.append("code=\(code)")
        }
        if let action, !action.isEmpty {
            parts.append("action=\(action)")
        }
        parts.append("reason=\(reason)")
        log(parts.joined(separator: " "))
    }

    func flushForTesting() {
        queue.sync {}
    }

    private func rotateIfNeeded() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: logFile.path),
              let size = attrs[.size] as? UInt64,
              size >= maxLogBytes else {
            purgeExpiredArchives()
            return
        }

        try? fileHandle?.close()
        fileHandle = nil

        let archivedURL = logFile.deletingLastPathComponent()
            .appendingPathComponent(logFile.lastPathComponent + ".1")
        try? fm.removeItem(at: archivedURL)
        try? fm.moveItem(at: logFile, to: archivedURL)

        fm.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        Self.enforceOwnerOnlyPermissions(at: logFile)
        fileHandle = try? FileHandle(forWritingTo: logFile)
        _ = try? fileHandle?.seekToEnd()

        purgeExpiredArchives()
    }

    private func purgeExpiredArchives() {
        let fm = FileManager.default
        let dir = logFile.deletingLastPathComponent()
        let prefix = logFile.lastPathComponent + "."

        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let archives = entries.filter { $0.hasPrefix(prefix) }.sorted()

        let cutoff = Date().addingTimeInterval(-Self.logTTLSeconds)
        for name in archives {
            let url = dir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let modified = attrs[.modificationDate] as? Date,
               modified < cutoff {
                try? fm.removeItem(at: url)
            }
        }

        let remaining = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }
            .sorted(by: >)
        for name in remaining.dropFirst(Self.maxArchivedFiles) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
