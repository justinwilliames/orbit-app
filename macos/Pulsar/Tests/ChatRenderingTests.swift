import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Neutral fixture text: a reply that uses every markdown feature the chat draws.
enum ChatRenderingFixture {
    static let reply = """
    ## Spring bed plan

    Here is a first pass. **Peas** go in first, then *broad beans*, and ~~onions~~ wait.

    1. Clear the north bed
    2. Add compost
       - Two bags per bed
       - Fork it in
    3. Sow peas along the fence

    - Keep soil moist
    - Thin seedlings at the second leaf

    > Frost can still arrive in early spring, so keep fleece nearby.

    ```swift
    let beds = ["North", "South", "Greenhouse"] // three beds this year
    for bed in beds { print("Prepare \\(bed) with two bags of compost and a line long enough to scroll sideways") }
    ```

    | Bed | Crop | Week | Notes |
    | --- | :---: | ---: | --- |
    | North | Peas | 1 | Along the fence |
    | South | Beans | 2 | `stake early` |

    ---

    ![Bed layout sketch](https://example.com/beds.png)

    See the [planting guide](https://example.com/planting) for spacing, and `bed.width` for the config key.
    """
}

final class ChatRenderingTests: XCTestCase {
    private func first<T>(_ blocks: [ChatMarkdownBlock], _ match: (ChatMarkdownBlock) -> T?) -> T? { blocks.lazy.compactMap(match).first }

    func testBlocksSplitProseCodeTableQuoteImageAndRule() throws {
        let blocks = ChatMarkdownBlocks.parse(ChatRenderingFixture.reply)
        let code = try XCTUnwrap(first(blocks) { if case .code(let language, let code) = $0 { return (language, code) }; return nil })
        XCTAssertEqual(code.0, "swift")
        XCTAssertTrue(code.1.hasPrefix("let beds"), code.1)
        XCTAssertFalse(code.1.contains("```"))
        let table = try XCTUnwrap(first(blocks) { if case .table(let h, let r, let a) = $0 { return (h, r, a) }; return nil })
        XCTAssertEqual(table.0, ["Bed", "Crop", "Week", "Notes"])
        XCTAssertEqual(table.1, [["North", "Peas", "1", "Along the fence"], ["South", "Beans", "2", "`stake early`"]])
        XCTAssertEqual(table.2, [.leading, .center, .trailing, .leading])
        let quote = try XCTUnwrap(first(blocks) { if case .quote(let q) = $0 { return q }; return nil })
        XCTAssertTrue(quote.hasPrefix("Frost can still arrive"))
        XCTAssertTrue(blocks.contains(.rule))
        XCTAssertTrue(blocks.contains(.image(alt: "Bed layout sketch", url: "https://example.com/beds.png")))
        XCTAssertTrue(blocks.contains { if case .prose(let text) = $0 { return text.contains("## Spring bed plan") }; return false })
    }

    func testFencesTildesInfoStringsAndLongerClosers() {
        XCTAssertEqual(ChatMarkdownBlocks.parse("~~~\nplain\n~~~"), [.code(language: "", code: "plain")])
        XCTAssertEqual(ChatMarkdownBlocks.parse("```python title=x\nprint(1)\n```"), [.code(language: "python title=x", code: "print(1)")])
        // A four-backtick fence keeps a three-backtick line inside it.
        XCTAssertEqual(ChatMarkdownBlocks.parse("````md\n```\ninner\n```\n````"), [.code(language: "md", code: "```\ninner\n```")])
        XCTAssertEqual(ChatCodeBlockView.label("Python title=x"), "python")
        XCTAssertEqual(ChatCodeBlockView.label(""), "Code")
    }

