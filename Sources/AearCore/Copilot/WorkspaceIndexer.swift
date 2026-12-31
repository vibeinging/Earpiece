import Foundation
import Darwin
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(AppKit)
import AppKit
#endif

public final class WorkspaceIndexer: @unchecked Sendable {
    private struct File {
        let root: String
        let relative: String
        var path: String { root + relative }
        func displayPath(multiRoot: Bool) -> String {
            multiRoot ? (root as NSString).lastPathComponent + "/" + relative : relative
        }
    }

    private struct Snapshot {
        var roots: [String] = []
        var brief: WorkspaceBrief?
        var glossary: [String] = []
    }

    // Serialize rebuilds separately so readers can keep using the last complete snapshot.
    private let buildLock = NSLock()
    private let lock = NSLock()
    private var snapshot = Snapshot()

    public init() {}

    public func clear() {
        buildLock.withLock { lock.withLock { snapshot = Snapshot() } }
    }

    public func currentBrief() -> WorkspaceBrief? {
        lock.withLock { snapshot.brief }
    }

    /// Bind all reads for an engine configuration to the same completed build.
    /// The collections share storage until changed. An unfinished profile has no files.
    func snapshot(matching brief: WorkspaceBrief?) -> WorkspaceIndexer {
        let reader = WorkspaceIndexer()
        guard let brief else { return reader }
        lock.withLock {
            if snapshot.brief == brief { reader.snapshot = snapshot }
        }
        return reader
    }

