import Foundation

public enum CloudDocPlatform: String, Codable, Equatable, Sendable, CaseIterable {
    case feishu
    case tencentDocs

    public var displayName: String {
        switch self {
        case .feishu: return "飞书文档"
        case .tencentDocs: return "腾讯文档"
        }
    }
}

public enum CloudDocResourceKind: String, Codable, Equatable, Sendable {
    case document
    case wiki
    case spreadsheet
    case folder
    case wikiSpace
    case searchQuery
}

public struct ParsedCloudDocLink: Codable, Equatable, Sendable, Hashable {
    public var platform: CloudDocPlatform
    public var kind: CloudDocResourceKind
    public var tokenOrID: String
    public var rawURL: String

    public init(platform: CloudDocPlatform, kind: CloudDocResourceKind, tokenOrID: String, rawURL: String) {
        self.platform = platform
        self.kind = kind
        self.tokenOrID = tokenOrID
        self.rawURL = rawURL
    }
}

public struct ParsedMeetingInvite: Equatable, Sendable {
    public var title: String
    public var timeText: String
    public var attendees: [String]
    public var docLinks: [ParsedCloudDocLink]
    public var agendaLines: [String]
    public var rawText: String

    public init(
        title: String = "",
        timeText: String = "",
        attendees: [String] = [],
        docLinks: [ParsedCloudDocLink] = [],
        agendaLines: [String] = [],
        rawText: String = ""
    ) {
        self.title = title
        self.timeText = timeText
        self.attendees = attendees
        self.docLinks = docLinks
        self.agendaLines = agendaLines
        self.rawText = rawText
    }
}

public struct CloudDocSubscription: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var platform: CloudDocPlatform
    public var kind: CloudDocResourceKind
    public var targetIDOrURL: String
    public var title: String
    public var workspaceProfileID: String?
    public var autoSyncIntervalMinutes: Int
    public var lastSyncedMS: Int64?
    public var lastSyncCount: Int
    public var lastError: String?

    public init(
        id: String = "cdsub_\(UUID().uuidString.prefix(8).lowercased())",
        platform: CloudDocPlatform,
        kind: CloudDocResourceKind,
        targetIDOrURL: String,
        title: String,
        workspaceProfileID: String? = nil,
        autoSyncIntervalMinutes: Int = 60,
        lastSyncedMS: Int64? = nil,
        lastSyncCount: Int = 0,
        lastError: String? = nil
    ) {
        self.id = id
        self.platform = platform
        self.kind = kind
        self.targetIDOrURL = targetIDOrURL
        self.title = title
        self.workspaceProfileID = workspaceProfileID
        self.autoSyncIntervalMinutes = autoSyncIntervalMinutes
        self.lastSyncedMS = lastSyncedMS
        self.lastSyncCount = lastSyncCount
        self.lastError = lastError
    }
}

public struct CachedCloudDocRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var platform: CloudDocPlatform
    public var docID: String
    public var title: String
    public var sourceURL: String
    public var relativePath: String
    public var remoteModifiedText: String
    public var syncedAtMS: Int64
    public var subscriptionID: String?
    public var profileID: String?

    public init(
        platform: CloudDocPlatform,
        docID: String,
        title: String,
        sourceURL: String,
        relativePath: String,
        remoteModifiedText: String = "",
        syncedAtMS: Int64 = DayTime.nowMS(),
        subscriptionID: String? = nil,
        profileID: String? = nil
    ) {
        self.id = "\(platform.rawValue):\(docID)"
        self.platform = platform
        self.docID = docID
        self.title = title
        self.sourceURL = sourceURL
        self.relativePath = relativePath
        self.remoteModifiedText = remoteModifiedText
        self.syncedAtMS = syncedAtMS
        self.subscriptionID = subscriptionID
        self.profileID = profileID
    }
}

public struct CloudDocsConfiguration: Codable, Equatable, Sendable {
    public static let feishuAppSecretKeychainAccount = "earpiece-feishu-app-secret-v1"
    public static let feishuOAuthTokenKeychainAccount = "earpiece-feishu-oauth-token-v1"
    public static let tencentDocsTokenKeychainAccount = "earpiece-tencent-docs-token-v1"
    public static let defaultTencentMCPEndpoint = "https://docs.qq.com/openapi/mcp"

    public var preferLocalLarkCLI: Bool
    public var feishuBrand: String
    public var feishuAppID: String
    public var tencentMCPEndpoint: String
    public var subscriptions: [CloudDocSubscription]

