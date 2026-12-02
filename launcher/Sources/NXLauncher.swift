// NX Launcher: a small Mac front end for nxnative.
// Shows the games you have packed as Mac apps and starts them with a click,
// and builds new ones from a game folder or file without opening Terminal.
// It only drives scripts/build_ipa_from_nsp.py (--progress json), as docs/frontends.md describes.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings

enum Prefs {
    static let d = UserDefaults.standard
    static var repoPath: String {
        get { d.string(forKey: "repoPath") ?? (Bundle.main.object(forInfoDictionaryKey: "NXRepoPath") as? String ?? "") }
        set { d.set(newValue, forKey: "repoPath") }
    }
    static var libraryPath: String {
        get { d.string(forKey: "libraryPath") ?? (NSHomeDirectory() + "/Applications/NX Games") }
        set { d.set(newValue, forKey: "libraryPath") }
    }
    static var keysPath: String {
        get { d.string(forKey: "keysPath") ?? "" }
        set { d.set(newValue, forKey: "keysPath") }
    }
    static var extraApps: [String] {
        get { d.stringArray(forKey: "extraApps") ?? [] }
        set { d.set(newValue, forKey: "extraApps") }
    }
}

// MARK: - Library

struct Game: Identifiable, Hashable {
    let url: URL
    let name: String
    let titleID: String
    let bundleID: String
    var id: String { url.path }
    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }
    var logURL: URL { URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/nxnative/\(titleID).log") }
    var dataURL: URL { URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/nxnative/\(titleID)") }

    init?(url: URL) {
        guard let b = Bundle(url: url), let tid = b.object(forInfoDictionaryKey: "DMTitleID") as? String, !tid.isEmpty else { return nil }
        self.url = url
        self.titleID = tid
        self.bundleID = b.bundleIdentifier ?? ""
        self.name = (b.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (b.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }
}

@MainActor @Observable
final class Library {
    var games: [Game] = []
    var running: Set<String> = []
    var message: String?

    init() {
        refresh()
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateRunning() }
            }
        }
    }

    func refresh() {
        let fm = FileManager.default
        let lib = URL(fileURLWithPath: Prefs.libraryPath)
        try? fm.createDirectory(at: lib, withIntermediateDirectories: true)
        var urls = (try? fm.contentsOfDirectory(at: lib, includingPropertiesForKeys: nil))?.filter { $0.pathExtension == "app" } ?? []
        let extras = Prefs.extraApps.filter { fm.fileExists(atPath: $0) }
        Prefs.extraApps = extras
        urls += extras.map { URL(fileURLWithPath: $0) }
        var seen = Set<String>()
        games = urls.compactMap(Game.init(url:))
            .filter { seen.insert($0.url.standardizedFileURL.path).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        updateRunning()
    }

    func updateRunning() {
        let ids = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleURL?.standardizedFileURL.path))
        running = Set(games.map(\.id).filter { ids.contains(URL(fileURLWithPath: $0).standardizedFileURL.path) })
    }

    func play(_ g: Game) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: g.url, configuration: cfg) { _, err in
            if let err { Task { @MainActor in self.message = "Could not start \(g.name): \(err.localizedDescription)" } }
        }
    }

    /// Adds .app bundles that nxnative packed (dropped or picked) without moving them.
    func add(urls: [URL]) {
        var extras = Prefs.extraApps
        var rejected: [String] = []
        for u in urls {
            if Game(url: u) != nil {
                if !extras.contains(u.path) { extras.append(u.path) }
            } else {
                rejected.append(u.lastPathComponent)
            }
        }
        Prefs.extraApps = extras
        if !rejected.isEmpty { message = "Not an nxnative game app: " + rejected.joined(separator: ", ") }
        refresh()
    }

    func remove(_ g: Game, trash: Bool) {
        Prefs.extraApps = Prefs.extraApps.filter { $0 != g.url.path }
        if trash {
            NSWorkspace.shared.recycle([g.url]) { _, err in
                Task { @MainActor in
                    if let err { self.message = err.localizedDescription }
                    self.refresh()
                }
            }
        } else {
            refresh()
        }
    }
}

