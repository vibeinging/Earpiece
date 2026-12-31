import Foundation

/// Output returned by any `PiAgentTool` execution. Errors are returned as data (`isError = true`)
/// rather than throwing out of the agent loop so the model can recover or switch tools.
public struct PiToolExecutionResult: Equatable, Sendable {
    static let cancelled = PiToolExecutionResult(content: "Operation cancelled.", isError: true, summary: "操作已取消")

    public var content: String
    public var isError: Bool
    public var citations: [String]
    public var summary: String

    public init(content: String, isError: Bool = false, citations: [String] = [], summary: String = "") {
        self.content = content
        self.isError = isError
        self.citations = citations
        self.summary = summary
    }
}

extension JSONValue {
    var exactInt64: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(exactly: d)
        case .string(let s): return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }
}

public protocol PiAgentTool: Sendable {
    var name: String { get }
    var promptSnippet: String { get }
    var promptGuidelines: [String] { get }
    var definition: LLMToolDefinition { get }
    func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult
}

public enum PiAgentToolRegistry {
    /// Builds the full toolset for the in-app Mini-Pi Agent Loop (workspace + git + Earpiece + macOS tools).
    public static func defaultTools(
        workspaceIndexer: WorkspaceIndexer,
        store: Store?,
        pinnedMeetingKeys: [String] = [],
        onTodosMutated: (@Sendable () -> Void)? = nil,
        cloudDocs: CloudDocsSyncManager? = nil
    ) -> [any PiAgentTool] {
        var tools: [any PiAgentTool] = [
            PiReadTool(indexer: workspaceIndexer),
            PiGrepTool(indexer: workspaceIndexer),
            PiFindTool(indexer: workspaceIndexer),
            PiLsTool(indexer: workspaceIndexer),
        ]
        #if os(macOS)
        tools.append(PiGitTool(indexer: workspaceIndexer))
        #endif
        if let cloudDocs {
            tools.append(PiCloudDocsTool(cloudDocs: cloudDocs))
        }
        tools.append(contentsOf: mcpTools(store: store, pinnedMeetingKeys: pinnedMeetingKeys, onStoreMutated: onTodosMutated))
        return tools
    }

    /// Builds the Earpiece domain & macOS meeting toolset exposed to external MCP clients
    /// (Codex, Claude Code, Cursor, Antigravity) without colliding with their own coding tools.
    public static func mcpTools(
        store: Store?,
        pinnedMeetingKeys: [String] = [],
        onStoreMutated: (@Sendable () -> Void)? = nil,
        liveSnapshotURL: URL? = nil
    ) -> [any PiAgentTool] {
        var tools: [any PiAgentTool] = [
            PiReadLiveTranscriptTool(store: store, liveSnapshotURL: liveSnapshotURL),
            PiSearchMeetingsTool(store: store, pinnedMeetingKeys: pinnedMeetingKeys),
            PiReadMeetingTool(store: store),
            PiSearchBySpeakerTool(store: store),
            PiManageTodosTool(store: store, onTodosMutated: onStoreMutated),
            PiManageNotesTool(store: store, onStoreMutated: onStoreMutated),
            PiUpdateMeetingSummaryTool(store: store, onStoreMutated: onStoreMutated),
        ]
        #if os(macOS)
        tools.append(PiCalendarTool())
        tools.append(PiScheduleReminderTool())
        #endif
        return tools
    }
}

// MARK: - 1. read

public struct PiReadTool: PiAgentTool {
    private let indexer: WorkspaceIndexer

    public init(indexer: WorkspaceIndexer) {
        self.indexer = indexer
    }

    public let name = "read"
    public let promptSnippet = "Read file contents"
    public let promptGuidelines = [
        "Use read to examine files instead of guessing their contents.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Read the contents of a text or document file in the attached workspace with 1-based line numbers. Supports pagination via offset and limit.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Path to the file to read (relative to workspace root or absolute within workspace)."),
                    ]),
                    "offset": .object([
                        "type": .string("integer"),
                        "description": .string("1-based line number to start reading from (default: 1)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of lines to read (default: 200, max: 500)."),
                    ]),
                ]),
                "required": .array([.string("path")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let path = arguments["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            return PiToolExecutionResult(content: "Missing required parameter: path", isError: true, summary: "缺少 path 参数")
        }
        let offset = arguments["offset"]?.intValue ?? 1
        let limit = arguments["limit"]?.intValue ?? 200
        switch indexer.readLines(path: path, offset: offset, limit: limit) {
        case .success(let res):
            return PiToolExecutionResult(
                content: res.output,
                isError: false,
                citations: [res.citation],
                summary: "读取 \(res.citation)"
            )
        case .failure(let error):
            return PiToolExecutionResult(
                content: error.localizedDescription,
                isError: true,
                summary: "无法读取 \(path)"
            )
        }
    }
}

// MARK: - 2. grep

public struct PiGrepTool: PiAgentTool {
    private let indexer: WorkspaceIndexer

    public init(indexer: WorkspaceIndexer) {
        self.indexer = indexer
    }

