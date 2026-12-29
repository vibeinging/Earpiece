import Foundation
import Darwin
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(AppKit)
import AppKit
#endif

public final class WorkspaceIndexer: @unchecked Sendable {
    private struct File: Equatable {
        let root: String
        let relative: String
        let modifiedNS: Int64
        let size: Int64
        var path: String { root + relative }
    }

    private struct Document {
        var chunk: WorkspaceChunk
        let frequencies: [String: Int]
        let headingTerms: Set<String>
        let length: Int

        init(_ chunk: WorkspaceChunk) {
            self.chunk = chunk
            let tokens = FastSearchTokenizer.tokenizeForIndex(chunk.snippet)
            self.chunk.symbols = tokens.exactSymbols.union(
                FastSearchTokenizer.tokenizeForIndex(chunk.headingOrSymbol).exactSymbols
            )
            let metadata = FastSearchTokenizer.tokenizeForIndex(chunk.relativePath + " " + chunk.headingOrSymbol)
            headingTerms = Set(metadata.termFrequencies.keys)
            frequencies = tokens.termFrequencies.merging(metadata.termFrequencies, uniquingKeysWith: max)
            length = tokens.length + metadata.length
        }
    }

    private struct Snapshot {
        var roots: [String] = []
        var files: [File] = []
        var cache: [String: [Document]] = [:]
        var documents: [Document] = []
        var postings: [String: [Int]] = [:]
        var average = 0.0
        var glossary: [String] = []
        var brief: WorkspaceBrief?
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

    public func index(
        profile: CopilotWorkspaceProfile, historicalHits: [HistoricalMeetingHit] = [],
        userRoleBrief: String = "", maxBriefChars: Int = 2800
    ) -> WorkspaceBrief {
        buildLock.lock()
        defer { buildLock.unlock() }
        let start = DispatchTime.now().uptimeNanoseconds
        let old = lock.withLock { snapshot }
        let roots = profile.folderPaths.compactMap { path -> String? in
            guard let path = Self.canonical(path), !Self.blockedPath(path) else { return nil }
            return path == "/" ? path : path + "/"
        }
        let files = Self.discover(roots)
        var next = Snapshot()
        if files == old.files, old.cache.count == files.count {
            next = old
        } else {
            next.files = files
            var length = 0
            var seen = Set<String>()
            let previous = Dictionary(uniqueKeysWithValues: old.files.map { ($0.path, $0) })
            for file in files {
                let docs: [Document]
                if previous[file.path] == file, let cached = old.cache[file.path] {
                    docs = cached
                } else {
                    guard let lines = Self.lines(file.path) else { continue }
                    docs = Self.chunks(file, lines: lines).map(Document.init)
                }
                guard !docs.isEmpty else { continue }
                next.cache[file.path] = docs
                for doc in docs {
                    let index = next.documents.count
                    next.documents.append(doc)
                    length += doc.length
                    for term in doc.frequencies.keys { next.postings[term, default: []].append(index) }
                    let label = doc.chunk.headingOrSymbol.isEmpty
                        ? (doc.chunk.relativePath as NSString).lastPathComponent : doc.chunk.headingOrSymbol
                    if next.glossary.count < 80, !label.isEmpty, seen.insert(label).inserted {
                        next.glossary.append(label)
                    }
                }
            }
            next.average = Double(length) / Double(max(1, next.documents.count))
        }
        next.roots = roots
        // The engine supplies the role separately. Keep searchable content out of its frozen prefix.
        let pins = CopilotMeetingPins(profile.pinnedMeetingKeys)
        var context = ["目标：\(profile.sessionGoal.prefix(500))"]
        for hit in historicalHits.lazy.filter({ pins.contains(day: $0.day, start: $0.conversationStartMS) }).prefix(4) {
            context.append("置顶会议：\(hit.day) \(hit.title.prefix(60)) \(hit.snippet.prefix(180))")
        }
        var modules = Set<String>()
        var outline = [String]()
        var overview = [String]()
        for file in next.files {
            guard let documents = next.cache[file.path] else { continue }
            let path = file.relative as NSString
            let directory = path.deletingLastPathComponent
            modules.insert(directory.isEmpty ? path.lastPathComponent :
                directory.split(separator: "/").prefix(2).joined(separator: "/") + "/")
            if overview.count < 2, ["readme", "readme.md", "agents.md"].contains(file.relative.lowercased()),
               let paragraph = Self.overview(documents) {
                overview.append("\(file.relative)：\(paragraph)")
            }
            guard outline.count < 16, ["md", "mdx", "markdown"].contains(path.pathExtension.lowercased()) else { continue }
            for doc in documents where !doc.chunk.headingOrSymbol.isEmpty {
                let heading = "\(file.relative) · \(doc.chunk.headingOrSymbol)"
                if outline.last != heading { outline.append(heading) }
                if outline.count == 16 { break }
            }
        }
        context += overview
        if !modules.isEmpty { context.append("目录与模块：" + modules.sorted().prefix(24).joined(separator: "、")) }
        context += outline
        let brief = WorkspaceBrief(
            profileID: profile.id, profileName: profile.name,
            promptContext: String(context.joined(separator: "\n").prefix(max(0, min(2800, maxBriefChars)))),
            glossaryTerms: next.glossary, indexedFileCount: next.cache.count,
            indexedChunkCount: next.documents.count,
            buildElapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        )
        next.brief = brief
        lock.withLock { snapshot = next }
        return brief
    }

