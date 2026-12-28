import CryptoKit
import Foundation

/// Rendering a graphics project runs its code, so the user has to allow it.
/// `rendering` receives the project's name when its tool starts.
public struct GraphicsAccess: Sendable {
    let allowed: Bool
    let rendering: @Sendable (String) async -> Void

    public init(allowed: Bool, rendering: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.allowed = allowed
        self.rendering = rendering
    }
    public static let denied = GraphicsAccess(allowed: false)

    func check(_ recipe: Recipe) throws {
        let names = recipe.projects
        try require(allowed || names.isEmpty,
                    "This recipe runs code from \(names.joined(separator: ", ")). Allow it with --allow-projects")
    }
}

/// A HyperFrames or Remotion project. Its own tool draws it, Illume places the result.
struct GraphicsProject {
    enum Tool: String { case hyperframes, remotion }
    let name: String
    let folder: URL
    let composition: String?
    let tool: Tool
    let fps: Int?

    init(name: String, root: URL, composition: String?, fps: Int?) throws {
        self.name = name
        // Tools and file listings must agree on the path, for example under /tmp.
        folder = root.appendingPathComponent(name).resolvingSymlinksInPath()
        self.composition = composition
        self.fps = fps
        var directory: ObjCBool = false
        try require(FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory) && directory.boolValue,
                    "Missing graphics project: \(name)")
        if Self.usesRemotion(folder) {
            tool = .remotion
            try require(composition != nil, "Name the Remotion composition for \(name)")
        } else {
            tool = .hyperframes
            let page = folder.appendingPathComponent(composition ?? "index.html")
            try require(FileManager.default.isReadableFile(atPath: page.path),
                        "\(name) is not a HyperFrames or Remotion project")
        }
    }

    private struct Package: Decodable {
        let dependencies, devDependencies: [String: String]?
    }

    private static func usesRemotion(_ folder: URL) -> Bool {
        let configs = ["ts", "js", "mjs"].map { folder.appendingPathComponent("remotion.config." + $0).path }
        if configs.contains(where: FileManager.default.fileExists(atPath:)) { return true }
        guard let package: Package = try? load(folder.appendingPathComponent("package.json")) else { return false }
        return package.dependencies?["remotion"] != nil || package.devDependencies?["remotion"] != nil
    }

    /// Changes whenever a project file does. Skips dependencies, hidden files and
    /// rendered output, which tools write inside the project.
    func fingerprint() throws -> String {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let targetKeys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let skipped: Set<String> = ["node_modules", "renders", "out", "dist"]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                         options: [.skipsHiddenFiles, .producesRelativePathURLs])
        else { throw Failure("Cannot read graphics project: \(name)") }
        var rows = [String]()
        for case let file as URL in files {
            if skipped.contains(file.lastPathComponent) {
                files.skipDescendants()
                continue
            }
            guard let raw = try? file.resourceValues(forKeys: keySet) else { continue }
            let info: URLResourceValues
            if raw.isSymbolicLink == true {
                // Follow links, so replacing a linked logo counts as a change.
                guard let target = try? file.resolvingSymlinksInPath().resourceValues(forKeys: targetKeys) else { continue }
                info = target
            } else {
                info = raw
            }
            guard info.isDirectory != true else { continue }
            try require(rows.count < 20000, "Too many files in graphics project: \(name)")
            rows.append("\(file.relativePath)\t\(info.fileSize ?? 0)\t\(info.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        rows.sort()
        return digest(rows)
    }

    /// Returns the rendered movie, running the tool only when the project changed.
    /// `fingerprints` holds the projects already read, so layers that share one read its files once.
    func movie(access: GraphicsAccess, cache: URL? = nil, fingerprints: inout [URL: String]) async throws -> URL {
        let manager = FileManager.default
        let cache = try cache ?? manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Illume/graphics")
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        let command = try findTool()
        let program = command.resolvingSymlinksInPath()
        let updated = try program.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        func place(_ fingerprint: String) -> URL {
            let key = digest(arguments(to: cache) + [folder.path, program.path,
                                                     String(updated?.timeIntervalSince1970 ?? 0), fingerprint])
            return cache.appendingPathComponent(key + ".mov")
        }
        if let known = fingerprints[folder] {
            let movie = place(known)
            if reuse(movie) { return movie }
        }
        // Read the files right before rendering, so the movie is never stored under an older version.
        let current = try fingerprint()
        fingerprints[folder] = current
        let movie = place(current)
        if reuse(movie) { return movie }
        // Files can change during a render, and tools can write into projects. Read them all again after it.
        fingerprints.removeAll()
        await access.rendering(name)
        let temporary = cache.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? manager.removeItem(at: temporary) }
        do {
            try await run(command, arguments(to: temporary), in: folder)
        } catch let failure as Failure {
            throw Failure("\(name): \(failure)")
        }
        try require(manager.fileExists(atPath: temporary.path), "\(name): \(tool.rawValue) wrote no movie")
        _ = try manager.replaceItemAt(movie, withItemAt: temporary)
        removeOldMovies(in: cache)
        return movie
    }

    func arguments(to output: URL) -> [String] {
        switch tool {
        case .hyperframes:
            var arguments = ["render", folder.path, "--output", output.path, "--format", "mov", "--sdr"]
            if let composition { arguments += ["--composition", composition] }
            if let fps { arguments += ["--fps", String(fps)] }
            return arguments
        case .remotion:
            return ["render", composition ?? "", output.path, "--codec=prores", "--prores-profile=4444",
                    "--pixel-format=yuva444p10le", "--image-format=png", "--color-space=bt709"]
        }
    }

    /// An explicit command wins, then the version the project installed, then PATH.
    /// Illume never downloads a tool.
    func findTool(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        let manager = FileManager.default
        let variable = "ILLUME_" + tool.rawValue.uppercased()
        if let path = environment[variable], !path.isEmpty {
            try require(path.hasPrefix("/") && manager.isExecutableFile(atPath: path), "\(variable) needs the full path of a command")
            return URL(fileURLWithPath: path)
        }
        var places = [URL]()
        var parent = folder
        while parent.path != "/" {
            places.append(parent.appendingPathComponent("node_modules/.bin"))
            parent.deleteLastPathComponent()
        }
        places += searchPath(environment).split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        for place in places {
            let command = place.appendingPathComponent(tool.rawValue)
            if manager.isExecutableFile(atPath: command.path) { return command }
        }
        let package = tool == .remotion ? "@remotion/cli" : "hyperframes"
        throw Failure("\(name) needs \(tool.rawValue). Run npm install \(package) in the project, or set \(variable)")
    }
}

