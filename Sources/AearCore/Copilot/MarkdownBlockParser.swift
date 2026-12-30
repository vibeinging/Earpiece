import Foundation

/// Structured block AST produced by `MarkdownBlockParser` for rendering AI chat replies
/// cleanly in both the compact Stealth HUD and the full MainWindow canvas.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String, code: String, isClosed: Bool)
    case listItem(orderedIndex: Int?, indentLevel: Int, checkbox: Bool?, text: String)
    case blockquote(String)
    case table(headers: [String], rows: [[String]])
    case thematicBreak
}

/// Fast, streaming-safe Markdown block parser (Foundation-only for macOS/iOS/watchOS).
public enum MarkdownBlockParser {
    public static func parse(_ raw: String) -> [MarkdownBlock] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Skip blank lines
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if let fence = parseFenceOpen(trimmed) {
                var codeLines: [String] = []
                var closed = false
                i += 1
                while i < lines.count {
                    let candidate = lines[i]
                    if isFenceClose(candidate.trimmingCharacters(in: .whitespaces), marker: fence.marker, minWidth: fence.width) {
                        closed = true
                        i += 1
                        break
                    }
                    codeLines.append(candidate)
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n"), isClosed: closed))
                continue
            }

            // 2. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            // 3. ATX Heading (# to ######, clamped 1...4)
            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(level: min(4, heading.level), text: heading.text))
                i += 1
                continue
            }

            // 4. GFM Pipe Table (header row + separator row)
            if i + 1 < lines.count,
               let headers = parseTableRow(trimmed),
               isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces), columnCount: headers.count) {
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                    guard let cells = parseTableRow(rowTrimmed) else { break }
                    var padded = cells
                    while padded.count < headers.count { padded.append("") }
                    if padded.count > headers.count { padded = Array(padded.prefix(headers.count)) }
                    rows.append(padded)
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // 5. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let q = lines[i].trimmingCharacters(in: .whitespaces)
                    guard q.hasPrefix(">") else { break }
                    var body = String(q.dropFirst())
                    if body.hasPrefix(" ") { body.removeFirst() }
                    quoteLines.append(body)
                    i += 1
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
                continue
            }

            // 6. List item (unordered -, *, + or ordered 1. / 1), with optional task checkbox)
            if let item = parseListItem(line) {
                blocks.append(.listItem(
                    orderedIndex: item.orderedIndex,
                    indentLevel: item.indentLevel,
                    checkbox: item.checkbox,
                    text: item.text
                ))
                i += 1
                continue
            }

            // 7. Paragraph (merge consecutive plain lines until next block boundary)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let next = lines[i]
                let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || parseFenceOpen(nextTrimmed) != nil
                    || isThematicBreak(nextTrimmed)
                    || parseHeading(nextTrimmed) != nil
                    || nextTrimmed.hasPrefix(">")
                    || parseListItem(next) != nil {
                    break
                }
                if i + 1 < lines.count,
                   let headers = parseTableRow(nextTrimmed),
                   isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces), columnCount: headers.count) {
                    break
                }
                paraLines.append(next)
                i += 1
            }
            blocks.append(.paragraph(paraLines.joined(separator: "\n")))
        }

        return blocks
    }

    /// Balances unclosed trailing inline backticks (`` ` ``) or bold markers (`**`) so
    /// `AttributedString(markdown:)` renders cleanly mid-stream without raw token flicker.
    public static func balanceStreamingInline(_ raw: String) -> String {
        var result = raw

        // Count unescaped single backticks
        var backticks = 0
        var escaped = false
        for ch in result {
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "`" { backticks += 1 }
        }
        if backticks % 2 == 1 {
            result += "`"
        }

        // Count `**` outside of inline code spans
        var inCode = false
        var boldCount = 0
        let chars = Array(result)
        var idx = 0
        while idx < chars.count {
            let ch = chars[idx]
            if ch == "\\" {
                idx += 2
                continue
            }
            if ch == "`" {
                inCode.toggle()
                idx += 1
                continue
            }
            if !inCode && ch == "*" && idx + 1 < chars.count && chars[idx + 1] == "*" {
                boldCount += 1
                idx += 2
                continue
            }
            idx += 1
        }
        if boldCount % 2 == 1 {
            result += "**"
        }

        return result
    }

    // MARK: - Block Recognizers

    private static func parseFenceOpen(_ trimmed: String) -> (marker: Character, width: Int, language: String)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let width = trimmed.prefix(while: { $0 == first }).count
        guard width >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(width)).trimmingCharacters(in: .whitespaces)
        // Backtick info string cannot contain backticks (that would be an inline code span).
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return (first, width, lang)
    }

    private static func isFenceClose(_ trimmed: String, marker: Character, minWidth: Int) -> Bool {
        guard trimmed.first == marker else { return false }
        let run = trimmed.prefix(while: { $0 == marker }).count
        guard run >= minWidth else { return false }
        return trimmed.dropFirst(run).allSatisfy(\.isWhitespace)
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        guard trimmed.first == "#" else { return nil }
        let level = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level) else { return nil }
        let after = trimmed.dropFirst(level)
        guard after.first?.isWhitespace == true else { return nil }
        var title = after.trimmingCharacters(in: .whitespaces)
        // Strip optional closing ATX hashes (`## Title ##`)
        while title.hasSuffix("#") {
            let trimmedRight = title.dropLast().trimmingCharacters(in: .whitespaces)
            if title.dropLast().last == " " || title.dropLast().last == "#" {
                title = trimmedRight
            } else {
                break
            }
        }
        guard !title.isEmpty else { return nil }
        return (level, title)
    }

    private static func parseListItem(_ line: String) -> (orderedIndex: Int?, indentLevel: Int, checkbox: Bool?, text: String)? {
        var spaces = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " { spaces += 1; idx = line.index(after: idx) }
            else if ch == "\t" { spaces += 2; idx = line.index(after: idx) }
            else { break }
        }
        let rest = line[idx...]
        guard !rest.isEmpty else { return nil }
        let indentLevel = min(3, spaces / 2)

        // Unordered: `- `, `* `, `+ `
        if let first = rest.first, (first == "-" || first == "*" || first == "+") {
            let afterMarker = rest.dropFirst()
            guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
            let body = afterMarker.drop(while: { $0 == " " || $0 == "\t" })
            let (checkbox, text) = extractCheckbox(String(body))
            guard !text.isEmpty else { return nil }
            return (nil, indentLevel, checkbox, text)
        }

        // Ordered: `1. ` or `1) `
        let digits = rest.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 4, let num = Int(digits) {
            let afterDigits = rest.dropFirst(digits.count)
            if let delim = afterDigits.first, (delim == "." || delim == ")") {
                let afterDelim = afterDigits.dropFirst()
                guard afterDelim.first == " " || afterDelim.first == "\t" else { return nil }
                let body = afterDelim.drop(while: { $0 == " " || $0 == "\t" })
                let (checkbox, text) = extractCheckbox(String(body))
                guard !text.isEmpty else { return nil }
                return (num, indentLevel, checkbox, text)
            }
        }

        return nil
    }

    private static func extractCheckbox(_ text: String) -> (Bool?, String) {
        if text.hasPrefix("[ ] ") {
            return (false, String(text.dropFirst(4)))
        }
        if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") {
            return (true, String(text.dropFirst(4)))
        }
        return (nil, text)
    }

    private static func parseTableRow(_ trimmed: String) -> [String]? {
        guard trimmed.contains("|") else { return nil }
        var inner = trimmed
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        let cells = inner.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard cells.count >= 2, cells.contains(where: { !$0.isEmpty }) else { return nil }
        return cells
    }

    private static func isTableSeparator(_ trimmed: String, columnCount: Int) -> Bool {
        guard trimmed.contains("|"), let cells = parseTableRow(trimmed), cells.count == columnCount else {
            return false
        }
        return cells.allSatisfy { cell in
            guard !cell.isEmpty else { return false }
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }
}