    public func index(
        profile: CopilotWorkspaceProfile, historicalHits: [HistoricalMeetingHit] = [],
        userRoleBrief: String = "", maxBriefChars: Int = 2800, extraFolderPaths: [String] = []
    ) -> WorkspaceBrief {
        buildLock.lock()
        defer { buildLock.unlock() }
        let start = DispatchTime.now().uptimeNanoseconds
        let combinedPaths = profile.folderPaths + extraFolderPaths.filter { !profile.folderPaths.contains($0) }
        let roots = combinedPaths.compactMap { path -> String? in
            guard !Self.blockedPath(path), let path = Self.canonical(path), !Self.blockedPath(path) else { return nil }
            return path == "/" ? path : path + "/"
        }
        var next = Snapshot(roots: roots)
        var count = 0
        var modules = Set<String>()
        var overview = [String]()
        for root in roots {
            Self.walk(root, under: root) { file in
                count += 1
                let path = file.relative as NSString
                let directory = path.deletingLastPathComponent
                if modules.count < 24 {
                    modules.insert(directory.isEmpty ? path.lastPathComponent :
                        directory.split(separator: "/").prefix(2).joined(separator: "/") + "/")
                }
                let label = String((path.lastPathComponent as NSString).deletingPathExtension.prefix(48))
                if next.glossary.count < 32, !next.glossary.contains(label) {
                    next.glossary.append(label)
                }
                if overview.count < 2, ["readme", "readme.md"].contains(file.relative.lowercased()),
                   let lines = Self.lines(file.path), let paragraph = Self.overview(lines) {
                    overview.append("\(file.relative)：\(paragraph)")
                }
                return true
            }
        }
        for term in profile.preparedGlossary where next.glossary.count < 64 && !next.glossary.contains(term) {
            next.glossary.append(term)
        }
        // The engine supplies the role separately. Keep searchable content out of its frozen prefix.
        let pins = CopilotMeetingPins(profile.pinnedMeetingKeys)
        var context = ["目标：\(profile.sessionGoal.prefix(500))"]
        for hit in historicalHits.lazy.filter({ pins.contains(day: $0.day, start: $0.conversationStartMS) }).prefix(4) {
            context.append("置顶会议：\(hit.day) \(hit.title.prefix(60)) \(hit.snippet.prefix(180))")
        }
        context += overview
        if !modules.isEmpty { context.append("目录与模块：" + modules.sorted().prefix(24).joined(separator: "、")) }
        if !next.glossary.isEmpty { context.append("文件名：" + next.glossary.prefix(32).joined(separator: "、")) }
        var prompt = ""
        for character in context.joined(separator: "\n").prefix(max(0, maxBriefChars)) {
            guard prompt.utf8.count + character.utf8.count < 2048 else { break }
            prompt.append(character)
        }
        let brief = WorkspaceBrief(
            profileID: profile.id, profileName: profile.name,
            promptContext: prompt, glossaryTerms: next.glossary,
            indexedFileCount: count, indexedChunkCount: 0,
            buildElapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000),
            oralToCodeSynonyms: profile.preparedSynonyms,
            preparedCheatSheet: profile.preparedCheatSheet
        )
        next.brief = brief
        lock.withLock { snapshot = next }
        return brief
    }

    private static func overview(_ lines: [String]) -> String? {
        for line in lines.prefix(32) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") { continue }
            if text.hasPrefix("```") || text.hasPrefix("~~~") || line.hasPrefix("    ") { return nil }
            return String(text.prefix(180))
        }
        return nil
    }

    public func search(query: String, limit: Int = 5) -> [WorkspaceSearchHit] {
        search(query: query, limit: limit, deadline: .now() + .seconds(2))
    }

    public func search(query: String, limit: Int, deadline: DispatchTime) -> [WorkspaceSearchHit] {
        let tokens = FastSearchTokenizer.tokenizeQuery(query)
        guard limit > 0, !tokens.terms.isEmpty else { return [] }
        let roots = lock.withLock { snapshot.roots }
        let terms = tokens.terms.filter { !$0.hasPrefix("u:") || tokens.bigrams.isEmpty }
            .map { $0.hasPrefix("u:") ? String($0.dropFirst(2)) : $0 }
        let needles = terms.map { Array($0.utf8) }
        let capacity = min(limit, 200)
        var hits = [WorkspaceSearchHit]()
        var deferredDocs = [File]()

        func scoreFile(_ file: File, text: String, pathTerms: [String], activeIndices: [Int]) {
            let lines = Self.splitLines(text)
            for (position, candidate) in Self.chunks(file, lines: lines).enumerated() {
                var chunk = candidate
                if Task.isCancelled || DispatchTime.now() >= deadline { return }
                var matches = [String]()
                var score = 0.0
                for idx in activeIndices {
                    let term = terms[idx]
                    let needle = needles[idx]
                    let inPath = pathTerms.contains(term)
                    let inHeading = !chunk.headingOrSymbol.isEmpty && Self.utf8Contains(chunk.headingOrSymbol, needle: needle)
                    let inBody = Self.utf8Contains(chunk.snippet, needle: needle)
                    guard inBody || inHeading || (position == 0 && inPath) else { continue }
                    matches.append(term)
                    let weight = tokens.exactSymbols.contains(term) ? 4.0 : 1.0
                    score += weight * (inHeading || inPath ? 2 : 1)
                }
                guard !matches.isEmpty else { continue }
                if hits.count == capacity, let last = hits.last, score <= last.score { continue }
                chunk.snippet = String(chunk.snippet.prefix(8192))
                chunk.symbols = FastSearchTokenizer.tokenizeQuery(chunk.snippet).exactSymbols
                let citation = "\(file.displayPath(multiRoot: roots.count > 1)):\(chunk.startLine)-\(chunk.endLine)"
                let hit = WorkspaceSearchHit(chunk: chunk, score: score, matchedTerms: matches, citation: citation)
                hits.insert(hit, at: hits.firstIndex { $0.score < score } ?? hits.count)
                if hits.count > capacity { hits.removeLast() }
            }
        }

        func upperBound(_ indices: [Int]) -> Double {
            var total = 0.0
            for idx in indices {
                total += (tokens.exactSymbols.contains(terms[idx]) ? 4.0 : 1.0) * 2.0
            }
            return total
        }

        for root in roots {
            Self.walk(root, under: root, deadline: deadline) { file in
                let ext = (file.relative as NSString).pathExtension.lowercased()
                if ext == "pdf" || ext == "rtf" || ext == "docx" {
                    deferredDocs.append(file)
                    return true
                }
                let path = file.relative.lowercased()
                let pathTerms = terms.filter { path.contains($0) }
                guard let data = Self.rawBytes(file.path), !data.contains(0) else { return true }
                var active = [Int]()
                for i in terms.indices {
                    if pathTerms.contains(terms[i]) || Self.bytesContain(data, needle: needles[i], ignoreCase: true) {
                        active.append(i)
                    }
                }
                guard !active.isEmpty else { return true }
                if hits.count == capacity, let last = hits.last, upperBound(active) <= last.score { return true }
                guard let text = Self.decode(data, ext: ext) else { return true }
                scoreFile(file, text: text, pathTerms: pathTerms, activeIndices: active)
                return true
            }
        }

        for file in deferredDocs {
            if Task.isCancelled || DispatchTime.now() >= deadline { break }
            autoreleasepool {
                let path = file.relative.lowercased()
                let pathTerms = terms.filter { path.contains($0) }
                guard let text = Self.text(file.path) else { return }
                var active = [Int]()
                for i in terms.indices {
                    if pathTerms.contains(terms[i]) || Self.utf8Contains(text, needle: needles[i]) {
                        active.append(i)
                    }
                }
                guard !active.isEmpty else { return }
                if hits.count == capacity, let last = hits.last, upperBound(active) <= last.score { return }
                scoreFile(file, text: text, pathTerms: pathTerms, activeIndices: active)
            }
        }
        return hits
    }

    public func readFileWindow(absolutePath: String, aroundLine: Int, radius: Int = 25) -> String? {
        guard radius >= 0, aroundLine > 0, !Self.blockedPath(absolutePath), let path = Self.canonical(absolutePath) else { return nil }
        let roots = lock.withLock { snapshot.roots }
        guard roots.contains(where: { path.hasPrefix($0) }), !Self.blockedPath(path),
              Self.allowed(URL(fileURLWithPath: path).lastPathComponent),
              let lines = Self.lines(path), aroundLine <= lines.count else { return nil }
        let lower = max(0, aroundLine - 1 - radius)
        let upper = aroundLine + min(radius, lines.count - aroundLine)
        return lines[lower..<upper].joined(separator: "\n")
    }

    private static let excluded: Set<String> = [
        ".git", ".hg", ".svn", ".build", "build", "deriveddata", "dist", "node_modules",
        "venv", ".venv", "__pycache__", "pods", "vendor", ".next", "target"
    ]
    private static let sensitive: Set<String> = [
        ".env", "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml", ".netrc", "id_rsa", "id_ed25519"
    ]
    private static let docs: Set<String> = ["md", "mdx", "markdown", "txt", "rst", "pdf", "rtf", "docx", "html", "htm"]
    private static let configs: Set<String> = ["json", "yaml", "yml", "toml", "ini", "xml", "plist", "conf", "properties"]
    private static let code: Set<String> = [
        "swift", "m", "mm", "h", "hpp", "c", "cpp", "cc", "cs", "go", "rs", "java", "kt", "py", "rb",
        "js", "jsx", "ts", "tsx", "mjs", "vue", "sql", "sh", "bash", "zsh", "php", "scala", "dart", "css"
    ]
    private static let byteLimit = 1_572_864

    // Foundation may shorten /private/tmp back to /tmp, which O_NOFOLLOW_ANY rejects.
    private static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains(".."), !path.utf8.contains(0),
              let resolved = realpath(URL(fileURLWithPath: path).standardizedFileURL.path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    private static func blockedPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { excluded.contains($0.lowercased()) || isSensitiveFileName(String($0)) }
    }

    private static func allowed(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower == "readme" { return true }
        guard !isSensitiveFileName(lower) else { return false }
        let ext = (lower as NSString).pathExtension
        return docs.contains(ext) || configs.contains(ext) || code.contains(ext)
    }

    @discardableResult
    private static func walk(
        _ directory: String, under root: String, deadline: DispatchTime = .distantFuture,
        visit: (File) -> Bool
    ) -> Bool {
        guard let walker = FileManager.default.enumerator(atPath: directory) else { return true }
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        while let relative = walker.nextObject() as? String {
            if Task.isCancelled || DispatchTime.now() >= deadline { return false }
            let name = (relative as NSString).lastPathComponent
            if excluded.contains(name.lowercased()) || isSensitiveFileName(name) {
                walker.skipDescendants()
                continue
            }
            guard allowed(name) else { continue }
            let path = prefix + relative
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= byteLimit else { continue }
            if !autoreleasepool(invoking: { visit(File(root: root, relative: String(path.dropFirst(root.count)))) }) {
                return false
            }
        }
        return true
    }

    private static func splitLines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }

    private static func lines(_ path: String) -> [String]? {
        text(path).map(splitLines)
    }

    private static func rawBytes(_ path: String) -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= byteLimit,
              let data = try? handle.read(upToCount: byteLimit + 1), data.count <= byteLimit else { return nil }
        return data
    }

    private static func bytesContain(base: UnsafePointer<UInt8>, count: Int, needle: [UInt8], ignoreCase: Bool) -> Bool {
        let nLen = needle.count
        guard nLen > 0, count >= nLen else { return false }
        return needle.withUnsafeBufferPointer { nBuf in
            guard let nBase = nBuf.baseAddress else { return false }
            let limit = count - nLen
            let first = nBase[0]
            if !ignoreCase {
                var i = 0
                while i <= limit {
                    guard let hit = memchr(base + i, Int32(first), limit - i + 1) else { return false }
                    let pos = UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)) - base
                    if nLen == 1 || memcmp(base + pos + 1, nBase + 1, nLen - 1) == 0 {
                        return true
                    }
                    i = pos + 1
                }
                return false
            }
            let alt = (first >= 97 && first <= 122) ? first &- 32 : first
            for i in 0...limit {
                let b = base[i]
                if b != first && b != alt { continue }
                var j = 1
                while j < nLen {
                    var c = base[i + j]
                    if c >= 65 && c <= 90 { c &+= 32 }
                    if c != nBase[j] { break }
                    j += 1
                }
                if j == nLen { return true }
            }
            return false
        }
    }

    private static func bytesContain(_ data: Data, needle: [UInt8], ignoreCase: Bool) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return bytesContain(base: base, count: raw.count, needle: needle, ignoreCase: ignoreCase)
        }
    }

    private static func utf8Contains(_ string: String, needle: [UInt8]) -> Bool {
        var copy = string
        return copy.withUTF8 { buf in
            guard let base = buf.baseAddress else { return false }
            return bytesContain(base: base, count: buf.count, needle: needle, ignoreCase: true)
        }
    }

    private static func decode(_ data: Data, ext: String) -> String? {
        switch ext {
        #if canImport(PDFKit)
        case "pdf": return PDFDocument(data: data)?.string
        #endif
        #if canImport(AppKit)
        case "rtf", "docx":
            let type: NSAttributedString.DocumentType = ext == "rtf" ? .rtf : .officeOpenXML
            return try? NSAttributedString(data: data, options: [.documentType: type], documentAttributes: nil).string
        #endif
        case "html", "htm":
            // Avoid loading remote resources through the AppKit HTML importer.
            return String(data: data, encoding: .utf8)?.replacingOccurrences(
                of: "<[^>]*>", with: " ", options: .regularExpression
            )
        default:
            guard !data.contains(0) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    private static func text(_ path: String) -> String? {
        guard let data = rawBytes(path) else { return nil }
        return decode(data, ext: (path as NSString).pathExtension.lowercased())
    }

    private static let declaration = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:public|private|internal|open|final|static|override|async|export|default|abstract|fileprivate|mutating|indirect)\s+)*(?:func|function|def|class|struct|enum|protocol|actor|interface|type|export(?:\s+(?:const|let|var))?|(?i:CREATE\s+TABLE(?:\s+IF\s+NOT\s+EXISTS)?))\s+[\x60"\[]?([\w.]+)"#
    )

    private static func chunks(_ file: File, lines: [String]) -> [WorkspaceChunk] {
        let ext = (file.relative as NSString).pathExtension.lowercased()
        let kind: WorkspaceChunk.Kind = docs.contains(ext) ? .doc : configs.contains(ext) ? .config : .code
        var boundaries = [(0, "")]
        var headings = [String]()
        let markdown = ["md", "mdx", "markdown"].contains(ext)
        var fence: (marker: Character, width: Int)?
        for (i, line) in lines.enumerated() {
            if markdown {
                let trimmed = line.drop(while: { $0.isWhitespace })
                if let open = fence {
                    let run = trimmed.prefix(while: { $0 == open.marker })
                    if run.count >= open.width, trimmed.dropFirst(run.count).allSatisfy(\.isWhitespace) {
                        fence = nil
                    }
                    continue
                }
                if let marker = trimmed.first, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    fence = (marker, trimmed.prefix(while: { $0 == marker }).count)
                    continue
                }
            }
            if kind == .doc, line.first == "#" {
                let depth = line.prefix(while: { $0 == "#" }).count
                guard depth <= 3, line.dropFirst(depth).first?.isWhitespace == true else { continue }
                headings = Array(headings.prefix(depth - 1))
                while headings.count < depth - 1 { headings.append("") }
                headings.append(String(line.dropFirst(depth).prefix(100)).trimmingCharacters(in: .whitespaces))
                boundaries.append((i, headings.filter { !$0.isEmpty }.joined(separator: " › ")))
            } else if kind == .code,
                      let match = declaration.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let range = Range(match.range(at: 1), in: line) {
                boundaries.append((i, String(line[range].prefix(100))))
            }
        }
        if kind == .code, lines.count >= 25 {
            // Keep adjacent short declarations together. Split long bodies at the
            // last line that still leaves at least 25 lines for the next window.
            var grouped = [(Int, String)]()
            var start = 0
            var labels = [String]()
            for (line, label) in boundaries where !label.isEmpty {
                if line - start >= 25, lines.count - line >= 25 {
                    grouped.append((start, labels.joined(separator: ", ")))
                    labels.removeAll(keepingCapacity: true)
                    start = line
                }
                labels.append(label)
            }
            grouped.append((start, labels.joined(separator: ", ")))
            boundaries = grouped
        }
        boundaries.append((lines.count, ""))
        var result = [WorkspaceChunk]()
        for ((start, heading), (end, _)) in zip(boundaries, boundaries.dropFirst()) {
            var offset = start
            while offset < end {
                let remaining = end - offset
                let upper = remaining <= 65 ? end : offset + min(65, remaining - 25)
                let body = lines[offset..<upper].joined(separator: "\n")
                if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.append(WorkspaceChunk(
                        id: "\(file.path)#L\(offset + 1)", rootPath: file.root == "/" ? "/" : String(file.root.dropLast()),
                        relativePath: file.relative, absolutePath: file.path, kind: kind, headingOrSymbol: heading,
                        startLine: offset + 1, endLine: upper, snippet: body
                    ))
                }
                offset = upper
            }
        }
        return result
    }
}

