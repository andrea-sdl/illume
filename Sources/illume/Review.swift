import SwiftUI
import AVKit
import Combine
import LumeKit
import UniformTypeIdentifiers

struct PauseMark: Codable {
    let cutStart, cutEnd, outputTime: Double
}

private struct Plan: Decodable {
    let pauses: [PauseMark]
}

struct Note: Codable, Identifiable {
    let id: UUID
    let time: Double
    let end: Double?
    let sourceTime: Double
    let sourceEnd: Double?
    let text: String
    var revision: UUID?
    var reply: String?
    var strokes: [NoteStroke]?
    var drawingTime: Double?
    var graphics: [GraphicReference]?

    var token: UUID { revision ?? id }

    func isActive(at position: Double) -> Bool { position >= time && position < (end ?? time + 0.5) }
}

struct ReviewFile: Codable {
    let movie, original: String
    let units: String
    let notes: [Note]
}

func stamp(_ time: Double) -> String {
    let t = Int((time * 100).rounded())
    return String(format: "%02d:%02d.%02d", t / 6000, (t / 100) % 60, t % 100)
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

/// The playback position, apart from Session because it changes many times a second.
/// Only the views that show the position observe it, so the others are not built again.
@MainActor
final class Playhead: ObservableObject {
    @Published var time = 0.0
    /// The position under the pointer while the user drags the slider.
    @Published var scrub: Double?
}

/// The notes to highlight at the playback position.
@MainActor
final class ActiveNotes: ObservableObject {
    @Published var ids = Set<UUID>()
}

@MainActor
final class Session: ObservableObject {
    let player = AVPlayer()
    @Published var movie: URL?
    let playhead = Playhead()
    let activeNotes = ActiveNotes()
    @Published var notes = [Note]() { didSet { updateActiveNotes() } }
    @Published var pauses = [PauseMark]()
    /// Not published, so that typing does not build the window again. The views only need `canSave`.
    var draft = "" {
        didSet {
            let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if canSave != hasText { canSave = hasText }
        }
    }
    @Published private(set) var canSave = false
    @Published var anchor: Double?
    @Published var point: Double?
    @Published var editing: UUID?
    @Published var message = ""
    @Published var running = false
    @Published var strokes = [NoteStroke]()
    @Published var presentationSize = CGSize(width: 16, height: 9)
    private var sizeObservation: AnyCancellable?
    @Published var workingToken: UUID?
    @Published var agentWaiting = false
    @Published var agentStopped = false
    private var expiry: Task<Void, Never>?
    @Published var duration = 0.0
    var port: CFMessagePort?
    var watcher: Task<Void, Never>?
    var previewURL: URL?
    @Published var revision = 0
    var previewError: String?
    @Published var rendering: String?
    var graphics = [PlacedGraphic]()
    private var resume = false
    private var durationObservation: AnyCancellable?
    private var token: Any?
    private var snapshot: Data?
    private var source: URL?
    private var trimmed = false
    var folder: URL { movie?.deletingLastPathComponent() ?? Bundle.main.bundleURL.deletingLastPathComponent() }
    var files: [URL] {
        ["swift-social.mov", "swift-reel.mov", "tight-social.mov", "tight-reel.mov"].map {
            folder.appendingPathComponent($0)
        }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
    var sidecar: URL? { movie?.appendingPathExtension("notes.json") }
    var now: Double {
        let value = player.currentTime().seconds
        return value.isFinite ? max(0,value) : 0
    }

    init() {
        sizeObservation = player.publisher(for: \.currentItem)
            .map { item -> AnyPublisher<CGSize, Never> in
                guard let item else { return Just(.zero).eraseToAnyPublisher() }
                return item.publisher(for: \.presentationSize).eraseToAnyPublisher()
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] size in
                if size.width > 0 && size.height > 0 { self?.presentationSize = size }
            }
        durationObservation = player.publisher(for: \.currentItem)
            .map { item -> AnyPublisher<CMTime, Never> in
                guard let item else { return Just(.zero).eraseToAnyPublisher() }
                return item.publisher(for: \.duration).eraseToAnyPublisher()
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                self?.duration = value.seconds.isFinite ? max(0, value.seconds) : 0
            }
        token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let time = self.now
                if self.playhead.time != time {
                    self.playhead.time = time
                    self.updateActiveNotes()
                }
                let running = self.player.rate != 0
                if self.running != running { self.running = running }
            }
        }
    }

    private func updateActiveNotes() {
        let ids = Set(notes.lazy.filter { $0.isActive(at: self.playhead.time) }.map(\.id))
        if activeNotes.ids != ids { activeNotes.ids = ids }
    }

    deinit {
        watcher?.cancel()
        if let port { CFMessagePortInvalidate(port) }
        if let token { player.removeTimeObserver(token) }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.pathExtension.lowercased() == "json" {
            guard let allowed = confirmProjects(url) else { return }
            watch(url, seconds: nil, scope: nil, edit: nil, allowProjects: allowed)
        } else {
            open(url)
        }
    }

    /// Returns nil when the user cancels. Projects run code, so opening a recipe is not enough.
    private func confirmProjects(_ url: URL) -> Bool? {
        guard let projects = try? Preview.projects(in: url), !projects.isEmpty else { return false }
        let alert = NSAlert()
        alert.messageText = "Run this recipe’s graphics projects?"
        alert.informativeText = "To show their graphics, Illume runs code from:\n\n" + projects.joined(separator: "\n")
            + "\n\nAllow this only if you trust them. It applies until you open something else."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? true : nil
    }

    private func showRendering(_ project: String) {
        rendering = project
        message = "Rendering \(project)…"
    }

    func watch(_ url: URL, seconds: Double?, scope: MediaScope?, edit: String?, allowProjects: Bool = false) {
        watcher?.cancel()
        rendering = nil
        previewURL = url
        previewError = nil
        revision = 0
        watcher = Task { [weak self] in
            let access = GraphicsAccess(allowed: allowProjects) { [weak self] project in
                guard !Task.isCancelled else { return }
                await self?.showRendering(project)
            }
            var previous: String?
            var checked: String?
            while !Task.isCancelled {
                var attempted: String?
                do {
                    try scope?.validate(url, sidecar: true)
                    let version = try await Preview.version(of: url, scope: scope, edit: edit)
                    // A preview cannot replace the one behind an open note. Build it once to report its errors,
                    // then again when the note closes, not on every check.
                    let noteOpen = self.map { $0.point != nil || $0.anchor != nil } ?? false
                    if version != previous && !(noteOpen && version == checked) {
                        attempted = version
                        let preview = try await Preview(url, scope: scope, edit: edit, graphics: access)
                        guard !Task.isCancelled, let self else { return }
                        checked = version
                        self.rendering = nil
                        if self.point == nil && self.anchor == nil {
                            let initial = self.revision == 0
                            let resume = !initial && self.player.rate != 0
                            let position = initial ? (seconds ?? 0) : self.now
                            if initial && position >= preview.duration { throw Failure("Position exceeds duration") }
                            if initial {
                                try scope?.validate(url.appendingPathExtension("notes.json"), sidecar: true)
                                self.open(url, item: preview.playerItem())
                                guard self.message.isEmpty else { throw Failure(self.message) }
                            } else {
                                self.player.replaceCurrentItem(with: preview.playerItem())
                            }
                            let target = min(position, max(0, preview.duration - 0.05))
                            let time = CMTime(seconds: target, preferredTimescale: 60000)
                            self.player.pause()
                            let landed = await self.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                            guard !Task.isCancelled else { return }
                            if let error = self.player.currentItem?.error { throw error }
                            if landed && resume && self.point == nil { self.player.play() }
                            self.graphics = preview.graphics
                            self.revision += 1
                            self.previewError = nil
                            self.message = ""
                            previous = version
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.rendering = nil
                    self?.previewError = String(describing: error)
                    self?.message = "Preview failed. " + String(describing: error)
                    previous = attempted
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    func open(_ url: URL, item: AVPlayerItem? = nil) {
        guard point == nil else { message = "Save or cancel the current note first."; return }
        player.pause()
        let notesURL = url.appendingPathExtension("notes.json")
        let name = url.lastPathComponent
        let isTrimmed = ["tight-social.mov","tight-reel.mov"].contains(name)
        let original = url.deletingLastPathComponent().appendingPathComponent(
            isTrimmed ? name.replacingOccurrences(of: "tight-", with: "swift-") : name)
        let plan = original.deletingPathExtension().appendingPathExtension("pauses.json")
        do {
            let decoder = JSONDecoder()
            var data: Data?
            var saved = [Note]()
            if FileManager.default.fileExists(atPath: notesURL.path) {
                let bytes = try Data(contentsOf: notesURL)
                let file = try decoder.decode(ReviewFile.self, from: bytes)
                guard file.movie == name else { message = "The note file belongs to another movie."; return }
                data = bytes
                saved = file.notes
            }
            var marks = [PauseMark]()
            if item == nil && FileManager.default.fileExists(atPath: plan.path) {
                marks = try decoder.decode(Plan.self, from: Data(contentsOf: plan)).pauses
            }
            if item == nil {
                watcher?.cancel()
                watcher = nil
                previewURL = nil
                previewError = nil
                rendering = nil
                graphics = []
                revision = 0
            }
            if movie != url {
                agentWaiting = false
                workingToken = nil
                agentStopped = false
                expiry?.cancel()
            }
            movie = url
            snapshot = data
            notes = saved
            pauses = marks
            trimmed = isTrimmed && !marks.isEmpty
            source = trimmed ? original : url
            anchor = nil
            message = ""
            player.replaceCurrentItem(with: item ?? AVPlayerItem(url: url))
        } catch { message = "Could not read notes or markers. \(error.localizedDescription)" }
    }

    func originalTime(_ position: Double) -> Double {
        guard trimmed else { return position }
        return pauses.filter { $0.outputTime <= position }.reduce(position) { $0 + $1.cutEnd - $1.cutStart }
    }

    func markTime(_ pause: PauseMark) -> Double { trimmed ? pause.outputTime : pause.cutStart }

    func seek(_ seconds: Double, play: Bool = false) {
        player.pause()
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 60000),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        if play { player.play() }
    }

    func togglePlayback() {
        guard point == nil else { return }
        if player.rate != 0 { player.pause() }
        else if duration > 0 && now >= duration { seek(0, play: true) }
        else { player.play() }
    }

    func begin(_ note: Note? = nil) {
        guard point == nil, movie != nil else { return }
        resume = player.rate != 0
        player.pause()
        let position = now
        if let note {
            editing = note.id
            anchor = note.end == nil ? nil : note.time
            point = note.end ?? note.time
            draft = note.text
            strokes = note.strokes ?? []
            seek(note.drawingTime ?? note.time)
        } else {
            point = position
            draft = ""
        }
        message = ""
    }

    func finish() {
        point = nil
        strokes = []
        editing = nil
        anchor = nil
        draft = ""
        if resume { player.play() }
    }

    func encoded(_ items: [Note]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(ReviewFile(movie: movie?.lastPathComponent ?? "",
            original: source?.lastPathComponent ?? "", units: "seconds", notes: items))
    }

    func save() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let point, let url = sidecar else { return }
        let start = min(anchor ?? point, point)
        let end = anchor.map { max($0, point) }
        let visible = graphics.visible(from: start, to: end, drawing: strokes.bounds)
        let note = Note(id: editing ?? UUID(), time: start, end: end,
                        sourceTime: originalTime(start), sourceEnd: end.map(originalTime), text: text, revision: UUID(),
                        strokes: strokes.isEmpty ? nil : strokes,
                        drawingTime: strokes.isEmpty ? nil : now,
                        graphics: visible.isEmpty ? nil : visible)
        let updated = (notes.filter { $0.id != note.id } + [note]).sorted { $0.time < $1.time }
        do {
            try persist(updated, at: url)
            if let workingToken, !updated.contains(where: { $0.token == workingToken }) {
                self.workingToken = nil
            }
            message = agentWaiting ? "Saved. Waiting for the agent’s reply." : "Saved locally"
            finish()
        } catch { message = String(describing: error) }
    }

    private func persist(_ updated: [Note], at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            guard try Data(contentsOf: url) == snapshot else {
                throw Failure("Notes changed on disk. Copy your draft and reopen the review.")
            }
        } else if snapshot != nil {
            throw Failure("The notes file was removed. Reopen the review.")
        }
        let bytes = try encoded(updated)
        try bytes.write(to: url, options: .atomic)
        snapshot = bytes
        notes = updated
    }

    var agentStatus: String {
        if agentStopped { return "Agent paused" }
        if workingToken != nil { return "Agent reviewing" }
        if agentWaiting { return "Agent listening" }
        return "Agent idle"
    }

    func pendingNote() throws -> Note? {
        guard !agentStopped else { throw Failure("Feedback paused by reviewer. Stop waiting.") }
        if let note = notes.first(where: { $0.reply == nil && $0.id != editing }) {
            agentWaiting = false
            workingToken = note.token
            expiry?.cancel()
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(90))
                if !Task.isCancelled { self?.workingToken = nil }
            }
            return note
        }
        // A waiting agent asks several times a second, and each published value redraws the window.
        if workingToken != nil { workingToken = nil }
        if !agentWaiting { agentWaiting = true }
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.agentWaiting = false }
        }
        return nil
    }

    func receiveReply(token: UUID, text: String) throws {
        let response = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !agentStopped, let url = sidecar, !response.isEmpty, response.utf8.count <= 4096,
              let index = notes.firstIndex(where: { $0.token == token }),
              notes[index].id != editing, notes[index].reply == nil else {
            throw Failure("Reply unavailable. Check the note revision, reply length and review state.")
        }
        var updated = notes
        updated[index].reply = response
        try persist(updated, at: url)
        if workingToken == token { workingToken = nil }
        message = "Agent replied at " + stamp(updated[index].time)
    }

    func copy() {
        guard let data = try? encoded(notes) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
        message = "Copied. Paste into your agent chat."
    }
}

