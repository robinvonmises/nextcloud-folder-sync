import Foundation
import CoreServices
import Security

/// Localized string from Contents/Resources/<lang>.lproj/Localizable.strings.
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// Watches local folders via FSEvents and reports changed paths.
final class FolderWatcher {
    var onChange: (([String]) -> Void)?
    private var stream: FSEventStreamRef?

    func start(paths: [String]) {
        stop()
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, _, _ in
            guard let info = info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(eventPaths, to: NSArray.self)
            let paths = (0..<count).compactMap { array[$0] as? String }
            watcher.onChange?(paths)
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else { return }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}

/// Minimal WebDAV client: only used for connection tests and ETag polling.
/// Nextcloud changes a folder's ETag whenever anything inside it changes.
enum WebDAV {
    static func propfind(url: URL, user: String, password: String) async throws -> (Int, String) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let credentials = Data("\(user):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>"#.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (code, String(decoding: data, as: UTF8.self))
    }

    static func etag(url: URL, user: String, password: String) async throws -> String? {
        let (code, body) = try await propfind(url: url, user: user, password: password)
        guard code == 207,
              let range = body.range(of: #"getetag>[^<]*<"#, options: .regularExpression) else { return nil }
        return String(body[range])
    }
}

/// The app password lives in the login keychain, never in a file.
enum Keychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.robinvonmises.nextcloud-folder-sync",
            kSecAttrAccount as String: "nextcloud",
        ]
    }

    static var password: String? {
        get {
            var q = query
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let value = newValue, !value.isEmpty else { return }
            var q = query
            q[kSecValueData as String] = Data(value.utf8)
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

/// Where the app password lives.
///
/// Without a paid Apple developer account, the keychain ties its entries to
/// the exact build, so every update would ask for the keychain password.
/// The app password is therefore kept in a file only this user can read
/// (mode 600, like rclone.conf). It is a Nextcloud *app* password that can be
/// revoked at any time in Nextcloud. Older versions stored it in the keychain;
/// it is moved over once.
enum CredentialStore {
    private static var file: URL {
        SyncJob.supportDir.appendingPathComponent("credentials")
    }

    static func load() -> String? {
        if let data = try? Data(contentsOf: file),
           let decoded = Data(base64Encoded: data),
           let value = String(data: decoded, encoding: .utf8), !value.isEmpty {
            return value
        }
        // One-time migration from the keychain (may ask one last time).
        if let old = Keychain.password, !old.isEmpty {
            save(old)
            return old
        }
        return nil
    }

    static func save(_ value: String) {
        let data = Data(value.utf8).base64EncodedData()
        let fm = FileManager.default
        try? fm.removeItem(at: file)
        fm.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
    }
}
