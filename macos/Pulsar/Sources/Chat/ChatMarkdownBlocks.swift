import AppKit
import Foundation

/// One block of a reply. Prose (paragraphs, headings, lists) stays in AppKit text so it can
/// stream, select and report its first drawn glyph; code, tables, quotes and images get their
/// own views.
enum ChatMarkdownBlock: Equatable {
    enum Alignment: Equatable { case leading, center, trailing }
    case prose(String)
    case code(language: String, code: String)
    case table(header: [String], rows: [[String]], alignments: [Alignment])
    case quote(String)
    case image(alt: String, url: String)
    case rule
}

enum ChatMarkdownBlocks {
    /// Splits markdown into blocks line by line. An unclosed fence (a reply still streaming)
    /// runs to the end as code, so the block never flickers between prose and code.
    /// While `streaming`, a trailing line that could still become a table header or a fence
    /// is held back until the next line settles what it is, so pipes and backticks never flash.
    static func parse(_ text: String, streaming: Bool = false) -> [ChatMarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [ChatMarkdownBlock] = []
        var prose: [String] = []
        func flushProse() {
            let joined = prose.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blocks.append(.prose(joined)) }
            prose = []
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if let fence = fence(line) {
                flushProse()
                var body: [String] = []
                index += 1
                while index < lines.count {
                    if let close = Self.fence(lines[index]), close.marker == fence.marker, close.length >= fence.length, close.info.isEmpty { break }
                    body.append(lines[index]); index += 1
                }
                blocks.append(.code(language: fence.info, code: body.joined(separator: "\n")))
                index += 1
                continue
            }
            if streaming, heldBack(lines, from: index) { break }
            if index + 1 < lines.count, line.contains("|"), let alignments = separator(lines[index + 1]) {
                let header = cells(line)
                if header.count == alignments.count || header.count > 1 {
                    flushProse()
                    var rows: [[String]] = []
                    index += 2
                    while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                        rows.append(cells(lines[index])); index += 1
                    }
                    let width = max(header.count, alignments.count)
                    blocks.append(.table(header: pad(header, to: width), rows: rows.map { pad($0, to: width) },
                                         alignments: alignments + Array(repeating: .leading, count: max(0, width - alignments.count))))
                    continue
                }
            }
            if let quoted = quoteLine(line) {
                flushProse()
                var body = [quoted]
                index += 1
                while index < lines.count, let next = quoteLine(lines[index]) { body.append(next); index += 1 }
                blocks.append(.quote(body.joined(separator: "\n")))
                continue
            }
            if let image = imageLine(line) {
                flushProse(); blocks.append(image); index += 1; continue
            }
            if isRule(line), prose.last.map({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? true {
                flushProse(); blocks.append(.rule); index += 1; continue
            }
            prose.append(line); index += 1
        }
        flushProse()
        return blocks
    }

    /// True for the last one or two lines of a streaming reply when they may still turn into
    /// a table (pipe rows with no separator yet) or a fence (one or two backticks so far).
    private static func heldBack(_ lines: [String], from index: Int) -> Bool {
        let rest = lines[index...].map { $0.trimmingCharacters(in: .whitespaces) }
        guard rest.count <= 2, let first = rest.first, !first.isEmpty else { return false }
        if rest.count == 1, !first.isEmpty, first.allSatisfy({ $0 == "`" || $0 == "~" }), first.count < 3 { return true }
        return first.hasPrefix("|") && rest.dropFirst().allSatisfy { $0.isEmpty || $0.hasPrefix("|") } && (rest.count == 1 || separator(rest[rest.startIndex + 1]) == nil)
    }

    static func fence(_ line: String) -> (marker: Character, length: Int, info: String)? {
        let leading = line.prefix { $0 == " " }.count
        guard leading <= 3 else { return nil }
        let rest = line.dropFirst(leading)
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        let length = rest.prefix { $0 == marker }.count
        guard length >= 3 else { return nil }
        let info = rest.dropFirst(length).trimmingCharacters(in: .whitespaces)
        if marker == "`" && info.contains("`") { return nil }
        return (marker, length, info)
    }
    private static func quoteLine(_ line: String) -> String? {
        let trimmed = line.drop { $0 == " " }
        guard line.count - trimmed.count <= 3, trimmed.first == ">" else { return nil }
        let body = trimmed.dropFirst()
        return String(body.first == " " ? body.dropFirst() : body)
    }
    /// A line that is only `![alt](url)` (optionally with a title) becomes its own image block.
    private static func imageLine(_ line: String) -> ChatMarkdownBlock? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("!["), trimmed.hasSuffix(")"), let close = trimmed.range(of: "](") else { return nil }
        let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<close.lowerBound])
        var target = String(trimmed[close.upperBound..<trimmed.index(before: trimmed.endIndex)]).trimmingCharacters(in: .whitespaces)
        if target.hasPrefix("<"), let end = target.firstIndex(of: ">") {
            target = String(target[target.index(after: target.startIndex)..<end])
        } else if let space = target.firstIndex(of: " ") {
            target = String(target[..<space])
        }
        guard !target.isEmpty, !alt.contains("]"), !target.contains(")") else { return nil }
        return .image(alt: alt, url: target)
    }
    private static func isRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }
    private static func separator(_ line: String) -> [ChatMarkdownBlock.Alignment]? {
        guard line.contains("-") else { return nil }
        let parts = cells(line)
        guard !parts.isEmpty, line.contains("|") || parts.count > 1 else { return nil }
        var alignments: [ChatMarkdownBlock.Alignment] = []
        for part in parts {
            let cell = part.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty, cell.allSatisfy({ $0 == "-" || $0 == ":" }), cell.contains("-") else { return nil }
            alignments.append(cell.hasPrefix(":") && cell.hasSuffix(":") ? .center : cell.hasSuffix(":") ? .trailing : .leading)
        }
        return alignments
    }
    static func cells(_ line: String) -> [String] {
        var body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") && !body.hasSuffix("\\|") { body.removeLast() }
        var cells: [String] = [], current = "", escaped = false
        for character in body {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" { escaped = true; current.append(character); continue }
            if character == "|" { cells.append(current); current = ""; continue }
            current.append(character)
        }
        cells.append(current)
        return cells.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "|") }
    }
    private static func pad(_ row: [String], to width: Int) -> [String] {
        Array(row.prefix(width)) + Array(repeating: "", count: max(0, width - row.count))
    }
}