// Focus the actual AppKit field once it is in the window. AVPlayerView
// otherwise consumes the first space as a playback command.
private struct NoteField: NSViewRepresentable {
    @ObservedObject var session: Session

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        let session: Session
        init(_ session: Session) { self.session = session }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { session.draft = field.stringValue }
        }
        @objc func submit(_ sender: NSTextField) {
            session.draft = sender.stringValue
            session.save()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: session.draft)
        field.placeholderString = "Draw on the video, then type or dictate"
        field.font = .systemFont(ofSize: 15)
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {}
}

private struct Keycap: View {
    let keys: String
    init(_ keys: String) { self.keys = keys }
    var body: some View {
        Text(keys)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5).frame(minWidth: 20, minHeight: 19)
            .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.primary.opacity(0.14)))
            .fixedSize().accessibilityHidden(true)
    }
}

private struct ReviewButton: View {
    let title: String
    let icon: String
    let keys: String
    let key: KeyEquivalent
    var modifiers: EventModifiers = []
    var prominent = false
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 9 : 11) {
                Image(systemName: icon)
                if !compact { Text(title).fontWeight(.medium).frame(minWidth: key == .space ? 43 : nil) }
                Keycap(keys)
            }.fixedSize().padding(.horizontal, compact ? 4 : 7).frame(minHeight: 28)
        }
        .keyboardShortcut(key, modifiers: modifiers)
        .accessibilityLabel(title).help(title + "  " + keys)
        .buttonBorderShape(.capsule)
        .modifier(ReviewStyle(prominent: prominent))
    }
}