    public let name = "grep"
    public let promptSnippet = "Search file contents for patterns (respects .gitignore)"
    public let promptGuidelines = [
        "Prefer grep over reading entire files when locating symbols, config values, or specific logic.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Search file contents for a regex or literal pattern across the attached workspace. Returns matching lines with file paths and line numbers.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "pattern": .object([
                        "type": .string("string"),
                        "description": .string("Search pattern (regex or literal string)."),
                    ]),
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Optional subdirectory or file to search (default: workspace root)."),
                    ]),
                    "glob": .object([
                        "type": .string("string"),
                        "description": .string("Optional glob filter for files, e.g. '*.swift' or 'Sources/**/*.swift'."),
                    ]),
                    "ignoreCase": .object([
                        "type": .string("boolean"),
                        "description": .string("Case-insensitive search (default: false)."),
                    ]),
                    "literal": .object([
                        "type": .string("boolean"),
                        "description": .string("Treat pattern as a literal string instead of regex (default: false)."),
                    ]),
                    "context": .object([
                        "type": .string("integer"),
                        "description": .string("Number of context lines before and after each match (0-5, default: 0)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of matches to return (default: 100)."),
                    ]),
                ]),
                "required": .array([.string("pattern")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let pattern = arguments["pattern"]?.stringValue, !pattern.isEmpty else {
            return PiToolExecutionResult(content: "Missing required parameter: pattern", isError: true, summary: "缺少 pattern 参数")
        }
        let path = arguments["path"]?.stringValue
        let glob = arguments["glob"]?.stringValue
        let ignoreCase = arguments["ignoreCase"]?.boolValue ?? false
        let literal = arguments["literal"]?.boolValue ?? false
        let context = arguments["context"]?.intValue ?? 0
        let limit = arguments["limit"]?.intValue ?? 100

        switch indexer.grepFiles(
            pattern: pattern, path: path, glob: glob,
            ignoreCase: ignoreCase, literal: literal, context: context, limit: limit
        ) {
        case .success(let res):
            return PiToolExecutionResult(
                content: res.output,
                isError: false,
                citations: res.citations,
                summary: "搜索 \"\(pattern.prefix(32))\""
            )
        case .failure(let error):
            return PiToolExecutionResult(
                content: error.localizedDescription,
                isError: true,
                summary: "搜索失败"
            )
        }
    }
}

// MARK: - 3. find

public struct PiFindTool: PiAgentTool {
    private let indexer: WorkspaceIndexer

    public init(indexer: WorkspaceIndexer) {
        self.indexer = indexer
    }

    public let name = "find"
    public let promptSnippet = "Find files by glob pattern"
    public let promptGuidelines: [String] = []

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Search for files and directories by glob pattern (e.g. '*.swift', '**/*Controller*').",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "pattern": .object([
                        "type": .string("string"),
                        "description": .string("Glob pattern to match files (e.g. '*.md', 'Sources/**/*.swift')."),
                    ]),
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Optional subdirectory to search in (default: workspace root)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of results (default: 200)."),
                    ]),
                ]),
                "required": .array([.string("pattern")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let pattern = arguments["pattern"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pattern.isEmpty else {
            return PiToolExecutionResult(content: "Missing required parameter: pattern", isError: true, summary: "缺少 pattern 参数")
        }
        let path = arguments["path"]?.stringValue
        let limit = arguments["limit"]?.intValue ?? 200
        switch indexer.findFiles(pattern: pattern, path: path, limit: limit) {
        case .success(let output):
            return PiToolExecutionResult(content: output, isError: false, summary: "查找 \(pattern.prefix(32))")
        case .failure(let error):
            return PiToolExecutionResult(content: error.localizedDescription, isError: true, summary: "查找失败")
        }
    }
}

// MARK: - 4. ls

public struct PiLsTool: PiAgentTool {
    private let indexer: WorkspaceIndexer

    public init(indexer: WorkspaceIndexer) {
        self.indexer = indexer
    }

    public let name = "ls"
    public let promptSnippet = "List directory contents"
    public let promptGuidelines: [String] = []

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "List directory contents in the attached workspace. Directories have a trailing '/'.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Directory to list (default: workspace root)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of entries to return (default: 500)."),
                    ]),
                ]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        let path = arguments["path"]?.stringValue
        let limit = arguments["limit"]?.intValue ?? 500
        switch indexer.listDirectory(path: path, limit: limit) {
        case .success(let output):
            let label = (path?.isEmpty == false) ? path! : "."
            return PiToolExecutionResult(content: output, isError: false, summary: "查看目录 \(label.prefix(32))")
        case .failure(let error):
            return PiToolExecutionResult(content: error.localizedDescription, isError: true, summary: "列目录失败")
        }
    }
}

// MARK: - 5. git (macOS read-only allowlist, zero shell)

#if os(macOS)
public struct PiGitTool: PiAgentTool {
    private let indexer: WorkspaceIndexer
    private static let allowedSubcommands: Set<String> = ["status", "log", "blame", "show", "diff"]
    private static let blockedFlagPrefixes: [String] = [
        "--output", "--ext-diff", "--exec", "--upload-pack", "--receive-pack",
        "--config-env", "--git-dir", "--work-tree", "--exec-path", "--textconv", "--paginate"
    ]
    private static let outputByteLimit = 32_768

    public init(indexer: WorkspaceIndexer) {
        self.indexer = indexer
    }