// MARK: - Read-only Agent Tool Primitives

public enum WorkspaceToolError: Error, LocalizedError, Equatable, Sendable {
    case noWorkspaceAttached
    case pathOutsideWorkspace(String)
    case sensitiveOrBlockedPath(String)
    case fileNotFound(String)
    case unreadableFile(String)
    case invalidPattern(String)

    public var errorDescription: String? {
        switch self {
        case .noWorkspaceAttached:
            return "No project workspace folder is attached. You can still use search_meetings / read_meeting or answer from the live meeting context."
        case .pathOutsideWorkspace(let path):
            return "Access denied: path '\(path)' is outside the attached workspace."
        case .sensitiveOrBlockedPath(let path):
            return "Access denied: '\(path)' is a blocked or sensitive path."
        case .fileNotFound(let path):
            return "Path not found in workspace: '\(path)'."
        case .unreadableFile(let path):
            return "Cannot read '\(path)' (binary, symlink, directory, or exceeds size limit)."
        case .invalidPattern(let detail):
            return "Invalid search pattern: \(detail)"
        }
    }
}

public extension WorkspaceIndexer {
    private static let agentOutputByteLimit = 32_768
    private static let sensitiveExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keystore", "jks"]

    /// Canonical root directories currently attached to this workspace (without trailing slash except "/").
    func workspaceRoots() -> [String] {
        lock.withLock {
            snapshot.roots.map { $0 == "/" ? "/" : String($0.dropLast()) }
        }
    }

