import SwiftUI
import UniformTypeIdentifiers
import FairleadKit

/// One file tab: shows the folders of an SSH server and copies files both ways.
@MainActor @Observable
final class SFTPSession: NetSession {
    /// Files on their way.
    @MainActor @Observable
    final class Copy: Identifiable {
        enum State: Equatable { case running, done(FileCopy.Result), failed(String) }
        let title: String, isUpload: Bool
        fileprivate(set) var state = State.running
        fileprivate(set) var bytes = 0
        fileprivate var task: Task<Void, Never>?
        init(_ title: String, isUpload: Bool) { self.title = title; self.isUpload = isUpload }
        func cancel() { task?.cancel() }
    }

    private(set) var folder = RemotePath("/")
    private(set) var files: [RemoteFile] = []
    private(set) var isLoading = false
    /// Why the last thing didn't work, while the connection is fine.
    var problem: String?
    private(set) var copies: [Copy] = []
    /// Files to upload whose names are taken, until the user has decided.
    private(set) var conflict: (urls: [URL], names: [String])?
    var selection: Set<RemotePath> = []

    private let startFolder: String
    private let log: ((ActivityEvent.Place) -> ActivityEvent) -> Void
    private var client: SFTPClient?
    private var home = RemotePath("/")
    /// Goes up with every connection and every folder, so late answers are ignored.
    private var attempt = 0
    private var visit = 0
    private var hasFolder = false
    private var isGreeting = false

    init(_ place: Place, folder: String, guide: TunnelGuide, log: @escaping ((ActivityEvent.Place) -> ActivityEvent) -> Void) {
        startFolder = folder
        self.log = log
        super.init(place, guide: guide)
    }

    // MARK: Connecting