    public init(
        preferLocalLarkCLI: Bool = true,
        feishuBrand: String = "feishu",
        feishuAppID: String = "",
        tencentMCPEndpoint: String = Self.defaultTencentMCPEndpoint,
        subscriptions: [CloudDocSubscription] = []
    ) {
        self.preferLocalLarkCLI = preferLocalLarkCLI
        self.feishuBrand = feishuBrand
        self.feishuAppID = feishuAppID
        self.tencentMCPEndpoint = tencentMCPEndpoint
        self.subscriptions = subscriptions
    }

    private enum CodingKeys: String, CodingKey {
        case preferLocalLarkCLI, feishuBrand, feishuAppID, tencentMCPEndpoint, subscriptions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preferLocalLarkCLI = (try? c.decodeIfPresent(Bool.self, forKey: .preferLocalLarkCLI)) ?? true
        feishuBrand = (try? c.decodeIfPresent(String.self, forKey: .feishuBrand)) ?? "feishu"
        feishuAppID = (try? c.decodeIfPresent(String.self, forKey: .feishuAppID)) ?? ""
        let rawEndpoint = (try? c.decodeIfPresent(String.self, forKey: .tencentMCPEndpoint)) ?? ""
        tencentMCPEndpoint = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultTencentMCPEndpoint
            : rawEndpoint
        subscriptions = (try? c.decodeIfPresent([CloudDocSubscription].self, forKey: .subscriptions)) ?? []
    }
}

public enum CloudDocsError: Error, LocalizedError, Equatable {
    case unsupportedURL(String)
    case missingCredentials(String)
    case commandFailed(String)
    case apiError(String)
    case oauthCancelled

    public var errorDescription: String? {
        switch self {
        case .unsupportedURL(let raw):
            return "暂不支持该云文档链接：\(raw)"
        case .missingCredentials(let detail):
            return detail
        case .commandFailed(let detail):
            return detail
        case .apiError(let detail):
            return detail
        case .oauthCancelled:
            return "授权已取消或超时，请重试"
        }
    }
}

public enum CloudDocURLParser {
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>()"'，。；！？、）】》」』]+"#,
        options: [.caseInsensitive]
    )

    public static func extractLinks(from text: String) -> [ParsedCloudDocLink] {
        let ns = text as NSString
        let matches = urlRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var results: [ParsedCloudDocLink] = []
        for match in matches {
            let candidate = ns.substring(with: match.range)
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}>\"'"))
            guard let parsed = parse(urlString: candidate) else { continue }
            let key = "\(parsed.platform.rawValue):\(parsed.kind.rawValue):\(parsed.tokenOrID)"
            if seen.insert(key).inserted {
                results.append(parsed)
            }
        }
        return results
    }

    public static func parse(urlString: String) -> ParsedCloudDocLink? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            return nil
        }

        let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let cleanURL: String = {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.fragment = nil
            return comps?.url?.absoluteString ?? trimmed
        }()

        // Tencent Docs: docs.qq.com/(doc|sheet|slide|mind|pdf|aio|smartcanvas|folder)/<id>
        if host == "docs.qq.com" || host.hasSuffix(".docs.qq.com") {
            if segments.count >= 2 {
                let first = segments[0].lowercased()
                let id = segments[1]
                guard isValidToken(id) else { return nil }
                switch first {
                case "doc", "aio", "smartcanvas", "pdf", "mind", "slide", "form":
                    return ParsedCloudDocLink(platform: .tencentDocs, kind: .document, tokenOrID: id, rawURL: cleanURL)
                case "sheet":
                    return ParsedCloudDocLink(platform: .tencentDocs, kind: .spreadsheet, tokenOrID: id, rawURL: cleanURL)
                case "folder":
                    return ParsedCloudDocLink(platform: .tencentDocs, kind: .folder, tokenOrID: id, rawURL: cleanURL)
                default:
                    break
                }
            }
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let id = comps.queryItems?.first(where: { $0.name == "id" || $0.name == "file_id" })?.value,
               isValidToken(id) {
                return ParsedCloudDocLink(platform: .tencentDocs, kind: .document, tokenOrID: id, rawURL: cleanURL)
            }
            return nil
        }

        // Feishu / Lark / Doubao cloud docs by domain or explicit Feishu path pattern
        let isFeishuHost = host.contains("feishu.cn") || host.contains("larksuite.com")
            || host.contains("larkoffice.com") || host.contains("feishu.net")
        guard isFeishuHost else { return nil }

        if let idx = segments.firstIndex(where: { ["docx", "doc", "wiki", "sheets", "sheet", "file"].contains($0.lowercased()) }),
           idx + 1 < segments.count {
            let marker = segments[idx].lowercased()
            let token = segments[idx + 1]
            guard isValidToken(token) else { return nil }
            let kind: CloudDocResourceKind
            switch marker {
            case "wiki": kind = .wiki
            case "sheets", "sheet": kind = .spreadsheet
            default: kind = .document
            }
            return ParsedCloudDocLink(platform: .feishu, kind: kind, tokenOrID: token, rawURL: cleanURL)
        }
        if let idx = segments.firstIndex(where: { $0.lowercased() == "folder" }), idx + 1 < segments.count {
            let token = segments[idx + 1]
            guard isValidToken(token) else { return nil }
            return ParsedCloudDocLink(platform: .feishu, kind: .folder, tokenOrID: token, rawURL: cleanURL)
        }
        return nil
    }

    private static func isValidToken(_ token: String) -> Bool {
        !token.isEmpty && token.count <= 160 && token.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
        }
    }
}

