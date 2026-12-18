import SwiftUI
import AVKit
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
        view.controlsStyle = .inline
        view.showsFrameSteppingButtons = true
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

@MainActor
final class Session: ObservableObject {
    let player = AVPlayer()
    @Published var movie: URL?
    @Published var notes = [Note]()
    @Published var pauses = [PauseMark]()
    @Published var time = 0.0
    @Published var draft = ""
    @Published var anchor: Double?
    @Published var point: Double?
    @Published var editing: UUID?
    @Published var message = ""
    @Published var running = false
    var port: CFMessagePort?
    private var resume = false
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
        token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.time = self.now
                self.running = self.player.rate != 0
            }
        }
        listen()
    }

    deinit {
        if let port { CFMessagePortInvalidate(port) }
        if let token { player.removeTimeObserver(token) }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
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
            if FileManager.default.fileExists(atPath: plan.path) {
                marks = try decoder.decode(Plan.self, from: Data(contentsOf: plan)).pauses
            }
            movie = url
            snapshot = data
            notes = saved
            pauses = marks
            trimmed = isTrimmed && !marks.isEmpty
            source = trimmed ? original : url
            anchor = nil
            message = ""
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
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
            seek(note.time)
        } else {
            point = position
            draft = ""
        }
        message = ""
    }

    func finish() {
        point = nil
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
        let note = Note(id: editing ?? UUID(), time: start, end: end,
                        sourceTime: originalTime(start), sourceEnd: end.map(originalTime), text: text)
        let updated = (notes.filter { $0.id != note.id } + [note]).sorted { $0.time < $1.time }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                guard try Data(contentsOf: url) == snapshot else {
                    message = "Notes changed on disk. Copy your draft and reopen the movie."; return
                }
            }
            let bytes = try encoded(updated)
            try bytes.write(to: url, options: .atomic)
            snapshot = bytes
            notes = updated
            message = "Saved beside the movie"
            finish()
        } catch { message = error.localizedDescription }
    }

    func copy() {
        guard let data = try? encoded(notes) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
        message = "Copied notes with timestamps"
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
        field.placeholderString = "Type or dictate feedback"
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

struct ReviewWindow: View {
    @StateObject private var session = Session()


    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "film").foregroundStyle(.orange)
                Text("Illume Review").font(.headline)
                Divider().frame(height: 18)
                Menu(session.movie?.lastPathComponent ?? "Choose a movie") {
                    ForEach(session.files, id: \.self) { url in
                        Button(url.lastPathComponent) { session.open(url) }
                    }
                    Divider()
                    Button("Open other movie…") { session.choose() }.keyboardShortcut("o")
                }.fixedSize().disabled(session.point != nil)
                Spacer()
                Text(stamp(session.time)).font(.system(.title3, design: .monospaced))
                Button("Copy for AI", systemImage: "doc.on.doc") { session.copy() }
                    .disabled(session.notes.isEmpty)
            }.padding(16)
            Divider()
            HStack(spacing: 0) {
                PlayerSurface(player: session.player).background(.black).allowsHitTesting(session.point == nil)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Notes").font(.title2.bold())
                        Spacer()
                        if let url = session.sidecar, !session.notes.isEmpty {
                            Button("Show file") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if session.notes.isEmpty {
                                Text("Press N to pause and type or dictate a note. Return saves it.").foregroundStyle(.secondary)
                                Text("For a range, press I at the start and N at the end.").foregroundStyle(.secondary)
                            }
                            ForEach(session.notes) { note in
                                HStack(alignment: .top) {
                                    Button {
                                        session.seek(note.time)
                                    } label: {
                                        VStack(alignment: .leading) {
                                            Text(stamp(note.time) + (note.end.map { " – " + stamp($0) } ?? ""))
                                                .monospacedDigit().foregroundStyle(.orange)
                                            Text(note.text).multilineTextAlignment(.leading)
                                        }
                                    }.buttonStyle(.plain)
                                    Spacer()
                                    Button { session.begin(note) } label: { Image(systemName: "pencil") }
                                        .accessibilityLabel("Edit note")
                                }
                            }
                            if !session.pauses.isEmpty {
                                Divider()
                                Text("Pause review").font(.headline)
                                Text("Play from 2 seconds before each edit.").foregroundStyle(.secondary)
                                ForEach(session.pauses, id: \.cutStart) { item in
                                    let at = session.markTime(item)
                                    Button { session.seek(at - 2, play: true) } label: {
                                        HStack {
                                            Image(systemName: "play.circle")
                                            Text(stamp(at)).monospacedDigit()
                                            Spacer()
                                            Text(String(format: "−%.2f s", item.cutEnd - item.cutStart)).foregroundStyle(.secondary)
                                        }.padding(.vertical, 3).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !session.message.isEmpty { Text(session.message).font(.caption).foregroundStyle(.orange) }
                }.padding(18).frame(width: 290)
            }
            Divider()
            HStack {
                if let point = session.point {
                    Text(stamp(point)).monospacedDigit()
                    NoteField(session: session).frame(maxWidth: .infinity)
                    Button("Cancel") { session.finish() }.keyboardShortcut(.cancelAction)
                    Button("Save note") { session.save() }.keyboardShortcut(.defaultAction)
                } else {
                    Button(session.running ? "Pause" : "Play", systemImage: session.running ? "pause.fill" : "play.fill") {
                        if session.player.rate == 0 { session.player.play() } else { session.player.pause() }
                    }.keyboardShortcut(.space, modifiers: [])
                    Button(session.anchor.map { "Clear " + stamp($0) } ?? "Mark start   I") {
                        session.anchor = session.anchor == nil ? session.now : nil
                    }.keyboardShortcut("i", modifiers: [])
                    Spacer()
                    Button("Add note   N", systemImage: "plus") { session.begin() }
                        .keyboardShortcut("n", modifiers: []).buttonStyle(.borderedProminent)
                }
            }.controlSize(.large).padding(14).disabled(session.movie == nil)
        }.frame(minWidth: 850, minHeight: 520).preferredColorScheme(.dark)

    }
}

struct ReviewApp: App {
    var body: some Scene {
        Window("Illume Review", id: "review") {
            ReviewWindow().onAppear { NSApp.activate(ignoringOtherApps: true) }
                .onDisappear { NSApp.terminate(nil) }
        }
            .defaultSize(width: 1160, height: 720)
    }
}
