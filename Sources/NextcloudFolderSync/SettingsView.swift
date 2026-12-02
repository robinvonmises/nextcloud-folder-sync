import SwiftUI
import AppKit

private struct NewPair: Identifiable {
    let id = UUID()
    let local: String
    let suggestedRemote: String
}

struct SettingsView: View {
    @ObservedObject var state: AppState

    @State private var server = ""
    @State private var user = ""
    @State private var password = ""
    @State private var testMessage = ""
    @State private var testOK = false
    @State private var testing = false
    @State private var newPair: NewPair?
    @State private var warning: String?
    @State private var launchAtLogin = false

    var body: some View {
        Form {
            Section("Nextcloud-Konto") {
                TextField("Server", text: $server, prompt: Text("https://cloud.example.com"))
                TextField("Benutzername", text: $user)
                SecureField("App-Passwort", text: $password,
                            prompt: Text(state.hasPassword ? "gespeichert – nur zum Ändern ausfüllen" : ""))
                HStack(spacing: 10) {
                    Button("Speichern & testen") { saveAccount() }
                        .disabled(server.isEmpty || user.isEmpty || testing
                                  || (password.isEmpty && !state.hasPassword))
                    if testing { ProgressView().controlSize(.small) }
                    if !testMessage.isEmpty {
                        Label(testMessage, systemImage: testOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(testOK ? .green : .red)
                    }
                }
                Text("App-Passwort anlegen: Nextcloud im Browser → Persönliche Einstellungen → Sicherheit → „Neues App-Passwort erstellen“.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Synchronisierte Ordner") {
                if state.pairs.isEmpty {
                    Text("Noch keine Ordner verbunden.")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.pairs) { pair in
                    PairRow(pair: pair, state: state)
                }
                Button("Ordner hinzufügen …") { chooseFolder() }
                    .disabled(!state.isConfigured)
            }

            Section {
                Toggle("Beim Anmelden automatisch starten", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { value in state.setLaunchAtLogin(value) }
                Button("Protokolle anzeigen") { NSWorkspace.shared.open(SyncLog.dir) }
            } footer: {
                Text("Änderungen auf dem Mac werden nach wenigen Sekunden hochgeladen, Änderungen auf dem Server spätestens nach etwa einer Minute geholt. Bei Konflikten gewinnt die neuere Datei; die ältere bleibt als „Name.conflict1“ erhalten.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 620)
        .onAppear {
            server = state.serverURL
            user = state.username
            launchAtLogin = state.launchAtLoginEnabled
        }
        .sheet(item: $newPair) { item in
            AddPairSheet(local: item.local, remote: item.suggestedRemote) { remote in
                state.addPair(local: item.local, remote: remote)
            }
        }
        .alert("Ordner nicht möglich", isPresented: Binding(
            get: { warning != nil }, set: { if !$0 { warning = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(warning ?? "")
        }
    }

    private func saveAccount() {
        state.saveAccount(server: server.trimmingCharacters(in: .whitespacesAndNewlines),
                          user: user.trimmingCharacters(in: .whitespacesAndNewlines),
                          newPassword: password)
        password = ""
        testing = true
        testMessage = ""
        Task {
            let result = await state.testConnection()
            testOK = result.ok
            testMessage = result.message
            testing = false
            if result.ok { state.syncAll() }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Auswählen"
        panel.message = "Welcher Ordner auf diesem Mac soll synchronisiert werden?"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path

        if let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            warning = "„\(url.lastPathComponent)“ ist nur ein Verweis (Symlink) auf einen anderen Ort. Ersetze ihn zuerst durch einen echten Ordner."
            return
        }
        if AppState.realPath(path).contains("/Library/CloudStorage/") {
            warning = "Dieser Ordner liegt im Bereich „Orte“ eines Cloud-Anbieters. Wähle einen normalen Ordner auf dem Mac."
            return
        }
        if state.containsPair(local: path) {
            warning = "Dieser Ordner wird bereits synchronisiert."
            return
        }
        newPair = NewPair(local: path, suggestedRemote: url.lastPathComponent)
    }
}

private struct PairRow: View {
    let pair: SyncPair
    @ObservedObject var state: AppState

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: state.symbol(for: pair.id))
                .foregroundStyle(state.color(for: pair.id))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text((pair.localPath as NSString).abbreviatingWithTildeInPath)
                Text("↔ Nextcloud: /\(pair.remotePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(state.statusText(pair.id))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if state.needsForce.contains(pair.id) {
                    Button("Löschungen trotzdem übernehmen") { state.requestSync(pair.id, force: true) }
                        .controlSize(.small)
                }
            }
            Spacer()
            Button { state.requestSync(pair.id) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Jetzt synchronisieren")
            Button { state.removePair(pair.id) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help("Verbindung entfernen – die Dateien bleiben auf beiden Seiten erhalten")
        }
        .padding(.vertical, 2)
    }
}

private struct AddPairSheet: View {
    let local: String
    @State var remote: String
    let onAdd: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    init(local: String, remote: String, onAdd: @escaping (String) -> Void) {
        self.local = local
        self._remote = State(initialValue: remote)
        self.onAdd = onAdd
    }

    private var cleaned: String {
        remote.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ordner verbinden").font(.headline)
            LabeledContent("Auf diesem Mac", value: (local as NSString).abbreviatingWithTildeInPath)
            TextField("In Nextcloud", text: $remote, prompt: Text("z. B. Desktop oder Fotos/2026"))
            Text("Pfad innerhalb deiner Nextcloud. Gibt es ihn noch nicht, wird er angelegt. Beim ersten Abgleich werden beide Seiten zusammengeführt – dabei wird nichts gelöscht.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Verbinden") {
                    onAdd(cleaned)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(cleaned.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