// MARK: - Builds

@MainActor @Observable
final class Builder {
    enum State: Equatable { case idle, running, finished(URL), failed(String), cancelled }

    var state: State = .idle
    var stage = ""
    var stageCount = ""
    var detail = ""
    var fraction: Double? = nil
    var eta: Double? = nil
    var gameName = ""
    var log: [String] = []

    private var process: Process?
    private var buffer = Data()
    private var stderrTail = Data()
    private var outPath: String?
    private var activity: NSObjectProtocol?

    var isRunning: Bool { state == .running }

    func start(input: String, keys: String, appName: String, library: Library) {
        guard !isRunning else { return }
        let repo = Prefs.repoPath
        guard FileManager.default.fileExists(atPath: repo + "/scripts/build_ipa_from_nsp.py") else {
            state = .failed("Can't find the nxnative folder. Set it in Settings (⌘,).")
            return
        }
        state = .running
        stage = "Starting…"; stageCount = ""; detail = ""; fraction = nil; eta = nil; log = []
        gameName = URL(fileURLWithPath: input).deletingPathExtension().lastPathComponent
        buffer = Data(); stderrTail = Data(); outPath = nil

        // The script takes a single file only for a .nup; .nsp/.xci/.nsz/.xcz games are read from their folder,
        // with any updates and DLC beside them.
        var source = input
        let u = URL(fileURLWithPath: input)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: input, isDirectory: &isDir), !isDir.boolValue,
           ["nsp", "xci", "nsz", "xcz"].contains(u.pathExtension.lowercased()) {
            source = u.deletingLastPathComponent().path
        }

        var args = [source, "--platform", "mac-app", "--progress", "json"]
        if !keys.isEmpty { args += ["-k", keys] }
        if !appName.isEmpty { args += ["--app-name", appName] }

        // A login shell gives the build the same PATH (Homebrew, python3) it has in Terminal.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-l", "-c", "cd \"$0\" && exec python3 scripts/build_ipa_from_nsp.py \"$@\"", repo] + args
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            Task { @MainActor in self?.consume(d) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            Task { @MainActor in
                guard let self else { return }
                self.stderrTail.append(d)
                if self.stderrTail.count > 16_000 { self.stderrTail = self.stderrTail.suffix(16_000) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let rest = out.fileHandleForReading.readDataToEndOfFile()
            Task { @MainActor in
                self?.consume(rest)
                self?.finish(code: code, library: library)
            }
        }
        do {
            try p.run()
            process = p
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Building a game")
        } catch {
            state = .failed("Could not start the build: \(error.localizedDescription)")
        }
    }

    func cancel() {
        process?.terminate() // SIGTERM: the script stops its tools and exits 143
    }

    private func consume(_ d: Data) {
        guard !d.isEmpty else { return }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer = Data(buffer[buffer.index(after: nl)...])
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let ev = obj["ev"] as? String else {
                if let s = String(data: line, encoding: .utf8), !s.isEmpty { append(s) }
                continue
            }
            handle(ev, obj)
        }
    }

    private func handle(_ ev: String, _ o: [String: Any]) {
        switch ev {
        case "stage":
            stage = (o["name"] as? String) ?? stage
            if let k = o["k"] as? Int, let n = o["n"] as? Int { stageCount = "Step \(k) of \(n)" }
            detail = (o["step"] as? String) ?? ""
            fraction = nil; eta = nil
        case "step":
            detail = (o["step"] as? String) ?? detail
            fraction = nil; eta = nil
        case "progress":
            if let s = o["step"] as? String { detail = s }
            fraction = o["frac"] as? Double
            eta = o["eta"] as? Double
        case "stage_end":
            if let s = o["summary"] as? String, !s.isEmpty { append("✓ \(stage): \(s)") }
        case "game":
            if let n = o["name"] as? String { gameName = n }
            outPath = o["out"] as? String
        case "say":
            if let m = o["msg"] as? String { append(m) }
        default:
            break
        }
    }