private struct ReviewStyle: ViewModifier {
    let prominent: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if prominent { content.buttonStyle(.glass).tint(.mint) }
            else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) }
            else { content.buttonStyle(.bordered) }
        }
    }
}

private struct PlaybackClock: View {
    @ObservedObject var playhead: Playhead

    var body: some View {
        Text(stamp(playhead.scrub ?? playhead.time)).foregroundStyle(.mint)
    }
}

private struct PlaybackSlider: View {
    let session: Session
    @ObservedObject var playhead: Playhead
    let duration: Double
    @State private var resume = false
    @State private var dragging = false

    var body: some View {
        Slider(value: Binding(get: { playhead.scrub ?? playhead.time }, set: { value in
            if dragging { playhead.scrub = value }
            else { session.seek(value) }
        }),
               in: 0...max(duration, 0.01)) { editing in
            dragging = editing
            if editing {
                resume = session.player.rate != 0
                session.player.pause()
            } else if let value = playhead.scrub {
                session.seek(value, play: resume)
                playhead.scrub = nil
            }
        }
        .tint(.mint)
        .accessibilityLabel("Playback position")
    }
}

private struct NoteHighlight: ViewModifier {
    @ObservedObject var activeNotes: ActiveNotes
    let id: UUID

    func body(content: Content) -> some View {
        let active = activeNotes.ids.contains(id)
        content
            .background(active ? Color.mint.opacity(0.1) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(active ? Color.mint.opacity(0.45) : .clear))
    }
}

