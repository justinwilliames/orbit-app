import AppKit

/// A small, forgiving tokenizer for code blocks in chat replies. It colours keywords,
/// strings, comments, numbers and type names for common languages; anything it does not
/// recognise stays plain text. It never changes the characters, only their colour.
enum ChatSyntax {
    enum Kind: Equatable { case keyword, string, comment, number, type }
    struct Token: Equatable { let range: Range<String.Index>; let kind: Kind }

    private struct Grammar {
        var keywords: Set<String>
        var lineComments: [String]
        var blockComment: (open: String, close: String)?
        var quotes: Set<Character>
        var capitalisedTypes: Bool
    }

    private static let cLike = ["//"]
    private static let grammars: [String: Grammar] = {
        let swift: Set<String> = ["let", "var", "func", "if", "else", "for", "in", "while", "return", "struct", "class", "enum", "case",
                                  "switch", "default", "import", "guard", "true", "false", "nil", "self", "Self", "static", "private",
                                  "public", "internal", "fileprivate", "init", "protocol", "extension", "where", "throws", "throw", "try",
                                  "await", "async", "do", "catch", "some", "any", "final", "override", "mutating", "break", "continue",
                                  "repeat", "defer", "inout", "is", "as", "typealias", "associatedtype", "weak", "lazy"]
        let js: Set<String> = ["const", "let", "var", "function", "return", "if", "else", "for", "while", "of", "in", "new", "class",
                               "extends", "import", "from", "export", "default", "async", "await", "try", "catch", "finally", "throw",
                               "true", "false", "null", "undefined", "this", "typeof", "instanceof", "switch", "case", "break",
                               "continue", "interface", "type", "enum", "implements", "public", "private", "protected", "readonly", "as", "void"]
        let python: Set<String> = ["def", "class", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or", "is", "import",
                                   "from", "as", "with", "try", "except", "finally", "raise", "lambda", "yield", "pass", "break",
                                   "continue", "True", "False", "None", "self", "async", "await", "global", "nonlocal", "assert", "del"]
        let shell: Set<String> = ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac", "function",
                                  "return", "export", "local", "readonly", "echo", "cd", "set", "unset", "source", "exit", "true", "false"]
        let go: Set<String> = ["func", "package", "import", "var", "const", "type", "struct", "interface", "map", "chan", "go", "defer",
                               "return", "if", "else", "for", "range", "switch", "case", "default", "break", "continue", "nil", "true", "false", "select"]
        let rust: Set<String> = ["fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "use", "mod", "match", "if", "else", "for",
                                 "in", "while", "loop", "return", "self", "Self", "true", "false", "as", "ref", "where", "async", "await",
                                 "move", "const", "static", "crate", "super", "dyn", "unsafe"]
        let ruby: Set<String> = ["def", "end", "class", "module", "if", "elsif", "else", "unless", "while", "until", "for", "in", "do",
                                 "return", "yield", "true", "false", "nil", "self", "require", "begin", "rescue", "ensure", "then", "case", "when"]
        let java: Set<String> = ["public", "private", "protected", "class", "interface", "extends", "implements", "static", "final", "void",
                                 "return", "if", "else", "for", "while", "new", "this", "null", "true", "false", "import", "package",
                                 "try", "catch", "finally", "throw", "throws", "switch", "case", "break", "continue", "int", "long",
                                 "double", "float", "boolean", "char", "fun", "val", "var", "when", "object", "override", "data"]
        let c: Set<String> = ["int", "char", "float", "double", "void", "long", "short", "unsigned", "signed", "const", "static", "struct",
                              "union", "enum", "typedef", "return", "if", "else", "for", "while", "do", "switch", "case", "break",
                              "continue", "sizeof", "include", "define", "class", "public", "private", "protected", "namespace",
                              "template", "typename", "new", "delete", "nullptr", "true", "false", "auto", "using", "virtual"]
        let sql: Set<String> = ["select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete",
                                "create", "table", "drop", "alter", "join", "left", "right", "inner", "outer", "on", "group", "by",
                                "order", "having", "limit", "as", "distinct", "null", "is", "in", "like", "count", "union", "with"]
        let json: Set<String> = ["true", "false", "null"]
        let css: Set<String> = ["important", "media", "import", "keyframes", "from", "to"]
        let quotes: Set<Character> = ["\"", "'"]
        let ticks: Set<Character> = ["\"", "'", "`"]
        var table: [String: Grammar] = [:]
        func add(_ names: [String], _ grammar: Grammar) { for name in names { table[name] = grammar } }
        add(["swift"], Grammar(keywords: swift, lineComments: cLike, blockComment: ("/*", "*/"), quotes: ["\""], capitalisedTypes: true))
        add(["js", "javascript", "jsx", "ts", "typescript", "tsx", "mjs", "cjs"],
            Grammar(keywords: js, lineComments: cLike, blockComment: ("/*", "*/"), quotes: ticks, capitalisedTypes: true))
        add(["py", "python", "python3"], Grammar(keywords: python, lineComments: ["#"], blockComment: nil, quotes: quotes, capitalisedTypes: true))
        add(["sh", "bash", "zsh", "shell", "console", "fish"],
            Grammar(keywords: shell, lineComments: ["#"], blockComment: nil, quotes: ticks, capitalisedTypes: false))
        add(["go", "golang"], Grammar(keywords: go, lineComments: cLike, blockComment: ("/*", "*/"), quotes: ticks, capitalisedTypes: true))
        add(["rs", "rust"], Grammar(keywords: rust, lineComments: cLike, blockComment: ("/*", "*/"), quotes: ["\""], capitalisedTypes: true))
        add(["rb", "ruby"], Grammar(keywords: ruby, lineComments: ["#"], blockComment: nil, quotes: quotes, capitalisedTypes: true))
        add(["java", "kotlin", "kt", "scala", "cs", "csharp"],
            Grammar(keywords: java, lineComments: cLike, blockComment: ("/*", "*/"), quotes: quotes, capitalisedTypes: true))
        add(["c", "h", "cpp", "c++", "cc", "hpp", "objc", "objective-c", "m"],
            Grammar(keywords: c, lineComments: cLike, blockComment: ("/*", "*/"), quotes: quotes, capitalisedTypes: true))
        add(["sql", "postgres", "postgresql", "sqlite", "mysql"],
            Grammar(keywords: sql, lineComments: ["--"], blockComment: ("/*", "*/"), quotes: quotes, capitalisedTypes: false))
        add(["json", "jsonc", "json5"], Grammar(keywords: json, lineComments: cLike, blockComment: nil, quotes: ["\""], capitalisedTypes: false))
        add(["yaml", "yml", "toml", "ini", "dockerfile", "makefile"],
            Grammar(keywords: json.union(["yes", "no", "on", "off"]), lineComments: ["#"], blockComment: nil, quotes: quotes, capitalisedTypes: false))
        add(["css", "scss", "less"], Grammar(keywords: css, lineComments: [], blockComment: ("/*", "*/"), quotes: quotes, capitalisedTypes: false))
        return table
    }()

    /// The language label as written after the fence, normalised for lookup.
    static func normalised(_ language: String) -> String {
        language.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map { String($0).lowercased() } ?? ""
    }
    static func supports(_ language: String) -> Bool { grammars[normalised(language)] != nil }

    static func tokens(_ code: String, language: String) -> [Token] {
        guard let grammar = grammars[normalised(language)] else { return [] }
        let caseInsensitive = ["sql", "postgres", "postgresql", "sqlite", "mysql"].contains(normalised(language))
        var tokens: [Token] = []
        var index = code.startIndex
        func starts(_ prefix: String, at position: String.Index) -> Bool { code[position...].hasPrefix(prefix) }
        while index < code.endIndex {
            let character = code[index]
            if let block = grammar.blockComment, starts(block.open, at: index) {
                let searchStart = code.index(index, offsetBy: block.open.count)
                let end = code.range(of: block.close, range: searchStart..<code.endIndex)?.upperBound ?? code.endIndex
                tokens.append(Token(range: index..<end, kind: .comment)); index = end; continue
            }
            if let marker = grammar.lineComments.first(where: { starts($0, at: index) }),
               // A shell `#` only starts a comment at a word boundary (`$#` and `a#b` are not comments).
               marker != "#" || index == code.startIndex || code[code.index(before: index)].isWhitespace {
                let end = code[index...].firstIndex(of: "\n") ?? code.endIndex
                tokens.append(Token(range: index..<end, kind: .comment)); index = end; continue
            }
            if grammar.quotes.contains(character) {
                var cursor = code.index(after: index)
                while cursor < code.endIndex {
                    let next = code[cursor]
                    if next == "\\" { cursor = code.index(after: cursor); if cursor < code.endIndex { cursor = code.index(after: cursor) }; continue }
                    if next == character { cursor = code.index(after: cursor); break }
                    // Unterminated single-line strings end at the line break, so one stray quote cannot colour the rest.
                    if next == "\n" && character != "`" { break }
                    cursor = code.index(after: cursor)
                }
                tokens.append(Token(range: index..<cursor, kind: .string)); index = cursor; continue
            }
            if character.isNumber {
                let previous = index > code.startIndex ? code[code.index(before: index)] : " "
                if !(previous.isLetter || previous == "_") {
                    var cursor = index
                    while cursor < code.endIndex, code[cursor].isHexDigit || code[cursor] == "." || code[cursor] == "_" || code[cursor] == "x" {
                        cursor = code.index(after: cursor)
                    }
                    tokens.append(Token(range: index..<cursor, kind: .number)); index = cursor; continue
                }
            }
            if character.isLetter || character == "_" || character == "@" {
                var cursor = code.index(after: index)
                while cursor < code.endIndex, code[cursor].isLetter || code[cursor].isNumber || code[cursor] == "_" { cursor = code.index(after: cursor) }
                let word = String(code[index..<cursor])
                if grammar.keywords.contains(caseInsensitive ? word.lowercased() : word) {
                    tokens.append(Token(range: index..<cursor, kind: .keyword))
                } else if grammar.capitalisedTypes, word.first?.isUppercase == true, word.count > 1 {
                    tokens.append(Token(range: index..<cursor, kind: .type))
                }
                index = cursor; continue
            }
            index = code.index(after: index)
        }
        return tokens
    }

    static func colour(_ kind: Kind) -> NSColor {
        switch kind {
        case .keyword: DesignTokens.nativeColour(.accentText)
        case .string: DesignTokens.nativeColour(.done)
        case .comment: DesignTokens.nativeColour(.textSecondary)
        case .number: DesignTokens.nativeColour(.waiting)
        case .type: DesignTokens.nativeColour(.stale)
        }
    }

    /// The code with token colours applied; plain text stays the body text colour.
    /// The characters are never changed, so a copy of the string is the exact code.
    static func highlighted(_ code: String, language: String, font: NSFont) -> NSAttributedString {
        let output = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: DesignTokens.nativeColour(.text)])
        for token in tokens(code, language: language) {
            output.addAttribute(.foregroundColor, value: colour(token.kind), range: NSRange(token.range, in: code))
        }
        return output
    }
}
