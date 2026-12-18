import AppKit
import LumeKit

@main struct CLI {
    static let version = "0.1.0"

    @MainActor static func main() async {
        let args = CommandLine.arguments
        let command = URL(fileURLWithPath: args[0]).lastPathComponent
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
                        throw Failure("Usage: \(command) mcp [--root directory]...")
                    }
                    roots.append(directory)
                }
                try await MCP.serve(scope: MediaScope(paths: roots))
                return
            case "review", "status", "play", "pause", "seek", "notes":
                print(try await review(Array(args.dropFirst())))
                return
            case "--help", "-h", nil:
                print("""
                \(command) review [movie.mov] [seconds]
                \(command) status | play | pause | seek seconds | notes movie.mov
                \(command) project.json output.mov|output.m4a
                \(command) voices movie.mov centered.wav
                \(command) pauses movie.mov recipe.json [thresholdDB minimumSeconds retainedSeconds]
                \(command) mcp [--root directory]
                \(command) --version
                """)
                return
            case "voices":
                guard args.count == 4 else { throw Failure("\(command) voices input centered.wav") }
                try await centerVoices(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]))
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
            let length = try await export(URL(fileURLWithPath:args[1]),to:URL(fileURLWithPath:args[2]))
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            print(length/elapsed)
        } catch {
            FileHandle.standardError.write(Data("\(command): \(error)\n".utf8))
            exit(1)
        }
    }
}
