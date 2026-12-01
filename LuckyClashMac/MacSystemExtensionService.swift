import Foundation
import Observation
import SystemExtensions

@MainActor @Observable
final class MacSystemExtensionService: NSObject, OSSystemExtensionRequestDelegate {
    enum State: Equatable {
        case idle, activating, deactivating, awaitingApproval, ready, restartRequired, failed(String)
        var message: String {
            switch self {
            case .idle: "首次连接将请求安装网络系统扩展。"
            case .activating: "正在激活网络系统扩展…"
            case .deactivating: "正在停用网络系统扩展…"
            case .awaitingApproval: "请在系统设置 → 通用 → 登录项与扩展 → 网络扩展中允许 LuckyClash。"
            case .ready: "网络系统扩展已就绪。"
            case .restartRequired: "系统扩展更新需要重新启动 Mac。"
            case .failed(let message): message
            }
        }
    }
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    private(set) var state: State = .idle
    @ObservationIgnored private var pending: CheckedContinuation<Void, Error>?
    @ObservationIgnored private var request: OSSystemExtensionRequest?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var activating = true

    static func validInstallation(_ url: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == "/Applications"
    }

    func activate() async throws { try await submit(activation: true) }

    /// Call only after the owner's tunnel has stopped. Normal app exit keeps the extension installed.
    func deactivate() async throws { try await submit(activation: false) }

    private func submit(activation: Bool) async throws {
        guard pending == nil else { throw Failure(message: "系统扩展授权正在进行，请完成或稍后重试。") }
        guard Self.validInstallation(Bundle.main.bundleURL) else {
            state = .failed("请将 LuckyClashMac.app 移至 /Applications 后重新打开。")
            throw Failure(message: state.message)
        }
        activating = activation
        state = activation ? .activating : .deactivating
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            let request = activation
                ? OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: PlatformEnvironment.providerIdentifier, queue: .main)
                : OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: PlatformEnvironment.providerIdentifier, queue: .main)
            self.request = request
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled else { return }
                self?.finish(.failure(Failure(message: "扩展授权尚未完成。请允许网络扩展后重试连接。")))
            }
        }
    }

    func cancelWaiting() {
        finish(.failure(Failure(message: "已取消等待扩展授权，可稍后重试。")))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let pending else { return }
        self.pending = nil
        timeout?.cancel()
        timeout = nil
        request = nil
        if case .failure(let error) = result { state = .failed(error.localizedDescription) }
        pending.resume(with: result)
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            guard self.request === request else { return }
            self.state = .awaitingApproval
        }
    }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            guard self.request === request else { return }
            if result == .completed {
                self.state = self.activating ? .ready : .idle
                self.finish(.success(()))
            } else {
                self.finish(.failure(Failure(message: "系统扩展更新需要重新启动 Mac。")))
                self.state = .restartRequired
            }
        }
    }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in
            guard self.request === request else { return }
            self.finish(.failure(Failure(message: "网络扩展激活失败：\(error.localizedDescription)")))
        }
    }
    nonisolated func request(_ request: OSSystemExtensionRequest,
                            actionForReplacingExtension existing: OSSystemExtensionProperties,
                            withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }
}
