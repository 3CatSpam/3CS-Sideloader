import SwiftUI
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications

struct Sideloaded: Codable, Identifiable {
    var id: String { file }
    var name: String
    var file: String
    var signed: Date
    var expires: Date
    var paused: Bool?
    // After the chosen number of days, or sooner if the profile is about to run out.
    func due(after days: Double) -> Bool {
        Date().timeIntervalSince(signed) >= days * 86400 || expires.timeIntervalSinceNow < 86400
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var apps: [Sideloaded] = []
    @Published var status = "Ready"
    @Published var busy = false
    @Published var days = UserDefaults.standard.object(forKey: "resignDays") as? Double ?? 6 {
        didSet { UserDefaults.standard.set(days, forKey: "resignDays") }
    }
    @Published var stripExtensions = UserDefaults.standard.object(forKey: "stripExtensions") as? Bool ?? true {
        didSet { UserDefaults.standard.set(stripExtensions, forKey: "stripExtensions") }
    }
    @Published var atLogin = SMAppService.mainApp.status == .enabled

    private let dir = URL.applicationSupportDirectory.appending(path: "Resigner")
    private var list: URL { dir.appending(path: "apps.json") }
    private var timer: Timer?
    private var statusReset: Task<Void, Never>?

    // Shows a finished-job message, then goes back to "Ready" unless something newer replaced it.
    private func finish(_ text: String, after seconds: Double = 8) {
        status = text
        statusReset?.cancel()
        statusReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.status == text else { return }
            self.status = "Ready"
        }
    }

    init() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: list),
           let saved = try? JSONDecoder().decode([Sideloaded].self, from: data) { apps = saved }
        // Checks hourly, so a missed refresh is retried once the iPhone is reachable.
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh(all: false) }
        }
        Task { await refresh(all: false) }
    }

    func sideload() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await add(url) }
    }

    func add(_ source: URL) async {
        while busy { try? await Task.sleep(for: .seconds(1)) }
        busy = true
        defer { busy = false }
        let copy = dir.appending(path: source.lastPathComponent)
        do {
            if source.standardizedFileURL != copy.standardizedFileURL {
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: source, to: copy)
            }
        } catch {
            status = "Could not copy the IPA: \(error.localizedDescription)"
            return
        }
        await sign(copy.lastPathComponent)
    }

    func refresh(all: Bool) async {
        if busy { return }
        busy = true
        for app in apps where app.paused != true && (all || app.due(after: days)) { await sign(app.file) }
        busy = false
    }

    func resign(_ app: Sideloaded) async {
        if busy { return }
        busy = true
        await sign(app.file)
        busy = false
    }

    // On: signs and installs again. Off: stops re-signing, and can free one of the 3 slots.
    func setActive(_ app: Sideloaded, _ active: Bool) {
        if active {
            Task { await resign(app) }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Turn off \(app.name)?"
        alert.informativeText = "Removing it from the iPhone frees a slot but deletes the app's data. Keeping it only stops re-signing, so it still uses a slot and stops opening when it expires."
        alert.addButton(withTitle: "Keep on iPhone")
        alert.addButton(withTitle: "Remove from iPhone").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: pause(app)
        case .alertSecondButtonReturn: Task { await uninstall(app) }
        default: break
        }
    }

    private func pause(_ app: Sideloaded) {
        guard let i = apps.firstIndex(where: { $0.file == app.file }) else { return }
        apps[i].paused = true
        save()
    }

    private func uninstall(_ app: Sideloaded) async {
        if busy { return }
        busy = true
        defer { busy = false }
        statusReset?.cancel()
        status = "Removing \(app.name)..."
        let output = await run("uninstall", app.name)
        if output.split(separator: "\n").last == "REMOVED" {
            pause(app)
            finish("Removed \(app.name) from the iPhone")
        } else {
            status = output
        }
    }

    private func run(_ name: String, _ argument: String) async -> String {
        let script = Bundle.main.path(forResource: name, ofType: "sh")!
        let strip = stripExtensions
        return await Task.detached { () -> String in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script, argument]
            process.environment = ProcessInfo.processInfo.environment.merging(["STRIP_EXTENSIONS": strip ? "1" : "0"]) { $1 }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do { try process.run() } catch { return error.localizedDescription }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    // Asks first: this deletes the stored IPA, so the app can't be re-signed again until it is added back.
    func confirmRemove(_ app: Sideloaded) {
        let alert = NSAlert()
        alert.messageText = "Delete \(app.name)?"
        alert.informativeText = "3CS Sideloader stops re-signing it and deletes its saved IPA. The app stays on the iPhone until it expires, and you'll need the IPA again to sideload it back."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { remove(app) }
    }

    func remove(_ app: Sideloaded) {
        apps.removeAll { $0.file == app.file }
        try? FileManager.default.removeItem(at: dir.appending(path: app.file))
        save()
    }

    func setAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { status = "Login item: \(error.localizedDescription)" }
        atLogin = SMAppService.mainApp.status == .enabled
    }

    // Tells you when signing failed, so an app doesn't expire unnoticed.
    private func notifyFailure(_ file: String) {
        let content = UNMutableNotificationContent()
        content.title = "Couldn't sign \(apps.first { $0.file == file }?.name ?? file)"
        content.body = status
        content.sound = .default
        // One identifier per app: an hourly retry replaces the old notification instead of stacking.
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: file, content: content, trigger: nil))
    }

    private func save() {
        try? JSONEncoder().encode(apps).write(to: list, options: .atomic)
    }

    private func sign(_ file: String) async {
        statusReset?.cancel()
        status = "Signing \(file)..."
        let output = await run("sign", dir.appending(path: file).path)

        let lines = output.split(separator: "\n").map(String.init)
        if let result = lines.last(where: { $0.hasPrefix("RESULT|") }) {
            let parts = result.components(separatedBy: "|")
            if parts.count == 3, let expires = ISO8601DateFormatter().date(from: parts[2]) {
                // Two IPAs of the same app share one entry.
                apps.removeAll { $0.file == file || $0.name == parts[1] }
                apps.append(Sideloaded(name: parts[1], file: file, signed: Date(), expires: expires))
                save()
                finish("Installed \(parts[1])")
                return
            }
        }
        status = lines.suffix(4).joined(separator: "\n")
        notifyFailure(file)
    }
}

