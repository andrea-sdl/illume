import AVKit
import LumeKit

private let portName = "local.illume.review.\(getuid())" as CFString

private struct Command: Codable {
    let action: String
    var movie: URL?
    var seconds: Double?
    var roots: [String]?
}

private struct State: Codable {
    var movie: String?
    var seconds: Double?
    var playing: Bool?
    var notes: Int?
    var editing: Bool?
    var error: String?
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
        if let paths = command.roots, let active = command.movie ?? movie {
            do {
                let allowed = try MediaScope(paths: paths)
                try allowed.validate(active)
            } catch { return State(error: "Movie outside configured media roots") }
        }
        if command.action != "status" && point != nil { return State(error: "Finish the open note first") }
        if command.action == "review", command.movie != nil, anchor != nil {
            return State(error: "Finish or clear the marked range first")
        }
        if command.action != "review" && command.action != "status" && movie == nil {
            return State(error: "Open a movie first")
        }
        switch command.action {
        case "review":
            if let url = command.movie {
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
        if let seconds = command.seconds {
            guard seconds >= 0, seconds < 1e12, let item = player.currentItem,
                  !item.duration.seconds.isFinite || seconds <= item.duration.seconds else {
                return State(error: "Invalid movie position")
            }
            seek(seconds)
        }
        return State(movie: movie?.path, seconds: command.seconds ?? now, playing: player.rate != 0,
                     notes: notes.count, editing: point != nil)
    }
}

func review(_ args: [String], scope: MediaScope? = nil) async throws -> String {
    var command = Command(action: args[0], roots: scope?.roots.map(\.path))
    switch args[0] {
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
    if remote == nil && command.action == "review" {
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
    var reply: Unmanaged<CFData>?
    let data = try JSONEncoder().encode(command)
    let code = CFMessagePortSendRequest(remote, 0, data as CFData, 2, 5, CFRunLoopMode.defaultMode.rawValue, &reply)
    guard code == kCFMessagePortSuccess, let bytes = reply?.takeRetainedValue() else {
        throw Failure("Review window did not respond")
    }
    let state = try JSONDecoder().decode(State.self, from: bytes as Data)
    if let error = state.error { throw Failure(error) }
    return String(decoding: bytes as Data, as: UTF8.self)
}

private func position(_ value: String) throws -> Double {
    guard let seconds = Double(value), seconds >= 0, seconds < 1e12 else { throw Failure("Invalid seconds") }
    return seconds
}
