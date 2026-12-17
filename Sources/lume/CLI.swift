import Foundation
import LumeKit

@main struct CLI {
    static func main() async {
        do {
            let args = CommandLine.arguments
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
