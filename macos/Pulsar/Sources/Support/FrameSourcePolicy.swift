import Foundation

/// The frame sources a page's own Content-Security-Policy allows, read from its response at
/// runtime. claude.ai serves each artifact from its own subdomain and names exactly that host
/// in `frame-src`, so a fixed host list goes stale; reading the live policy never does.
/// Only subframes use this. Top-level navigation keeps its own, stricter rule.
struct FrameSourcePolicy: Equatable {
    private(set) var sources: [String] = []

    /// Parses `frame-src`, falling back to `child-src`, then `default-src`, as CSP does.
    static func sources(fromCSP header: String, documentURL: URL) -> [String] {
        var directives: [String: [String]] = [:]
        for part in header.split(separator: ";") {
            let tokens = part.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let name = tokens.first?.lowercased(), directives[name] == nil else { continue }
            directives[name] = Array(tokens.dropFirst())
        }
        let list = directives["frame-src"] ?? directives["child-src"] ?? directives["default-src"] ?? []
        return list.compactMap { token in
            let t = token.lowercased()
            if t == "'self'" {
                guard let scheme = documentURL.scheme, let host = documentURL.host else { return nil }
                return "\(scheme)://\(host.lowercased())"
            }
            if t.hasPrefix("'") { return nil }   // 'none', nonces and hashes name no frame host
            return t
        }
    }

    mutating func add(cspHeader: String, documentURL: URL) {
        for s in Self.sources(fromCSP: cspHeader, documentURL: documentURL) where !sources.contains(s) {
            sources.append(s)
        }
    }

    /// Whether any collected source matches. Only https frames are ever allowed, even
    /// when a policy permits `*` or a bare scheme.
    func allows(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return sources.contains { Self.matches(source: $0, host: host) }
    }

    static func matches(source: String, host: String) -> Bool {
        if source == "*" || source == "https:" { return true }
        var s = source
        if s.hasPrefix("https://") { s.removeFirst("https://".count) }
        else if s.contains("://") { return false }
        if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        if let colon = s.lastIndex(of: ":") { s = String(s[..<colon]) }
        if s.hasPrefix("*.") { return host.hasSuffix(String(s.dropFirst(1))) }
        return host == s
    }
}
