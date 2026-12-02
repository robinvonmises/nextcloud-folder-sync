import SwiftUI
import AppKit

@main
struct NextcloudFolderSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var state = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(state: state)
        } label: {
            Image(systemName: state.menuIcon)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        RunningProcesses.terminateAll()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let state = AppState.shared
            state.start()
            Updater.shared.start()
            if !state.isConfigured || state.pairs.isEmpty {
                SettingsWindow.show()
            }
        }
    }
}

/// Settings live in a plain NSWindow so they can be opened from anywhere
/// (menu, first launch) without relying on SwiftUI window scenes.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(state: AppState.shared))
            let w = NSWindow(contentViewController: host)
            w.title = "Nextcloud Folder Sync"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The panel that opens from the menu bar icon: status per folder and,
/// while syncing, the files being transferred with progress and speed.
struct MenuPanel: View {
    @ObservedObject var state: AppState
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: state.menuIcon)
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Nextcloud Folder Sync").font(.headline)
                    Text(verbatim: state.summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !state.pairs.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(state.pairs) { pair in
                            PanelPairRow(pair: pair, state: state)
                        }
                    }
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let release = updater.available, !updater.autoInstall {
                Divider()
                HStack {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.blue)
                    Text(String(format: L("Build %lld is available"), release.build)).font(.caption)
                    Spacer()
                    Button("Install") { updater.install() }
                        .controlSize(.small)
                }
            }

            Divider()
            HStack {
                Button { state.syncAll() } label: { Label("Sync now", systemImage: "arrow.clockwise") }
                    .disabled(!state.isConfigured || state.pairs.isEmpty)
                Spacer()
                Button { SettingsWindow.show() } label: { Image(systemName: "gearshape") }
                    .help("Settings …")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .help("Quit")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .background(PanelSizeFollower())
    }
}

/// MenuBarExtra windows grow with their content but never shrink back,
/// leaving an empty glass area once a sync with file details finishes.
/// This keeps the window exactly as tall as the panel, anchored at the top.
private struct PanelSizeFollower: NSViewRepresentable {
    final class Tracker: NSView {
        override func layout() {
            super.layout()
            fit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            fit()
        }

        func fit() {
            guard let window, let content = window.contentView else { return }
            // The tracker sits behind the panel and has exactly its size.
            let wanted = bounds.height
            let current = content.frame.height
            guard wanted > 1, abs(wanted - current) > 0.5 else { return }
            var frame = window.frame
            let delta = wanted - current
            frame.origin.y -= delta        // keep the top edge under the menu bar
            frame.size.height += delta
            DispatchQueue.main.async { window.setFrame(frame, display: true, animate: false) }
        }
    }

    func makeNSView(context: Context) -> Tracker { Tracker() }
    func updateNSView(_ nsView: Tracker, context: Context) { nsView.needsLayout = true }
}

private struct PanelPairRow: View {
    let pair: SyncPair
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: state.symbol(for: pair.id))
                    .foregroundStyle(state.color(for: pair.id))
                    .frame(width: 16)
                Text(verbatim: pair.displayName).fontWeight(.medium)
                Spacer()
                if progress == nil && !isError {
                    Text(verbatim: state.statusText(pair.id))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if let p = progress {
                ProgressView(value: p.fraction)
                    .progressViewStyle(.linear)
                Text(verbatim: AppState.progressLine(p))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(p.files.prefix(6)) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(verbatim: (file.name as NSString).lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.name)
                        Spacer(minLength: 4)
                        Text(verbatim: "\(file.percentage) %")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(verbatim: file.speed > 0 ? AppState.speed(file.speed) : AppState.bytes(file.size))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 78, alignment: .trailing)
                    }
                    ProgressView(value: Double(file.percentage), total: 100)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                }
                if p.files.count > 6 {
                    Text(String(format: L("+ %lld more"), p.files.count - 6))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if isError {
                Text(verbatim: state.statusText(pair.id))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if state.statusText(pair.id) == L("No access to the folder – check Privacy & Security settings") {
                    Button("Open System Settings") { FullDiskAccess.openSettings() }
                        .controlSize(.small)
                }
            }
        }
    }

    private var isError: Bool {
        if case .error = state.status[pair.id] ?? .idle { return true }
        return false
    }

    /// Only shown while files are actually moving.
    private var progress: SyncProgress? {
        guard let p = state.progress[pair.id], p.isTransferring,
              case .syncing = state.status[pair.id] ?? .idle else { return nil }
        return p
    }
}