    func testTablesEscapedPipesRaggedRowsAndNonTables() {
        XCTAssertEqual(ChatMarkdownBlocks.cells("| a \\| b | c |"), ["a | b", "c"])
        XCTAssertEqual(ChatMarkdownBlocks.parse("| A | B |\n|---|---|\n| 1 |\n| 2 | 3 | 4 |"),
                       [.table(header: ["A", "B"], rows: [["1", ""], ["2", "3"]], alignments: [.leading, .leading])])
        // A pipe in prose with no separator line stays prose.
        XCTAssertEqual(ChatMarkdownBlocks.parse("Use a | b here"), [.prose("Use a | b here")])
        // A dash line straight under text is a setext heading, not a rule.
        XCTAssertEqual(ChatMarkdownBlocks.parse("Title\n---"), [.prose("Title\n---")])
        XCTAssertEqual(ChatMarkdownBlocks.parse("A\n\n---\n\nB"), [.prose("A\n"), .rule, .prose("\nB")])
    }

    func testImagesOnlyAsTheirOwnLineAndOnlyHttpsLoads() {
        XCTAssertEqual(ChatMarkdownBlocks.parse("![Chart](<https://example.com/a b.png> \"t\")"), [.image(alt: "Chart", url: "https://example.com/a b.png")])
        XCTAssertEqual(ChatMarkdownBlocks.parse("Inline ![x](https://example.com/x.png) image"), [.prose("Inline ![x](https://example.com/x.png) image")])
        XCTAssertNotNil(ChatMarkdownImageCard.loadable("https://example.com/x.png"))
        XCTAssertNil(ChatMarkdownImageCard.loadable("http://example.com/x.png"))
        XCTAssertNil(ChatMarkdownImageCard.loadable("file:///etc/hosts"))
        XCTAssertNil(ChatMarkdownImageCard.loadable("images/x.png"))
    }

    @MainActor
    func testInlineImageInProseIsALinkNotAFetch() throws {
        let prose = ChatProse.attributed("See ![the chart](https://example.com/c.png) here.")
        XCTAssertTrue(prose.string.contains("Image: the chart"), prose.string)
        let location = (prose.string as NSString).range(of: "Image: the chart").location
        XCTAssertEqual(prose.attribute(.link, at: location, effectiveRange: nil) as? URL, URL(string: "https://example.com/c.png"))
    }

    @MainActor
    func testProseHeadingsEmphasisLinksAndNestedListsWithHangingIndent() throws {
        let prose = ChatProse.attributed("# Title\n\nIntro with **bold**, *italic*, `code` and a [link](https://example.com).\n\n1. One\n2. Two\n   - Nested\n\n- Dot\n\nAfter.")
        let text = prose.string
        XCTAssertTrue(text.hasPrefix("Title\nIntro with bold, italic, code and a link."), text)
        XCTAssertTrue(text.contains("1.\tOne\n2.\tTwo\n◦\tNested\n•\tDot\nAfter."), text)
        XCTAssertFalse(text.contains("\n\n"), "paragraph spacing, not blank lines")
        func attribute(_ key: NSAttributedString.Key, at needle: String) -> Any? {
            prose.attribute(key, at: (text as NSString).range(of: needle).location, effectiveRange: nil)
        }
        let title = try XCTUnwrap(attribute(.font, at: "Title") as? NSFont)
        XCTAssertEqual(title.pointSize, 18)
        XCTAssertTrue(NSFontManager.shared.traits(of: try XCTUnwrap(attribute(.font, at: "bold") as? NSFont)).contains(.boldFontMask))
        XCTAssertTrue(NSFontManager.shared.traits(of: try XCTUnwrap(attribute(.font, at: "italic") as? NSFont)).contains(.italicFontMask))
        XCTAssertTrue(try XCTUnwrap(attribute(.font, at: "code") as? NSFont).isFixedPitch)
        XCTAssertEqual(attribute(.link, at: "link") as? URL, URL(string: "https://example.com"))
        let nested = try XCTUnwrap(attribute(.paragraphStyle, at: "Nested") as? NSParagraphStyle)
        XCTAssertEqual(nested.headIndent, 36, "a nested item hangs one level deeper")
        let two = try XCTUnwrap(attribute(.paragraphStyle, at: "Two") as? NSParagraphStyle)
        XCTAssertEqual(two.paragraphSpacingBefore, 4, "items in one list sit 4 pt apart")
        XCTAssertEqual(two.headIndent, 18)
    }