struct ReviewWindow: View {
    @StateObject private var session = Session()
    @State private var showsFeedback = true
    @State private var muted = false
    @State private var volume = 1.0
    private let accent = Color.mint

    var body: some View {
        HStack(spacing: 14) {
            VStack(spacing: 14) {
                ZStack {
                    Color.black
                    if session.movie != nil {
                        PlayerSurface(player: session.player).allowsHitTesting(false)
                            .accessibilityLabel("Video preview")
                        ReviewCanvas(session: session)
                    } else {
                        ContentUnavailableView("Open a movie or recipe", systemImage: "film.stack",
                            description: Text("Use Open or press ⌘O to start a review."))
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 18))
                timeline
                controls
                if !showsFeedback && !session.message.isEmpty {
                    Text(session.message).font(.callout).textSelection(.enabled)
                }
            }
            .padding(.bottom, 4)
            if showsFeedback { feedback }
        }
        .padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 8)
        .background(LinearGradient(colors: [Color(red: 0.105, green: 0.13, blue: 0.16),
            Color(red: 0.045, green: 0.055, blue: 0.072)], startPoint: .topLeading, endPoint: .bottomTrailing)
            .ignoresSafeArea())
        .preferredColorScheme(.dark)
        .toolbar { header }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .frame(minWidth: showsFeedback ? 1190 : 860, minHeight: 560)
        .onAppear {
            if session.port == nil { session.listen() }
        }
        .navigationTitle(session.movie?.lastPathComponent ?? "Illume Review")
    }

    @ToolbarContentBuilder private var header: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            ReviewButton(title: "Open", icon: "folder", keys: "⌘O", key: "o", modifiers: .command) {
                session.choose()
            }
            .disabled(session.point != nil || session.anchor != nil)
            .contextMenu {
                ForEach(session.files, id: \.self) { url in
                    Button(url.lastPathComponent) { session.open(url) }
                }
            }
        }
        ToolbarItem(placement: .principal) {
            HStack(spacing: 12) {
                Text(session.movie?.lastPathComponent ?? "Illume Review")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                agentBadge
                if session.revision > 0 {
                    Label("Live · \(session.revision)", systemImage: "waveform")
                        .labelStyle(.titleAndIcon).fixedSize()
                        .font(.callout.weight(.semibold)).foregroundStyle(.mint)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.mint.opacity(0.13), in: Capsule())
                        .help("Live preview revision")
                }
            }
        }
        if #available(macOS 26, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
        }
        ToolbarItem(placement: .primaryAction) {
            ReviewButton(title: showsFeedback ? "Hide feedback" : "Show feedback",
                         icon: "sidebar.right", keys: "⌥⌘F", key: "f", modifiers: [.command, .option]) {
                showsFeedback.toggle()
            }
        }
    }

    private var agentBadge: some View {
        let color: Color = session.agentStopped ? .orange :
            (session.workingToken != nil ? .yellow : (session.agentWaiting ? .mint : .secondary))
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(session.agentStatus).font(.callout.weight(.semibold))
        }.foregroundStyle(color).fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.13), in: Capsule())
            .accessibilityElement(children: .combine)
    }

    private var timeline: some View {
        HStack(spacing: 12) {
            PlaybackClock(playhead: session.playhead)
            PlaybackSlider(session: session, playhead: session.playhead, duration: session.duration)
            .overlay(alignment: .topLeading) {
                GeometryReader { geo in
                    let scale = max(0, geo.size.width - 16) / max(session.duration, 0.01)
                    ForEach(session.notes) { note in
                        Capsule().fill(.mint)
                            .frame(width: max(5, ((note.end ?? note.time) - note.time) * scale), height: 4)
                            .offset(x: 6 + min(note.time, session.duration) * scale)
                    }
                }.frame(height: 4).clipped().offset(y: -4).allowsHitTesting(false)
            }
            Text(session.duration > 0 ? stamp(session.duration) : "--:--.--").foregroundStyle(.secondary)
        }.font(.system(.callout, design: .monospaced).weight(.medium))
            .disabled(session.point != nil || session.duration <= 0)
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if session.point != nil {
                NoteField(session: session).frame(maxWidth: .infinity)
                if !session.strokes.isEmpty {
                    ReviewButton(title: "Undo stroke", icon: "arrow.uturn.backward", keys: "⇧⌘U",
                                 key: "u", modifiers: [.shift, .command]) {
                        _ = session.strokes.popLast()
                    }
                }
                ReviewButton(title: "Cancel", icon: "xmark", keys: "Esc", key: .escape) { session.finish() }
                ReviewButton(title: "Save note", icon: "checkmark", keys: "↩", key: .return, prominent: true) {
                    session.save()
                }.disabled(!session.canSave)
            } else {
                ReviewButton(title: session.running ? "Pause" : "Play",
                             icon: session.running ? "pause.fill" : "play.fill", keys: "Space", key: .space) {
                    session.togglePlayback()
                }
                step(-1)
                step(1)
                ReviewButton(title: muted ? "Unmute" : "Mute", icon: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                             keys: "M", key: "m", compact: true) {
                    muted.toggle()
                    session.player.isMuted = muted
                }
                Slider(value: $volume, in: 0...1).frame(minWidth: 44, idealWidth: 72, maxWidth: 90)
                    .tint(.mint).accessibilityLabel("Volume").onChange(of: volume) {
                        session.player.volume = Float(volume)
                        session.player.isMuted = false
                        muted = false
                    }
                Spacer(minLength: 0)
                ReviewButton(title: session.anchor.map { "Clear " + stamp($0) } ?? "Mark start",
                             icon: "flag", keys: "I", key: "i") {
                    session.anchor = session.anchor == nil ? session.now : nil
                }
                ReviewButton(title: session.anchor == nil ? "Add note" : "End & note",
                             icon: "square.and.pencil", keys: "N", key: "n", prominent: true) { session.begin() }
            }
        }.controlSize(.large).disabled(session.movie == nil)
    }

    private func step(_ count: Int) -> some View {
        ReviewButton(title: count < 0 ? "Previous frame" : "Next frame",
                     icon: count < 0 ? "backward.frame.fill" : "forward.frame.fill",
                     keys: count < 0 ? "←" : "→", key: count < 0 ? .leftArrow : .rightArrow, compact: true) {
            session.player.pause()
            session.player.currentItem?.step(byCount: count)
        }
    }

    private var feedbackStatus: String {
        if session.agentStopped { return "Agent replies paused for this review." }
        if session.agentWaiting { return "Agent listening. Save a note to share it." }
        if !session.message.isEmpty { return session.message }
        return "Ask your agent to wait for notes, or copy them into chat."
    }

    private var feedback: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text("Feedback").font(.title2.bold())
                Text("\(session.notes.count)").font(.callout.bold()).foregroundStyle(accent)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(accent.opacity(0.1), in: Capsule())
                Spacer()
                if let url = session.sidecar, !session.notes.isEmpty {
                    ReviewButton(title: "Reveal notes in Finder", icon: "folder", keys: "⇧⌘R",
                                 key: "r", modifiers: [.command, .shift], compact: true) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if session.notes.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "text.bubble").font(.system(size: 30)).foregroundStyle(accent)
                                .frame(width: 64, height: 64).background(accent.opacity(0.1), in: Circle())
                            Text("Leave a note").font(.headline)
                            Text("Press N to pause and type or dictate. Press Return to save.")
                            Text("For a range, press I at the start and N at the end.").foregroundStyle(.secondary)
                        }.multilineTextAlignment(.center).lineSpacing(3).padding(24).frame(maxWidth: .infinity)
                    }
                    ForEach(Array(session.notes.enumerated()), id: \.element.id) { index, note in
                        NoteCard(session: session, note: note, index: index,
                                 received: session.workingToken == note.token, canEdit: session.anchor == nil)
                    }
                    if !session.pauses.isEmpty {
                        Text("Pause review").font(.headline)
                        Text("Play from 2 seconds before each edit.").foregroundStyle(.secondary)
                        ForEach(session.pauses, id: \.cutStart) { item in
                            let at = session.markTime(item)
                            Button { session.seek(at - 2, play: true) } label: {
                                HStack {
                                    Image(systemName: "play.circle")
                                    Text(stamp(at)).monospacedDigit()
                                    Spacer()
                                    Text(String(format: "−%.2f s", item.cutEnd - item.cutStart))
                                    Keycap("↩")
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).focusable().onKeyPress(.return) {
                                session.seek(at - 2, play: true)
                                return .handled
                            }
                        }
                    }
                }.disabled(session.point != nil).padding(2)
            }
            if session.agentWaiting || session.agentStopped || session.workingToken != nil {
                ReviewButton(title: session.agentStopped ? "Allow agent" : "Stop waiting",
                             icon: session.agentStopped ? "play" : "stop", keys: "⇧⌘L", key: "l", modifiers: [.shift, .command]) {
                    session.agentStopped.toggle()
                    session.workingToken = nil
                    session.agentWaiting = false
                    session.message = ""
                }
            }
            Text(feedbackStatus)
                .textSelection(.enabled).lineLimit(4).help(session.message)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ReviewButton(title: "Copy for AI", icon: "doc.on.doc", keys: "⇧⌘C", key: "c", modifiers: [.command, .shift]) {
                session.copy()
            }.controlSize(.large).disabled(session.notes.isEmpty || session.point != nil).frame(maxWidth: .infinity)
        }.padding(18).frame(width: 320)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.primary.opacity(0.08)))
    }
}