    private func append(_ s: String) {
        log.append(s)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    private func finish(code: Int32, library: Library) {
        process = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        NSApp.requestUserAttention(.informationalRequest)
        switch code {
        case 0:
            guard let out = outPath, FileManager.default.fileExists(atPath: out) else {
                state = .failed("The build finished but its app wasn't found.")
                return
            }
            state = .finished(moveIntoLibrary(URL(fileURLWithPath: out), library: library))
        case 130, 143:
            state = .cancelled
        default:
            let red = log.last(where: { $0.hasPrefix("[RED] ") }).map { String($0.dropFirst(6)) }
            let errText = String(data: stderrTail, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            state = .failed(red ?? (errText.isEmpty ? "The build stopped (exit code \(code))." : String(errText.suffix(2000))))
        }
    }

    /// Moves the finished app into the library folder so it shows up here, in Launchpad and in Spotlight.
    private func moveIntoLibrary(_ app: URL, library: Library) -> URL {
        let fm = FileManager.default
        let lib = URL(fileURLWithPath: Prefs.libraryPath)
        try? fm.createDirectory(at: lib, withIntermediateDirectories: true)
        let dest = lib.appendingPathComponent(app.lastPathComponent)
        if dest.standardizedFileURL == app.standardizedFileURL { library.refresh(); return dest }
        do {
            if fm.fileExists(atPath: dest.path) { try fm.trashItem(at: dest, resultingItemURL: nil) }
            try fm.moveItem(at: app, to: dest)
            library.refresh()
            return dest
        } catch {
            append("Could not move the app to the library (\(error.localizedDescription)); it stays at \(app.path).")
            library.add(urls: [app])
            return app
        }
    }
}

// MARK: - Views

struct ContentView: View {
    @Environment(Library.self) private var library
    @Environment(Builder.self) private var builder
    @State private var showAdd = false
    @State private var selection: Game.ID?
    @State private var confirmTrash: Game?

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 20)]