    /// Every prefix of a streamed reply parses without flashing raw markdown: no prose line is a
    /// bare pipe row or a run of backticks, and code blocks never turn back into prose.
    func testStreamingPrefixesNeverFlashPipesOrFences() {
        let reply = ChatRenderingFixture.reply
        var previousCode = 0
        var index = reply.startIndex
        while index < reply.endIndex {
            index = reply.index(after: index)
            let blocks = ChatMarkdownBlocks.parse(String(reply[..<index]), streaming: true)
            for case .prose(let text) in blocks {
                for line in text.components(separatedBy: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    XCTAssertFalse(trimmed.hasPrefix("|"), "pipe row shown as prose: \(trimmed)")
                    XCTAssertFalse(!trimmed.isEmpty && trimmed.allSatisfy { $0 == "`" }, "fence shown as prose: \(trimmed)")
                }
            }
            let code = blocks.filter { if case .code = $0 { return true }; return false }.count
            XCTAssertGreaterThanOrEqual(code, previousCode, "a code block disappeared mid-stream")
            previousCode = code
        }
        // An unclosed fence streams as code; the final text parses the same with or without streaming.
        XCTAssertEqual(ChatMarkdownBlocks.parse("Intro\n\n```py\nprint(1)", streaming: true), [.prose("Intro\n"), .code(language: "py", code: "print(1)")])
        XCTAssertEqual(ChatMarkdownBlocks.parse(reply, streaming: true), ChatMarkdownBlocks.parse(reply))
        // Held back only while streaming: a finished reply shows its last pipe line.
        XCTAssertEqual(ChatMarkdownBlocks.parse("Done\n| not a table", streaming: true), [.prose("Done")])
        XCTAssertEqual(ChatMarkdownBlocks.parse("Done\n| not a table"), [.prose("Done\n| not a table")])
    }

    @MainActor
    func testCodeCopyIsExactlyTheCodeAndHighlightingKeepsCharacters() throws {
        let code = "let x = \"a\" // note\nfor i in 0..<3 { print(i) }"
        let blocks = ChatMarkdownBlocks.parse("Before\n\n```swift\n" + code + "\n```\n\nAfter")
        guard case .code(_, let parsed)? = blocks.first(where: { if case .code = $0 { return true }; return false }) else { return XCTFail("\(blocks)") }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChatRenderingTests." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        ChatCodeBlockView.copy(parsed, to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), code)
        let highlighted = ChatSyntax.highlighted(code, language: "swift", font: ChatCodeBlockView.font)
        XCTAssertEqual(highlighted.string, code)
        let keyword = highlighted.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(keyword, ChatSyntax.colour(.keyword))
        let comment = highlighted.attribute(.foregroundColor, at: (code as NSString).range(of: "// note").location, effectiveRange: nil) as? NSColor
        XCTAssertEqual(comment, ChatSyntax.colour(.comment))
        XCTAssertTrue(ChatSyntax.tokens("plain words", language: "unknown-language").isEmpty)
    }

    /// The block view draws real glyphs offscreen and reports them, for prose and for a reply
    /// that opens with a code block (the submit-to-glyph timing reads this callback).
    @MainActor
    func testBlocksReportDrawnGlyphsOffscreen() async throws {
        _ = NSApplication.shared
        for text in ["Plain answer with **bold**.", "```sh\necho fixture\n```", ChatRenderingFixture.reply] {
            var drawn = 0
            let host = NSHostingView(rootView: ChatMarkdownView(text: text, streaming: false, didDraw: { drawn += 1 }).frame(width: 520))
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            let deadline = Date().addingTimeInterval(3)
            while drawn == 0 && Date() < deadline {
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: bitmap) }
                try await SafeSleep.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertGreaterThan(drawn, 0, "no glyph drawn for: \(text.prefix(30))")
            XCTAssertGreaterThan(host.fittingSize.height, 10)
            XCTAssertFalse(window.isOnAnyScreen)
        }
    }
}
