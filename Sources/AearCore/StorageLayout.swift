import Foundation

/// Where Earpiece keeps its data. Recordings may live on another volume; everything small stays here.
public enum StorageLayout {
    private static let supportRoot: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private static let defaultRoot = supportRoot.appendingPathComponent("Earpiece", isDirectory: true)
    public static var legacyDefaultRoot: URL { supportRoot.appendingPathComponent("A-ear", isDirectory: true) }

    /// Tests and verification runs point this at a scratch folder so the real data is never touched.
    private static var root = defaultRoot

    public static var applicationSupportDirectory: URL { root }

    public static func useRoot(_ url: URL) {
        root = url
    }

    public static var databaseURL: URL { applicationSupportDirectory.appendingPathComponent("earpiece.sqlite3") }

    @discardableResult
    public static func migrateLegacyDataDirectoryIfNeeded(fileManager: FileManager = .default) -> Bool {
        guard root == defaultRoot else { return false }
        return (try? migrateLegacyDirectory(from: legacyDefaultRoot, to: defaultRoot, fileManager: fileManager)) ?? false
    }

    static func prepareDatabase(at url: URL) throws {
        guard root == defaultRoot, url == databaseURL else { return }
        // Propagate migration errors before SQLite can create an empty replacement database.
        try migrateLegacyDirectory(from: legacyDefaultRoot, to: defaultRoot)
    }

    @discardableResult
    public static func migrateLegacyDirectory(
        from legacyRoot: URL, to newRoot: URL, fileManager: FileManager = .default
    ) throws -> Bool {
        guard legacyRoot.standardizedFileURL != newRoot.standardizedFileURL,
              !fileManager.fileExists(atPath: newRoot.appendingPathComponent("earpiece.sqlite3").path)
        else { return false }

        let oldDatabase = legacyRoot.appendingPathComponent("aear.sqlite3")
        let pendingDatabase = newRoot.appendingPathComponent("aear.sqlite3")
        var moved = false
        if !fileManager.fileExists(atPath: newRoot.path) {
            var directory: ObjCBool = false
            guard fileManager.fileExists(atPath: legacyRoot.path, isDirectory: &directory),
                  directory.boolValue else { return false }
            try fileManager.moveItem(at: legacyRoot, to: newRoot)
            moved = true
        } else if !fileManager.fileExists(atPath: pendingDatabase.path),
                  fileManager.fileExists(atPath: oldDatabase.path) {
            // Another component may already have created the destination. Avoid merging
            // conflicting trees or creating an empty database over an unfinished move.
            let names = try fileManager.contentsOfDirectory(atPath: legacyRoot.path)
            for name in names where fileManager.fileExists(atPath: newRoot.appendingPathComponent(name).path) {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: newRoot.appendingPathComponent(name).path])
            }
            for name in names where name != "aear.sqlite3" {
                try fileManager.moveItem(at: legacyRoot.appendingPathComponent(name), to: newRoot.appendingPathComponent(name))
            }
            try fileManager.moveItem(at: oldDatabase, to: pendingDatabase)
        }

        // Resume after an interrupted directory move. Publish the database last so a
        // retry can finish renaming its journal without ever opening a partial database.
        guard fileManager.fileExists(atPath: pendingDatabase.path)
        else { return moved }
        for suffix in ["-wal", "-shm", "-journal", ""] {
            let source = newRoot.appendingPathComponent("aear.sqlite3" + suffix)
            if fileManager.fileExists(atPath: source.path) {
                try fileManager.moveItem(at: source, to: newRoot.appendingPathComponent("earpiece.sqlite3" + suffix))
            }
        }
        return true
    }

    /// Recordings when no other location is set.
    public static var defaultRecordingsDirectory: URL { applicationSupportDirectory.appendingPathComponent("Recordings", isDirectory: true) }
    /// Where chunks go while the recordings location cannot be reached.
    public static var stagingDirectory: URL { applicationSupportDirectory.appendingPathComponent("Staging", isDirectory: true) }
    public static var handoffDirectory: URL { applicationSupportDirectory.appendingPathComponent("handoff", isDirectory: true) }
    /// Always-up-to-date daily transcripts (`<YYYY-MM-DD>/transcript.md`, `transcript.json`, `manifest.json`).
    public static var transcriptsDirectory: URL { applicationSupportDirectory.appendingPathComponent("transcripts", isDirectory: true) }
    /// Local Markdown cache for pulled/synced Feishu and Tencent Docs knowledge bases.
    public static var cloudDocsDirectory: URL { applicationSupportDirectory.appendingPathComponent("CloudDocs", isDirectory: true) }
    /// Machine-readable snapshot of active paths so exported Skills follow storage location changes.
    public static var pathsFileURL: URL { applicationSupportDirectory.appendingPathComponent("paths.json") }
    /// Live streaming utterances from the chunk currently being recorded, so external Agents
    /// can read what was just said without waiting for the 5-minute chunk to seal.
    public static var liveTranscriptURL: URL { applicationSupportDirectory.appendingPathComponent("live.json") }

    /// Cross-process notification posted when an in-app agent or external MCP client mutates
    /// todos, notes, or meeting summaries in SQLite so the running Earpiece GUI refreshes immediately.
    public static let storeDidMutateNotificationName = "com.four.earpiece.storeDidMutate"

    public static func postStoreDidMutate() {
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(storeDidMutateNotificationName),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        #endif
    }

    /// `<root>/2026-12-04`.
    public static func dayDirectory(root: URL, day: String) -> URL {
        root.appendingPathComponent(day, isDirectory: true)
    }

    /// Creates the directory (and parents) readable only by the current user.
    public static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Total size of the regular files under `url`; 0 when it does not exist.
    public static func size(ofDirectory url: URL, _ fileManager: FileManager = .default) -> Int64 {
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

public extension Int64 {
    static var kibibyte: Int64 { 1 << 10 }
    static var mebibyte: Int64 { 1 << 20 }
    static var gibibyte: Int64 { 1 << 30 }
}

/// Byte counts as shown to the user: "1 GB", "1.5 MB", "512 KB", "0 B".
public enum ByteSize {
    public static func string(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let rounded = value.rounded()
        let number = rounded == value ? String(Int(rounded)) : String(format: "%.1f", value)
        return number + " " + units[unit]
    }
}