    override func open(_ channel: ByteChannel) {
        attempt += 1
        isGreeting = true
        let current = attempt
        let ended: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in if let self, current == self.attempt { self.lost("The server closed the connection.") } }
        }
        Task {
            do {
                let client = try await SFTPClient(channel, onEnd: ended)
                let start = try await client.realPath(RemotePath("."))
                guard current == attempt else { return client.close() }
                self.client = client
                isGreeting = false
                home = start
                opened()
                if !hasFolder {
                    folder = home
                    if startFolder.isEmpty { hasFolder = true; await load(home) } else { await go(to: startFolder) }
                    hasFolder = true
                } else { await load(folder) } // back after a drop, in the same place
            } catch {
                guard current == attempt else { return }
                isGreeting = false
                lost(Self.noFiles) // one that worked before is brought back
            }
        }
    }

    private static let noFiles = "The sign-in worked, but this server doesn't offer SFTP."
    /// ssh may notice first that the server has no SFTP.
    override func explain(_ detail: String) -> String? { isGreeting ? Self.noFiles : nil }

    /// The server's own key is part of this session, unlike the keys of servers on the way.
    override var stage: SessionStage {
        guard phase == .connecting, let guide, guide.server.onTheWayTo == nil else { return super.stage }
        return switch guide.keyState {
        case .unknown(let key): .unknownKey(key)
        case .changed(_, let presented): .changedKey(presented)
        case nil: super.stage
        }
    }

    override func drop() {
        attempt += 1
        visit += 1
        isGreeting = false
        isLoading = false
        copies.forEach { $0.cancel() }
        client?.close()
        client = nil
    }

    // MARK: Folders

    var canGoUp: Bool { folder.parent != folder }
    func goUp() { Task { await load(folder.parent) } }
    func goHome() { Task { await load(home) } }
    func reload() { Task { await load(folder) } }

    /// A typed path. A short one starts in the current folder, "~" is the home folder.
    func go(to text: String) async {
        guard let client else { return }
        let path = text == "~" ? home : text.hasPrefix("~/") ? home.appending(RemotePath(String(text.dropFirst(2)))) : text.hasPrefix("/") ? RemotePath(text) : folder.appending(RemotePath(text))
        do { await load(try await client.realPath(path)) } catch {
            problem = "\(cleanName(text)): \(userMessage(error))"
            if !hasFolder { await load(home, keepsProblem: true) }
        }
    }

    private func cleanName(_ text: String) -> String { RemotePath(text).text }

    private func load(_ path: RemotePath, keepsProblem: Bool = false) async {
        guard let client else { return }
        visit += 1
        let current = visit
        isLoading = true
        do {
            let list = try await client.list(path)
            guard current == visit else { return }
            if path != folder { selection = [] }
            (folder, files) = (path, list)
            selection.formIntersection(list.map(\.name))
            if !keepsProblem { problem = nil }
        } catch {
            guard current == visit else { return }
            if self.client != nil { problem = "\(path.text): \(userMessage(error))" }
        }
        isLoading = false
    }

    /// Opens a folder, also behind a link.
    func open(_ file: RemoteFile) {
        let path = folder.appending(file.name)
        switch file.kind {
        case .folder: Task { await load(path) }
        case .link:
            Task {
                guard let client else { return }
                do {
                    guard try await client.look(at: path).kind == .folder else { return selection = [file.name] }
                    let real = try await client.realPath(path)
                    await load(real)
                } catch { problem = "\(file.name.text): \(userMessage(error))" }
            }
        case .file, .other: break
        }
    }

    // MARK: Changes

    private func change(_ what: String, _ work: @escaping (SFTPClient) async throws -> Void) {
        guard let client else { return }
        Task {
            do { try await work(client); problem = nil } catch { problem = "\(what): \(userMessage(error))"; await load(folder, keepsProblem: true); return }
            await load(folder)
        }
    }

    /// Whether a new name stays in this folder.
    static func isUsable(_ name: String) -> Bool { RemotePath(name).localName != nil }

    func makeFolder(_ name: String) {
        guard Self.isUsable(name) else { return }
        let path = folder.appending(RemotePath(name))
        change(cleanName(name)) { try await $0.makeFolder(path) }
    }

    func rename(_ file: RemoteFile, to name: String) {
        guard Self.isUsable(name), RemotePath(name) != file.name else { return }
        let from = folder.appending(file.name), to = folder.appending(RemotePath(name))
        change(file.name.text) { client in
            // Some servers would replace it.
            guard (try? await client.look(at: to, followingLinks: false)) == nil else { throw ConnectionProblem(message: "\(name) exists already.") }
            try await client.rename(from, to: to)
        }
    }

    func delete(_ files: [RemoteFile]) {
        let folder = folder
        change("Deleting") { [log] client in
            for file in files { try await client.delete(folder.appending(file.name), file.kind) }
            log { .filesDeleted($0, count: files.count) }
        }
    }

    // MARK: Copying

    func selected(_ names: Set<RemotePath>) -> [RemoteFile] { files.filter { names.contains($0.name) } }

    private func title(_ names: [String]) -> String { names.count == 1 ? names[0] : "\(names.count) items" }

    private func run(_ copy: Copy, _ work: @escaping @Sendable (FileCopy) async throws -> FileCopy.Result) {
        guard let client else { return }
        copies.removeAll { $0.state != .running }
        copies.append(copy)
        // Counted on other threads, shown a few times a second.
        let counter = ByteCounter()
        let show = Task {
            while !Task.isCancelled { copy.bytes = counter.total; try? await Task.sleep(for: .milliseconds(200)) }
        }
        copy.task = Task {
            defer { show.cancel(); copy.bytes = counter.total }
            do {
                let result = try await work(FileCopy(client) { counter.add($0) })
                copy.state = .done(result)
                log { copy.isUpload ? .filesSent($0, count: result.files) : .filesReceived($0, count: result.files) }
            } catch {
                copy.state = .failed(error is CancellationError || Task.isCancelled ? "Stopped" : userMessage(error))
                log { .filesFailed($0) }
            }
            if copy.isUpload { await load(folder, keepsProblem: true) }
        }
    }

    func download(_ files: [RemoteFile], to place: URL) {
        guard !files.isEmpty else { return }
        let folder = folder
        run(Copy(title(files.map(\.name.text)), isUpload: false)) { try await $0.download(files, in: folder, to: place) }
    }

    /// Asks first if something with that name is there.
    func upload(_ urls: [URL]) {
        guard !urls.isEmpty, client != nil else { return }
        let taken = Set(files.map(\.name))
        let names = urls.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }.filter { taken.contains(RemotePath($0)) }
        if names.isEmpty { upload(urls, replacing: false) } else { conflict = (urls, names) }
    }

    func resolveConflict(replacing: Bool?) {
        guard let (urls, _) = conflict else { return }
        conflict = nil
        if let replacing { upload(urls, replacing: replacing) }
    }

    private func upload(_ urls: [URL], replacing: Bool) {
        let folder = folder
        run(Copy(title(urls.map(\.lastPathComponent)), isUpload: true)) { try await $0.upload(urls, to: folder, replacing: replacing) }
    }

    func forget(_ copy: Copy) { copies.removeAll { $0 === copy } }
}

