import Foundation

/// Output returned by any `PiAgentTool` execution. Errors are returned as data (`isError = true`)
/// rather than throwing out of the agent loop so the model can recover or switch tools.
public struct PiToolExecutionResult: Equatable, Sendable {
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

public protocol PiAgentTool: Sendable {
    var name: String { get }
    var promptSnippet: String { get }
    var promptGuidelines: [String] { get }
    var definition: LLMToolDefinition { get }
    func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult
}

public enum PiAgentToolRegistry {
    /// Builds the full orthogonal read-only toolset for the Mini-Pi Agent Loop.
    public static func defaultTools(
        workspaceIndexer: WorkspaceIndexer,
        store: Store?,
        pinnedMeetingKeys: [String] = []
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
        tools.append(PiSearchMeetingsTool(store: store, pinnedMeetingKeys: pinnedMeetingKeys))
        tools.append(PiReadMeetingTool(store: store))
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
        let targetStartMS: Int64? = {
            if let v = arguments["conversation_start_ms"] {
                switch v {
                case .int(let i): return i
                case .double(let d) where d.isFinite: return Int64(d)
                case .string(let s): return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines))
                default: return nil
                }
            }
            return nil
        }()
        let offset = max(1, arguments["offset"]?.intValue ?? 1)
        let limit = max(1, min(arguments["limit"]?.intValue ?? 150, 400))

        do {
            let summaries = try store.conversationSummaries(onDay: day)
            let segments = try store.segments(onDay: day)
            let notes = try store.notes(onDay: day)
            let conversations = ConversationGrouper.group(segments)

            guard !segments.isEmpty || !summaries.isEmpty else {
                return PiToolExecutionResult(
                    content: "No recorded meeting found on \(day).",
                    isError: false,
                    summary: "\(day) 无会议记录"
                )
            }

            let chosenSummary: ConversationSummaryRecord?
            let chosenSegments: [SegmentRecord]
            let chosenTitle: String
            let chosenStartMS: Int64

            if let targetStartMS {
                chosenSummary = summaries.first(where: { $0.conversationStartMS == targetStartMS })
                if let conv = conversations.first(where: { $0.startMS == targetStartMS }) {
                    chosenSegments = conv.segments
                    chosenStartMS = conv.startMS
                } else if let sum = chosenSummary {
                    chosenSegments = segments.filter { $0.startMS >= sum.conversationStartMS && $0.startMS <= sum.conversationEndMS }
                    chosenStartMS = sum.conversationStartMS
                } else if let nearest = conversations.min(by: { abs($0.startMS - targetStartMS) < abs($1.startMS - targetStartMS) }) {
                    chosenSegments = nearest.segments
                    chosenStartMS = nearest.startMS
                } else {
                    chosenSegments = segments
                    chosenStartMS = segments.first?.startMS ?? targetStartMS
                }
                chosenTitle = chosenSummary?.title ?? "对话记录"
            } else if conversations.count == 1 {
                chosenSegments = conversations[0].segments
                chosenStartMS = conversations[0].startMS
                chosenSummary = summaries.first(where: { $0.conversationStartMS == chosenStartMS }) ?? summaries.first
                chosenTitle = chosenSummary?.title ?? "对话记录"
            } else if let lastSummary = summaries.last, conversations.isEmpty {
                chosenSummary = lastSummary
                chosenSegments = []
                chosenStartMS = lastSummary.conversationStartMS
                chosenTitle = lastSummary.title
            } else {
                // Multiple meetings on this day and no conversation_start_ms given: list meetings + read the latest one.
                let latest = conversations.last!
                chosenSegments = latest.segments
                chosenStartMS = latest.startMS
                chosenSummary = summaries.first(where: { $0.conversationStartMS == chosenStartMS })
                chosenTitle = chosenSummary?.title ?? "对话记录"
            }

            var sections: [String] = []
            let clock = DayTime.clockString(forMS: chosenStartMS)
            sections.append("# \(day) \(clock) \(chosenTitle)")

            if targetStartMS == nil && conversations.count > 1 {
                let others = conversations.map { conv -> String in
                    let t = summaries.first(where: { $0.conversationStartMS == conv.startMS })?.title ?? "对话记录"
                    return "- conversation_start_ms=\(conv.startMS) (\(DayTime.clockString(forMS: conv.startMS))) \(t) [\(conv.segments.count) lines]"
                }.joined(separator: "\n")
                sections.append("Note: \(conversations.count) meetings exist on \(day). Showing the latest one; pass conversation_start_ms to read another:\n\(others)")
            }

            if let summary = chosenSummary {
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