/// Opening a movie marks it as used, so cleanup leaves it alone.
func reuse(_ movie: URL) -> Bool {
    let manager = FileManager.default
    guard manager.fileExists(atPath: movie.path) else { return false }
    try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: movie.path)
    return true
}

func removeOldMovies(in cache: URL, types: Set<String> = ["mov", "caf"]) {
    let manager = FileManager.default
    let files = (try? manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    for file in files where types.contains(file.pathExtension) {
        let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let date, date.timeIntervalSinceNow < -30 * 24 * 3600 { try? manager.removeItem(at: file) }
    }
}

func digest(_ values: [String]) -> String {
    SHA256.hash(data: Data(values.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
}

/// Apps start with a short PATH that misses Homebrew, and these tools need Node.
private func searchPath(_ environment: [String: String]) -> String {
    (environment["PATH"].map { [$0] } ?? []).joined() + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
}

private func run(_ command: URL, _ arguments: [String], in folder: URL) async throws {
    let manager = FileManager.default
    let log = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
    try require(manager.createFile(atPath: log.path, contents: nil), "Cannot write a render log")
    defer { try? manager.removeItem(at: log) }
    let output = try FileHandle(forWritingTo: log)
    defer { try? output.close() }
    let process = Process()
    process.executableURL = command
    process.arguments = arguments
    process.currentDirectoryURL = folder
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = searchPath(environment)
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = output
    try Task.checkCancellation()
    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in done.resume() }
            do {
                try process.run()
                RunningTools.shared.add(process)
            } catch {
                process.terminationHandler = nil
                done.resume(throwing: error)
            }
        }
    } onCancel: {
        RunningTools.shared.stop(process)
    }
    RunningTools.shared.remove(process)
    try Task.checkCancellation()
    guard process.terminationStatus == 0 else {
        let text = String(decoding: (try? Data(contentsOf: log)) ?? Data(), as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
        // Leave out stack traces and machine-readable logs, which hide the reason.
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("at ") && $0.count < 600 }
        throw Failure("\(command.lastPathComponent) failed\n" + lines.suffix(12).joined(separator: "\n"))
    }
}

