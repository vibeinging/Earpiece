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