/// Does not observe the session, so a change elsewhere in the window does not build every card again.
private struct NoteCard: View {
    let session: Session
    let note: Note
    let index: Int
    let received: Bool
    let canEdit: Bool

    var body: some View {
        let number = String(index + 1)
        let timestamp = stamp(note.time) + (note.end.map { " – " + stamp($0) } ?? "")
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { session.seek(note.drawingTime ?? note.time) } label: {
                    HStack(spacing: 6) {
                        Text(timestamp).monospacedDigit().font(.callout.weight(.semibold)).foregroundStyle(.mint)
                        Keycap(index < 9 ? number : "↩")
                    }
                }.buttonStyle(.plain).help("Jump to note").noteShortcut(index: index, edit: false) {
                    session.seek(note.drawingTime ?? note.time)
                }
                Spacer(minLength: 2)
                Button { session.begin(note) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil")
                        Keycap(index < 9 ? "⌥" + number : "↩")
                    }
                }.buttonStyle(.plain).accessibilityLabel("Edit note at " + timestamp).help("Edit note")
                    .noteShortcut(index: index, edit: true) { session.begin(note) }
                    .disabled(!canEdit)
            }
            Text(note.text).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            if let strokes = note.strokes, !strokes.isEmpty {
                Label("Drawing · " + String(strokes.count) + (strokes.count == 1 ? " stroke" : " strokes"), systemImage: "pencil.tip")
                    .font(.callout).foregroundStyle(.yellow)
            }
            ForEach(note.graphics ?? [], id: \.layer) { graphic in
                Label((graphic.composition ?? graphic.project) + " · " + stamp(graphic.seconds), systemImage: "square.stack.3d.up")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help("\(graphic.project), \(stamp(graphic.seconds)) into the graphic")
            }
            if received {
                Label("Received · awaiting reply", systemImage: "sparkles").foregroundStyle(.yellow)
            } else if note.reply == nil {
                Text("Awaiting agent").font(.callout).foregroundStyle(.secondary)
            }
            if let reply = note.reply {
                Divider()
                Label("Agent", systemImage: "sparkles").font(.callout.bold()).foregroundStyle(.mint)
                Text(reply).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(NoteHighlight(activeNotes: session.activeNotes, id: note.id))
    }
}

private extension View {
    @ViewBuilder func noteShortcut(index: Int, edit: Bool, action: @escaping () -> Void) -> some View {
        if index < 9 {
            keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: edit ? .option : [])
        } else {
            focusable().onKeyPress(.return) {
                action()
                return .handled
            }
        }
    }
}

struct ReviewApp: App {
    var body: some Scene {
        Window("Illume Review", id: "review") {
            ReviewWindow().onAppear { NSApp.activate(ignoringOtherApps: true) }
                .onDisappear { NSApp.terminate(nil) }
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1280, height: 710)
    }
}