#if DEBUG
extension SFTPSession {
    /// For the website's pictures: another path above the same files.
    func showForPicture(folder path: String) { folder = RemotePath(path) }
}
#endif

struct SFTPSessionView: View {
    let session: SFTPSession
    @ViewState private var order = [KeyPathComparator(\RemoteFile.name.text, comparator: .localizedStandard)]
    @ViewState private var path = ""
    @ViewState private var naming: Naming?
    @ViewState private var newName = ""
    @ViewState private var deleting: [RemoteFile] = []
    @ViewState private var isTarget = false
    private enum Naming: Equatable { case folder, file(RemoteFile) }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let problem = session.problem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution).textSelection(.enabled)
                    Spacer()
                    Button("OK") { session.problem = nil }
                }
                .padding(10)
                Divider()
            }
            table
            ForEach(session.copies) { CopyRow(session: session, copy: $0) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: session.folder, initial: true) { path = session.folder.text }
        .alert(naming == .folder ? "New folder" : "Rename", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $newName)
            Button(naming == .folder ? "Create" : "Rename") {
                switch naming {
                case .folder: session.makeFolder(newName)
                case .file(let file): session.rename(file, to: newName)
                case nil: break
                }
            }
            .disabled(!SFTPSession.isUsable(newName))
            Button("Cancel", role: .cancel) {}
        }
        .alert(deleting.count == 1 ? "Delete “\(deleting[0].name.text)” from the server?" : "Delete \(deleting.count) items from the server?",
               isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Delete", role: .destructive) { [deleting] in session.delete(deleting) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleting.contains { $0.kind == .folder } ? "Folders go with everything in them. This can't be undone." : "This can't be undone.")
        }
        .alert(session.conflict.map { $0.names.count == 1 ? "“\($0.names[0])” is on the server already" : "\($0.names.count) of these are on the server already" } ?? "",
               isPresented: Binding(get: { session.conflict != nil }, set: { if !$0 { session.resolveConflict(replacing: nil) } })) {
            Button("Skip Existing Files") { session.resolveConflict(replacing: false) }.keyboardShortcut(.defaultAction)
            Button("Replace", role: .destructive) { session.resolveConflict(replacing: true) }
            Button("Cancel", role: .cancel) { session.resolveConflict(replacing: nil) }
        } message: { Text("Folders are merged. Replaced files can't be brought back.") }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            IconButton("Enclosing Folder", "chevron.up") { session.goUp() }.disabled(!session.canGoUp)
            IconButton("Home Folder", "house") { session.goHome() }
            IconButton("Reload", "arrow.clockwise") { session.reload() }
            TextField("Folder", text: $path).textFieldStyle(.plain).onSubmit { Task { await session.go(to: path) } }
                .padding(.horizontal, 12).frame(height: 26).background(.primary.opacity(0.07), in: .capsule).padding(.horizontal, 6)
            if session.isLoading { ProgressView().controlSize(.small).padding(.trailing, 6) }
            IconButton("New Folder", "folder.badge.plus") { newName = ""; naming = .folder }
            IconButton("Upload…", "square.and.arrow.up") { chooseUploads() }
            IconButton("Download…", "square.and.arrow.down") { chooseDownload(session.selected(session.selection)) }.disabled(session.selection.isEmpty)
        }
        .font(.app(.callout)).padding(.horizontal, 6).frame(height: 38).disabled(session.phase != .connected)
    }

    private var table: some View {
        @Bindable var session = session
        // Folders first, then as the user sorts.
        let files = session.files.sorted(using: order), rows = files.filter { $0.kind == .folder } + files.filter { $0.kind != .folder }
        return Table(rows, selection: $session.selection, sortOrder: $order) {
            TableColumn("Name", value: \.name.text, comparator: .localizedStandard) { file in
                Label(file.name.text, systemImage: symbol(file)).lineLimit(1).truncationMode(.middle)
            }.width(min: 180, ideal: 320)
            TableColumn("Size", value: \.sortSize) { file in
                Text(file.kind == .file ? file.size.map { Int64(clamping: $0).formatted(.byteCount(style: .file)) } ?? "" : "").monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 60, ideal: 90)
            TableColumn("Modified", value: \.sortDate) { file in
                Text(file.modified?.formatted(date: .abbreviated, time: .shortened) ?? "").foregroundStyle(.secondary)
            }.width(min: 100, ideal: 160)
            TableColumn("Permissions", value: \.permissionText) { Text($0.permissionText).font(.callout.monospaced()).foregroundStyle(.secondary) }.width(min: 80, ideal: 100)
        }
        .contextMenu(forSelectionType: RemotePath.self) { names in menu(session.selected(names)) } primaryAction: { names in
            let chosen = session.selected(names)
            if chosen.count == 1, chosen[0].kind != .file { session.open(chosen[0]) } else { chooseDownload(chosen) }
        }
        .overlay { if rows.isEmpty, !session.isLoading, session.phase == .connected { Text("This folder is empty").foregroundStyle(.secondary) } }
        .overlay { if isTarget { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentTeal, lineWidth: 3).padding(3).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            let local = urls.filter(\.isFileURL)
            session.upload(local)
            return !local.isEmpty
        } isTargeted: { isTarget = $0 }
        .onDeleteCommand { deleting = session.selected(session.selection) }
    }

    @ViewBuilder private func menu(_ files: [RemoteFile]) -> some View {
        if files.isEmpty {
            Button("New Folder…") { newName = ""; naming = .folder }
            Button("Upload…") { chooseUploads() }
        } else {
            if files.count == 1, files[0].kind == .folder || files[0].kind == .link { Button("Open") { session.open(files[0]) } }
            Button("Download…") { chooseDownload(files) }
            if files.count == 1 { Button("Rename…") { newName = files[0].name.text; naming = .file(files[0]) } }
            Divider()
            Button("Delete…", role: .destructive) { deleting = files }
        }
    }

    private func symbol(_ file: RemoteFile) -> String {
        switch file.kind { case .folder: "folder.fill"; case .file: "doc"; case .link: "arrowshape.turn.up.right"; case .other: "questionmark.square.dashed" }
    }

    private func chooseUploads() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Upload"
        panel.message = "Choose what to copy to \(session.folder.text) on \(session.name)"
        if panel.runModal() == .OK { session.upload(panel.urls) }
    }

    private func chooseDownload(_ files: [RemoteFile]) {
        guard !files.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = .downloadsDirectory
        panel.prompt = "Download"
        panel.message = files.count == 1 ? "Choose a folder for \(files[0].name.text)" : "Choose a folder for \(files.count) items"
        if panel.runModal() == .OK, let place = panel.url { session.download(files, to: place) }
    }
}

