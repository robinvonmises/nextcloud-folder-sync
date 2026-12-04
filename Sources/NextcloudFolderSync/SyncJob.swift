import Foundation

enum SyncResult {
    case success
    case failure(String, needsForce: Bool)
    /// Temporary problem (server throttling, offline): try again automatically.
    case retryLater(String)
    /// One side was emptied completely. bisync refuses that as a safety measure,
    /// so the user has to confirm. `local` = the folder on this Mac is the empty one.
    case emptySide(local: Bool)
    /// macOS refused access ("operation not permitted"). `path` is the item
    /// rclone could not read or write, relative to the pair root ("" = the
    /// folder itself, nil = unknown).
    case noAccess(path: String?, reason: String)
}

/// One run of `rclone bisync` for one folder pair. Runs off the main thread.
struct SyncJob {
    let pair: SyncPair
    let davURL: String
    let user: String
    let password: String
    let force: Bool
    /// User confirmed that an emptied side should be mirrored to the other one.
    var applyEmpty = false
    /// Live transfer statistics, called about once per second from a background thread.
    var onProgress: ((SyncProgress) -> Void)? = nil
    /// Files that were uploaded, downloaded or deleted in this run.
    var onActivity: (([Activity]) -> Void)? = nil

    static var rclonePath: String {
        Bundle.main.path(forResource: "rclone", ofType: nil) ?? "/opt/homebrew/bin/rclone"
    }

    static var supportDir: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NextcloudFolderSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Empty config file so rclone never touches a user's own rclone.conf.
    static var configFile: String {
        let url = supportDir.appendingPathComponent("rclone.conf")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        return url.path
    }

    func run() -> SyncResult {
        var log = ""
        defer { onActivity?(Self.parseActivity(log, pair: pair)) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: pair.localPath, isDirectory: &isDir), isDir.boolValue else {
            return .failure(L("Local folder not found"), needsForce: false)
        }
        guard let obscured = Self.obscure(password) else {
            return .failure(L("Internal error: rclone does not start"), needsForce: false)
        }

        var env = ProcessInfo.processInfo.environment
        env["RCLONE_CONFIG"] = Self.configFile
        env["RCLONE_CONFIG_NC_TYPE"] = "webdav"
        env["RCLONE_CONFIG_NC_URL"] = davURL
        env["RCLONE_CONFIG_NC_VENDOR"] = "nextcloud"
        env["RCLONE_CONFIG_NC_USER"] = user
        env["RCLONE_CONFIG_NC_PASS"] = obscured

        let remote = "nc:" + pair.remotePath

        if !pair.initialized {
            let (code, out) = Self.rclone(["mkdir", remote], env: env)
            log += out
            if code != 0 {
                SyncLog.write(log, pair: pair)
                return failure(from: out)
            }
        }

        var (code, out) = Self.rclone(bisyncArgs(remote: remote, resync: !pair.initialized), env: env, onStats: onProgress)
        log += out

        // Merge both sides again (--resync never deletes anything) when
        // - bisync lost its state (e.g. interrupted run), or
        // - the previous listing was empty: bisync refuses to sync from an
        //   empty listing as a safety measure, which happens for every new,
        //   still empty folder. With nothing listed there is nothing to delete.
        if code != 0, pair.initialized,
           out.contains("Must run --resync") || out.contains("cannot find prior")
            || out.contains("run --resync to recover") || out.contains("out of sync")
            || out.lowercased().contains("empty prior") {
            (code, out) = Self.rclone(bisyncArgs(remote: remote, resync: true), env: env, onStats: onProgress)
            log += "\n--- automatic resync ---\n" + out
        }

        SyncLog.write(log, pair: pair)

        if code == 0 { return .success }

        let lower = out.lowercased()
        let localEmpty = lower.contains("empty current path1 listing")
        let remoteEmpty = lower.contains("empty current path2 listing")
        if localEmpty || remoteEmpty {
            guard applyEmpty else { return .emptySide(local: localEmpty) }
            if localEmpty {
                // Make Nextcloud match the empty local folder (excluded items stay).
                // Deleted files remain in the Nextcloud trash bin.
                let (c, o) = Self.rclone(["sync", pair.localPath, remote, "--color", "NEVER", "-v", "--use-json-log", "--stats", "1s"] + filterArgs(), env: env, onStats: onProgress)
                log += "\n--- empty Nextcloud folder (confirmed) ---\n" + o
                if c != 0 { SyncLog.write(log, pair: pair); return failure(from: o) }
            } else {
                log += "\n--- move local files to Trash (confirmed) ---\n" + trashLocalContents()
            }
            (code, out) = Self.rclone(bisyncArgs(remote: remote, resync: true), env: env, onStats: onProgress)
            log += "\n--- resync ---\n" + out
            SyncLog.write(log, pair: pair)
            return code == 0 ? .success : failure(from: out)
        }

        if out.contains("too many deletes") {
            return .failure(L("Safety stop: unusually many deletions"), needsForce: true)
        }
        return failure(from: out)
    }