    private static func overview(_ documents: [Document]) -> String? {
        for doc in documents.prefix(2) {
            for line in doc.chunk.snippet.split(whereSeparator: \.isNewline) {
                let text = line.trimmingCharacters(in: .whitespaces)
                if text.isEmpty || text.hasPrefix("#") { continue }
                if text.hasPrefix("```") || text.hasPrefix("~~~") || line.hasPrefix("    ") { return nil }
                return String(text.prefix(180))
            }
        }
        return nil
    }

    public func search(query: String, limit: Int = 5) -> [WorkspaceSearchHit] {
        guard limit > 0 else { return [] }
        let state = lock.withLock { snapshot }
        let tokens = FastSearchTokenizer.tokenizeQuery(query)
        var scores = [Int: Double]()
        for term in tokens.terms {
            guard let posting = state.postings[term] else { continue }
            for index in posting {
                let doc = state.documents[index]
                var score = FastSearchTokenizer.bm25(
                    frequency: doc.frequencies[term] ?? 0, length: doc.length, average: state.average,
                    documents: state.documents.count, matches: posting.count
                )
                if term.hasPrefix("u:") { score *= 0.08 }
                if tokens.exactSymbols.contains(term), doc.chunk.symbols.contains(term) { score *= 3 }
                if doc.headingTerms.contains(term) { score *= 2 }
                scores[index, default: 0] += score
            }
        }
        return scores.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(limit).map { index, score in
            let doc = state.documents[index]
            let chunk = doc.chunk
            return WorkspaceSearchHit(
                chunk: chunk, score: score, matchedTerms: tokens.terms.filter { doc.frequencies[$0] != nil },
                citation: "\(chunk.relativePath):\(chunk.startLine)-\(chunk.endLine)"
            )
        }
    }

    public func readFileWindow(absolutePath: String, aroundLine: Int, radius: Int = 25) -> String? {
        guard radius >= 0, aroundLine > 0, let path = Self.canonical(absolutePath) else { return nil }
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
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              let resolved = realpath(URL(fileURLWithPath: path).standardizedFileURL.path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    private static func blockedPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { excluded.contains($0.lowercased()) }
    }

    private static func allowed(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !sensitive.contains(lower), !lower.hasPrefix(".env.") else { return false }
        let ext = (lower as NSString).pathExtension
        return docs.contains(ext) || configs.contains(ext) || code.contains(ext)
    }

    private static func discover(_ roots: [String]) -> [File] {
        var files = [String: File]()
        for root in roots {
            guard let walker = FileManager.default.enumerator(atPath: root) else { continue }
            while let relative = walker.nextObject() as? String {
                let name = (relative as NSString).lastPathComponent
                if excluded.contains(name.lowercased()) {
                    walker.skipDescendants()
                    continue
                }
                guard allowed(name) else { continue }
                let path = root + relative
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_size > 0, info.st_size <= byteLimit else { continue }
                let time = info.st_mtimespec
                files[path] = File(root: root, relative: relative,
                                   modifiedNS: Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec),
                                   size: info.st_size)
            }
        }
        return Array(files.values.sorted {
            $0.modifiedNS == $1.modifiedNS ? $0.path < $1.path : $0.modifiedNS > $1.modifiedNS
        }.prefix(4000))
    }

