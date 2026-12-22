import AVKit
import LumeKit

private let portName = "local.illume.review.v2.\(getuid())" as CFString

private struct Command: Codable {
    let action: String
    var movie: URL?
    var seconds: Double?
    var roots: [String]?
    var edit: String?
    var token: UUID?
    var response: String?
    var allowProjects: Bool?
}

private struct State: Codable {
    var movie: String?
    var seconds: Double?
    var playing: Bool?
    var notes: Int?
    var editing: Bool?
    var preview: String?
    var revision: Int?
    var previewError: String?
    /// The graphics project being rendered.
    var rendering: String?
    var error: String?
    var pending: Note?
    var token: UUID?
    var accepted: Bool?
}

extension Session {
    func listen() {
        var context = CFMessagePortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        port = CFMessagePortCreateLocal(nil, portName, { _, _, data, info in
            guard let data, let info,
                  let command = try? JSONDecoder().decode(Command.self, from: data as Data) else { return nil }
            return MainActor.assumeIsolated {
                let session = Unmanaged<Session>.fromOpaque(info).takeUnretainedValue()
                let result = session.apply(command)
                guard let bytes = try? JSONEncoder().encode(result) else { return nil }
                return Unmanaged.passRetained(bytes as CFData)
            }
        }, &context, nil)
        guard let port else { NSApp.terminate(nil); return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMessagePortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    private func apply(_ command: Command) -> State {
        if let paths = command.roots {
            do {
                let allowed = try MediaScope(paths: paths)
                if let target = command.movie {
                    try allowed.validate(target)
                    if ["wait_notes", "reply"].contains(command.action) {
                        try allowed.validate(target.appendingPathExtension("notes.json"), sidecar: true)
                    }
                } else if command.action == "status", let previewURL, revision == 0 {
                    try allowed.validate(previewURL)
                    return State(preview: previewURL.path, revision: 0, previewError: previewError, rendering: rendering)
                } else {
                    if let movie { try allowed.validate(movie) }
                    if let previewURL { try allowed.validate(previewURL) }
                }
            } catch { return State(error: "Movie outside configured media roots") }
        }
        if command.action == "wait_notes" || command.action == "reply" {
            guard let url = command.movie, movie?.standardizedFileURL == url,
                  previewURL == nil || previewURL == movie else {
                return State(error: "Open the requested movie or recipe in Review first")
            }
            do {
                if command.action == "wait_notes" {
                    let note = try pendingNote()
                    return State(pending: note, token: note?.token)
                }
                guard let token = command.token, let response = command.response else {
                    return State(error: "Expected token and response")
                }
                try receiveReply(token: token, text: response)
                return State(accepted: true)
            } catch { return State(error: String(describing: error)) }
        }
        if command.action != "status" && point != nil { return State(error: "Finish the open note first") }
        if ["review", "preview"].contains(command.action), command.movie != nil, anchor != nil {
            return State(error: "Finish or clear the marked range first")
        }
        if !["review", "preview", "status"].contains(command.action) && movie == nil {
            return State(error: "Open a movie first")
        }
        switch command.action {
        case "review", "preview":
            if command.action == "preview", let url = command.movie {
                do {
                    let scope = try command.roots.map { try MediaScope(paths: $0) }
                    watch(url, seconds: command.seconds, scope: scope, edit: command.edit,
                          allowProjects: command.allowProjects == true)
                } catch { return State(error: String(describing: error)) }
            } else if let url = command.movie {
                guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else {
                    return State(error: "Unreadable movie")
                }
                open(url)
                if !message.isEmpty { return State(error: message) }
            }
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        case "play": player.play()
        case "pause": player.pause()
        case "status", "seek": break
        default: return State(error: "Unknown control")
        }
        if command.action != "preview", let seconds = command.seconds {
            guard seconds >= 0, seconds < 1e12, let item = player.currentItem,
                  !item.duration.seconds.isFinite || seconds <= item.duration.seconds else {
                return State(error: "Invalid movie position")
            }
            seek(seconds)
        }
        return State(movie: movie?.path, seconds: command.seconds ?? now, playing: player.rate != 0,
                     notes: notes.count, editing: point != nil, preview: previewURL?.path,
                     revision: previewURL == nil ? nil : revision, previewError: previewError, rendering: rendering)
    }
}

func review(_ args: [String], scope: MediaScope? = nil, allowProjects: Bool = false) async throws -> String {
    var command = Command(action: args[0], roots: scope?.roots.map(\.path))
    var timeout = 0.0
    switch args[0] {
    case "wait_notes", "reply":
        if args[0] == "reply" {
            guard args.count == 4, let token = UUID(uuidString: args[2]), args[3].utf8.count <= 4096
            else { throw Failure("Expected movie, token and reply up to 4096 bytes") }
            command.token = token
            command.response = args[3]
        } else {
            guard (2...3).contains(args.count), let seconds = Double(args.count == 3 ? args[2] : "15"),
                  (0...30).contains(seconds) else { throw Failure("Expected movie and timeout from 0 to 30 seconds") }
            timeout = seconds
        }
        let url = URL(fileURLWithPath: args[1]).standardizedFileURL
        try scope?.validate(url)
        command.movie = url
    case "preview":
        guard (2...4).contains(args.count) else { throw Failure("Expected recipe and optional seconds") }
        let url = URL(fileURLWithPath: args[1]).standardizedFileURL
        try scope?.validate(url)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw Failure("Unreadable recipe") }
        command.movie = url
        command.allowProjects = allowProjects
        if args.count >= 3 { command.seconds = try position(args[2]) }
        if args.count == 4 { command.edit = args[3] }
    case "notes", "review":
        guard args.count <= 3 else { throw Failure("Expected movie and optional seconds") }
        if args.count > 1 {
            let url = URL(fileURLWithPath: args[1]).standardizedFileURL
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw Failure("Unreadable movie") }
            try scope?.validate(url.appendingPathExtension("notes.json"), sidecar: true)
            let original = url.lastPathComponent.replacingOccurrences(of: "tight-", with: "swift-")
            for name in [original,url.lastPathComponent] {
                let plan = url.deletingLastPathComponent().appendingPathComponent(name)
                    .deletingPathExtension().appendingPathExtension("pauses.json")
                try scope?.validate(plan, sidecar: true)
            }
            if args[0] == "notes" {
                guard args.count == 2 else { throw Failure("Expected one movie") }
                let path = url.appendingPathExtension("notes.json")
                guard FileManager.default.fileExists(atPath: path.path) else { return #"{"notes":[]}"# }
                let file = try JSONDecoder().decode(ReviewFile.self, from: Data(contentsOf: path))
                guard file.movie == url.lastPathComponent else { throw Failure("Notes belong to another movie") }
                return String(decoding: try JSONEncoder().encode(file), as: UTF8.self)
            }
            let asset = AVURLAsset(url: url)
            guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw Failure("No video") }
            command.movie = url
            if args.count == 3 {
                let start = try position(args[2])
                command.seconds = start
                let duration = try await asset.load(.duration)
                guard start <= duration.seconds else { throw Failure("Position exceeds duration") }
            }
        } else if args[0] == "notes" { throw Failure("Expected a movie") }
    case "seek":
        guard args.count == 2 else { throw Failure("Expected seconds") }
        command.seconds = try position(args[1])
    default:
        guard args.count == 1 else { throw Failure("Unexpected arguments") }
    }