extension RemoteFile {
    var sortSize: UInt64 { size ?? 0 }
    var sortDate: Date { modified ?? .distantPast }
}

private struct CopyRow: View {
    let session: SFTPSession, copy: SFTPSession.Copy

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Image(systemName: copy.isUpload ? "arrow.up.circle" : "arrow.down.circle").foregroundStyle(Color.accentTeal)
                Text(copy.title).lineLimit(1).truncationMode(.middle)
                Text(status).foregroundStyle(failed ? Color.caution : .secondary).lineLimit(2)
                Spacer()
                if copy.state == .running {
                    ProgressView().controlSize(.small)
                    Button("Stop") { copy.cancel() }
                } else { Button("Dismiss", systemImage: "xmark") { session.forget(copy) }.labelStyle(.iconOnly).buttonStyle(.plain) }
            }
            .font(.app(.callout)).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 7)
        }
    }

    private var failed: Bool { if case .failed = copy.state { true } else { false } }
    private var status: String {
        let size = Int64(copy.bytes).formatted(.byteCount(style: .file))
        return switch copy.state {
        case .running: size
        case .done(let result):
            "\(size), \(result.files) file\(result.files == 1 ? "" : "s") copied" + (result.skipped > 0 ? ", \(result.skipped) skipped" : "")
        case .failed(let why): why
        }
    }
}