    private static func lines(_ path: String) -> [String]? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= byteLimit,
              let data = try? handle.read(upToCount: byteLimit + 1), data.count <= byteLimit else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        let text: String?
        switch ext {
        #if canImport(PDFKit)
        case "pdf": text = PDFDocument(data: data)?.string
        #endif
        #if canImport(AppKit)
        case "rtf", "docx":
            let type: NSAttributedString.DocumentType = ext == "rtf" ? .rtf : .officeOpenXML
            text = try? NSAttributedString(data: data, options: [.documentType: type], documentAttributes: nil).string
        #endif
        case "html", "htm":
            // Avoid loading remote resources through the AppKit HTML importer.
            text = String(data: data, encoding: .utf8)?.replacingOccurrences(
                of: "<[^>]*>", with: " ", options: .regularExpression
            )
        default:
            guard !data.contains(0) else { return nil }
            text = String(data: data, encoding: .utf8)
        }
        return text?.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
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

    /// Resolves a workspace citation (`relativePath:startLine-endLine` or `relativePath:line` or `relativePath`)
    /// strictly against files present in the current indexed snapshot so untrusted/non-indexed paths return nil.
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
        let state = lock.withLock { snapshot }
        guard !state.files.isEmpty else { return nil }
        if let exact = state.files.first(where: { $0.relative == rawPath || $0.path == rawPath }) {
            return (URL(fileURLWithPath: exact.path), line)
        }
        // Support multi-root citations prefixed with root directory name (e.g. "MyRepo/Sources/Foo.swift").
        for file in state.files {
            let rootName = URL(fileURLWithPath: file.root == "/" ? "/" : String(file.root.dropLast())).lastPathComponent
            if "\(rootName)/\(file.relative)" == rawPath {
                return (URL(fileURLWithPath: file.path), line)
            }
        }
        return nil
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
                      !Self.blockedRelativePath(String(resolved.dropFirst(root.count))),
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
                if Self.excluded.contains(name.lowercased()) {
                    walker.skipDescendants()
                    continue
                }
                if Self.isSensitiveFileName(name) { continue }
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

        // Determine candidate files
        struct CandidateFile {
            let absolutePath: String
            let displayPath: String
        }
        var candidates: [CandidateFile] = []
        let trimmedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if trimmedPath.isEmpty || trimmedPath == "." {
            let state = lock.withLock { snapshot }
            for file in state.files {
                let prefix = roots.count > 1
                    ? URL(fileURLWithPath: file.root == "/" ? "/" : String(file.root.dropLast())).lastPathComponent + "/"
                    : ""
                candidates.append(CandidateFile(absolutePath: file.path, displayPath: prefix + file.relative))
            }
            // Fallback if snapshot has roots but zero indexed files (e.g. non-standard extensions)
            if candidates.isEmpty {
                for root in roots {
                    candidates.append(contentsOf: Self.collectReadableFiles(in: root == "/" ? "/" : String(root.dropLast()), root: root, multiRoot: roots.count > 1).map {
                        CandidateFile(absolutePath: $0.absolutePath, displayPath: $0.displayPath)
                    })
                }
            }
        } else {
            switch resolveTarget(trimmedPath, roots: roots, requireDirectory: false) {
            case .failure(let error):
                return .failure(error)
            case .success(let target):
                let rootPrefix = roots.count > 1
                    ? URL(fileURLWithPath: target.root == "/" ? "/" : String(target.root.dropLast())).lastPathComponent + "/"
                    : ""
                if target.isDirectory {
                    candidates = Self.collectReadableFiles(in: target.absolutePath, root: target.root, multiRoot: roots.count > 1).map {
                        CandidateFile(absolutePath: $0.absolutePath, displayPath: $0.displayPath)
                    }
                } else {
                    candidates = [CandidateFile(absolutePath: target.absolutePath, displayPath: rootPrefix + target.relativePath)]
                }
            }
        }