    /// Resolve citations against the current workspace, including newly created files.
    func resolveCitation(_ citation: String) -> (url: URL, line: Int)? {
        let trimmed = citation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0]).trimmingCharacters(in: .whitespaces)
        guard !rawPath.isEmpty else { return nil }
        let line: Int
        if parts.count == 2 {
            let linePart = parts[1].split(separator: "-", maxSplits: 1).first ?? parts[1]
            line = max(1, Int(linePart.trimmingCharacters(in: .whitespaces)) ?? 1)
        } else {
            line = 1
        }
        let roots = lock.withLock { snapshot.roots }
        guard case .success(let target) = resolveTarget(rawPath, roots: roots, requireDirectory: false),
              !target.isDirectory, Self.allowed((target.absolutePath as NSString).lastPathComponent) else { return nil }
        return (URL(fileURLWithPath: target.absolutePath), line)
    }

    /// Loads `AGENTS.md` / `CLAUDE.md` from workspace roots for pi's `<project_context>` section.
    func loadProjectContextFiles(maxCharsPerFile: Int = 8000) -> [PiSystemPrompt.ContextFile] {
        let roots = lock.withLock { snapshot.roots }
        var loaded: [PiSystemPrompt.ContextFile] = []
        var seenCanonical = Set<String>()
        let candidateNames = ["AGENTS.md", "CLAUDE.md"]

        for root in roots {
            for name in candidateNames {
                let rawPath = root + name
                guard let resolved = Self.canonical(rawPath),
                      resolved.hasPrefix(root),
                      !Self.blockedPath(String(resolved.dropFirst(root.count))),
                      seenCanonical.insert(resolved).inserted,
                      let lines = Self.lines(resolved) else { continue }
                let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !joined.isEmpty else { continue }
                let clipped = joined.count > maxCharsPerFile
                    ? String(joined.prefix(maxCharsPerFile)) + "\n...[truncated]"
                    : joined
                let displayPath = roots.count > 1
                    ? "\(URL(fileURLWithPath: String(root.dropLast())).lastPathComponent)/\(name)"
                    : name
                loaded.append(PiSystemPrompt.ContextFile(path: displayPath, content: clipped))
            }
        }
        return loaded
    }

    /// Lists files and subdirectories at `path` (defaults to workspace root(s)).
    func listDirectory(path: String? = nil, limit: Int = 500) -> Result<String, WorkspaceToolError> {
        let roots = lock.withLock { snapshot.roots }
        guard !roots.isEmpty else { return .failure(.noWorkspaceAttached) }
        let clampedLimit = max(1, min(limit, 500))
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if trimmed.isEmpty || trimmed == "." {
            if roots.count == 1 {
                return listSingleDirectory(absoluteDir: String(roots[0].dropLast()), root: roots[0], limit: clampedLimit)
            }
            var sections: [String] = []
            for root in roots {
                let rootDir = root == "/" ? "/" : String(root.dropLast())
                let rootName = URL(fileURLWithPath: rootDir).lastPathComponent
                switch listSingleDirectory(absoluteDir: rootDir, root: root, limit: clampedLimit) {
                case .success(let body):
                    sections.append("=== \(rootName)/ ===\n\(body)")
                case .failure:
                    continue
                }
            }
            return .success(Self.truncateOutput(sections.joined(separator: "\n\n")))
        }

        switch resolveTarget(trimmed, roots: roots, requireDirectory: true) {
        case .failure(let error):
            return .failure(error)
        case .success(let target):
            return listSingleDirectory(absoluteDir: target.absolutePath, root: target.root, limit: clampedLimit)
        }
    }

    /// Finds workspace files matching a glob pattern (`*`, `**`, `?`).
    func findFiles(pattern: String, path: String? = nil, limit: Int = 200) -> Result<String, WorkspaceToolError> {
        let roots = lock.withLock { snapshot.roots }
        guard !roots.isEmpty else { return .failure(.noWorkspaceAttached) }
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else {
            return .failure(.invalidPattern("pattern must not be empty"))
        }
        guard let regex = Self.globToRegex(trimmedPattern) else {
            return .failure(.invalidPattern("could not compile glob '\(trimmedPattern)'"))
        }
        let clampedLimit = max(1, min(limit, 500))
        let matchBasenameOnly = !trimmedPattern.contains("/")

        let targets: [(root: String, dir: String)]
        let trimmedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedPath.isEmpty || trimmedPath == "." {
            targets = roots.map { ($0, $0 == "/" ? "/" : String($0.dropLast())) }
        } else {
            switch resolveTarget(trimmedPath, roots: roots, requireDirectory: true) {
            case .failure(let error): return .failure(error)
            case .success(let target): targets = [(target.root, target.absolutePath)]
            }
        }

        var matches: [String] = []
        var truncated = false
        for target in targets {
            let rootPrefix = roots.count > 1
                ? URL(fileURLWithPath: target.root == "/" ? "/" : String(target.root.dropLast())).lastPathComponent + "/"
                : ""
            let dirPrefix = target.dir.hasSuffix("/") ? target.dir : target.dir + "/"
            guard let walker = FileManager.default.enumerator(atPath: target.dir) else { continue }
            while let relFromDir = walker.nextObject() as? String {
                let name = (relFromDir as NSString).lastPathComponent
                if Self.excluded.contains(name.lowercased()) || Self.isSensitiveFileName(name) {
                    walker.skipDescendants()
                    continue
                }
                let absPath = dirPrefix + relFromDir
                var info = stat()
                guard lstat(absPath, &info) == 0 else { continue }
                let isDir = (info.st_mode & S_IFMT) == S_IFDIR
                let isReg = (info.st_mode & S_IFMT) == S_IFREG
                guard isDir || isReg else { continue }

                let relFromRoot = absPath.hasPrefix(target.root) ? String(absPath.dropFirst(target.root.count)) : relFromDir
                let candidate = matchBasenameOnly ? name : relFromRoot
                let range = NSRange(candidate.startIndex..., in: candidate)
                if regex.firstMatch(in: candidate, range: range) != nil {
                    matches.append(rootPrefix + relFromRoot + (isDir ? "/" : ""))
                    if matches.count >= clampedLimit {
                        truncated = true
                        break
                    }
                }
            }
            if truncated { break }
        }

        if matches.isEmpty {
            return .success("No files found matching pattern '\(trimmedPattern)'.")
        }
        matches.sort()
        var output = matches.joined(separator: "\n")
        if truncated {
            output += "\n[\(clampedLimit) results limit reached. Narrow your pattern or path.]"
        }
        return .success(Self.truncateOutput(output))
    }

    /// Searches workspace file contents using regex or literal matching.
    func grepFiles(
        pattern: String,
        path: String? = nil,
        glob: String? = nil,
        ignoreCase: Bool = false,
        literal: Bool = false,
        context: Int = 0,
        limit: Int = 100
    ) -> Result<(output: String, citations: [String]), WorkspaceToolError> {
        let roots = lock.withLock { snapshot.roots }
        guard !roots.isEmpty else { return .failure(.noWorkspaceAttached) }
        guard !pattern.isEmpty else { return .failure(.invalidPattern("pattern must not be empty")) }

        let regexPattern = literal ? NSRegularExpression.escapedPattern(for: pattern) : pattern
        var options: NSRegularExpression.Options = []
        if ignoreCase { options.insert(.caseInsensitive) }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: regexPattern, options: options)
        } catch {
            return .failure(.invalidPattern(error.localizedDescription))
        }

        let globRegex: NSRegularExpression?
        let globBasenameOnly: Bool
        if let g = glob?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            guard let compiled = Self.globToRegex(g) else {
                return .failure(.invalidPattern("invalid glob '\(g)'"))
            }
            globRegex = compiled
            globBasenameOnly = !g.contains("/")
        } else {
            globRegex = nil
            globBasenameOnly = false
        }

        let clampedLimit = max(1, min(limit, 200))
        let clampedContext = max(0, min(context, 5))

        let trimmedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targets: [ResolvedWorkspaceTarget]
        if trimmedPath.isEmpty || trimmedPath == "." {
            targets = roots.map { .init(root: $0, absolutePath: $0, relativePath: "", isDirectory: true) }
        } else {
            switch resolveTarget(trimmedPath, roots: roots, requireDirectory: false) {
            case .failure(let error): return .failure(error)
            case .success(let target): targets = [target]
            }
        }

        var outputLines: [String] = []
        var citations: [String] = []
        var seenCitations = Set<String>()
        var matchCount = 0
        var truncated = false
        var bytesUsed = 0

        let deadline = DispatchTime.now() + .seconds(2)
        let literalNeedle = literal ? Array((ignoreCase ? pattern.lowercased() : pattern).utf8) : nil
        let wholeFileRegex = try? NSRegularExpression(pattern: regexPattern, options: options.union(.anchorsMatchLines))
        var deferredDocs = [File]()
        func scan(_ file: File, allowHeavyDocs: Bool) -> Bool {
            let displayPath = file.displayPath(multiRoot: roots.count > 1)
            if let globRegex {
                let check = globBasenameOnly ? (displayPath as NSString).lastPathComponent : displayPath
                let range = NSRange(check.startIndex..., in: check)
                if globRegex.firstMatch(in: check, range: range) == nil { return true }
            }
            let ext = (file.path as NSString).pathExtension.lowercased()
            let isHeavyDoc = ext == "pdf" || ext == "rtf" || ext == "docx"
            if isHeavyDoc && !allowHeavyDocs {
                deferredDocs.append(file)
                return true
            }
            let text: String
            if let literalNeedle {
                guard let data = Self.rawBytes(file.path) else { return true }
                if isHeavyDoc {
                    guard let decoded = Self.decode(data, ext: ext),
                          Self.bytesContain(Data(decoded.utf8), needle: literalNeedle, ignoreCase: ignoreCase) else { return true }
                    text = decoded
                } else {
                    guard !data.contains(0),
                          Self.bytesContain(data, needle: literalNeedle, ignoreCase: ignoreCase),
                          let decoded = Self.decode(data, ext: ext) else { return true }
                    text = decoded
                }
            } else {
                guard let loaded = Self.text(file.path) else { return true }
                if let wholeFileRegex,
                   wholeFileRegex.firstMatch(in: loaded, range: NSRange(loaded.startIndex..., in: loaded)) == nil {
                    return true
                }
                text = loaded
            }
            var previous = [(Int, String)]()
            var number = 0
            var through = 0
            func emit(_ number: Int, _ line: String, separator: String) {
                let formatted = "\(displayPath)\(separator)\(number)\(separator) \(Self.clipLine(line, maxChars: 500))"
                bytesUsed += formatted.utf8.count + 1
                outputLines.append(formatted)
            }
            text.enumerateLines { line, stop in
                number += 1
                if Task.isCancelled || DispatchTime.now() >= deadline {
                    truncated = true
                    stop = true
                    return
                }
                let matches = matchCount < clampedLimit &&
                    regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
                if matches {
                    for (index, before) in previous { emit(index, before, separator: "-") }
                    previous.removeAll(keepingCapacity: true)
                    emit(number, line, separator: ":")
                    let cite = "\(displayPath):\(number)"
                    if citations.count < 8, seenCitations.insert(cite).inserted { citations.append(cite) }
                    matchCount += 1
                    through = number + clampedContext
                } else if number <= through {
                    emit(number, line, separator: "-")
                } else if clampedContext > 0 {
                    previous.append((number, line))
                    if previous.count > clampedContext { previous.removeFirst() }
                }
                truncated = matchCount >= clampedLimit || bytesUsed >= Self.agentOutputByteLimit
                stop = bytesUsed >= Self.agentOutputByteLimit || (truncated && number >= through)
            }
            return !truncated
        }
        for target in targets {
            if target.isDirectory {
                if !Self.walk(target.absolutePath, under: target.root, deadline: deadline, visit: { scan($0, allowHeavyDocs: false) }) {
                    truncated = true
                    break
                }
            } else {
                _ = scan(File(root: target.root, relative: target.relativePath), allowHeavyDocs: true)
            }
        }
        if !truncated {
            for file in deferredDocs {
                if Task.isCancelled || DispatchTime.now() >= deadline {
                    truncated = true
                    break
                }
                if !autoreleasepool(invoking: { scan(file, allowHeavyDocs: true) }) { break }
            }
        }

        if outputLines.isEmpty && !truncated {
            return .success(("No matches found for pattern '\(pattern)'.", []))
        }
        var output = outputLines.joined(separator: "\n")
        if truncated {
            output += "\n[Output truncated at \(matchCount) matches (time, match or size limit). Narrow path, glob, or pattern.]"
        }
        return .success((output, citations))
    }

    /// Reads lines from a workspace file with 1-based `offset` and `limit`, formatted with line numbers.
    func readLines(path: String, offset: Int = 1, limit: Int = 200) -> Result<(output: String, citation: String), WorkspaceToolError> {
        let roots = lock.withLock { snapshot.roots }
        guard !roots.isEmpty else { return .failure(.noWorkspaceAttached) }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.fileNotFound(path)) }

        switch resolveTarget(trimmed, roots: roots, requireDirectory: false) {
        case .failure(let error):
            return .failure(error)
        case .success(let target):
            guard !target.isDirectory else {
                return .failure(.unreadableFile(trimmed))
            }
            guard let lines = Self.lines(target.absolutePath) else {
                return .failure(.unreadableFile(trimmed))
            }
            let totalLines = lines.count
            guard totalLines > 0 else {
                let cite = "\(target.relativePath):1-1"
                return .success(("(empty file)", cite))
            }
            let startLine = max(1, offset)
            guard startLine <= totalLines else {
                return .failure(.invalidPattern("offset \(startLine) exceeds file length (\(totalLines) lines)"))
            }
            let clampedLimit = max(1, min(limit, 500))
            let endLine = min(totalLines, startLine + clampedLimit - 1)

            var rendered: [String] = []
            var bytesUsed = 0
            var actualEnd = startLine - 1
            for lineNum in startLine...endLine {
                let text = lines[lineNum - 1]
                let formatted = "L\(lineNum): \(text)"
                let nextBytes = bytesUsed + formatted.utf8.count + 1
                if !rendered.isEmpty && nextBytes > Self.agentOutputByteLimit {
                    break
                }
                rendered.append(formatted)
                bytesUsed = nextBytes
                actualEnd = lineNum
            }

            let rootPrefix = roots.count > 1
                ? URL(fileURLWithPath: target.root == "/" ? "/" : String(target.root.dropLast())).lastPathComponent + "/"
                : ""
            let displayPath = rootPrefix + target.relativePath
            let citation = "\(displayPath):\(startLine)-\(actualEnd)"
            var output = rendered.joined(separator: "\n")
            if actualEnd < totalLines {
                output += "\n\n[Showing lines \(startLine)-\(actualEnd) of \(totalLines). Use offset=\(actualEnd + 1) to continue.]"
            }
            return .success((output, citation))
        }
    }

    // MARK: - Path & Glob Helpers

    private struct ResolvedWorkspaceTarget {
        let root: String
        let absolutePath: String
        let relativePath: String
        let isDirectory: Bool
    }

    private func resolveTarget(
        _ rawPath: String,
        roots: [String],
        requireDirectory: Bool
    ) -> Result<ResolvedWorkspaceTarget, WorkspaceToolError> {
        let cleaned = rawPath.hasPrefix("@") ? String(rawPath.dropFirst()) : rawPath
        guard !cleaned.utf8.contains(0) else {
            return .failure(.pathOutsideWorkspace(rawPath))
        }

        if cleaned.split(separator: "/").contains("..") { return .failure(.pathOutsideWorkspace(rawPath)) }
        if Self.blockedPath(cleaned) { return .failure(.sensitiveOrBlockedPath(rawPath)) }

        // Build candidate full paths to resolve.
        var candidates: [(root: String, full: String)] = []
        if cleaned.hasPrefix("/") {
            for root in roots {
                candidates.append((root, cleaned))
            }
        } else {
            for root in roots {
                let rootDir = root == "/" ? "/" : String(root.dropLast())
                let rootName = URL(fileURLWithPath: rootDir).lastPathComponent
                if roots.count > 1, cleaned == rootName {
                    candidates.append((root, rootDir))
                } else if roots.count > 1, cleaned.hasPrefix(rootName + "/") {
                    candidates.append((root, root + String(cleaned.dropFirst(rootName.count + 1))))
                }
                candidates.append((root, root + cleaned))
            }
        }

        var sawOutside = false
        var sawBlocked = false
        for candidate in candidates {
            guard let resolved = Self.canonical(candidate.full) else { continue }
            let rootNoSlash = candidate.root == "/" ? "/" : String(candidate.root.dropLast())
            let isWithinRoot = resolved == rootNoSlash || resolved.hasPrefix(candidate.root)
            guard isWithinRoot else {
                sawOutside = true
                continue
            }
            let relative = resolved == rootNoSlash ? "" : String(resolved.dropFirst(candidate.root.count))
            if Self.blockedPath(relative) {
                sawBlocked = true
                continue
            }
            var info = stat()
            guard lstat(resolved, &info) == 0 else { continue }
            let isDir = (info.st_mode & S_IFMT) == S_IFDIR
            if !isDir {
                let name = (resolved as NSString).lastPathComponent
                if Self.isSensitiveFileName(name) {
                    sawBlocked = true
                    continue
                }
                if requireDirectory { continue }
            }
            return .success(ResolvedWorkspaceTarget(
                root: candidate.root,
                absolutePath: resolved,
                relativePath: relative,
                isDirectory: isDir
            ))
        }

        if sawBlocked { return .failure(.sensitiveOrBlockedPath(rawPath)) }
        if sawOutside || cleaned.contains("..") || cleaned.hasPrefix("/") {
            return .failure(.pathOutsideWorkspace(rawPath))
        }
        return .failure(.fileNotFound(rawPath))
    }

    private func listSingleDirectory(absoluteDir: String, root: String, limit: Int) -> Result<String, WorkspaceToolError> {
        guard let rawEntries = try? FileManager.default.contentsOfDirectory(atPath: absoluteDir) else {
            return .failure(.fileNotFound(absoluteDir))
        }
        var formatted: [String] = []
        let dirPrefix = absoluteDir.hasSuffix("/") ? absoluteDir : absoluteDir + "/"
        for entry in rawEntries.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            let lower = entry.lowercased()
            if Self.excluded.contains(lower) || Self.isSensitiveFileName(entry) { continue }
            var info = stat()
            guard lstat(dirPrefix + entry, &info) == 0 else { continue }
            let mode = info.st_mode & S_IFMT
            if mode == S_IFDIR {
                formatted.append(entry + "/")
            } else if mode == S_IFREG {
                formatted.append(entry)
            }
        }
        if formatted.isEmpty {
            return .success("(empty directory)")
        }
        let truncated = formatted.count > limit
        var output = formatted.prefix(limit).joined(separator: "\n")
        if truncated {
            output += "\n[\(limit) entries limit reached out of \(formatted.count). Use a more specific path.]"
        }
        return .success(Self.truncateOutput(output))
    }

    private static func isSensitiveFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if sensitive.contains(lower) || lower.hasPrefix(".env") { return true }
        let ext = (lower as NSString).pathExtension
        return sensitiveExtensions.contains(ext)
    }

    private static func clipLine(_ line: String, maxChars: Int) -> String {
        guard line.count > maxChars else { return line }
        return String(line.prefix(maxChars)) + "..."
    }

    private static func truncateOutput(_ text: String) -> String {
        guard text.utf8.count > agentOutputByteLimit else { return text }
        var prefix = String(text.prefix(agentOutputByteLimit / 2))
        while prefix.utf8.count > agentOutputByteLimit - 96, !prefix.isEmpty {
            prefix.removeLast()
        }
        return prefix + "\n[Output truncated at 32KB limit.]"
    }

    /// Compiles a standard glob pattern (`**`, `*`, `?`) into a anchored `NSRegularExpression`.
    static func globToRegex(_ glob: String) -> NSRegularExpression? {
        var regex = "^"
        let chars = Array(glob)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        regex += "(?:.*/)?"
                        i += 3
                    } else {
                        regex += ".*"
                        i += 2
                    }
                } else {
                    regex += "[^/]*"
                    i += 1
                }
            } else if ch == "?" {
                regex += "[^/]"
                i += 1
            } else if "\\.+^$()[]{}|".contains(ch) {
                regex += "\\\(ch)"
                i += 1
            } else {
                regex.append(ch)
                i += 1
            }
        }
        regex += "$"
        return try? NSRegularExpression(pattern: regex, options: [.caseInsensitive])
    }
}
