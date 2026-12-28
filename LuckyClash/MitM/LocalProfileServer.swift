import Foundation
import Network

/// Ephemeral `127.0.0.1` HTTP server used on iOS (and optionally macOS) to serve
/// the generated `.mobileconfig` configuration profile and `.cer` public CA file
/// to Safari. Automatically shuts down after `lifetimeSeconds` (default 60 s).
nonisolated final class LocalProfileServer: @unchecked Sendable {
    enum Failure: LocalizedError {
        case failedToStart(String)
        case invalidPayload

        var errorDescription: String? {
            switch self {
            case .failedToStart(let reason): "无法启动本地描述文件服务：\(reason)"
            case .invalidPayload: "描述文件数据为空。"
            }
        }
    }

    private let queue = DispatchQueue(label: "com.luckyfish.LuckyClash.MitM.LocalProfileServer")
    private let lock = NSLock()
    private var listener: NWListener?
    private var autoStopWorkItem: DispatchWorkItem?
    private var mobileConfigData = Data()
    private var cerData = Data()
    private var activePort: UInt16?
    private var token: String = ""

    var isRunning: Bool {
        lock.withLock { listener != nil && activePort != nil }
    }

    var mobileConfigURL: URL? {
        lock.withLock {
            guard let port = activePort else { return nil }
            return URL(string: "http://127.0.0.1:\(port)/ca.mobileconfig?t=\(token)")
        }
    }

    var cerURL: URL? {
        lock.withLock {
            guard let port = activePort else { return nil }
            return URL(string: "http://127.0.0.1:\(port)/ca.cer?t=\(token)")
        }
    }

    /// Starts the loopback-only HTTP server and returns the `.mobileconfig` URL.
    func start(
        mobileConfig: Data,
        cerData: Data? = nil,
        lifetimeSeconds: TimeInterval = 60
    ) async throws -> URL {
        guard !mobileConfig.isEmpty else {
            throw Failure.invalidPayload
        }

        stop()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: .any
        )

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            throw Failure.failedToStart(error.localizedDescription)
        }

        let newToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        lock.withLock {
            self.mobileConfigData = mobileConfig
            self.cerData = cerData ?? Data()
            self.token = String(newToken)
            self.listener = newListener
        }

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let resumeLock = NSLock()
            func finish(_ result: Result<URL, Error>) {
                resumeLock.lock()
                defer { resumeLock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = newListener.port?.rawValue else {
                        finish(.failure(Failure.failedToStart("未分配端口")))
                        self.stop()
                        return
                    }
                    self.lock.withLock { self.activePort = port }
                    self.scheduleAutoStop(after: lifetimeSeconds)
                    if let url = self.mobileConfigURL {
                        finish(.success(url))
                    } else {
                        finish(.failure(Failure.failedToStart("无法构造本地 URL")))
                        self.stop()
                    }
                case .failed(let error):
                    finish(.failure(Failure.failedToStart(error.localizedDescription)))
                    self.stop()
                case .cancelled:
                    finish(.failure(Failure.failedToStart("服务已取消")))
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }

            newListener.start(queue: queue)
        }
    }

    func stop() {
        lock.lock()
        let currentListener = listener
        let currentTimer = autoStopWorkItem
        listener = nil
        autoStopWorkItem = nil
        activePort = nil
        mobileConfigData = Data()
        cerData = Data()
        token = ""
        lock.unlock()

        currentTimer?.cancel()
        currentListener?.cancel()
    }

    private func scheduleAutoStop(after seconds: TimeInterval) {
        let clamped = max(1, seconds)
        let work = DispatchWorkItem { [weak self] in
            self?.stop()
        }
        lock.withLock {
            autoStopWorkItem?.cancel()
            autoStopWorkItem = work
        }
        queue.asyncAfter(deadline: .now() + clamped, execute: work)
    }

    private func handle(_ connection: NWConnection) {
        // Double-check remote endpoint is loopback.
        if case .hostPort(let host, _) = connection.endpoint {
            switch host {
            case .ipv4(let addr) where addr == .loopback:
                break
            case .ipv6(let addr) where addr == .loopback:
                break
            case .name(let name, _) where name == "127.0.0.1" || name == "localhost" || name == "::1":
                break
            default:
                connection.cancel()
                return
            }
        }

        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, !data.isEmpty else {
                connection.cancel()
                return
            }
            let response = self.buildHTTPResponse(for: data)
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func buildHTTPResponse(for requestData: Data) -> Data {
        guard let requestText = String(data: requestData, encoding: .utf8),
              let requestLine = requestText.components(separatedBy: "\r\n").first else {
            return httpResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8))
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            return httpResponse(status: "405 Method Not Allowed", contentType: "text/plain; charset=utf-8", body: Data("Method Not Allowed".utf8))
        }

        let rawTarget = String(parts[1])
        let components = URLComponents(string: "http://127.0.0.1" + rawTarget)
        let path = components?.path ?? rawTarget
        let queryToken = components?.queryItems?.first(where: { $0.name == "t" })?.value

        let (expectedToken, profileData, certData) = lock.withLock {
            (self.token, self.mobileConfigData, self.cerData)
        }

        guard !expectedToken.isEmpty, queryToken == expectedToken else {
            return httpResponse(status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("Forbidden".utf8))
        }

        switch path {
        case "/ca.mobileconfig":
            return httpResponse(
                status: "200 OK",
                contentType: "application/x-apple-aspen-config",
                extraHeaders: ["Content-Disposition": "attachment; filename=\"LuckyClash-CA.mobileconfig\""],
                body: profileData
            )
        case "/ca.cer" where !certData.isEmpty:
            return httpResponse(
                status: "200 OK",
                contentType: "application/x-x509-ca-cert",
                extraHeaders: ["Content-Disposition": "attachment; filename=\"LuckyClash-CA.cer\""],
                body: certData
            )
        default:
            return httpResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
        }
    }

    private func httpResponse(
        status: String,
        contentType: String,
        extraHeaders: [String: String] = [:],
        body: Data
    ) -> Data {
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store, no-cache, must-revalidate",
            "Connection: close",
        ]
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        var result = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        result.append(body)
        return result
    }
}