    public let name = "git"
    public let promptSnippet = "Inspect git status, log, blame, diff, and commits (read-only)"
    public let promptGuidelines = [
        "Use git (status, log, blame, show, diff) when asked about recent changes, commits, or who changed a file.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Run a read-only git inspection command inside an attached workspace repository. Allowed subcommands: status, log, blame, show, diff.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "subcommand": .object([
                        "type": .string("string"),
                        "enum": .array([.string("status"), .string("log"), .string("blame"), .string("show"), .string("diff")]),
                        "description": .string("Read-only git subcommand."),
                    ]),
                    "args": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional arguments for the subcommand, e.g. ['-n', '10', '--oneline'] or ['--stat', 'HEAD~1..HEAD']."),
                    ]),
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Optional workspace directory containing the git repo (default: first attached workspace root)."),
                    ]),
                ]),
                "required": .array([.string("subcommand")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let sub = arguments["subcommand"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              Self.allowedSubcommands.contains(sub) else {
            let raw = arguments["subcommand"]?.stringValue ?? ""
            return PiToolExecutionResult(
                content: "Disallowed git subcommand '\(raw)'. Only read-only subcommands are permitted: status, log, blame, show, diff.",
                isError: true,
                summary: "拒绝非只读 git 命令"
            )
        }

        let roots = indexer.workspaceRoots()
        guard !roots.isEmpty else {
            return PiToolExecutionResult(
                content: WorkspaceToolError.noWorkspaceAttached.localizedDescription,
                isError: true,
                summary: "未绑定项目工作区"
            )
        }

        let workingDir: String
        if let requested = arguments["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requested.isEmpty, requested != "." {
            guard let resolved = resolveRepoDir(requested, roots: roots) else {
                return PiToolExecutionResult(
                    content: "Access denied or invalid repository directory: '\(requested)'.",
                    isError: true,
                    summary: "git 目录越界"
                )
            }
            workingDir = resolved
        } else {
            workingDir = roots[0]
        }

        var extraArgs: [String] = []
        if let rawArgs = arguments["args"]?.arrayValue {
            for item in rawArgs {
                guard let arg = item.stringValue else {
                    return PiToolExecutionResult(content: "All git args must be strings.", isError: true, summary: "git 参数无效")
                }
                if let rejection = Self.validateArg(arg) {
                    return PiToolExecutionResult(content: rejection, isError: true, summary: "拒绝不安全 git 参数")
                }
                extraArgs.append(arg)
            }
        }
        // Cap unbounded `git log` so it doesn't dump thousands of commits by default.
        if sub == "log" && !extraArgs.contains(where: { $0 == "-n" || $0.hasPrefix("-n") || $0.hasPrefix("--max-count") || ($0.hasPrefix("-") && $0.dropFirst().allSatisfy(\.isNumber)) }) {
            extraArgs.insert(contentsOf: ["-n", "20"], at: 0)
        }

        let fullArgs = ["--no-pager", sub] + extraArgs
        return await runGit(args: fullArgs, cwd: workingDir, subcommand: sub)
    }

    private func resolveRepoDir(_ requested: String, roots: [String]) -> String? {
        guard !requested.utf8.contains(0) else { return nil }
        let candidates: [String] = requested.hasPrefix("/")
            ? [requested]
            : roots.map { ($0 == "/" ? "/" : $0 + "/") + requested }
        for cand in candidates {
            guard let cResolved = realpath(URL(fileURLWithPath: cand).standardizedFileURL.path, nil) else { continue }
            defer { free(cResolved) }
            guard let resolved = String(validatingUTF8: cResolved) else { continue }
            let within = roots.contains { root in
                resolved == root || resolved.hasPrefix(root == "/" ? "/" : root + "/")
            }
            guard within else { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue {
                return resolved
            }
        }
        return nil
    }

    private static func validateArg(_ arg: String) -> String? {
        guard !arg.utf8.contains(0) else { return "Invalid NUL byte in git argument." }
        let lower = arg.lowercased()
        if lower == "-c" || lower.hasPrefix("-c") && lower.contains("=") || lower == "-o" {
            return "Blocked git flag '\(arg)' (read-only mode)."
        }
        for prefix in blockedFlagPrefixes where lower == prefix || lower.hasPrefix(prefix + "=") {
            return "Blocked git flag '\(arg)' (read-only mode)."
        }
        if arg.split(separator: "/").contains("..") {
            return "Blocked path traversal in git argument '\(arg)'."
        }
        return nil
    }

    private func runGit(args: [String], cwd: String, subcommand: String) async -> PiToolExecutionResult {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "earpiece.pi.git", qos: .userInitiated)
            queue.async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = args
                process.currentDirectoryURL = URL(fileURLWithPath: cwd)
                var env = ProcessInfo.processInfo.environment
                env["GIT_TERMINAL_PROMPT"] = "0"
                env["GIT_PAGER"] = "cat"
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: PiToolExecutionResult(
                        content: "Failed to run /usr/bin/git: \(error.localizedDescription)",
                        isError: true,
                        summary: "git 启动失败"
                    ))
                    return
                }

                let timeoutItem = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeoutItem)

                // Read pipes concurrently to prevent deadlocks when output exceeds OS pipe buffer.
                var outData = Data()
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    outData = stdoutPipe.fileHandleForReading.readData(ofLength: Self.outputByteLimit + 1024)
                    try? stdoutPipe.fileHandleForReading.close()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global().async {
                    errData = stderrPipe.fileHandleForReading.readData(ofLength: 8192)
                    try? stderrPipe.fileHandleForReading.close()
                    group.leave()
                }

                process.waitUntilExit()
                timeoutItem.cancel()
                group.wait()

                let outText = String(decoding: outData.prefix(Self.outputByteLimit), as: UTF8.self)
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let wasTruncated = outData.count > Self.outputByteLimit

                if process.terminationStatus != 0 {
                    let message = errText.isEmpty ? "git \(subcommand) exited with status \(process.terminationStatus)" : errText
                    continuation.resume(returning: PiToolExecutionResult(
                        content: message,
                        isError: true,
                        summary: "git \(subcommand) 失败"
                    ))
                    return
                }

                var result = outText.trimmingCharacters(in: .newlines)
                if result.isEmpty {
                    result = "(no output)"
                } else if wasTruncated {
                    result += "\n[Output truncated at 32KB limit.]"
                }
                continuation.resume(returning: PiToolExecutionResult(
                    content: result,
                    isError: false,
                    summary: "git \(subcommand)"
                ))
            }
        }
    }
}
#endif

