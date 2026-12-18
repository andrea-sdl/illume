import AppKit
import LumeKit

@main struct CLI {
    @MainActor static func main() async {
        do {
            let args = CommandLine.arguments
            switch args.dropFirst().first {
            case "--review-window":
                NSApplication.shared.setActivationPolicy(.regular)
                ReviewApp.main()
                return
            case "mcp":
                guard args.count == 2 else { throw Failure("Usage: lume mcp") }
                await MCP.serve()
                return
            case "review", "status", "play", "pause", "seek", "notes":
                print(try await review(Array(args.dropFirst())))
                return
            case "--help", "-h", nil:
                print("""
                lume review [movie.mov] [seconds]
                lume status | play | pause | seek seconds | notes movie.mov
                lume project.json output.mov|output.m4a
                lume pauses movie.mov recipe.json [thresholdDB minimumSeconds retainedSeconds]
                lume mcp
                """)
                return
            case "pauses":
                let values = args.dropFirst(4).compactMap(Double.init)
                guard args.count == 4 || (args.count == 7 && values.count == 3) else {
                    throw Failure("lume pauses movie.mov recipe.json [thresholdDB minimumSeconds retainedSeconds]")
                }
                let settings = values.isEmpty ? [-50.0, 1.0, 0.66] : values
                let count = try await planPauses(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]),
                                                threshold: settings[0], minimum: settings[1], retain: settings[2])
                print("\(count) proposed trims. Source unchanged.")
                return
            default: break
            }
            guard args.count == 3 else { throw Failure("lume project.json output.mov|output.m4a") }
            let start = ProcessInfo.processInfo.systemUptime
            let length = try await export(URL(fileURLWithPath:args[1]),to:URL(fileURLWithPath:args[2]))
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            print(length/elapsed)
        } catch {
            FileHandle.standardError.write(Data("lume: \(error)\n".utf8))
            exit(1)
        }
    }
}