    var remote = CFMessagePortCreateRemote(nil, portName)
    if remote == nil && ["review", "preview"].contains(command.action) {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--review-window"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            remote = CFMessagePortCreateRemote(nil, portName)
            if remote != nil { break }
        }
    }
    guard let remote else { throw Failure("No review window. Run illume review first.") }
    let request = try JSONEncoder().encode(command)
    let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
    var bytes = Data()
    repeat {
        try Task.checkCancellation()
        var reply: Unmanaged<CFData>?
        let code = CFMessagePortSendRequest(remote, 0, request as CFData, 2, 5, CFRunLoopMode.defaultMode.rawValue, &reply)
        guard code == kCFMessagePortSuccess, let result = reply?.takeRetainedValue() else {
            throw Failure("Review window did not respond")
        }
        bytes = result as Data
        let state = try JSONDecoder().decode(State.self, from: bytes)
        if let error = state.error { throw Failure(error) }
        if command.action != "wait_notes" { break }
        if state.pending != nil { break }
        if ContinuousClock.now >= deadline { return #"{"timeout":true}"# }
        try await Task.sleep(for: .milliseconds(400))
    } while true
    if command.action == "preview" {
        let start = ContinuousClock.now
        var rendered = false
        while true {
            try await Task.sleep(for: .milliseconds(50))
            let response = try await review(["status"], scope: scope)
            let current = try JSONDecoder().decode(State.self, from: Data(response.utf8))
            guard current.preview == command.movie?.path else { throw Failure("Preview was replaced") }
            if let error = current.previewError { throw Failure(error) }
            if (current.revision ?? 0) > 0 { return response }
            // Graphics can take minutes. The window keeps rendering after this returns.
            let elapsed = start.duration(to: .now)
            if current.rendering != nil { rendered = true }
            if rendered {
                if elapsed > .seconds(120) { return response }
            } else if elapsed > .seconds(5) {
                throw Failure("Preview not ready. Check status for the current revision.")
            }
        }
    }
    return String(decoding: bytes as Data, as: UTF8.self)
}

private func position(_ value: String) throws -> Double {
    guard let seconds = Double(value), seconds >= 0, seconds < 1e12 else { throw Failure("Invalid seconds") }
    return seconds
}