// MARK: - 6. search_meetings

public struct PiSearchMeetingsTool: PiAgentTool {
    private let store: Store?
    private let pinnedMeetingKeys: [String]

    public init(store: Store?, pinnedMeetingKeys: [String] = []) {
        self.store = store
        self.pinnedMeetingKeys = pinnedMeetingKeys
    }

    public let name = "search_meetings"
    public let promptSnippet = "Search recorded meeting transcripts, summaries, notes, and action items"
    public let promptGuidelines = [
        "Use search_meetings and read_meeting when the user asks about past meetings, prior decisions, or earlier transcripts.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Search recorded meetings in Earpiece (AI summaries, transcripts, notes, and action items). Pass an empty query to list the most recent meetings.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Keywords to search across past meetings. Leave empty to list recent meetings."),
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("How many past days to search (default: 90)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of results to return (default: 8)."),
                    ]),
                ]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let store else {
            return PiToolExecutionResult(
                content: "Meeting history store is unavailable in this session.",
                isError: true,
                summary: "历史会议库不可用"
            )
        }
        let query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let days = max(1, min(arguments["days"]?.intValue ?? 90, 3650))
        let limit = max(1, min(arguments["limit"]?.intValue ?? 8, 25))

        do {
            if query.isEmpty || query == "*" {
                let summaries = try store.recentConversationSummaries(limitDays: days)
                if !summaries.isEmpty {
                    var lines: [String] = []
                    var citations: [String] = []
                    for s in summaries.prefix(limit) {
                        let clock = DayTime.clockString(forMS: s.conversationStartMS)
                        let cite = "\(s.day) \(clock) \(s.title)"
                        citations.append(cite)
                        lines.append("- [day=\(s.day), conversation_start_ms=\(s.conversationStartMS)] \(clock) 《\(s.title)》\n  摘要：\(s.summary.prefix(240))")
                    }
                    return PiToolExecutionResult(
                        content: lines.joined(separator: "\n"),
                        isError: false,
                        citations: Array(citations.prefix(4)),
                        summary: "列出近期 \(min(summaries.count, limit)) 场会议"
                    )
                }
                let recordedDays = try store.transcribedDays()
                if recordedDays.isEmpty {
                    return PiToolExecutionResult(content: "No recorded meetings found.", isError: false, summary: "暂无历史会议")
                }
                let lines = recordedDays.prefix(limit).map { "- day=\($0) (use read_meeting with day='\($0)' to inspect)" }
                return PiToolExecutionResult(content: lines.joined(separator: "\n"), isError: false, summary: "列出近期录音日期")
            }

            let ranked = try store.rankRelevantHistory(
                query: query,
                pinnedMeetingKeys: pinnedMeetingKeys,
                limitDays: days,
                limit: limit
            )
            let cutoffDay = DayTime.dayKey(forMS: DayTime.nowMS() - Int64(days) * 86_400_000)
            let globalHits = (try? store.searchAll(query: query, sinceDay: cutoffDay, limit: limit)) ?? []

            var lines: [String] = []
            var citations: [String] = []
            var seenIDs = Set<String>()

            for hit in ranked {
                seenIDs.insert(hit.id)
                citations.append(hit.citation)
                lines.append("- [day=\(hit.day), conversation_start_ms=\(hit.conversationStartMS)] \(hit.citation)\n  \(hit.snippet.prefix(320))")
            }
            for hit in globalHits where lines.count < limit {
                let key = "\(hit.day)|\(hit.conversationStartMS ?? hit.timeMS)"
                guard seenIDs.insert(key).inserted else { continue }
                let clock = DayTime.clockString(forMS: hit.timeMS)
                let cite = "\(hit.day) \(clock) \(hit.title)"
                citations.append(cite)
                let startInfo = hit.conversationStartMS.map { ", conversation_start_ms=\($0)" } ?? ""
                lines.append("- [\(hit.kind.rawValue), day=\(hit.day)\(startInfo)] \(cite)\n  \(hit.snippet.prefix(320))")
            }

            if lines.isEmpty {
                return PiToolExecutionResult(
                    content: "No historical meetings matched '\(query)' in the last \(days) days.",
                    isError: false,
                    summary: "未找到匹配会议"
                )
            }
            return PiToolExecutionResult(
                content: lines.joined(separator: "\n"),
                isError: false,
                citations: Array(citations.prefix(4)),
                summary: "检索会议 \"\(query.prefix(24))\""
            )
        } catch {
            return PiToolExecutionResult(
                content: "Failed to search meetings: \(error.localizedDescription)",
                isError: true,
                summary: "检索历史会议失败"
            )
        }
    }
}

// MARK: - 7. read_meeting

/// Both meeting tools use the same start times, including meetings with no summary or no transcript.
struct PiMeeting {
    let startMS: Int64
    let summary: ConversationSummaryRecord?
    let segments: [SegmentRecord]

    static func load(day: String, store: Store) throws -> [PiMeeting] {
        let records = try store.conversationSummaries(onDay: day)
        let summaries = Dictionary(uniqueKeysWithValues: records.map { ($0.conversationStartMS, $0) })
        let segments = try store.segments(onDay: day)
        let groups = ConversationGrouper.group(segments)
        let starts = Set(groups.map(\.startMS)).union(summaries.keys).sorted()

        // A later meeting's first segment must never be included in an earlier meeting's edit.
        var byStart: [Int64: [SegmentRecord]] = [:]
        var index = 0
        for segment in segments {
            while index + 1 < starts.count && segment.startMS >= starts[index + 1] { index += 1 }
            guard index < starts.count, segment.startMS >= starts[index] else { continue }
            byStart[starts[index], default: []].append(segment)
        }
        return starts.map { PiMeeting(startMS: $0, summary: summaries[$0], segments: byStart[$0] ?? []) }
    }
}

