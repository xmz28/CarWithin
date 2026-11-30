import Foundation

/// Bounded, on-device diagnostics. No network upload; logs are excluded from backups.
///
/// Every process start rotates the previous `current.log` into `Diagnostics/sessions/` before
/// writing a new header. A previous session without the "session ended" footer is named
/// `crashed-*.log`, so a crash report does not get mixed into / overwritten by the next launch.
enum LocalDiagnosticLog {
    private static let queue = DispatchQueue(label: "CarWithin.diagnostic-log", qos: .utility)
    private static let debugKey = "debugPersistentLogs"
    private static let maximumBytes = 8 * 1024 * 1024
    private static let normalRetentionCount = 5
    private static let debugRetentionCount = 50
    private static let normalRetentionBytes = 8 * 1024 * 1024
    private static let debugRetentionBytes = 64 * 1024 * 1024
    private static var sessionStarted = false
    private static var sessionEnded = false

    private static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
    }
    private static var sessionsDirectory: URL { directory.appendingPathComponent("sessions", isDirectory: true) }
    private static var currentURL: URL { directory.appendingPathComponent("current.log") }
    private static var legacyPreviousURL: URL { directory.appendingPathComponent("previous.log") }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    static var isDebugModeEnabled: Bool { UserDefaults.standard.bool(forKey: debugKey) }

    static func setDebugMode(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: debugKey)
    }

    /// Called once from application(_:didFinishLaunchingWithOptions:).
    static func beginSession() {
        queue.sync {
            guard !sessionStarted else { return }
            sessionStarted = true
            sessionEnded = false
            prepareDirectories()
            rotatePreviousSession()
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
            writeLine("=== CarWithin session \(dateStamp()) version \(version) (\(build)) debug=\(isDebugModeEnabled ? "on" : "off") ===", durable: true)
            trimSessions()
        }
    }

    /// Called from applicationWillTerminate / sceneDidDisconnect. A crash never reaches this,
    /// which is exactly how the next launch identifies the previous session as crashed.
    static func endSession(reason: String) {
        queue.sync {
            guard sessionStarted, !sessionEnded else { return }
            sessionEnded = true
            writeLine("=== session ended: \(reason) \(dateStamp()) ===", durable: true)
        }
    }

    static func append(_ line: String) {
        // Debug mode writes synchronously so a crash cannot leave the line in a dispatch backlog.
        if isDebugModeEnabled {
            queue.sync { writeLine(line, durable: true) }
        } else {
            queue.async { writeLine(line, durable: false) }
        }
    }

    static var savedSessionCount: Int {
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: sessionsDirectory, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.pathExtension == "log" }.count
        }
    }

    /// Newest session that did not write an end marker (i.e. the process died).
    static var lastCrashSessionName: String? {
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: sessionsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return files
                .filter { $0.lastPathComponent.hasPrefix("crashed-") && $0.pathExtension == "log" }
                .sorted {
                    let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return left > right
                }
                .first?.lastPathComponent
        }
    }

    static func clearSessions() {
        queue.sync {
            let fileManager = FileManager.default
            let files = (try? fileManager.contentsOfDirectory(
                at: sessionsDirectory, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "log" {
                try? fileManager.removeItem(at: file)
            }
            try? fileManager.removeItem(at: legacyPreviousURL)
        }
    }

    static func export(_ completion: @escaping (URL?) -> Void) {
        queue.async {
            let fileManager = FileManager.default
            var files = (try? fileManager.contentsOfDirectory(
                at: sessionsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            files = files.filter { $0.pathExtension == "log" }.sorted {
                let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return left < right
            }
            if fileManager.fileExists(atPath: currentURL.path) { files.append(currentURL) }

            var content = Data()
            for file in files {
                guard let data = try? Data(contentsOf: file), !data.isEmpty else { continue }
                content.append(Data("=== file: \(file.lastPathComponent) ===\n".utf8))
                content.append(data)
                content.append(Data("\n".utf8))
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("CarWithin-diagnostics.txt")
            do {
                try content.write(to: url, options: .atomic)
                DispatchQueue.main.async { completion(url) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    private static func prepareDirectories() {
        let fileManager = FileManager.default
        for folder in [directory, sessionsDirectory] {
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                var folder = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
            } catch { /* Diagnostics must not stop a projection session. */ }
        }
    }

    private static func rotatePreviousSession() {
        let fileManager = FileManager.default
        prepareDirectories()
        if fileManager.fileExists(atPath: currentURL.path) {
            let data = (try? Data(contentsOf: currentURL)) ?? Data()
            let tail = String(decoding: data.suffix(8192), as: UTF8.self)
            let clean = tail.contains("=== session ended")
            let size = data.count
            if size == 0 {
                try? fileManager.removeItem(at: currentURL)
            } else {
                let prefix = clean ? "session" : "crashed"
                var destination = sessionsDirectory.appendingPathComponent("\(prefix)-\(dateStamp()).log")
                if fileManager.fileExists(atPath: destination.path) {
                    destination = sessionsDirectory.appendingPathComponent("\(prefix)-\(dateStamp())-\(UUID().uuidString.prefix(8)).log")
                }
                do { try fileManager.moveItem(at: currentURL, to: destination) }
                catch { try? fileManager.removeItem(at: currentURL) }
            }
        }
        if fileManager.fileExists(atPath: legacyPreviousURL.path) {
            let destination = sessionsDirectory.appendingPathComponent("legacy-\(dateStamp())-\(UUID().uuidString.prefix(8)).log")
            try? fileManager.moveItem(at: legacyPreviousURL, to: destination)
        }
    }

    private static func trimSessions() {
        let fileManager = FileManager.default
        let limitCount = isDebugModeEnabled ? debugRetentionCount : normalRetentionCount
        let limitBytes = isDebugModeEnabled ? debugRetentionBytes : normalRetentionBytes
        var files = (try? fileManager.contentsOfDirectory(
            at: sessionsDirectory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        files = files.filter { $0.pathExtension == "log" }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return left < right
        }
        var totalBytes = files.reduce(0) { sum, file in
            sum + ((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        var removeCount = max(0, files.count - limitCount)
        for file in files {
            if removeCount > 0 || totalBytes > limitBytes {
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                if (try? fileManager.removeItem(at: file)) != nil {
                    totalBytes -= size
                    if removeCount > 0 { removeCount -= 1 }
                }
            }
        }
    }

    private static func writeLine(_ line: String, durable: Bool) {
        prepareDirectories()
        do {
            let fileManager = FileManager.default
            if let size = (try? currentURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
               size >= maximumBytes {
                let archive = sessionsDirectory.appendingPathComponent("session-\(dateStamp())-overflow.log")
                if (try? fileManager.moveItem(at: currentURL, to: archive)) == nil {
                    try? fileManager.removeItem(at: currentURL)
                }
            }
            // Defensive redaction for accidentally interpolated credentials.
            let clean = line.replacingOccurrences(
                of: #"(?i)(password|pwd|privateKey|pairingKey)\s*[=:]\s*[^\s,}]+"#,
                with: "$1=<redacted>", options: .regularExpression)
            let bytes = Data((clean.prefix(8192) + "\n").utf8)
            if !fileManager.fileExists(atPath: currentURL.path) {
                try bytes.write(to: currentURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } else {
                let handle = try FileHandle(forWritingTo: currentURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: bytes)
                if durable { try? handle.synchronize() }
            }
        } catch { /* Diagnostics must not stop a projection session. */ }
    }

    private static func dateStamp() -> String { timestampFormatter.string(from: Date()) }
}