    var body: some View {
        VStack(spacing: 0) {
            if builder.state != .idle { BuildBanner(showAdd: $showAdd).padding(12) }
            if library.games.isEmpty {
                ContentUnavailableView {
                    Label("No games yet", systemImage: "gamecontroller")
                } description: {
                    Text("Build a game from your own dump (.nsp, .xci, .nsz, .xcz, .nup or a dump folder), or drop a packed game app here.")
                } actions: {
                    Button("Build a Game…") { showAdd = true }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 24) {
                        ForEach(library.games) { g in
                            GameTile(game: g, selected: selection == g.id, running: library.running.contains(g.id))
                                .onTapGesture(count: 2) { library.play(g) }
                                .simultaneousGesture(TapGesture().onEnded { selection = g.id })
                                .contextMenu { menu(for: g) }
                        }
                    }
                    .padding(24)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .dropDestination(for: URL.self) { urls, _ in
            library.add(urls: urls.filter { $0.pathExtension == "app" })
            return true
        }
        .toolbar {
            ToolbarItem {
                Button { library.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            }
            ToolbarItem {
                Button { showAdd = true } label: { Label("Build a Game", systemImage: "plus") }
                    .disabled(builder.isRunning)
            }
        }
        .sheet(isPresented: $showAdd) { AddGameSheet() }
        .alert("Remove \(confirmTrash?.name ?? "")?", isPresented: Binding(get: { confirmTrash != nil }, set: { if !$0 { confirmTrash = nil } })) {
            Button("Move App to Trash", role: .destructive) { if let g = confirmTrash { library.remove(g, trash: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The app goes to the Trash. Your save stays in ~/Library/Application Support/nxnative.")
        }
        .alert(library.message ?? "", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("OK") {}
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in library.refresh() }
    }

    @ViewBuilder private func menu(for g: Game) -> some View {
        Button("Play") { library.play(g) }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([g.url]) }
        Button("Open Save Folder") { NSWorkspace.shared.open(g.dataURL) }.disabled(!FileManager.default.fileExists(atPath: g.dataURL.path))
        Button("Open Last Log") { NSWorkspace.shared.open(g.logURL) }.disabled(!FileManager.default.fileExists(atPath: g.logURL.path))
        Divider()
        if Prefs.extraApps.contains(g.url.path) {
            Button("Remove from Library") { library.remove(g, trash: false) }
        }
        Button("Move to Trash…", role: .destructive) { confirmTrash = g }
    }
}

struct GameTile: View {
    let game: Game
    let selected: Bool
    let running: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: game.icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(1, contentMode: .fit)
                .frame(width: 128, height: 128)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(radius: selected ? 6 : 2, y: 2)
                .overlay(alignment: .bottomTrailing) {
                    if running {
                        Image(systemName: "play.circle.fill")
                            .font(.title2).foregroundStyle(.white, .green)
                            .offset(x: 6, y: 6)
                    }
                }
            Text(game.name)
                .font(.callout.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14).fill(selected ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(Rectangle())
        .help("Double-click to play")
    }
}

struct BuildBanner: View {
    @Environment(Builder.self) private var builder
    @Binding var showAdd: Bool
    @State private var showLog = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                switch builder.state {
                case .running:
                    HStack {
                        Text("Building \(builder.gameName)").font(.headline)
                        Spacer()
                        Text(builder.stageCount).foregroundStyle(.secondary)
                        Button("Stop") { builder.cancel() }
                    }
                    if let f = builder.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                    HStack {
                        Text([builder.stage, builder.detail].filter { !$0.isEmpty }.joined(separator: " — "))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let eta = builder.eta { Text("about \(Self.format(eta)) left") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    Text("The first build of a game can take 30–60 minutes. You can keep using your Mac.")
                        .font(.caption2).foregroundStyle(.tertiary)
                case .finished(let url):
                    HStack {
                        Label("\(builder.gameName) is ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button("Play") { NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
                            .buttonStyle(.borderedProminent)
                        Button("Done") { builder.state = .idle }
                    }
                case .failed(let why):
                    HStack(alignment: .top) {
                        Label("The build didn't finish", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Spacer()
                        Button("Try Again…") { builder.state = .idle; showAdd = true }
                        Button("Dismiss") { builder.state = .idle }
                    }
                    Text(why).font(.caption).textSelection(.enabled).lineLimit(8)
                case .cancelled:
                    HStack {
                        Label("Build stopped", systemImage: "stop.circle")
                        Spacer()
                        Button("Dismiss") { builder.state = .idle }
                    }
                case .idle:
                    EmptyView()
                }
                if !builder.log.isEmpty {
                    DisclosureGroup("Details", isExpanded: $showLog) {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(builder.log.enumerated()), id: \.offset) { i, line in
                                        Text(line).font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(line.hasPrefix("[RED]") ? .red : .primary)
                                            .textSelection(.enabled).id(i)
                                    }
                                }
                            }
                            .frame(height: 140)
                            .onChange(of: builder.log.count) { _, n in proxy.scrollTo(n - 1, anchor: .bottom) }
                        }
                    }
                    .font(.caption)
                }
            }
            .padding(4)
        }
    }

    static func format(_ s: Double) -> String {
        let m = Int(s / 60)
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : (m > 0 ? "\(m) min" : "\(Int(s)) s")
    }
}

struct AddGameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Builder.self) private var builder
    @Environment(Library.self) private var library
    @State private var input = ""
    @State private var keys = Prefs.keysPath
    @State private var appName = ""

