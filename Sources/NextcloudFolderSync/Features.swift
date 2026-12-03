import SwiftUI
import AppKit

// MARK: - Recently synced files

struct Activity: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case upload, download, deletedLocal, deletedRemote
    }

    var id = UUID()
    let pairID: UUID
    let folder: String
    let localRoot: String
    /// Relative to the folder pair.
    let path: String
    let kind: Kind
    let date: Date

    var name: String { (path as NSString).lastPathComponent }
    var localURL: URL { URL(fileURLWithPath: localRoot).appendingPathComponent(path) }

    var symbol: String {
        switch kind {
        case .upload: return "arrow.up.circle.fill"
        case .download: return "arrow.down.circle.fill"
        case .deletedLocal, .deletedRemote: return "trash.circle.fill"
        }
    }

    var color: Color {
        switch kind {
        case .upload: return .blue
        case .download: return .green
        case .deletedLocal, .deletedRemote: return .secondary
        }
    }

    var detail: String {
        switch kind {
        case .upload: return String(format: L("%@ · uploaded"), folder)
        case .download: return String(format: L("%@ · downloaded"), folder)
        case .deletedLocal: return String(format: L("%@ · deleted on this Mac"), folder)
        case .deletedRemote: return String(format: L("%@ · deleted in Nextcloud"), folder)
        }
    }
}

@MainActor
final class ActivityLog: ObservableObject {
    static let shared = ActivityLog()
    @Published private(set) var items: [Activity] = []
    private let key = "recentActivity"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([Activity].self, from: data) {
            items = decoded
        }
    }

    func add(_ new: [Activity]) {
        guard !new.isEmpty else { return }
        items = Array((new.reversed() + items).prefix(50))
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func clear() {
        items = []
        UserDefaults.standard.removeObject(forKey: key)
    }

    func reveal(_ item: Activity) {
        let url = item.localURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: item.localRoot, isDirectory: true))
        }
    }
}

struct RecentRow: View {
    let item: Activity

    var body: some View {
        Button { ActivityLog.shared.reveal(item) } label: {
            HStack(spacing: 6) {
                Image(systemName: item.symbol)
                    .foregroundStyle(item.color)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: item.name)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: item.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(item.date, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.path)
    }
}

// MARK: - Conflicts

struct ConflictFile: Identifiable, Equatable {
    var id: String { conflictPath }
    let pairID: UUID
    let folder: String
    let root: String
    /// e.g. ".../Report.conflict1.docx" – the version that lost.
    let conflictPath: String
    /// e.g. ".../Report.docx" – the version that won.
    let originalPath: String
    let conflictDate: Date?
    let originalDate: Date?

    var name: String { (originalPath as NSString).lastPathComponent }
    var relative: String { String(originalPath.dropFirst(root.count + 1)) }
    var originalExists: Bool { FileManager.default.fileExists(atPath: originalPath) }

    /// True if the conflict copy is the newer one.
    var conflictIsNewer: Bool {
        guard let c = conflictDate else { return false }
        guard let o = originalDate else { return true }
        return c > o
    }
}

@MainActor
final class ConflictCenter: ObservableObject {
    static let shared = ConflictCenter()
    @Published private(set) var items: [ConflictFile] = []

    private var scanning = false
    private var scanPending = false
    private var lastScan = Date.distantPast

    /// Scans all folders, at most every two minutes (big folders take a moment).
    func scheduleScan(now: Bool = false) {
        guard !scanPending else { return }
        let wait = now ? 0 : max(0, 120 - Date().timeIntervalSince(lastScan))
        scanPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.scanPending = false
            self?.scan()
        }
    }

    private func scan() {
        guard !scanning else { scheduleScan(); return }
        scanning = true
        lastScan = Date()
        let pairs = AppState.shared.pairs
        Task.detached(priority: .background) {
            let found = ConflictCenter.find(in: pairs)
            await MainActor.run {
                ConflictCenter.shared.items = found
                ConflictCenter.shared.scanning = false
            }
        }
    }

