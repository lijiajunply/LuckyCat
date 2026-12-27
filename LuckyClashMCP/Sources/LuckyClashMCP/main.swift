import Darwin
import Foundation

// MARK: - Minimal JSON Value

enum JSONValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let v = try? container.decode(Bool.self) { self = .bool(v) }
        else if let v = try? container.decode(Int.self) { self = .int(v) }
        else if let v = try? container.decode(Double.self) { self = .double(v) }
        else if let v = try? container.decode(String.self) { self = .string(v) }
        else if let v = try? container.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? container.decode([String: JSONValue].self) { self = .object(v) }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid JSON") }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    func prettyString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

// MARK: - IPC Types (mirrors MacAIControlServer)

struct IPCRequest: Encodable {
    let id: String
    let token: String
    let action: String
    let tool: String?
    let arguments: [String: JSONValue]?
    let clientInfo: String?
}

struct IPCToolDescriptor: Decodable {
    let name: String
    let description: String
    let riskLevel: String
    let inputSchema: JSONValue
}

struct IPCResponse: Decodable {
    let id: String
    let ok: Bool
    let data: JSONValue?
    let tools: [IPCToolDescriptor]?
    let error: String?
    let errorCode: String?
    let snapshotId: String?
}

// MARK: - Unix Socket Client

enum BridgeError: LocalizedError {
    case missingToken
    case socketPathTooLong
    case connectFailed(String)
    case transportFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingToken:
            "缺少环境变量 LUCKYCLASH_MCP_TOKEN。请在 LuckyClash 设置 -> AI 调控中复制配置。"
        case .socketPathTooLong:
            "Unix Socket 路径超过系统限制（104 字节）。"
        case .connectFailed(let path):
            "无法连接到 LuckyClashMac（\(path)）。请确认 LuckyClash 已启动且在「AI 调控」中启用了外部调控服务。"
        case .transportFailed(let message):
            "与 LuckyClashMac 通信失败：\(message)"
        }
    }
}

struct UnixSocketClient {
    let socketPath: String
    let token: String

    func send(_ request: IPCRequest) throws -> IPCResponse {
        guard !token.isEmpty else { throw BridgeError.missingToken }
        guard socketPath.utf8.count < 104 else { throw BridgeError.socketPathTooLong }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError.connectFailed(socketPath) }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout.size(ofValue: noSigPipe)))

        var timeout = timeval(tv_sec: 70, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: Array(socketPath.utf8) + [0])
        }

        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw BridgeError.connectFailed(socketPath) }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try writeAll(payload, to: fd)

        let line = try readLine(from: fd)
        return try JSONDecoder().decode(IPCResponse.self, from: line)
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.send(fd, base.advanced(by: offset), buffer.count - offset, 0)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw BridgeError.transportFailed("写入失败") }
                offset += written
            }
        }
    }

    private func readLine(from fd: Int32) throws -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw BridgeError.transportFailed("连接已关闭或超时") }
            data.append(contentsOf: chunk.prefix(count))
            if let newline = data.firstIndex(of: 0x0A) {
                return Data(data.prefix(upTo: newline))
            }
            if data.count > 4_194_304 {
                throw BridgeError.transportFailed("响应超过大小限制")
            }
        }
    }
}

// MARK: - MCP JSON-RPC 2.0 Stdio Server

struct JSONRPCRequest: Decodable {
    let jsonrpc: String?
    let id: JSONValue?
    let method: String
    let params: JSONValue?
}