    func failure(from output: String) -> SyncResult {
        let lower = output.lowercased()
        // Another rclone still holds the lock (e.g. from before an app restart);
        // the lock expires by itself after --max-lock.
        if lower.contains("lock file found") || lower.contains(".lck") {
            return .retryLater(L("Previous run still active – retrying in a minute"))
        }
        if lower.contains("429") || lower.contains("too many requests") {
            return .retryLater(L("Server is busy (429) – retrying in a minute"))
        }
        if Self.isNetworkError(lower) {
            return .retryLater(L("Server not reachable – retrying in a minute"))
        }
        if lower.contains("operation not permitted") {
            let path = Self.blockedPath(in: output, root: pair.localPath)
            return .noAccess(path: path, reason: Self.accessReason(path: path, root: pair.localPath))
        }
        return .failure(Self.summarize(output), needsForce: false)
    }

    /// Finds the item behind the first "operation not permitted" in rclone's output,
    /// relative to the pair root.
    static func blockedPath(in output: String, root: String) -> String? {
        let roots = Set([root, AppState.realPath(root)].map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
        let lines = output.split(separator: "\n").map(String.init)
            .filter { $0.lowercased().contains("operation not permitted") }
        for line in lines {
            for r in roots {
                // rclone: "... open /Users/x/Music/a/b.m4a: operation not permitted"
                let pattern = "(" + NSRegularExpression.escapedPattern(for: r)
                    + #"(?:/[^"\n]*?)?)"?:\s*operation not permitted"#
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                      let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let range = Range(match.range(at: 1), in: line) else { continue }
                return String(line[range].dropFirst(r.count))   // "" or "/sub/file"
            }
        }
        return nil
    }

    /// Why macOS refused access to an item, checked in this process.
    static func accessReason(path: String?, root: String) -> String {
        guard let rel = path else { return "unknown" }
        let full = root + rel
        var st = stat()
        if lstat(full, &st) == 0 {
            if st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 { return "locked" }
            if st.st_uid != getuid() && access(full, R_OK) != 0 { return "owner" }
        }
        if !FullDiskAccess.granted { return "tcc" }
        return rel.isEmpty ? "tcc-root" : "protected"
    }

    static func isNetworkError(_ lower: String) -> Bool {
        lower.contains("no such host") || lower.contains("connection refused")
            || lower.contains("network is unreachable") || lower.contains("i/o timeout")
            || lower.contains("dial tcp") || lower.contains("connection reset")
    }

    private func bisyncArgs(remote: String, resync: Bool) -> [String] {
        var args = [
            "bisync", pair.localPath, remote,
            "--workdir", Self.supportDir.appendingPathComponent("bisync").path,
            "--resilient", "--recover", "--max-lock", "2m",
            // Newer file wins, the other one is kept as "name.conflict1.ext".
            "--conflict-resolve", "newer",
            "--conflict-loser", "num",
            "--conflict-suffix", "conflict",
            "--suffix-keep-extension",
            "--create-empty-src-dirs",
            // Be gentle with the server, several folders may sync at once.
            "--checkers", "8", "--transfers", "6",
            "--color", "NEVER",
            "-v",
            // JSON log lines carry live stats (files, speed) for the progress display.
            "--use-json-log", "--stats", "1s",
        ]
        args += filterArgs()
        if resync { args += ["--resync", "--resync-mode", "newer"] }
        if force { args.append("--force") }
        return args
    }

    /// Reads bisync's "Queue copy/delete" lines, e.g.
    /// "- Path1    Queue copy to Path2    - Reports/a.pdf".
    static func parseActivity(_ log: String, pair: SyncPair) -> [Activity] {
        guard let regex = try? NSRegularExpression(
            pattern: #"- Path([12])\s+Queue (copy to Path[12]|delete)\s+- (.+)$"#) else { return [] }
        var result: [Activity] = []
        var seen = Set<String>()
        let now = Date()
        for line in log.split(separator: "\n") {
            let text = String(line)
            let range = NSRange(text.startIndex..., in: text)
            guard let m = regex.firstMatch(in: text, range: range),
                  let side = Range(m.range(at: 1), in: text),
                  let action = Range(m.range(at: 2), in: text),
                  let file = Range(m.range(at: 3), in: text) else { continue }
            var path = String(text[file]).trimmingCharacters(in: .whitespaces)
            if path.hasPrefix(pair.localPath + "/") {
                path = String(path.dropFirst(pair.localPath.count + 1))
            } else if let r = path.range(of: ":" + pair.remotePath + "/") {
                path = String(path[r.upperBound...])
            }
            let kind: Activity.Kind
            switch (text[side], text[action]) {
            case (_, "copy to Path2"): kind = .upload
            case (_, "copy to Path1"): kind = .download
            case ("1", _): kind = .deletedLocal
            default: kind = .deletedRemote
            }
            guard seen.insert(kind.rawValue + path).inserted else { continue }
            result.append(Activity(pairID: pair.id, folder: pair.displayName, localRoot: pair.localPath,
                                   path: path, kind: kind, date: now))
        }
        return result
    }

    /// Built-in and user exclusions, shared by bisync and sync.
    private func filterArgs() -> [String] {
        var args = [
            "--exclude", ".DS_Store",
            "--exclude", "._*",
            "--exclude", ".localized",
            "--exclude", "Icon\r",
            "--exclude", "~$*",
            "--exclude", ".~lock.*#",
        ]
        for entry in pair.excludes {
            args += ["--exclude", Self.rclonePattern(entry)]
            // A name pattern should also cover folders of that name.
            if !entry.hasPrefix("/"), !entry.hasSuffix("**") {
                args += ["--exclude", entry + "/**"]
            }
        }
        return args
    }

    /// Moves everything in the local folder (except excluded items) to the Trash.
    private func trashLocalContents() -> String {
        let root = AppState.realPath(pair.localPath)
        let fm = FileManager.default
        var report = ""
        let names = (try? fm.contentsOfDirectory(atPath: root)) ?? []
        for name in names {
            if name == ".DS_Store" || name == ".localized" || name.hasPrefix("._") || name == "Icon\r" { continue }
            let path = root + "/" + name
            if pair.isExcluded(path, root: root) { continue }
            do {
                try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                report += "trashed: \(name)\n"
            } catch {
                report += "could not trash \(name): \(error.localizedDescription)\n"
            }
        }
        return report
    }

    // MARK: rclone helpers

    /// "/a/b/" → "/a/b/**", "/a/file" → "/a/file" (glob characters escaped), patterns unchanged.
    static func rclonePattern(_ entry: String) -> String {
        guard entry.hasPrefix("/") else { return entry }
        var escaped = ""
        for ch in entry {
            if "*?[]{}\\".contains(ch) { escaped.append("\\") }
            escaped.append(ch)
        }
        return entry.hasSuffix("/") ? escaped + "**" : escaped
    }

    static func rclone(_ args: [String], env: [String: String], stdin: String? = nil,
                       onStats: ((SyncProgress) -> Void)? = nil) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: rclonePath)
        process.arguments = args
        process.environment = env
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let input = Pipe()
        if stdin != nil { process.standardInput = input }
        do {
            try process.run()
            RunningProcesses.add(process)
        } catch {
            return (-1, "rclone could not be started: \(error.localizedDescription)")
        }
        if let text = stdin {
            input.fileHandleForWriting.write(Data(text.utf8))
            try? input.fileHandleForWriting.close()
        }
        // Read line by line until EOF (never let a full pipe block rclone).
        let handle = output.fileHandleForReading
        var text = ""
        var buffer = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                text += render(line, onStats: onStats)
            }
        }
        if !buffer.isEmpty { text += render(String(decoding: buffer, as: UTF8.self), onStats: onStats) }
        process.waitUntilExit()
        RunningProcesses.remove(process)
        return (process.terminationStatus, text)
    }

    /// Turns a JSON log line back into the classic text format
    /// ("2026/12/02 18:41:00 ERROR : message") and hands stats to the callback.
    private static func render(_ line: String, onStats: ((SyncProgress) -> Void)?) -> String {
        guard line.hasPrefix("{"),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return line + "\n"
        }
        if let stats = object["stats"] as? [String: Any] {
            onStats?(SyncProgress(stats: stats))
            return ""   // once per second – keep it out of the log
        }
        let message = object["msg"] as? String ?? ""
        let level = (object["level"] as? String ?? "info").uppercased()
        var time = object["time"] as? String ?? ""
        if time.count >= 19 {
            time = String(time.prefix(19))
                .replacingOccurrences(of: "-", with: "/")
                .replacingOccurrences(of: "T", with: " ")
        }
        return "\(time) \(level) : \(message)\n"
    }

    static func obscure(_ password: String) -> String? {
        var env = ProcessInfo.processInfo.environment
        env["RCLONE_CONFIG"] = configFile
        let (code, out) = rclone(["obscure", "-"], env: env, stdin: password)
        guard code == 0 else { return nil }
        return out.split(separator: "\n").last.map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func summarize(_ output: String) -> String {
        let lower = output.lowercased()
        if lower.contains("401") || lower.contains("unauthorized") {
            return L("Login failed – check the app password")
        }
        if isNetworkError(lower) {
            return L("Server not reachable")
        }
        if lower.contains("operation not permitted") {
            return L("No access to the folder – check Privacy & Security settings")
        }
        let lines = output.split(separator: "\n").map(String.init)
        let line = lines.last(where: { $0.contains("critical error") })
            ?? lines.first(where: { $0.contains("ERROR") || $0.contains("CRITICAL") })
            ?? lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            ?? L("Unknown error")
        var cleaned = line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(
            of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} [A-Z]+\s*:\s*"#,
            with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: "Bisync critical error: ", with: "")
        if cleaned.count > 160 { cleaned = String(cleaned.prefix(160)) + "…" }
        return cleaned
    }
}