public enum MeetingInviteParser {
    private static let titlePrefixes = [
        "会议主题：", "会议主题:", "主题：", "主题:", "议题：", "议题:",
        "标题：", "标题:", "Topic:", "Subject:", "Meeting Title:",
    ]
    private static let timePrefixes = [
        "会议时间：", "会议时间:", "时间：", "时间:", "Time:", "When:",
    ]
    private static let attendeePrefixes = [
        "参会人：", "参会人:", "参与人：", "参与人:", "邀请人：", "邀请人:", "Attendees:", "Participants:",
    ]
    private static let boilerplateSubstrings = [
        "点击链接入会", "腾讯会议：", "会议号：", "入会密码", "手机一键拨号", "复制该信息", "打开腾讯会议",
        "邀请您参加", "Join Zoom Meeting", "Meeting ID", "Passcode", "http://", "https://",
    ]

    public static func parse(_ text: String) -> ParsedMeetingInvite {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let links = CloudDocURLParser.extractLinks(from: normalized)
        var title = ""
        var timeText = ""
        var attendees: [String] = []
        var agenda: [String] = []

        for line in lines {
            if title.isEmpty, let value = stripAnyPrefix(titlePrefixes, from: line) {
                title = value
                continue
            }
            if timeText.isEmpty, let value = stripAnyPrefix(timePrefixes, from: line) {
                timeText = value
                continue
            }
            if let value = stripAnyPrefix(attendeePrefixes, from: line) {
                let names = value
                    .split(whereSeparator: { "、,，;；/ ".contains($0) })
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                for name in names where !attendees.contains(name) {
                    attendees.append(name)
                }
                continue
            }
            if boilerplateSubstrings.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
                // Keep non-URL topic prefix if a line looks like "相关文档：https://..."
                let withoutURLs = line.replacingOccurrences(
                    of: #"https?://\S+"#, with: "", options: .regularExpression
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if withoutURLs.count >= 4,
                   !boilerplateSubstrings.contains(where: { withoutURLs.localizedCaseInsensitiveContains($0) }) {
                    agenda.append(withoutURLs)
                }
                continue
            }
            agenda.append(line)
        }

        if title.isEmpty {
            title = agenda.first.map { String($0.prefix(60)) } ?? ""
        }

        return ParsedMeetingInvite(
            title: title,
            timeText: timeText,
            attendees: attendees,
            docLinks: links,
            agendaLines: Array(agenda.prefix(24)),
            rawText: normalized
        )
    }

    private static func stripAnyPrefix(_ prefixes: [String], from line: String) -> String? {
        for prefix in prefixes {
            if line.lowercased().hasPrefix(prefix.lowercased()) {
                let value = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }
}

public extension Store {
    private static let cloudDocsConfigKey = "clouddocs.config.v1"

    func cloudDocsConfiguration() throws -> CloudDocsConfiguration {
        let rows = try db.query("SELECT value FROM meta WHERE key = ?", [.text(Self.cloudDocsConfigKey)]) { $0.text(0) }
        guard let json = rows.first else { return CloudDocsConfiguration() }
        return try JSONDecoder().decode(CloudDocsConfiguration.self, from: Data(json.utf8))
    }

    func saveCloudDocsConfiguration(_ config: CloudDocsConfiguration) throws {
        try setValue(Self.cloudDocsConfigKey, config)
    }
}
