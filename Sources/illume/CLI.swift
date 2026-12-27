import AppKit
import AVFoundation
import LumeKit

@main struct CLI {
    static let version = "0.7.0"

    @MainActor static func main() async {
        // A reply is free text, so leave its words alone.
        let flag = CommandLine.arguments.dropFirst().first == "reply" ? nil : "--allow-projects"
        let args = CommandLine.arguments.filter { $0 != flag }
        let allowProjects = args.count < CommandLine.arguments.count
        let command = URL(fileURLWithPath: args[0]).lastPathComponent
        let graphics = GraphicsAccess(allowed: allowProjects) { name in
            FileHandle.standardError.write(Data("\(command): Rendering \(name).\n".utf8))
        }
        do {
            switch args.dropFirst().first {
            case "--version":
                print("\(command) \(version)")
                return
            case "--review-window":
                NSApplication.shared.setActivationPolicy(.regular)
                ReviewApp.main()
                return
            case "mcp":
                var roots = [String]()
                var options = args.dropFirst(2).makeIterator()
                while let option = options.next() {
                    guard option == "--root", let directory = options.next() else {
                        throw Failure("Usage: \(command) mcp [--allow-projects] [--root directory]...")
                    }
                    roots.append(directory)
                }
                try await MCP.serve(scope: MediaScope(paths: roots), allowProjects: allowProjects)
                return
            case "frame", "stream":
                let stream = args[1] == "stream"
                let length = stream ? 6 : 4
                guard (length...length+1).contains(args.count), let start = Double(args[3]),
                      let count = Int(stream ? args[4] : "1"), let step = Double(stream ? args[5] : "1")
                else { throw Failure("Use frame recipe.json seconds or stream recipe.json seconds count step") }
                let preview = try await Preview(URL(fileURLWithPath: args[2]), edit: args.count > length ? args.last : nil,
                                                graphics: graphics, showing: (start, start + Double(count - 1) * step), silent: true)
                try await preview.frames(start: start, count: count, step: step) { time, data in
                    if stream {
                        let row: [String: Any] = ["seconds": time, "jpeg": data.base64EncodedString()]
                        var bytes = try JSONSerialization.data(withJSONObject: row, options: .withoutEscapingSlashes)
                        bytes.append(10)
                        try FileHandle.standardOutput.write(contentsOf: bytes)
                    } else {
                        try FileHandle.standardOutput.write(contentsOf: data)
                    }
                }
                return
            case "probe":
                guard args.count == 3 else { throw Failure("Use probe movie") }
                let asset = AVURLAsset(url: URL(fileURLWithPath: args[2]))
                guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                    throw Failure("No video track")
                }
                let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
                let bounds = CGRect(origin: .zero, size: size).applying(transform)
                let seconds = try await asset.load(.duration).seconds
                guard seconds.isFinite else { throw Failure("Unknown movie duration") }
                let audio = try await asset.loadTracks(withMediaType: .audio)
                let metadata: [String: Any] = [
                    "seconds": seconds, "audio": !audio.isEmpty,
                    "width": bounds.width, "height": bounds.height
                ]
                let data = try JSONSerialization.data(withJSONObject: metadata, options: .sortedKeys)
                print(String(decoding: data, as: UTF8.self))
                return
            case "guide":
                print(try Guide.page(args.dropFirst(2).joined(separator: " ")))
                return
            case "sheet", "check", "loudness":
                guard args.count == 3 else { throw Failure("Use \(args[1]) with one file") }
                let file = URL(fileURLWithPath: args[2])
                if args[1] == "sheet" {
                    try FileHandle.standardOutput.write(contentsOf: await Preview(file, graphics: graphics, silent: true).sheet())
                } else if args[1] == "loudness" {
                    print(try await measureLoudness(file, graphics: graphics).json)
                } else {
                    let report = try await check(file, graphics: graphics)
                    print(report.json)
                    if !report.ok { exit(1) }
                }
                return
            case "wait_notes", "reply", "preview", "review", "status", "play", "pause", "seek", "notes":
                print(try await review(Array(args.dropFirst()), allowProjects: allowProjects))
                return
            case "--help", "-h", nil:
                print("""
                \(command) guide [topic]  (how to write recipes, start here)
                \(command) preview recipe.json [seconds [editJSON]]  (watch saved edits)
                \(command) frame recipe.json seconds [editJSON]  (JPEG to stdout)
                \(command) stream recipe.json seconds count step [editJSON]  (JSON lines with JPEG frames)
                \(command) probe movie  (seconds, display dimensions and audio track presence as JSON)
                \(command) sheet recipe.json  (JPEG to stdout with every cut, clip, layer and zoom)
                \(command) check recipe.json  (find mistakes and unreadable text, as JSON)
                \(command) loudness movie-or-recipe  (LUFS and true peak, as JSON)
                \(command) review [movie.mov] [seconds]
                \(command) status | play | pause | seek seconds | notes movie.mov
                \(command) wait_notes movie-or-recipe [seconds]
                \(command) reply movie-or-recipe token "response"
                \(command) project.json output.mov|output.mp4|output.m4a
                \(command) voices movie.mov centered.wav
                \(command) isolate movie.mov clean.wav [strength]  (keep the voice, 0 to 100)
                \(command) convert movie.mov smaller.mp4 720|1080 [quality]  (HEVC, quality 0 to 1)
                \(command) pauses movie.mov recipe.json [thresholdDB minimumSeconds retainedSeconds]
                \(command) mcp [--root directory]
                Add --allow-projects to run HyperFrames or Remotion projects named by a recipe.
                \(command) --version
                """)
                return
            case "voices":
                guard args.count == 4 else { throw Failure("\(command) voices input centered.wav") }
                try await centerVoices(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]))
                return
            case "isolate":
                let strength = args.count == 5 ? Double(args[4]) : 100
                guard (4...5).contains(args.count), let strength else {
                    throw Failure("\(command) isolate input clean.wav [strength]")
                }
                try await isolateVoice(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]), strength: strength)
                return
            case "convert":
                let quality = args.count == 6 ? Double(args[5]) : 0.6
                guard (5...6).contains(args.count), let shortSide = Int(args[4]), let quality else {
                    throw Failure("\(command) convert movie.mov smaller.mp4 720|1080 [quality]")
                }
                let start = ProcessInfo.processInfo.systemUptime
                let length = try await convert(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]),
                                               shortSide: shortSide, quality: quality)
                print(length / (ProcessInfo.processInfo.systemUptime - start))
                return
            case "pauses":
                let values = args.dropFirst(4).compactMap(Double.init)
                guard args.count == 4 || (args.count == 7 && values.count == 3) else {
                    throw Failure("\(command) pauses movie.mov recipe.json [thresholdDB minimumSeconds retainedSeconds]")
                }
                let settings = values.isEmpty ? [-50.0, 1.0, 0.66] : values
                let count = try await planPauses(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]),
                                                threshold: settings[0], minimum: settings[1], retain: settings[2])
                print("\(count) proposed trims. Source unchanged.")
                return
            default: break
            }
            guard args.count == 3 else { throw Failure("\(command) project.json output.mov|output.mp4|output.m4a") }
            let start = ProcessInfo.processInfo.systemUptime
            let length = try await export(URL(fileURLWithPath:args[1]),to:URL(fileURLWithPath:args[2]), graphics: graphics)
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            print(length/elapsed)
        } catch {
            FileHandle.standardError.write(Data("\(command): \(error)\n".utf8))
            exit(1)
        }
    }
}