public struct PiReadMeetingTool: PiAgentTool {
    private let store: Store?

    public init(store: Store?) {
        self.store = store
    }

    public let name = "read_meeting"
    public let promptSnippet = "Read full transcript and summary of a recorded meeting"
    public let promptGuidelines: [String] = []

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Read the summary, notes, action items, and full transcript of a recorded meeting on a given day. Supports pagination over transcript lines via offset and limit.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "day": .object([
                        "type": .string("string"),
                        "description": .string("Meeting date in YYYY-MM-DD format (e.g. '2026-12-28')."),
                    ]),
                    "conversation_start_ms": .object([
                        "type": .string("integer"),
                        "description": .string("Optional conversation start timestamp in milliseconds (returned by search_meetings)."),
                    ]),
                    "offset": .object([
                        "type": .string("integer"),
                        "description": .string("1-based transcript line number to start from (default: 1)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum transcript lines to return (default: 150, max: 400)."),
                    ]),
                ]),
                "required": .array([.string("day")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let store else {
            return PiToolExecutionResult(
                content: "Meeting history store is unavailable in this session.",
                isError: true,
                summary: "历史会议库不可用"
            )
        }
        guard let day = arguments["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !day.isEmpty else {
            return PiToolExecutionResult(content: "Missing required parameter: day (YYYY-MM-DD)", isError: true, summary: "缺少 day 参数")
        }
        let targetStartMS = arguments["conversation_start_ms"]?.exactInt64
        guard arguments["conversation_start_ms"] == nil || targetStartMS != nil else {
            return PiToolExecutionResult(content: "Invalid conversation_start_ms.", isError: true, summary: "会议开始时间无效")
        }
        let offset = max(1, arguments["offset"]?.intValue ?? 1)
        let limit = max(1, min(arguments["limit"]?.intValue ?? 150, 400))

        do {
            let meetings = try PiMeeting.load(day: day, store: store)
            guard let meeting = meetings.last(where: { targetStartMS == nil || $0.startMS == targetStartMS }) else {
                let selector = targetStartMS.map { " at conversation_start_ms=\($0)" } ?? ""
                return PiToolExecutionResult(
                    content: "No recorded meeting found on \(day)\(selector).",
                    isError: targetStartMS != nil,
                    summary: "未找到指定会议"
                )
            }
            let chosenStartMS = meeting.startMS
            let chosenSegments = meeting.segments
            let chosenTitle = meeting.summary?.title ?? "对话记录"
            let notes = try store.notes(onDay: day)
            var sections: [String] = []
            let clock = DayTime.clockString(forMS: chosenStartMS)
            sections.append("# \(day) \(clock) \(chosenTitle)")

            if targetStartMS == nil && meetings.count > 1 {
                let others = meetings.map { other -> String in
                    let title = other.summary?.title ?? "对话记录"
                    return "- conversation_start_ms=\(other.startMS) (\(DayTime.clockString(forMS: other.startMS))) \(title) [\(other.segments.count) lines]"
                }.joined(separator: "\n")
                sections.append("Note: \(meetings.count) meetings exist on \(day). Showing the latest one; pass conversation_start_ms to read another:\n\(others)")
            }

            if let summary = meeting.summary {
                var sumBlock = ["## Summary\n\(summary.summary)"]
                if !summary.keyPoints.isEmpty {
                    sumBlock.append("## Key Points\n" + summary.keyPoints.map { "- \($0)" }.joined(separator: "\n"))
                }
                if !summary.actionItems.isEmpty {
                    let items = summary.actionItems.map { item -> String in
                        let status = item.isDone ? "[x]" : "[ ]"
                        return "- \(status) [\(item.owner)] \(item.task)"
                    }.joined(separator: "\n")
                    sumBlock.append("## Action Items\n\(items)")
                }
                sections.append(sumBlock.joined(separator: "\n\n"))
            }

            let matchingNotes = notes.filter { $0.conversationStartMS == nil || $0.conversationStartMS == chosenStartMS }
            if !matchingNotes.isEmpty {
                let noteLines = matchingNotes.map { "[\(DayTime.clockString(forMS: $0.createdMS))] \($0.text)" }.joined(separator: "\n")
                sections.append("## Notes\n\(noteLines)")
            }

            if !chosenSegments.isEmpty {
                let total = chosenSegments.count
                let startIdx = min(max(1, offset), total)
                let endIdx = min(total, startIdx + limit - 1)
                var transcriptLines: [String] = []
                for idx in startIdx...endIdx {
                    let seg = chosenSegments[idx - 1]
                    let time = DayTime.clockString(forMS: seg.startMS)
                    let speaker = seg.displaySpeaker.map { "\($0): " } ?? ""
                    transcriptLines.append("L\(idx) [\(time)] \(speaker)\(seg.displayText)")
                }
                var body = "## Transcript (lines \(startIdx)-\(endIdx) of \(total))\n" + transcriptLines.joined(separator: "\n")
                if endIdx < total {
                    body += "\n[Use offset=\(endIdx + 1) to read further.]"
                }
                sections.append(body)
            }

            let citation = "\(day) \(clock) \(chosenTitle)"
            return PiToolExecutionResult(
                content: sections.joined(separator: "\n\n"),
                isError: false,
                citations: [citation],
                summary: "阅读会议 \(day) \(chosenTitle.prefix(18))"
            )
        } catch {
            return PiToolExecutionResult(
                content: "Failed to read meeting: \(error.localizedDescription)",
                isError: true,
                summary: "读取会议失败"
            )
        }
    }
}

