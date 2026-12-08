import Foundation
import Security

/// The WebCrypto master key for Pulsar's embedded web views (Slack, claude.ai).
///
/// Without a delegate answer, WebKit keeps this key in the login keychain as
/// "Pulsar WebCrypto Master Key". For an app without an Apple Team ID the item's
/// access is pinned to each build, so every rebuild asked for the keychain
/// password. Pulsar supplies the key itself from a 0600 file it owns, through
/// WebKit's `_webCryptoMasterKeyForWebView:` delegate hook, so the keychain is
/// never touched. The key wraps sites' persisted CryptoKeys only, like the web
/// views' other local storage.
enum WebCryptoMasterKey {
    private static let size = 16
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: [URL: Data] = [:]

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pulsar/webcrypto-master-key")
    }

    static func key(at url: URL = url) -> Data? {
        lock.lock(); defer { lock.unlock() }
        if let data = cached[url] { return data }
        if let data = try? Data(contentsOf: url), data.count == size {
            cached[url] = data
            return data
        }
        var bytes = [UInt8](repeating: 0, count: size)
        guard SecRandomCopyBytes(kSecRandomDefault, size, &bytes) == errSecSuccess else { return nil }
        let data = Data(bytes)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("[Pulsar] could not save the WebCrypto master key: %@", error.localizedDescription)
            return nil
        }
        cached[url] = data
        return data
    }
}
