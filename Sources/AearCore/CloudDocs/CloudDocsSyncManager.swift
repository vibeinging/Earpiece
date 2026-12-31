import Foundation

/// Manages pulling and incrementally syncing Feishu & Tencent Docs into local Markdown files
/// under `StorageLayout.cloudDocsDirectory` so `WorkspaceIndexer` searches them in <10ms offline.
public actor CloudDocsSyncManager {
    private struct Manifest: Codable {
        var records: [CachedCloudDocRecord] = []
    }

    private let store: Store?
    private let rootDirectory: URL
    public let feishu: FeishuDocsClient
    public let tencent: TencentDocsMCPClient
    private var manifest: Manifest

    public init(
        store: Store?,
        rootDirectory: URL = StorageLayout.cloudDocsDirectory,
        feishu: FeishuDocsClient = FeishuDocsClient(),
        tencent: TencentDocsMCPClient = TencentDocsMCPClient()
    ) {
        self.store = store
        self.rootDirectory = rootDirectory
        self.feishu = feishu
        self.tencent = tencent
        self.manifest = Self.loadManifest(from: rootDirectory)
    }

    public func configuration() -> CloudDocsConfiguration {
        (try? store?.cloudDocsConfiguration()) ?? CloudDocsConfiguration()
    }

    public func saveConfiguration(_ config: CloudDocsConfiguration) throws {
        try store?.saveCloudDocsConfiguration(config)
    }

    public func allCachedRecords() -> [CachedCloudDocRecord] {
        manifest.records.sorted { $0.syncedAtMS > $1.syncedAtMS }
    }

    public func cacheDirectoryURL() -> URL {
        rootDirectory
    }

    public func cachedFileURL(for record: CachedCloudDocRecord) -> URL {
        rootDirectory.appendingPathComponent(record.relativePath)
    }

    /// Returns existing local directories containing cached Feishu/Tencent Markdown files
    /// so `WorkspaceIndexer` can transparently include them in local <10ms search.
    public func activeCacheRoots() -> [String] {
        guard !manifest.records.isEmpty else { return [] }
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return [] }
        return [rootDirectory.path]
    }

    /// Pulls a single Feishu or Tencent Docs URL immediately and writes it to the local Markdown cache.
    @discardableResult
    public func pullLink(
        _ link: ParsedCloudDocLink,
        subscriptionID: String? = nil,
        profileID: String? = nil,
        configOverride: CloudDocsConfiguration? = nil
    ) async throws -> CachedCloudDocRecord {
        let config = configOverride ?? configuration()
        switch link.platform {
        case .feishu:
            let doc = try await feishu.fetchDocument(link: link, config: config)
            return try writeCachedDocument(
                platform: .feishu,
                docID: doc.docID,
                title: doc.title,
                sourceURL: doc.sourceURL,
                markdown: doc.markdown,
                modifiedText: doc.modifiedText,
                subscriptionID: subscriptionID,
                profileID: profileID
            )
        case .tencentDocs:
            let doc = try await tencent.fetchDocument(
                fileID: link.tokenOrID,
                rawURL: link.rawURL,
                endpoint: config.tencentMCPEndpoint
            )
            return try writeCachedDocument(
                platform: .tencentDocs,
                docID: doc.fileID,
                title: doc.title,
                sourceURL: doc.sourceURL,
                markdown: doc.markdown,
                modifiedText: doc.modifiedText,
                subscriptionID: subscriptionID,
                profileID: profileID
            )
        }
    }

    /// Pulls all Feishu & Tencent Docs links found inside arbitrary pasted text (e.g. a meeting invite).
    public func pullLinks(
        in text: String,
        profileID: String? = nil,
        configOverride: CloudDocsConfiguration? = nil
    ) async -> (pulled: [CachedCloudDocRecord], errors: [String]) {
        let links = CloudDocURLParser.extractLinks(from: text)
            .filter { $0.kind != .folder && $0.kind != .wikiSpace }
        var pulled: [CachedCloudDocRecord] = []
        var errors: [String] = []
        for link in links {
            do {
                let record = try await pullLink(link, profileID: profileID, configOverride: configOverride)
                pulled.append(record)
            } catch {
                errors.append("\(link.platform.displayName)（\(link.tokenOrID)）：\(error.localizedDescription)")
            }
        }
        return (pulled, errors)
    }

    /// Searches connected Feishu & Tencent Docs remotely (for meeting prep or live `cloud_docs` tool).
    public func searchRemote(
        query: String,
        platform: CloudDocPlatform? = nil,
        limitPerPlatform: Int = 5,
        configOverride: CloudDocsConfiguration? = nil
    ) async -> [(platform: CloudDocPlatform, title: String, url: String, tokenOrID: String)] {
        let config = configOverride ?? configuration()
        var results: [(CloudDocPlatform, String, String, String)] = []
        if platform == nil || platform == .feishu {
            if let hits = try? await feishu.searchDocs(query: query, config: config, limit: limitPerPlatform) {
                for hit in hits {
                    results.append((.feishu, hit.title, hit.url, hit.token))
                }
            }
        }
        if platform == nil || platform == .tencentDocs {
            if let hits = try? await tencent.searchFiles(query: query, limit: limitPerPlatform, endpoint: config.tencentMCPEndpoint) {
                for hit in hits where !hit.isFolder {
                    results.append((.tencentDocs, hit.title, hit.url, hit.fileID))
                }
            }
        }
        return results
    }

    /// Incrementally syncs one subscription (skips unchanged documents whose remote modified marker matches).
    @discardableResult
    public func syncSubscription(
        id: String,
        configOverride: CloudDocsConfiguration? = nil
    ) async throws -> Int {
        var config = configOverride ?? configuration()
        guard let idx = config.subscriptions.firstIndex(where: { $0.id == id }) else {
            throw CloudDocsError.apiError("未找到同步订阅：\(id)")
        }
        let sub = config.subscriptions[idx]
        var syncedCount = 0
        do {
            switch (sub.platform, sub.kind) {
            case (.feishu, .wikiSpace):
                let nodes = try await feishu.listWikiNodes(spaceID: sub.targetIDOrURL, config: config, limit: 50)
                for node in nodes {
                    if shouldSkip(platform: .feishu, docID: node.token, modifiedText: node.modifiedText) {
                        syncedCount += 1
                        continue
                    }
                    let link = ParsedCloudDocLink(
                        platform: .feishu,
                        kind: node.objType == "sheet" ? .spreadsheet : (node.objType == "wiki" ? .wiki : .document),
                        tokenOrID: node.token,
                        rawURL: node.url
                    )
                    if (try? await pullLink(link, subscriptionID: sub.id, profileID: sub.workspaceProfileID, configOverride: config)) != nil {
                        syncedCount += 1
                    }
                }
            case (.feishu, .folder):
                let files = try await feishu.listDriveFolder(folderToken: sub.targetIDOrURL, config: config, limit: 50)
                for file in files {
                    if shouldSkip(platform: .feishu, docID: file.token, modifiedText: file.modifiedText) {
                        syncedCount += 1
                        continue
                    }
                    let link = ParsedCloudDocLink(
                        platform: .feishu,
                        kind: file.objType == "sheet" ? .spreadsheet : .document,
                        tokenOrID: file.token,
                        rawURL: file.url
                    )
                    if (try? await pullLink(link, subscriptionID: sub.id, profileID: sub.workspaceProfileID, configOverride: config)) != nil {
                        syncedCount += 1
                    }
                }
            case (.tencentDocs, .folder):
                let nodes = try await tencent.listSpaceNodes(
                    nodeID: sub.targetIDOrURL,
                    limit: 40,
                    endpoint: config.tencentMCPEndpoint
                )
                for node in nodes where !node.isFolder {
                    if shouldSkip(platform: .tencentDocs, docID: node.fileID, modifiedText: node.modifiedText) {
                        syncedCount += 1
                        continue
                    }
                    let link = ParsedCloudDocLink(platform: .tencentDocs, kind: .document, tokenOrID: node.fileID, rawURL: node.url)
                    if (try? await pullLink(link, subscriptionID: sub.id, profileID: sub.workspaceProfileID, configOverride: config)) != nil {
                        syncedCount += 1
                    }
                }
            case (.tencentDocs, .searchQuery):
                let hits = try await tencent.searchFiles(
                    query: sub.targetIDOrURL,
                    limit: 20,
                    endpoint: config.tencentMCPEndpoint
                )
                for hit in hits where !hit.isFolder {
                    if shouldSkip(platform: .tencentDocs, docID: hit.fileID, modifiedText: hit.modifiedText) {
                        syncedCount += 1
                        continue
                    }
                    let link = ParsedCloudDocLink(platform: .tencentDocs, kind: .document, tokenOrID: hit.fileID, rawURL: hit.url)
                    if (try? await pullLink(link, subscriptionID: sub.id, profileID: sub.workspaceProfileID, configOverride: config)) != nil {
                        syncedCount += 1
                    }
                }
            default:
                if let parsed = CloudDocURLParser.parse(urlString: sub.targetIDOrURL) {
                    _ = try await pullLink(parsed, subscriptionID: sub.id, profileID: sub.workspaceProfileID, configOverride: config)
                    syncedCount = 1
                } else {
                    let fallback = ParsedCloudDocLink(
                        platform: sub.platform,
                        kind: sub.kind,
                        tokenOrID: sub.targetIDOrURL,
                        rawURL: sub.targetIDOrURL
                    )
                    _ = try await pullLink(fallback, subscriptionID: sub.id, profileID: sub.workspaceProfileID, configOverride: config)
                    syncedCount = 1
                }
            }

            config.subscriptions[idx].lastSyncedMS = DayTime.nowMS()
            config.subscriptions[idx].lastSyncCount = syncedCount
            config.subscriptions[idx].lastError = nil
            try? store?.saveCloudDocsConfiguration(config)
            return syncedCount
        } catch {
            config.subscriptions[idx].lastError = error.localizedDescription
            try? store?.saveCloudDocsConfiguration(config)
            throw error
        }
    }

    /// Syncs any subscriptions whose `autoSyncIntervalMinutes > 0` interval has elapsed.
    @discardableResult
    public func syncDueSubscriptions(nowMS: Int64 = DayTime.nowMS()) async -> Int {
        let config = configuration()
        var total = 0
        for sub in config.subscriptions where sub.autoSyncIntervalMinutes > 0 {
            let intervalMS = Int64(sub.autoSyncIntervalMinutes) * 60_000
            let last = sub.lastSyncedMS ?? 0
            guard nowMS - last >= intervalMS else { continue }
            if let count = try? await syncSubscription(id: sub.id) {
                total += count
            }
        }
        return total
    }

    public func removeCachedRecord(id: String) {
        if let idx = manifest.records.firstIndex(where: { $0.id == id }) {
            let record = manifest.records.remove(at: idx)
            let url = rootDirectory.appendingPathComponent(record.relativePath)
            try? FileManager.default.removeItem(at: url)
            saveManifest()
        }
    }

    public nonisolated static func extractSourceURL(fromCachedFile url: URL) -> URL? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: .newlines).prefix(10) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("source_url:") {
                let raw = trimmed.dropFirst("source_url:".count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if let parsed = URL(string: raw), parsed.scheme == "https" || parsed.scheme == "http" {
                    return parsed
                }
            }
        }
        return nil
    }

    // MARK: - Private Storage Helpers

    private func shouldSkip(platform: CloudDocPlatform, docID: String, modifiedText: String) -> Bool {
        guard !modifiedText.isEmpty else { return false }
        let recordID = "\(platform.rawValue):\(docID)"
        guard let existing = manifest.records.first(where: { $0.id == recordID }),
              existing.remoteModifiedText == modifiedText else { return false }
        let fileURL = rootDirectory.appendingPathComponent(existing.relativePath)
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    private func writeCachedDocument(
        platform: CloudDocPlatform,
        docID: String,
        title: String,
        sourceURL: String,
        markdown: String,
        modifiedText: String,
        subscriptionID: String?,
        profileID: String?
    ) throws -> CachedCloudDocRecord {
        let subFolder = platform == .feishu ? "feishu" : "tencent"
        let dir = rootDirectory.appendingPathComponent(subFolder, isDirectory: true)
        try StorageLayout.ensureDirectory(dir)

        let safeTitle = Self.sanitizeFilename(title.isEmpty ? docID : title)
        let shortID = String(docID.prefix(12))
        let fileName = "\(safeTitle)-\(shortID).md"
        let relativePath = "\(subFolder)/\(fileName)"
        let fileURL = rootDirectory.appendingPathComponent(relativePath)

        let nowMS = DayTime.nowMS()
        let stamp = "\(DayTime.dayKey(forMS: nowMS)) \(DayTime.clockString(forMS: nowMS))"
        let cleanTitle = title.replacingOccurrences(of: "\"", with: "'")
        let header = """
        ---
        title: "\(cleanTitle)"
        platform: \(platform.rawValue)
        source_url: "\(sourceURL)"
        synced_at: "\(stamp)"
        ---

        # \(title.isEmpty ? docID : title)

        """
        let fullContent = header + markdown + "\n"
        try fullContent.write(to: fileURL, atomically: true, encoding: .utf8)

        let record = CachedCloudDocRecord(
            platform: platform,
            docID: docID,
            title: title.isEmpty ? docID : title,
            sourceURL: sourceURL,
            relativePath: relativePath,
            remoteModifiedText: modifiedText,
            syncedAtMS: nowMS,
            subscriptionID: subscriptionID,
            profileID: profileID
        )
        manifest.records.removeAll { $0.id == record.id }
        manifest.records.insert(record, at: 0)
        saveManifest()
        return record
    }

    private func saveManifest() {
        try? StorageLayout.ensureDirectory(rootDirectory)
        let url = rootDirectory.appendingPathComponent("manifest.json")
        if let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private nonisolated static func loadManifest(from root: URL) -> Manifest {
        let url = root.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Manifest.self, from: data) else {
            return Manifest()
        }
        return decoded
    }

    private nonisolated static func sanitizeFilename(_ raw: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\?%*|\"<>.\n\r\t")
        let cleaned = raw.components(separatedBy: disallowed).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "doc" : cleaned).prefix(48))
    }
}