// MARK: - 8. manage_todos

public struct PiManageTodosTool: PiAgentTool {
    private let store: Store?
    private let onTodosMutated: (@Sendable () -> Void)?

    public init(store: Store?, onTodosMutated: (@Sendable () -> Void)? = nil) {
        self.store = store
        self.onTodosMutated = onTodosMutated
    }

    public let name = "manage_todos"
    public let promptSnippet = "List, add, complete, reopen, or delete todo items in Earpiece's Todo List"
    public let promptGuidelines = [
        "Use manage_todos whenever the user asks to create todos/action items, inspect existing todos, mark tasks done/undone, or delete todos.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Read or update Earpiece's built-in Todo List (synced live with the Todo tab and floating Todo capsule). Supports actions: list, add (single or batch), complete, reopen, delete.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array([.string("list"), .string("add"), .string("complete"), .string("reopen"), .string("delete")]),
                        "description": .string("Todo operation to perform."),
                    ]),
                    "status": .object([
                        "type": .string("string"),
                        "enum": .array([.string("open"), .string("done"), .string("all")]),
                        "description": .string("Filter for action='list' (default: 'open')."),
                    ]),
                    "items": .object([
                        "type": .string("array"),
                        "description": .string("List of todo items to add when action='add'."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "task": .object([
                                    "type": .string("string"),
                                    "description": .string("Clear, actionable todo description."),
                                ]),
                                "owner": .object([
                                    "type": .string("string"),
                                    "description": .string("Owner name (defaults to '我')."),
                                ]),
                                "day": .object([
                                    "type": .string("string"),
                                    "description": .string("Optional YYYY-MM-DD date of the originating meeting (defaults to today)."),
                                ]),
                                "conversation_start_ms": .object([
                                    "type": .string("integer"),
                                    "description": .string("Optional originating meeting conversation_start_ms to link back to the meeting record."),
                                ]),
                                "source_title": .object([
                                    "type": .string("string"),
                                    "description": .string("Optional originating meeting title displayed as the todo source."),
                                ]),
                            ]),
                            "required": .array([.string("task")]),
                        ]),
                    ]),
                    "task": .object([
                        "type": .string("string"),
                        "description": .string("Shorthand for adding a single todo when action='add' without using 'items'."),
                    ]),
                    "owner": .object([
                        "type": .string("string"),
                        "description": .string("Optional owner for single-item 'add' (defaults to '我')."),
                    ]),
                    "day": .object([
                        "type": .string("string"),
                        "description": .string("Optional YYYY-MM-DD date for single-item 'add'."),
                    ]),
                    "conversation_start_ms": .object([
                        "type": .string("integer"),
                        "description": .string("Optional originating meeting start timestamp for single-item 'add'."),
                    ]),
                    "source_title": .object([
                        "type": .string("string"),
                        "description": .string("Optional originating meeting title for single-item 'add'."),
                    ]),
                    "ids": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Todo IDs (returned by action='list') for complete, reopen, or delete."),
                    ]),
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Single todo ID shorthand for complete, reopen, or delete."),
                    ]),
                ]),
                "required": .array([.string("action")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard !Task.isCancelled else { return .cancelled }
        guard let store else {
            return PiToolExecutionResult(
                content: "Earpiece todo store is unavailable in this session.",
                isError: true,
                summary: "待办库不可用"
            )
        }
        guard let action = arguments["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return PiToolExecutionResult(
                content: "Missing required parameter: action (list, add, complete, reopen, delete).",
                isError: true,
                summary: "缺少 action 参数"
            )
        }

        switch action {
        case "list":
            return listTodos(store: store, status: arguments["status"]?.stringValue?.lowercased() ?? "open")
        case "add":
            return addTodos(store: store, arguments: arguments)
        case "complete":
            return setDone(store: store, arguments: arguments, isDone: true)
        case "reopen":
            return setDone(store: store, arguments: arguments, isDone: false)
        case "delete":
            return deleteTodos(store: store, arguments: arguments)
        default:
            return PiToolExecutionResult(
                content: "Unsupported action '\(action)'. Allowed: list, add, complete, reopen, delete.",
                isError: true,
                summary: "不支持的待办操作"
            )
        }
    }

    private func listTodos(store: Store, status: String) -> PiToolExecutionResult {
        do {
            let summaries = try store.recentConversationSummaries(limitDays: 60)
            let manual = try store.manualTodos()
            var lines: [String] = []

            func shouldInclude(_ isDone: Bool) -> Bool {
                switch status {
                case "done": return isDone
                case "all": return true
                default: return !isDone
                }
            }

            for item in manual where shouldInclude(item.isDone) {
                let mark = item.isDone ? "[x]" : "[ ]"
                let source = item.sourceTitle.map { " | 来源: \($0)" } ?? ""
                lines.append("- \(mark) id=manual:\(item.id) | [\(item.owner)] \(item.task) (\(item.day)\(source))")
            }
            for summary in summaries {
                for item in summary.actionItems where shouldInclude(item.isDone) {
                    let mark = item.isDone ? "[x]" : "[ ]"
                    lines.append("- \(mark) id=ai:\(summary.day):\(summary.conversationStartMS):\(item.id) | [\(item.owner)] \(item.task) (\(summary.day) | 来源: \(summary.title))")
                }
            }

            if lines.isEmpty {
                let label = status == "done" ? "已完成" : (status == "all" ? "" : "未完成")
                return PiToolExecutionResult(
                    content: "No \(status) todo items found in Earpiece.",
                    isError: false,
                    summary: "暂无\(label)待办"
                )
            }
            return PiToolExecutionResult(
                content: "Earpiece Todo List (\(status), \(lines.count) items):\n" + lines.joined(separator: "\n"),
                isError: false,
                summary: "查看 \(lines.count) 条待办"
            )
        } catch {
            return PiToolExecutionResult(
                content: "Failed to list todos: \(error.localizedDescription)",
                isError: true,
                summary: "读取待办失败"
            )
        }
    }

    private struct PendingTodo {
        var task: String
        var owner: String
        var day: String
        var conversationStartMS: Int64?
        var sourceTitle: String?
    }

    private func addTodos(store: Store, arguments: [String: JSONValue]) -> PiToolExecutionResult {
        let today = DayTime.dayKey(for: Date())
        let defaultDay = arguments["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultStartMS = arguments["conversation_start_ms"]?.exactInt64
        let defaultSourceTitle = arguments["source_title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultOwner = arguments["owner"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        var pending: [PendingTodo] = []
        if let rawItems = arguments["items"]?.arrayValue {
            for entry in rawItems {
                guard let obj = entry.objectValue,
                      let rawTask = obj["task"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawTask.isEmpty else { continue }
                let ownerRaw = obj["owner"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? defaultOwner ?? ""
                let dayRaw = obj["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? defaultDay ?? ""
                let startMS = obj["conversation_start_ms"]?.exactInt64 ?? defaultStartMS
                let titleRaw = obj["source_title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? defaultSourceTitle
                pending.append(PendingTodo(
                    task: rawTask,
                    owner: ownerRaw.isEmpty ? "我" : ownerRaw,
                    day: dayRaw.isEmpty ? today : dayRaw,
                    conversationStartMS: startMS,
                    sourceTitle: (titleRaw?.isEmpty == false) ? titleRaw : nil
                ))
            }
        } else if let rawTask = arguments["task"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTask.isEmpty {
            let ownerRaw = defaultOwner ?? ""
            let dayRaw = defaultDay ?? ""
            pending.append(PendingTodo(
                task: rawTask,
                owner: ownerRaw.isEmpty ? "我" : ownerRaw,
                day: dayRaw.isEmpty ? today : dayRaw,
                conversationStartMS: defaultStartMS,
                sourceTitle: (defaultSourceTitle?.isEmpty == false) ? defaultSourceTitle : nil
            ))
        }

        guard !pending.isEmpty else {
            return PiToolExecutionResult(
                content: "No valid todo items provided. Pass 'items': [{\"task\": \"...\"}] or 'task': \"...\".",
                isError: true,
                summary: "缺少待办内容"
            )
        }

        do {
            var addedLines: [String] = []
            var skippedLines: [String] = []
            var newlyCreated: [ManualTodoRecord] = []
            try store.updateManualTodos { existingManual in
                let existingSummaries = try store.recentConversationSummaries(limitDays: 60)
                // Automatic summary matching is deliberately fuzzy. Explicit adds
                // must preserve small differences such as invoice or issue numbers.
                func taskKey(_ task: String) -> String {
                    task.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
                }
                var existingOpenTasks = Set(existingManual.filter { !$0.isDone }.map { taskKey($0.task) })
                for summary in existingSummaries {
                    existingOpenTasks.formUnion(summary.actionItems.filter { !$0.isDone }.map { taskKey($0.task) })
                }

                var daySummariesCache: [String: [ConversationSummaryRecord]] = [:]
                let baseNow = DayTime.nowMS()

                for (idx, item) in pending.enumerated() {
                    try Task.checkCancellation()
                    guard existingOpenTasks.insert(taskKey(item.task)).inserted else {
                        skippedLines.append("- [skipped duplicate] [\(item.owner)] \(item.task)")
                        continue
                    }
                    var resolvedTitle = item.sourceTitle
                    if resolvedTitle == nil, let startMS = item.conversationStartMS {
                        let daySums: [ConversationSummaryRecord]
                        if let cached = daySummariesCache[item.day] {
                            daySums = cached
                        } else {
                            daySums = try store.conversationSummaries(onDay: item.day)
                            daySummariesCache[item.day] = daySums
                        }
                        resolvedTitle = daySums.first(where: { $0.conversationStartMS == startMS })?.title
                    }
                    let record = ManualTodoRecord(
                        task: item.task,
                        owner: item.owner,
                        day: item.day,
                        createdMS: baseNow + Int64(pending.count - idx),
                        isDone: false,
                        sourceTitle: resolvedTitle,
                        conversationStartMS: item.conversationStartMS
                    )
                    newlyCreated.append(record)
                    let src = resolvedTitle.map { " | 来源: \($0)" } ?? ""
                    addedLines.append("- [added] id=manual:\(record.id) | [\(record.owner)] \(record.task) (\(record.day)\(src))")
                }
                existingManual.insert(contentsOf: newlyCreated, at: 0)
            }

            if !newlyCreated.isEmpty {
                onTodosMutated?()
                StorageLayout.postStoreDidMutate()
            }

            var report: [String] = []
            if !addedLines.isEmpty {
                report.append("Added \(newlyCreated.count) todo(s) to Earpiece Todo List:\n" + addedLines.joined(separator: "\n"))
            }
            if !skippedLines.isEmpty {
                report.append("Skipped \(skippedLines.count) already-open duplicate(s):\n" + skippedLines.joined(separator: "\n"))
            }
            let summaryText: String
            if newlyCreated.isEmpty {
                summaryText = "跳过 \(skippedLines.count) 条重复待办"
            } else if skippedLines.isEmpty {
                summaryText = "已写入 \(newlyCreated.count) 条待办"
            } else {
                summaryText = "已写入 \(newlyCreated.count) 条待办（跳过 \(skippedLines.count) 条重复）"
            }
            return PiToolExecutionResult(
                content: report.joined(separator: "\n\n"),
                isError: false,
                summary: summaryText
            )
        } catch {
            return PiToolExecutionResult(
                content: "Failed to save todos: \(error.localizedDescription)",
                isError: true,
                summary: "保存待办失败"
            )
        }
    }

    private func setDone(store: Store, arguments: [String: JSONValue], isDone: Bool) -> PiToolExecutionResult {
        let targets = extractIDs(from: arguments)
        guard !targets.isEmpty else {
            return PiToolExecutionResult(
                content: "Missing required 'ids' (or 'id') parameter. Call manage_todos with action='list' first to get IDs.",
                isError: true,
                summary: "缺少待办 ID"
            )
        }

        do {
            var updated: [String] = []
            var notFound: [String] = []

            try store.updateManualTodos { manual in
                for rawID in targets {
                    try Task.checkCancellation()
                    if let parsedAI = parseAITodoID(rawID) {
                        if try store.setActionItemDone(day: parsedAI.day, conversationStartMS: parsedAI.startMS, actionItemID: parsedAI.itemID, isDone: isDone) {
                            updated.append(rawID)
                        } else {
                            notFound.append(rawID)
                        }
                    } else {
                        let cleanID = rawID.hasPrefix("manual:") ? String(rawID.dropFirst("manual:".count)) : rawID
                        if let idx = manual.firstIndex(where: { $0.id == cleanID }) {
                            manual[idx].isDone = isDone
                            updated.append("manual:\(cleanID)")
                        } else {
                            notFound.append(rawID)
                        }
                    }
                }
            }
            if !updated.isEmpty {
                onTodosMutated?()
                StorageLayout.postStoreDidMutate()
            }

            let verb = isDone ? "completed" : "reopened"
            let zhVerb = isDone ? "标记完成" : "重新打开"
            var msg = "Marked \(updated.count) todo(s) as \(verb): \(updated.joined(separator: ", "))"
            if !notFound.isEmpty {
                msg += "\nNot found: \(notFound.joined(separator: ", "))"
            }
            return PiToolExecutionResult(
                content: msg,
                isError: updated.isEmpty,
                summary: updated.isEmpty ? "未找到对应待办" : "已\(zhVerb) \(updated.count) 条待办"
            )
        } catch {
            return PiToolExecutionResult(
                content: "Failed to update todos: \(error.localizedDescription)",
                isError: true,
                summary: "更新待办失败"
            )
        }
    }

    private func deleteTodos(store: Store, arguments: [String: JSONValue]) -> PiToolExecutionResult {
        let targets = extractIDs(from: arguments)
        guard !targets.isEmpty else {
            return PiToolExecutionResult(
                content: "Missing required 'ids' (or 'id') parameter. Call manage_todos with action='list' first to get IDs.",
                isError: true,
                summary: "缺少待办 ID"
            )
        }

        do {
            var deleted: [String] = []
            var notFound: [String] = []

            try store.updateManualTodos { manual in
                for rawID in targets {
                    try Task.checkCancellation()
                    if let parsedAI = parseAITodoID(rawID) {
                        if try store.deleteActionItem(day: parsedAI.day, conversationStartMS: parsedAI.startMS, actionItemID: parsedAI.itemID) {
                            deleted.append(rawID)
                        } else {
                            notFound.append(rawID)
                        }
                    } else {
                        let cleanID = rawID.hasPrefix("manual:") ? String(rawID.dropFirst("manual:".count)) : rawID
                        let before = manual.count
                        manual.removeAll { $0.id == cleanID }
                        if manual.count < before {
                            deleted.append("manual:\(cleanID)")
                        } else {
                            notFound.append(rawID)
                        }
                    }
                }
            }
            if !deleted.isEmpty {
                onTodosMutated?()
                StorageLayout.postStoreDidMutate()
            }

            var msg = "Deleted \(deleted.count) todo(s): \(deleted.joined(separator: ", "))"
            if !notFound.isEmpty {
                msg += "\nNot found: \(notFound.joined(separator: ", "))"
            }
            return PiToolExecutionResult(
                content: msg,
                isError: deleted.isEmpty,
                summary: deleted.isEmpty ? "未找到对应待办" : "已删除 \(deleted.count) 条待办"
            )
        } catch {
            return PiToolExecutionResult(
                content: "Failed to delete todos: \(error.localizedDescription)",
                isError: true,
                summary: "删除待办失败"
            )
        }
    }

    private func extractIDs(from arguments: [String: JSONValue]) -> [String] {
        var ids: [String] = []
        if let arr = arguments["ids"]?.arrayValue {
            ids.append(contentsOf: arr.compactMap(\.stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        if let single = arguments["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !single.isEmpty {
            ids.append(single)
        }
        return ids
    }

    private func parseAITodoID(_ raw: String) -> (day: String, startMS: Int64, itemID: String)? {
        guard raw.hasPrefix("ai:") else { return nil }
        let parts = raw.dropFirst(3).split(separator: ":", maxSplits: 2)
        guard parts.count == 3, let startMS = Int64(parts[1]) else { return nil }
        return (String(parts[0]), startMS, String(parts[2]))
    }
}
