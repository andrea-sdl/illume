import AppKit
import LumeKit

@main struct CLI {
    static let version = "0.5.0"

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
                                                graphics: graphics)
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
            case "wait_notes", "reply", "preview", "review", "status", "play", "pause", "seek", "notes":
                print(try await review(Array(args.dropFirst()), allowProjects: allowProjects))
                return
            case "--help", "-h", nil:
                print("""
                \(command) preview recipe.json [seconds [editJSON]]  (watch saved edits)
                \(command) frame recipe.json seconds [editJSON]  (JPEG to stdout)
                \(command) stream recipe.json seconds count step [editJSON]  (JSON lines with JPEG frames)
                \(command) review [movie.mov] [seconds]
                \(command) status | play | pause | seek seconds | notes movie.mov
                \(command) wait_notes movie-or-recipe [seconds]
                \(command) reply movie-or-recipe token "response"
                \(command) project.json output.mov|output.m4a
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
            guard args.count == 3 else { throw Failure("\(command) project.json output.mov|output.m4a") }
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