        var outputLines: [String] = []
        var citations: [String] = []
        var seenCitations = Set<String>()
        var matchCount = 0
        var truncated = false
        var bytesUsed = 0

        for candidate in candidates {
            if let globRegex {
                let check = globBasenameOnly ? (candidate.displayPath as NSString).lastPathComponent : candidate.displayPath
                let range = NSRange(check.startIndex..., in: check)
                if globRegex.firstMatch(in: check, range: range) == nil { continue }
            }
            guard let lines = Self.lines(candidate.absolutePath) else { continue }
            var matchedLineIndices: [Int] = []
            for (idx, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if regex.firstMatch(in: line, range: range) != nil {
                    matchedLineIndices.append(idx)
                    matchCount += 1
                    if matchCount >= clampedLimit {
                        truncated = true
                        break
                    }
                }
            }
            guard !matchedLineIndices.isEmpty else { continue }

            var emittedLines = Set<Int>()
            for idx in matchedLineIndices {
                let cite = "\(candidate.displayPath):\(idx + 1)"
                if citations.count < 8, seenCitations.insert(cite).inserted {
                    citations.append(cite)
                }
                let lower = max(0, idx - clampedContext)
                let upper = min(lines.count - 1, idx + clampedContext)
                for lineIdx in lower...upper {
                    guard emittedLines.insert(lineIdx).inserted else { continue }
                    let sep = lineIdx == idx ? ":" : "-"
                    let clipped = Self.clipLine(lines[lineIdx], maxChars: 500)
                    let formatted = "\(candidate.displayPath)\(sep)\(lineIdx + 1)\(sep) \(clipped)"
                    bytesUsed += formatted.utf8.count + 1
                    outputLines.append(formatted)
                    if bytesUsed >= Self.agentOutputByteLimit {
                        truncated = true
                        break
                    }
                }
                if bytesUsed >= Self.agentOutputByteLimit { break }
            }
            if truncated { break }
        }

        if outputLines.isEmpty {
            return .success(("No matches found for pattern '\(pattern)'.", []))
        }
        var output = outputLines.joined(separator: "\n")
        if truncated {
            output += "\n[Output truncated at \(matchCount) matches / 32KB limit. Narrow path, glob, or pattern.]"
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
            if Self.blockedRelativePath(relative) {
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

    private static func collectReadableFiles(in directory: String, root: String, multiRoot: Bool) -> [(absolutePath: String, displayPath: String)] {
        var result: [(String, String)] = []
        let dirPrefix = directory.hasSuffix("/") ? directory : directory + "/"
        let rootPrefix = multiRoot
            ? URL(fileURLWithPath: root == "/" ? "/" : String(root.dropLast())).lastPathComponent + "/"
            : ""
        guard let walker = FileManager.default.enumerator(atPath: directory) else { return [] }
        while let rel = walker.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if excluded.contains(name.lowercased()) {
                walker.skipDescendants()
                continue
            }
            if isSensitiveFileName(name) { continue }
            let abs = dirPrefix + rel
            var info = stat()
            guard lstat(abs, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size > 0, info.st_size <= byteLimit else { continue }
            let relFromRoot = abs.hasPrefix(root) ? String(abs.dropFirst(root.count)) : rel
            result.append((abs, rootPrefix + relFromRoot))
            if result.count >= 4000 { break }
        }
        return result
    }

    private static func blockedRelativePath(_ relative: String) -> Bool {
        relative.split(separator: "/").contains { excluded.contains($0.lowercased()) }
    }

    private static func isSensitiveFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if sensitive.contains(lower) || lower.hasPrefix(".env.") { return true }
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