/// Tools start browsers and encoders. Stop the whole group when Illume cancels or quits.
private final class RunningTools: @unchecked Sendable {
    static let shared = RunningTools()
    private let lock = NSLock()
    private var running = [ObjectIdentifier: Process]()
    private var cancelled = Set<ObjectIdentifier>()
    private var signals = [DispatchSourceSignal]()

    func add(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        watchForExit()
        let id = ObjectIdentifier(process)
        running[id] = process
        // Cancellation can arrive before the process starts.
        if cancelled.contains(id) { end(process) }
    }

    func stop(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        cancelled.insert(ObjectIdentifier(process))
        if running[ObjectIdentifier(process)] != nil { end(process) }
    }

    func remove(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        running[ObjectIdentifier(process)] = nil
        cancelled.remove(ObjectIdentifier(process))
    }

    private func end(_ process: Process) {
        guard process.isRunning else { return }
        let id = process.processIdentifier
        if getpgid(id) == id { kill(-id, SIGTERM) } else { process.terminate() }
    }

    private func watchForExit() {
        guard signals.isEmpty else { return }
        atexit { RunningTools.shared.stopAll() }
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { exit(128 + number) }
            source.resume()
            signals.append(source)
        }
    }

    private func stopAll() {
        lock.lock()
        defer { lock.unlock() }
        running.values.forEach(end)
    }
}

extension Recipe {
    /// Enabled graphics projects, each named once.
    var projects: [String] {
        var names = [String]()
        for layer in layers ?? [] where layer.enabled != false {
            if let name = layer.project, !names.contains(name) { names.append(name) }
        }
        return names
    }

    func graphicsProject(_ layer: Layer, root: URL) throws -> GraphicsProject? {
        guard layer.enabled != false, let name = layer.project else { return nil }
        return try GraphicsProject(name: name, root: root, composition: layer.composition, fps: fps)
    }

    /// Turns off graphics that cannot be on screen between two times, so a broken or slow
    /// project only affects its own frames.
    mutating func skipGraphics(before first: Double, after last: Double) {
        // A frame can start up to one frame earlier than the time asked for.
        let frame = 1 / Double(fps ?? 1)
        for (index, layer) in (layers ?? []).enumerated() where layer.project != nil {
            // Without an end, only rendering the project tells how long it lasts.
            let ended = layer.end.map { $0 <= first - frame } ?? false
            if ended || (layer.start ?? 0) > last + 0.001 { layers?[index].enabled = false }
        }
    }

    /// Points every graphics layer at its rendered movie.
    /// When `audioOnly` is true, skips muted graphics layers (`layer.audio == nil`).
    mutating func renderGraphics(root: URL, duration: Double, access: GraphicsAccess, cache: URL? = nil,
                                 audioOnly: Bool = false) async throws {
        var fingerprints = [URL: String]()
        for (index, layer) in (layers ?? []).enumerated() {
            if audioOnly && layer.audio == nil { continue }
            guard let project = try graphicsProject(layer, root: root) else { continue }
            let movie = try await project.movie(access: access, cache: cache, fingerprints: &fingerprints)
            layers?[index].rendered = movie
            if layer.end == nil {
                let length = (try await videoLength(movie) - (layer.sourceStart ?? 0)) / (layer.speed ?? 1) + (layer.hold ?? 0)
                layers?[index].end = min(duration, (layer.start ?? 0) + length)
            }
        }
    }
}
