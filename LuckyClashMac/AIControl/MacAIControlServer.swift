#if os(macOS)
import Darwin
import Foundation

nonisolated struct MacAIControlIPCRequest: Codable, Sendable {
    let id: String
    let token: String?
    let action: String
    let tool: String?
    let arguments: [String: AIJSONValue]?
    let clientInfo: String?
}

nonisolated struct MacAIControlIPCResponse: Codable, Sendable {
    let id: String
    let ok: Bool
    let data: AIJSONValue?
    let tools: [AIToolDescriptor]?
    let error: String?
    let errorCode: String?
    let snapshotId: String?
}

/// User-scoped Unix Domain Socket server owned by the unprivileged LuckyClashMac app.
/// Never exposes the privileged System Extension directly; all requests flow through AIControlService.
nonisolated final class MacAIControlServer: @unchecked Sendable {
    private static let maxClients = 16
    private static let maxLineBytes = 1_048_576

    private let socketPath: String
    private let tokenProvider: @Sendable () -> String
    private let listToolsHandler: @Sendable () async -> [AIToolDescriptor]
    private let executeHandler: @Sendable (AIControlRequest) async -> AIControlResponse

    private let lock = NSLock()
    private var listenerFD: Int32 = -1
    private var activeClients: Set<Int32> = []
    private var running = false
    private let acceptQueue = DispatchQueue(label: "LuckyClash.aiControl.accept")
    private let clientQueue = DispatchQueue(label: "LuckyClash.aiControl.clients", attributes: .concurrent)

    var isRunning: Bool {
        lock.withLock { running }
    }

    var listeningPath: String { socketPath }

    init(
        socketPath: String = MacAIControlAuth.defaultSocketPath,
        tokenProvider: @escaping @Sendable () -> String = { MacAIControlAuth.loadOrCreateToken() },
        listToolsHandler: @escaping @Sendable () async -> [AIToolDescriptor],
        executeHandler: @escaping @Sendable (AIControlRequest) async -> AIControlResponse
    ) {
        self.socketPath = socketPath
        self.tokenProvider = tokenProvider
        self.listToolsHandler = listToolsHandler
        self.executeHandler = executeHandler
    }

    func start() throws {
        try lock.withLock {
            guard !running else { return }
            let directory = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
            try PlatformEnvironment.privateDirectory(directory)
            unlink(socketPath)
            let fd = try MacControlTransport.socket(socketPath, bind: true)
            guard listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw AIControlError.executionFailed("无法监听 AI 控制套接字。")
            }
            chmod(socketPath, 0o600)
            listenerFD = fd
            running = true
            acceptQueue.async { [weak self] in
                self?.acceptLoop(listener: fd)
            }
        }
    }

    func stop() {
        let (listener, clients) = lock.withLock { () -> (Int32, [Int32]) in
            running = false
            let fd = listenerFD
            listenerFD = -1
            let current = Array(activeClients)
            activeClients.removeAll()
            return (fd, current)
        }
        if listener >= 0 {
            shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
        }
        for client in clients {
            shutdown(client, SHUT_RDWR)
            Darwin.close(client)
        }
        unlink(socketPath)
    }

    deinit { stop() }

    private func acceptLoop(listener: Int32) {
        while lock.withLock({ running }) {
            let clientFD = accept(listener, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }

            // Enforce same-user access on the socket.
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == getuid() else {
                Darwin.close(clientFD)
                continue
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout.size(ofValue: noSigPipe)))

            let accepted = lock.withLock { () -> Bool in
                guard running, activeClients.count < Self.maxClients else { return false }
                activeClients.insert(clientFD)
                return true
            }
            guard accepted else {
                Darwin.close(clientFD)
                continue
            }

            clientQueue.async { [weak self] in
                self?.serveClient(clientFD)
            }
        }
    }

    private func serveClient(_ fd: Int32) {
        defer {
            _ = lock.withLock { activeClients.remove(fd) }
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while lock.withLock({ running }) {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk.prefix(count))

            if buffer.count > Self.maxLineBytes {
                send(
                    MacAIControlIPCResponse(
                        id: "0", ok: false, data: nil, tools: nil,
                        error: "请求体超过大小限制。", errorCode: "invalid_arguments", snapshotId: nil
                    ),
                    to: fd
                )
                break
            }

            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let line = buffer.prefix(upTo: newlineIndex)
                buffer.removeSubrange(...newlineIndex)
                if line.isEmpty { continue }

                let semaphore = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var response: MacAIControlIPCResponse?
                Task {
                    response = await self.handleLine(Data(line))
                    semaphore.signal()
                }
                semaphore.wait()

                if let response, !send(response, to: fd) {
                    return
                }
            }
        }
    }

    private func handleLine(_ data: Data) async -> MacAIControlIPCResponse {
        let request: MacAIControlIPCRequest
        do {
            request = try JSONDecoder().decode(MacAIControlIPCRequest.self, from: data)
        } catch {
            return MacAIControlIPCResponse(
                id: "0", ok: false, data: nil, tools: nil,
                error: "无效的 JSON 请求格式。", errorCode: "invalid_arguments", snapshotId: nil
            )
        }

        let expectedToken = tokenProvider()
        guard let provided = request.token, MacAIControlAuth.constantTimeEqual(provided, expectedToken) else {
            return MacAIControlIPCResponse(
                id: request.id, ok: false, data: nil, tools: nil,
                error: "鉴权失败：Token 无效。", errorCode: "unauthorized", snapshotId: nil
            )
        }

        switch request.action {
        case "ping":
            return MacAIControlIPCResponse(
                id: request.id, ok: true,
                data: .object(["pong": .bool(true), "app": .string("LuckyClashMac")]),
                tools: nil, error: nil, errorCode: nil, snapshotId: nil
            )
        case "list_tools":
            let tools = await listToolsHandler()
            return MacAIControlIPCResponse(
                id: request.id, ok: true, data: nil, tools: tools,
                error: nil, errorCode: nil, snapshotId: nil
            )
        case "call_tool":
            guard let tool = request.tool, !tool.isEmpty else {
                return MacAIControlIPCResponse(
                    id: request.id, ok: false, data: nil, tools: nil,
                    error: "缺少必填字段：tool", errorCode: "invalid_arguments", snapshotId: nil
                )
            }
            let result = await executeHandler(AIControlRequest(
                tool: tool,
                arguments: request.arguments ?? [:],
                source: .mcp,
                clientInfo: request.clientInfo
            ))
            return MacAIControlIPCResponse(
                id: request.id,
                ok: result.ok,
                data: result.data,
                tools: nil,
                error: result.error,
                errorCode: result.errorCode,
                snapshotId: result.snapshotId
            )
        default:
            return MacAIControlIPCResponse(
                id: request.id, ok: false, data: nil, tools: nil,
                error: "不支持的 action：\(request.action)", errorCode: "invalid_arguments", snapshotId: nil
            )
        }
    }

    @discardableResult
    private func send(_ response: MacAIControlIPCResponse, to fd: Int32) -> Bool {
        guard var encoded = try? JSONEncoder().encode(response) else { return false }
        encoded.append(0x0A)
        return MacControlTransport.writeAll(encoded, to: fd)
    }
}
#endif