    /// Switch 2 inputs (.nup files and dump folders) need no keys; .nsp/.xci/.nsz/.xcz do.
    private var needsKeys: Bool {
        guard !input.isEmpty else { return false }
        let u = URL(fileURLWithPath: input)
        if u.pathExtension.lowercased() == "nup" { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: input, isDirectory: &isDir) else { return false }
        if !isDir.boolValue { return ["nsp", "xci", "nsz", "xcz"].contains(u.pathExtension.lowercased()) }
        let items = (try? FileManager.default.contentsOfDirectory(atPath: input)) ?? []
        if items.contains(where: { $0.lowercased().hasSuffix(".nup") }) { return false }
        return items.contains { ["nsp", "xci", "nsz", "xcz"].contains(($0 as NSString).pathExtension.lowercased()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Build a Game").font(.title2.bold())
            Text("Pick the game you dumped from your own console: a folder with its .nsp/.xci files (plus any updates and DLC), a .nup file, or a Switch 2 dump folder.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                LabeledContent("Game") {
                    HStack {
                        Text(input.isEmpty ? "None chosen" : (input as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(input.isEmpty ? .secondary : .primary)
                        Spacer()
                        Button("Choose…") { if let p = pick(folders: true, files: true, types: nil) { input = p } }
                    }
                }
                LabeledContent("prod.keys") {
                    HStack {
                        Text(keys.isEmpty ? (needsKeys ? "Required for this game" : "Not needed for .nup or dump folders") : (keys as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(keys.isEmpty ? (needsKeys ? .red : .secondary) : .primary)
                        Spacer()
                        Button("Choose…") { if let p = pick(folders: false, files: true, types: nil) { keys = p } }
                    }
                }
                TextField("App name", text: $appName, prompt: Text("Optional — defaults to the game's name"))
            }
            .formStyle(.grouped)

            HStack {
                Text("The finished app goes to \((Prefs.libraryPath as NSString).abbreviatingWithTildeInPath).")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Build") {
                    Prefs.keysPath = keys
                    builder.start(input: input, keys: needsKeys ? keys : "", appName: appName, library: library)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(input.isEmpty || (needsKeys && keys.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func pick(folders: Bool, files: Bool, types: [UTType]?) -> String? {
        let p = NSOpenPanel()
        p.canChooseDirectories = folders
        p.canChooseFiles = files
        p.allowsMultipleSelection = false
        if let types { p.allowedContentTypes = types }
        return p.runModal() == .OK ? p.url?.path : nil
    }
}

struct SettingsView: View {
    @Environment(Library.self) private var library
    @State private var repo = Prefs.repoPath
    @State private var lib = Prefs.libraryPath

    var body: some View {
        Form {
            LabeledContent("nxnative folder") {
                HStack {
                    Text((repo as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Button("Change…") { if let p = pickFolder() { repo = p; Prefs.repoPath = p } }
                }
            }
            LabeledContent("Games folder") {
                HStack {
                    Text((lib as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Button("Change…") { if let p = pickFolder() { lib = p; Prefs.libraryPath = p; library.refresh() } }
                }
            }
            Text("Each game also has its own settings window (frame rate, render scale, controls) that opens when it starts.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }

    private func pickFolder() -> String? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        return p.runModal() == .OK ? p.url?.path : nil
    }
}

// MARK: - App

@main
struct NXLauncherApp: App {
    @State private var library = Library()
    @State private var builder = Builder()
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("NX Launcher", id: "main") {
            ContentView()
                .environment(library)
                .environment(builder)
                .onAppear { delegate.builder = builder }
        }
        .defaultSize(width: 820, height: 600)
        Settings {
            SettingsView().environment(library)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var builder: Builder?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !(builder?.isRunning ?? false) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let b = builder, b.isRunning else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "A game is still building"
        a.informativeText = "Quitting stops the build. The next build of this game picks up much of the work already done."
        a.addButton(withTitle: "Keep Building")
        a.addButton(withTitle: "Stop and Quit")
        if a.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        b.cancel()
        return .terminateNow
    }
}