/// Builds the attributed prose: headings, emphasis, inline code, links, strikethrough and
/// lists with hanging indents. Items in one list sit 4 pt apart; other blocks get paragraph
/// space rather than a blank line.
enum ChatProse {
    static let bodySize: CGFloat = 13
    static func attributed(_ markdown: String, muted: Bool = false) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        let parsed = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        let colour = DesignTokens.nativeColour(muted ? .textSecondary : .text)
        let output = NSMutableAttributedString()
        var previousBlock: Int?
        var previousWasListItem = false
        var previousListItem: Int?
        var previousList: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first?.identity
            var font = NSFont.systemFont(ofSize: bodySize)
            var headingLevel: Int?
            var listDepth = 0
            var listItem: (ordinal: Int, ordered: Bool)?
            var listItemIdentity: Int?
            var listIdentity: Int?
            var code = run.inlinePresentationIntent?.contains(.code) == true
            for (position, component) in components.enumerated() {
                switch component.kind {
                case .header(let level): headingLevel = level
                case .codeBlock: code = true
                case .listItem(let ordinal):
                    listDepth += 1
                    if listItem == nil {
                        listItemIdentity = component.identity
                        let parent = components.dropFirst(position + 1).first {
                            if case .orderedList = $0.kind { return true }
                            if case .unorderedList = $0.kind { return true }
                            return false
                        }
                        var ordered = false
                        if let parent, case .orderedList = parent.kind { ordered = true }
                        listIdentity = parent?.identity
                        listItem = (ordinal, ordered)
                    }
                default: break
                }
            }
            if let level = headingLevel {
                font = .systemFont(ofSize: [18, 16, 14, 13, 13, 13][min(max(level, 1), 6) - 1], weight: .semibold)
            }
            if code { font = .monospacedSystemFont(ofSize: 12, weight: .regular) }
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if run.inlinePresentationIntent?.contains(.emphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }

            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            var marker = ""
            if let listItem {
                let indent = CGFloat(listDepth - 1) * 18
                paragraph.firstLineHeadIndent = indent
                paragraph.headIndent = indent + 18
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent + 18)]
                paragraph.defaultTabInterval = 18
                marker = listItem.ordered ? "\(listItem.ordinal).\t" : (listDepth > 1 ? "◦\t" : "•\t")
            }
            let startsBlock = output.length > 0 && block != previousBlock
            if startsBlock {
                paragraph.paragraphSpacingBefore = listItem != nil && previousWasListItem && (listDepth > 1 || listIdentity == previousList) ? 4 : headingLevel != nil ? 14 : 10
                output.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: paragraph]))
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colour, .paragraphStyle: paragraph]
            // One marker per item, even when the item holds more than one paragraph.
            if block != previousBlock && !marker.isEmpty && listItemIdentity != previousListItem {
                var markerAttributes = attributes
                markerAttributes[.font] = listItem?.ordered == true ? NSFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .regular) : NSFont.systemFont(ofSize: bodySize)
                markerAttributes[.foregroundColor] = DesignTokens.nativeColour(.textSecondary)
                output.append(NSAttributedString(string: marker, attributes: markerAttributes))
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                attributes[.backgroundColor] = DesignTokens.nativeColour(.fill)
            }
            if let link = run.link { attributes[.link] = link }
            // An inline image shows its alt text as a link: the image itself is never fetched here.
            var piece = String(parsed[run.range].characters)
            if let image = run.imageURL {
                attributes[.link] = image
                piece = "Image: " + (piece.isEmpty ? (image.host ?? image.absoluteString) : piece)
            }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            output.append(NSAttributedString(string: piece, attributes: attributes))
            previousBlock = block
            previousWasListItem = listItem != nil
            previousListItem = listItemIdentity
            if listDepth <= 1 { previousList = listIdentity }
        }
        if output.length == 0 {
            output.append(NSAttributedString(string: markdown, attributes: [.font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: colour]))
        }
        return output
    }
}