    nonisolated static func find(in pairs: [SyncPair]) -> [ConflictFile] {
        guard let regex = try? NSRegularExpression(pattern: #"^(.+)\.conflict\d+(\.[^.]+)?$"#) else { return [] }
        var result: [ConflictFile] = []
        let fm = FileManager.default
        for pair in pairs {
            let root = AppState.realPath(pair.localPath)
            guard let walker = fm.enumerator(at: URL(fileURLWithPath: root, isDirectory: true),
                                             includingPropertiesForKeys: [.contentModificationDateKey],
                                             options: [.skipsHiddenFiles],
                                             errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in walker {
                let name = url.lastPathComponent
                guard name.contains(".conflict") else { continue }
                let range = NSRange(name.startIndex..., in: name)
                guard let m = regex.firstMatch(in: name, range: range),
                      let base = Range(m.range(at: 1), in: name) else { continue }
                let ext = Range(m.range(at: 2), in: name).map { String(name[$0]) } ?? ""
                let path = url.path
                if pair.isExcluded(path, root: root) { continue }
                let original = url.deletingLastPathComponent().appendingPathComponent(String(name[base]) + ext).path
                func modified(_ p: String) -> Date? {
                    (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date
                }
                result.append(ConflictFile(pairID: pair.id, folder: pair.displayName, root: root,
                                           conflictPath: path, originalPath: original,
                                           conflictDate: modified(path), originalDate: modified(original)))
            }
        }
        return result.sorted { ($0.conflictDate ?? .distantPast) > ($1.conflictDate ?? .distantPast) }
    }

    // MARK: Resolving (the change syncs to Nextcloud like any other edit)

    func keepNewer(_ c: ConflictFile) { keep(c, conflictVersion: c.conflictIsNewer) }
    func keepOlder(_ c: ConflictFile) { keep(c, conflictVersion: !c.conflictIsNewer) }

    /// Keeps one version under the original name; the other goes to the Trash.
    private func keep(_ c: ConflictFile, conflictVersion: Bool) {
        let fm = FileManager.default
        do {
            if conflictVersion {
                if fm.fileExists(atPath: c.originalPath) {
                    try fm.trashItem(at: URL(fileURLWithPath: c.originalPath), resultingItemURL: nil)
                }
                try fm.moveItem(atPath: c.conflictPath, toPath: c.originalPath)
            } else {
                try fm.trashItem(at: URL(fileURLWithPath: c.conflictPath), resultingItemURL: nil)
            }
            done(c)
        } catch {
            NSSound.beep()
        }
    }

    /// Keeps both: the conflict copy gets a normal name, e.g. "Report (2).docx".
    func keepBoth(_ c: ConflictFile) {
        let dir = (c.originalPath as NSString).deletingLastPathComponent
        let base = ((c.name as NSString).deletingPathExtension)
        let ext = (c.name as NSString).pathExtension
        var n = 2
        var target: String
        repeat {
            let candidate = "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            target = (dir as NSString).appendingPathComponent(candidate)
            n += 1
        } while FileManager.default.fileExists(atPath: target)
        do {
            try FileManager.default.moveItem(atPath: c.conflictPath, toPath: target)
            done(c)
        } catch {
            NSSound.beep()
        }
    }

    func reveal(_ c: ConflictFile) {
        let urls = [c.originalPath, c.conflictPath]
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func done(_ c: ConflictFile) {
        items.removeAll { $0.id == c.id }
        AppState.shared.requestSync(c.pairID)
    }
}

@MainActor
enum ConflictsWindow {
    private static var window: NSWindow?

    static func show() {
        ConflictCenter.shared.scheduleScan(now: true)
        if window == nil {
            let host = NSHostingController(rootView: ConflictsView(center: ConflictCenter.shared))
            let w = NSWindow(contentViewController: host)
            w.title = L("Conflicts")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 620, height: 440))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct ConflictsView: View {
    @ObservedObject var center: ConflictCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("When a file was changed on this Mac and in Nextcloud at the same time, the newer version keeps the name and the other one is kept as “name.conflict1”. Decide here which one to keep – the other version goes to the Trash.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if center.items.isEmpty {
                Spacer()
                HStack {
                    Spacer()
                    Label("No conflicts", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Spacer()
            } else {
                List(center.items) { c in
                    ConflictRow(conflict: c, center: center)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 360)
    }
}

private struct ConflictRow: View {
    let conflict: ConflictFile
    let center: ConflictCenter

    private func date(_ d: Date?) -> String {
        guard let d else { return "–" }
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: d)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "doc.on.doc").foregroundStyle(.orange)
                Text(verbatim: conflict.name).fontWeight(.medium)
                Spacer()
                Button { center.reveal(conflict) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
            }
            Text(verbatim: "\(conflict.folder)/\(conflict.relative)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: String(format: L("Version A: %@ · Version B (conflict copy): %@"),
                                  conflict.originalExists ? date(conflict.originalDate) : L("missing"),
                                  date(conflict.conflictDate)))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Keep newer") { center.keepNewer(conflict) }
                Button("Keep older") { center.keepOlder(conflict) }
                    .disabled(!conflict.originalExists)
                Button("Keep both") { center.keepBoth(conflict) }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}