final class MCPStdioServer {
    private let client: UnixSocketClient
    private var clientInfo: String = "mcp-client"
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return enc
    }()

    init(client: UnixSocketClient) {
        self.client = client
    }

    func run() {
        while let line = Swift.readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let req = try? JSONDecoder().decode(JSONRPCRequest.self, from: data) else {
                writeError(id: .null, code: -32700, message: "Parse error")
                continue
            }
            handle(req)
        }
    }

    private func handle(_ req: JSONRPCRequest) {
        switch req.method {
        case "initialize":
            if let info = req.params?.objectValue?["clientInfo"]?.objectValue?["name"]?.stringValue, !info.isEmpty {
                clientInfo = info
            }
            guard let id = req.id else { return }
            let protocolVersion = req.params?.objectValue?["protocolVersion"]?.stringValue ?? "2024-11-05"
            writeResult(id: id, result: .object([
                "protocolVersion": .string(protocolVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string("luckyclash-mcp"),
                    "version": .string("1.0.0")
                ])
            ]))

        case "notifications/initialized":
            // Notification: no response required.
            return

        case "ping":
            guard let id = req.id else { return }
            writeResult(id: id, result: .object([:]))

        case "tools/list":
            guard let id = req.id else { return }
            do {
                let response = try client.send(IPCRequest(
                    id: UUID().uuidString,
                    token: client.token,
                    action: "list_tools",
                    tool: nil,
                    arguments: nil,
                    clientInfo: clientInfo
                ))
                guard response.ok, let tools = response.tools else {
                    writeError(id: id, code: -32000, message: response.error ?? "无法获取工具列表")
                    return
                }
                let mcpTools: [JSONValue] = tools.map { tool in
                    .object([
                        "name": .string(tool.name),
                        "description": .string("[\(tool.riskLevel)] \(tool.description)"),
                        "inputSchema": tool.inputSchema
                    ])
                }
                writeResult(id: id, result: .object(["tools": .array(mcpTools)]))
            } catch {
                writeError(id: id, code: -32000, message: error.localizedDescription)
            }

        case "tools/call":
            guard let id = req.id else { return }
            guard let params = req.params?.objectValue,
                  let name = params["name"]?.stringValue, !name.isEmpty else {
                writeError(id: id, code: -32602, message: "Missing tool name")
                return
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            do {
                let response = try client.send(IPCRequest(
                    id: UUID().uuidString,
                    token: client.token,
                    action: "call_tool",
                    tool: name,
                    arguments: arguments,
                    clientInfo: clientInfo
                ))
                if response.ok {
                    var payload: [String: JSONValue] = [
                        "ok": .bool(true),
                        "data": response.data ?? .null
                    ]
                    if let snapshotId = response.snapshotId {
                        payload["snapshotId"] = .string(snapshotId)
                    }
                    writeResult(id: id, result: .object([
                        "content": .array([
                            .object([
                                "type": .string("text"),
                                "text": .string(JSONValue.object(payload).prettyString())
                            ])
                        ]),
                        "isError": .bool(false)
                    ]))
                } else {
                    let message = response.error ?? "工具执行失败"
                    writeResult(id: id, result: .object([
                        "content": .array([
                            .object([
                                "type": .string("text"),
                                "text": .string(message)
                            ])
                        ]),
                        "isError": .bool(true)
                    ]))
                }
            } catch {
                writeResult(id: id, result: .object([
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string(error.localizedDescription)
                        ])
                    ]),
                    "isError": .bool(true)
                ]))
            }

        default:
            if let id = req.id {
                writeError(id: id, code: -32601, message: "Method not found: \(req.method)")
            }
        }
    }

    private func writeResult(id: JSONValue, result: JSONValue) {
        writeLine(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ]))
    }

    private func writeError(id: JSONValue, code: Int, message: String) {
        writeLine(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message)
            ])
        ]))
    }

    private func writeLine(_ value: JSONValue) {
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8) else { return }
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
}

// MARK: - Entry Point

let env = ProcessInfo.processInfo.environment
let defaultSocket = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Caches/com.luckyfish.LuckyClashMac/ai.sock").path
let socketPath = env["LUCKYCLASH_MCP_SOCKET"]?.isEmpty == false ? env["LUCKYCLASH_MCP_SOCKET"]! : defaultSocket
let token = env["LUCKYCLASH_MCP_TOKEN"] ?? ""

let client = UnixSocketClient(socketPath: socketPath, token: token)
let server = MCPStdioServer(client: client)
server.run()
