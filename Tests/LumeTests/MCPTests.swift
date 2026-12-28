import Darwin
import Dispatch
import Foundation
import XCTest
@testable import illume
@testable import LumeKit

final class MCPTests: XCTestCase {
    private final class ReplyCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items = [MCP.Object]()

        func append(_ reply: MCP.Object?) {
            guard let reply else { return }
            lock.withLock { items.append(reply) }
        }

        var replies: [MCP.Object] {
            lock.withLock { items }
        }
    }

    private func runSession(_ payload: Data, chunkSize: Int = 64 * 1024) async throws -> [MCP.Object] {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        let readFD = fds[0]
        let writeFD = fds[1]
        defer { Darwin.close(readFD) }

        let writer = DispatchQueue(label: "illume.mcp.test.writer")
        writer.async {
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(writeFD, base.advanced(by: written), raw.count - written)
                    if n > 0 {
                        written += n
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
            Darwin.close(writeFD)
        }

        let collector = ReplyCollector()
        try await MCP.serve(input: readFD, chunkSize: chunkSize, scope: MediaScope(paths: []), allowProjects: false) {
            collector.append($0)
        }
        return collector.replies
    }

    private func errorCode(_ reply: MCP.Object) -> Int? {
        (reply["error"] as? MCP.Object)?["code"] as? Int
    }

    private func errorMessage(_ reply: MCP.Object) -> String? {
        (reply["error"] as? MCP.Object)?["message"] as? String
    }

    func testChunkBoundariesAndProtocolEdgeCases() async throws {
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"# + "\n",
            #"{"jsonrpc":"2.0","id":"two","method":"ping"}"# + "\r\n",
            "\n",
            "{malformed\n",
            "123\n",
            "\"fragment\"\n",
            "null\n",
            "[]\n",
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"# + "\n",
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n",
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"guide","arguments":{"topic":"clips"}}}"# + "\n",
            // Trailing data without newline must be ignored on EOF.
            #"{"jsonrpc":"2.0","id":999,"method":"ping"}"#,
        ]
        let payload = Data(lines.joined().utf8)

        for chunkSize in [1, 7, 64, 64 * 1024] {
            let replies = try await runSession(payload, chunkSize: chunkSize)
            XCTAssertEqual(replies.count, 10, "chunkSize=\(chunkSize)")
            XCTAssertEqual(replies[0]["id"] as? Int, 1)
            XCTAssertNotNil(replies[0]["result"] as? MCP.Object)

            XCTAssertEqual(replies[1]["id"] as? String, "two")
            XCTAssertNotNil(replies[1]["result"] as? MCP.Object)

            // Blank line and malformed JSON -> Parse error (-32700)
            XCTAssertEqual(errorCode(replies[2]), -32700)
            XCTAssertEqual(errorMessage(replies[2]), "Parse error")
            XCTAssertTrue(replies[2]["id"] is NSNull)

            XCTAssertEqual(errorCode(replies[3]), -32700)
            XCTAssertEqual(errorMessage(replies[3]), "Parse error")

            // JSON fragments -> Invalid request (-32600)
            for index in 4...7 {
                XCTAssertEqual(errorCode(replies[index]), -32600, "index=\(index) chunkSize=\(chunkSize)")
                XCTAssertEqual(errorMessage(replies[index]), "Invalid request")
            }

            // Boolean ID -> Invalid ID (-32600)
            XCTAssertEqual(errorCode(replies[8]), -32600)
            XCTAssertEqual(errorMessage(replies[8]), "Invalid ID")

            // tools/call guide succeeds (notification produced no reply)
            XCTAssertEqual(replies[9]["id"] as? Int, 3)
            let result = try XCTUnwrap(replies[9]["result"] as? MCP.Object)
            let content = try XCTUnwrap(result["content"] as? [MCP.Object])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            XCTAssertTrue(text.hasPrefix("## Clips\n"))
        }
    }

    func testExactByteLimitAndOverflowRecovery() async throws {
        let byteLimit = 1024 * 1024
        let prefix = #"{"jsonrpc":"2.0","id":"exact","method":"ping","pad":""#
        let suffix = "\"}"
        let exactPad = String(repeating: "a", count: byteLimit - prefix.utf8.count - suffix.utf8.count)
        let exactLine = prefix + exactPad + suffix + "\n"
        XCTAssertEqual(exactLine.utf8.count, byteLimit + 1)

        // Exactly 1 byte over byteLimit -> overflow -> Parse error (-32700)
        let overByOne = prefix + exactPad + "b" + suffix + "\n"
        XCTAssertEqual(overByOne.utf8.count, byteLimit + 2)

        // 2 MiB overflow line -> skipped without parsing, followed by valid ping
        let hugeOverflow = #"{"jsonrpc":"2.0","id":"huge","method":"ping","pad":""# + String(repeating: "x", count: 2 * byteLimit) + "\"}\n"
        let recovery = #"{"jsonrpc":"2.0","id":"after","method":"ping"}"# + "\n"

        var payload = Data()
        payload.append(contentsOf: exactLine.utf8)
        payload.append(contentsOf: overByOne.utf8)
        payload.append(contentsOf: hugeOverflow.utf8)
        payload.append(contentsOf: recovery.utf8)

        let replies = try await runSession(payload, chunkSize: 64 * 1024)
        XCTAssertEqual(replies.count, 4)

        XCTAssertEqual(replies[0]["id"] as? String, "exact")
        XCTAssertNotNil(replies[0]["result"] as? MCP.Object)

        XCTAssertEqual(errorCode(replies[1]), -32700)
        XCTAssertEqual(errorMessage(replies[1]), "Parse error")
        XCTAssertTrue(replies[1]["id"] is NSNull)

        XCTAssertEqual(errorCode(replies[2]), -32700)
        XCTAssertEqual(errorMessage(replies[2]), "Parse error")
        XCTAssertTrue(replies[2]["id"] is NSNull)

        XCTAssertEqual(replies[3]["id"] as? String, "after")
        XCTAssertNotNil(replies[3]["result"] as? MCP.Object)
    }

    func testNewlineAtExactChunkBoundary() async throws {
        let line1 = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let line2 = #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        let payload = Data((line1 + "\n" + line2 + "\n").utf8)
        // Chunk 1 has exact bytes of line1 without '\n'; Chunk 2 starts with '\n'.
        let replies = try await runSession(payload, chunkSize: line1.utf8.count)
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies[0]["id"] as? Int, 1)
        XCTAssertEqual(replies[1]["id"] as? Int, 2)
    }

    func testNearLimitPayloadsAndCallBackpressure() async throws {
        // Near-1 MiB payloads split across 64 KiB chunks.
        let pad = String(repeating: "z", count: 900 * 1024)
        var nearLimit = Data()
        for index in 0..<3 {
            let line = #"{"jsonrpc":"2.0","id":\#(index),"method":"ping","pad":"\#(pad)"}"# + "\n"
            nearLimit.append(contentsOf: line.utf8)
        }
        let pingReplies = try await runSession(nearLimit, chunkSize: 64 * 1024)
        XCTAssertEqual(pingReplies.map { $0["id"] as? Int }, [0, 1, 2])

        // More than callLimit (64) queued tools/call requests in a single chunk preserve order.
        var batch = Data()
        for index in 0..<80 {
            let line = #"{"jsonrpc":"2.0","id":\#(index),"method":"tools/call","params":{"name":"guide","arguments":{"topic":"clips"}}}"# + "\n"
            batch.append(contentsOf: line.utf8)
        }
        let callReplies = try await runSession(batch, chunkSize: 64 * 1024)
        XCTAssertEqual(callReplies.map { $0["id"] as? Int }, Array(0..<80))
    }
}
