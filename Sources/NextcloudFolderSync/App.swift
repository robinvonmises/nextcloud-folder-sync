import SwiftUI
import AppKit

@main
struct NextcloudFolderSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var state = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state)
        } label: {
            Image(systemName: state.menuIcon)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let state = AppState.shared
            state.start()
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

struct MenuContent: View {
    @ObservedObject var state: AppState

    var body: some View {
        Text(state.summary)
        if !state.pairs.isEmpty {
            Divider()
            ForEach(state.pairs) { pair in
                Text("\(pair.displayName) – \(state.statusText(pair.id))")
            }
        }
        Divider()
        Button("Jetzt synchronisieren") { state.syncAll() }
            .keyboardShortcut("s")
            .disabled(!state.isConfigured || state.pairs.isEmpty)
        Button("Einstellungen …") { SettingsWindow.show() }
            .keyboardShortcut(",")
        Divider()
        Button("Beenden") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