struct ContentView: View {
    @ObservedObject var store: Store
    let showSetup: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("3CS Sideloader").font(.headline)
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
            }

            if store.apps.isEmpty {
                Text("No apps yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                ForEach(store.apps) { app in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            Text("Expires \(app.expires.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("Active", isOn: Binding(get: { app.paused != true }, set: { store.setActive(app, $0) }))
                            .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                            .help("Keep this app signed")
                        Button { Task { await store.resign(app) } } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .help("Re-sign this app now")
                        Button { store.confirmRemove(app) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help("Delete this app from 3CS Sideloader")
                    }
                }
            }

            HStack(spacing: 8) {
                Button { store.sideload() } label: { Text("Sideload IPA...").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                Button { Task { await store.refresh(all: true) } } label: { Text("Re-sign all").frame(maxWidth: .infinity) }
                    .disabled(store.apps.isEmpty)
            }
            .controlSize(.large)

            if store.status != "Ready" {
                Text(store.status)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(store.days == 1 ? "Re-sign every day" : "Re-sign every \(Int(store.days)) days")
                Slider(value: $store.days, in: 1...7, step: 1)
            }

            Toggle("Remove app extensions", isOn: $store.stripExtensions)
                .help("On (default): removes widgets, share sheet and other extensions so a free Apple ID can install the app. Off is experimental and usually fails on a free account.")

            Divider()

            HStack {
                Toggle("Open at login", isOn: Binding(get: { store.atLogin }, set: { store.setAtLogin($0) }))
                Spacer()
                Button("Setup...") { showSetup() }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .disabled(store.busy)
        .padding(14)
        .frame(width: 320)
    }
}

struct SetupView: View {
    @ObservedObject var store: Store
    let done: () -> Void
    @State private var passed: Set<String> = []
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set up 3CS Sideloader").font(.title2.bold())
            step("xcode", "Install Xcode", "Get it from the App Store, then open it once.", "Get Xcode") {
                open("macappstore://apps.apple.com/app/id497799835")
            }
            step("account", "Sign in with your Apple ID", "In Xcode: Settings > Accounts > add your Apple ID. A free one works. 3CS Sideloader never sees your password.", "Open Xcode") {
                launch(["-b", "com.apple.dt.Xcode"])
            }
            step("phone", "Connect your iPhone", "Plug it in and tap Trust. On iOS 27 or later you can pair over Wi-Fi in Device Hub instead. Turn on Developer Mode in Settings > Privacy & Security.", "Open Device Hub") {
                launch(["-b", "com.apple.dt.Devices"])
            }
            Text("First install: click Always Allow if macOS asks for keychain access, then on the iPhone trust your Apple ID in Settings > General > VPN & Device Management.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Open at login (needed for automatic re-signing)",
                   isOn: Binding(get: { store.atLogin }, set: { store.setAtLogin($0) }))
            HStack {
                Button("Check again") { check() }.disabled(checking)
                if checking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Skip", action: done)
                Button("Done", action: done)
                    .buttonStyle(.borderedProminent)
                    .disabled(passed.count < 3)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { check() }
    }

    private func step(_ key: String, _ title: String, _ detail: String, _ button: String,
                      action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: passed.contains(key) ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(passed.contains(key) ? Color.green : Color.secondary)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(button, action: action)
            }
        }
    }

    private func open(_ link: String) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    private func launch(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        try? process.run()
    }

    private func check() {
        guard !checking, let script = Bundle.main.path(forResource: "check", ofType: "sh") else { return }
        checking = true
        Task {
            let output = await Task.detached { () -> String in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = [script]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return "" }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return String(decoding: data, as: UTF8.self)
            }.value
            passed = Set(output.split(separator: "\n").map(String.init))
            checking = false
        }
    }
}

// Creates the store at launch, so refreshes run even if the menu is never opened.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor lazy var store = Store()
    private var setupWindow: NSWindow?

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        _ = store
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if !UserDefaults.standard.bool(forKey: "setupDone") { showSetup() }
    }

    // .ipa files double-clicked or dropped on the app.
    @MainActor func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "ipa" {
            Task { await store.add(url) }
        }
    }

    @MainActor func showSetup() {
        if setupWindow == nil {
            let view = SetupView(store: store) { [weak self] in
                UserDefaults.standard.set(true, forKey: "setupDone")
                self?.setupWindow?.close()
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "3CS Sideloader Setup"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            setupWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }
}

@main
struct ResignerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("3CS Sideloader", systemImage: "arrow.triangle.2.circlepath") {
            ContentView(store: delegate.store, showSetup: { delegate.showSetup() })
        }
        .menuBarExtraStyle(.window)
    }
}
