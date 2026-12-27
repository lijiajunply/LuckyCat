import Darwin
import Foundation
import Testing
@testable import LuckyClashMac

@Suite(.serialized)
struct MacAIControlServerTests {
    @Test func unixSocketAuthAndToolDispatchRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "lc-ai-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appending(path: "ai.sock").path
        let token = "test-secret-token-0123456789abcdef"

        let server = MacAIControlServer(
            socketPath: socketPath,
            tokenProvider: { token },
            listToolsHandler: { AIControlTools.catalog },
            executeHandler: { request in
                .success(.object(["echoTool": .string(request.tool)]))
            }
        )
        try server.start()
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        // 1. Reject bad token
        let badResp = try sendIPC(
            MacAIControlIPCRequest(id: "1", token: "wrong", action: "ping", tool: nil, arguments: nil, clientInfo: "test"),
            to: socketPath
        )
        #expect(!badResp.ok)
        #expect(badResp.errorCode == "unauthorized")

        // 2. Accept ping
        let pingResp = try sendIPC(
            MacAIControlIPCRequest(id: "2", token: token, action: "ping", tool: nil, arguments: nil, clientInfo: "test"),
            to: socketPath
        )
        #expect(pingResp.ok)
        #expect(pingResp.data?.objectValue?["pong"]?.boolValue == true)

        // 3. List tools
        let listResp = try sendIPC(
            MacAIControlIPCRequest(id: "3", token: token, action: "list_tools", tool: nil, arguments: nil, clientInfo: "test"),
            to: socketPath
        )
        #expect(listResp.ok)
        #expect((listResp.tools?.count ?? 0) >= 20)

        // 4. Call tool
        let callResp = try sendIPC(
            MacAIControlIPCRequest(id: "4", token: token, action: "call_tool", tool: "get_vpn_status", arguments: [:], clientInfo: "test"),
            to: socketPath
        )
        #expect(callResp.ok)
        #expect(callResp.data?.objectValue?["echoTool"]?.stringValue == "get_vpn_status")
    }

    private func sendIPC(_ request: MacAIControlIPCRequest, to socketPath: String) throws -> MacAIControlIPCResponse {
        let fd = try MacControlTransport.socket(socketPath, bind: false)
        defer { Darwin.close(fd) }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        #expect(MacControlTransport.writeAll(payload, to: fd))

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: chunk.prefix(count))
            if let newline = data.firstIndex(of: 0x0A) {
                return try JSONDecoder().decode(MacAIControlIPCResponse.self, from: Data(data.prefix(upTo: newline)))
            }
        }
        throw AIControlError.executionFailed("No response from server")
    }
}