enum SyncLog {
    static var dir: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NextcloudFolderSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func write(_ text: String, pair: SyncPair) {
        let url = dir.appendingPathComponent("\(pair.displayName)-\(pair.id.uuidString.prefix(6)).log")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 2_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
        let entry = "\n=== \(Date()) ===\n" + text
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? entry.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// Snapshot of rclone's transfer statistics.
struct SyncProgress: Equatable {
    struct File: Equatable, Identifiable {
        var id: String { name }
        let name: String
        let size: Int64
        let percentage: Int
        let speed: Double
    }

    var bytes: Int64 = 0
    var totalBytes: Int64 = 0
    var speed: Double = 0
    var eta: Double?
    var transfers = 0
    var totalTransfers = 0
    var files: [File] = []

    var isTransferring: Bool { !files.isEmpty || totalTransfers > 0 }

    var fraction: Double {
        totalBytes > 0 ? min(1, Double(bytes) / Double(totalBytes)) : 0
    }

    private static func int(_ dict: [String: Any], _ key: String) -> Int64 {
        (dict[key] as? NSNumber)?.int64Value ?? 0
    }

    private static func double(_ dict: [String: Any], _ key: String) -> Double {
        (dict[key] as? NSNumber)?.doubleValue ?? 0
    }

    init(stats: [String: Any]) {
        bytes = Self.int(stats, "bytes")
        totalBytes = Self.int(stats, "totalBytes")
        speed = Self.double(stats, "speed")
        eta = (stats["eta"] as? NSNumber)?.doubleValue
        transfers = Int(Self.int(stats, "transfers"))
        totalTransfers = Int(Self.int(stats, "totalTransfers"))
        let transferring = stats["transferring"] as? [[String: Any]] ?? []
        files = transferring.map { item in
            File(name: item["name"] as? String ?? "",
                 size: Self.int(item, "size"),
                 percentage: Int(Self.int(item, "percentage")),
                 speed: Self.double(item, "speed"))
        }
    }
}

/// Keeps track of rclone child processes so they end together with the app.
enum RunningProcesses {
    private static let lock = NSLock()
    private static var processes: [ObjectIdentifier: Process] = [:]

    static func add(_ p: Process) {
        lock.lock(); processes[ObjectIdentifier(p)] = p; lock.unlock()
    }

    static func remove(_ p: Process) {
        lock.lock(); processes[ObjectIdentifier(p)] = nil; lock.unlock()
    }

    static func terminateAll() {
        lock.lock(); let all = Array(processes.values); lock.unlock()
        for p in all where p.isRunning { p.terminate() }
    }

    /// At launch: stop rclone runs left over from a previous app instance
    /// (e.g. after an update) and remove their now stale bisync locks.
    static func cleanUpLeftovers() {
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        kill.arguments = ["-f", SyncJob.rclonePath + " (bisync|sync) "]
        try? kill.run()
        kill.waitUntilExit()
        let dir = SyncJob.supportDir.appendingPathComponent("bisync")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in files where name.hasSuffix(".lck") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
