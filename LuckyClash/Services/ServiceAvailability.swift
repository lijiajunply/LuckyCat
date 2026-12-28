import Foundation
import Observation

nonisolated enum ServiceTarget: String, CaseIterable, Sendable, Identifiable {
    case claude = "Claude"
    case claudeAPI = "Claude API"
    case chatGPT = "ChatGPT"
    case openAIAPI = "OpenAI API"
    case gemini = "Gemini"
    case cursor = "Cursor"
    case google = "Google"
    case youtube = "YouTube"
    case netflix = "Netflix"

    nonisolated enum Category: String, Sendable {
        case ai
        case general
    }

    var id: String { rawValue }

    var category: Category {
        switch self {
        case .claude, .claudeAPI, .chatGPT, .openAIAPI, .gemini, .cursor:
            .ai
        case .google, .youtube, .netflix:
            .general
        }
    }

    var displayName: String {
        switch self {
        case .claude: "Claude Web"
        case .claudeAPI: "Claude API"
        case .chatGPT: "ChatGPT Web"
        case .openAIAPI: "OpenAI API"
        case .gemini: "Gemini"
        case .cursor: "Cursor"
        case .google: "Google"
        case .youtube: "YouTube"
        case .netflix: "Netflix"
        }
    }

    static var aiTargets: [ServiceTarget] {
        allCases.filter { $0.category == .ai }
    }

    static var generalTargets: [ServiceTarget] {
        allCases.filter { $0.category == .general }
    }

    var url: URL {
        let address: String
        switch self {
        case .claude: address = "https://claude.ai/cdn-cgi/trace"
        case .claudeAPI: address = "https://api.anthropic.com/v1/messages"
        case .chatGPT: address = "https://api.openai.com/compliance/cookie_requirements"
        case .openAIAPI: address = "https://api.openai.com/v1/models"
        case .gemini: address = "https://gemini.google.com/app"
        case .cursor: address = "https://www.cursor.com/cdn-cgi/trace"
        case .google: address = "https://www.google.com/generate_204"
        case .youtube: address = "https://www.youtube.com/premium?hl=en"
        case .netflix: address = "https://www.netflix.com/title/81280792"
        }
        return URL(string: address)!
    }

    /// Regions explicitly restricted by major US AI providers (Anthropic / OpenAI).
    static let aiRestrictedRegions: Set<String> = [
        "AF", "BY", "CN", "CU", "HK", "IR", "KP", "MO", "RU", "SY", "VE"
    ]
}

nonisolated struct ServiceAvailabilityResult: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case reachable
        case challenged
        case restricted
        case unavailable
        case unknown
    }
    let target: ServiceTarget
    let status: Status
    let latency: Int?
    let region: String?
    var detail: String? = nil
}

nonisolated enum ServiceAvailabilityProbe {
    private static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static func check(_ target: ServiceTarget) async -> ServiceAvailabilityResult {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        do {
            let primary = try await fetch(url: target.url, session: session, browserUA: target == .gemini)
            var result = interpret(
                target,
                status: primary.status,
                headers: primary.headers,
                body: primary.body,
                latency: primary.latency
            )

            // For Claude Web, also probe /login so we catch Cloudflare WAF
            // challenges or 403 blocks even when cdn-cgi/trace reports a US PoP.
            if target == .claude, result.status == .reachable,
               let loginURL = URL(string: "https://claude.ai/login"),
               let loginProbe = try? await fetch(url: loginURL, session: session, browserUA: true) {
                result = mergeClaudeLoginProbe(
                    base: result,
                    status: loginProbe.status,
                    headers: loginProbe.headers,
                    body: loginProbe.body
                )
            }
            return result
        } catch {
            return ServiceAvailabilityResult(
                target: target,
                status: .unavailable,
                latency: nil,
                region: nil,
                detail: "无法连接"
            )
        }
    }

    static func interpret(
        _ target: ServiceTarget,
        status: Int,
        body: String,
        latency: Int
    ) -> ServiceAvailabilityResult {
        interpret(target, status: status, headers: [:], body: body, latency: latency)
    }

    static func interpret(
        _ target: ServiceTarget,
        status: Int,
        headers: [String: String],
        body: String,
        latency: Int
    ) -> ServiceAvailabilityResult {
        let text = body.lowercased()
        let lowerHeaders = Dictionary(
            uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value.lowercased()) }
        )
        let isCFChallenged = isCloudflareChallenge(status: status, headers: lowerHeaders, lowerBody: text)

        var outcome: ServiceAvailabilityResult.Status = (200..<400).contains(status) ? .reachable : .unknown
        var region: String?
        var detail: String?

        switch target {
        case .claude:
            region = traceValue("loc", in: body)?.uppercased()
            if let region, ServiceTarget.aiRestrictedRegions.contains(region) {
                outcome = .restricted
                detail = "地区 \(region) 不在 Claude 支持列表"
            } else if isCFChallenged {
                outcome = .challenged
                detail = "触发 Cloudflare 风控质询"
            } else if status == 403 || status == 451 {
                outcome = .restricted
                detail = "HTTP \(status) 访问被拒"
            }

        case .claudeAPI:
            if isCFChallenged {
                outcome = .challenged
                detail = "触发 Cloudflare 风控质询"
            } else if text.contains("unsupported_country") || text.contains("region") && status == 403 {
                outcome = .restricted
                detail = "地区受限（HTTP \(status)）"
            } else if status == 401 || status == 400 || status == 405 || (200..<300).contains(status) {
                outcome = .reachable
                detail = "API 端点可达（HTTP \(status)）"
            } else if status == 403 {
                outcome = .restricted
                detail = "API 访问被拦截（HTTP 403）"
            }

        case .chatGPT:
            if isCFChallenged {
                outcome = .challenged
                detail = "触发 Cloudflare 风控质询"
            } else if text.contains("unsupported_country") || text.contains("not available in your country") {
                outcome = .restricted
                detail = "当前出口地区不受支持"
            } else if status == 403 || status == 451 {
                outcome = .restricted
                detail = "HTTP \(status) 访问受限"
            }

        case .openAIAPI:
            if isCFChallenged {
                outcome = .challenged
                detail = "触发 Cloudflare 风控质询"
            } else if text.contains("unsupported_country_region_territory") || text.contains("unsupported_country") {
                outcome = .restricted
                detail = "OpenAI API 地区受限"
            } else if status == 401 || (200..<300).contains(status) {
                outcome = .reachable
                detail = "API 端点可达（HTTP \(status)）"
            } else if status == 403 {
                outcome = .restricted
                detail = "API 访问被拦截（HTTP 403）"
            }

        case .gemini:
            if text.contains("not available in your country")
                || text.contains("isn't supported in your country")
                || text.contains("region is not supported")
                || text.contains("gemini isn't currently supported") {
                outcome = .restricted
                detail = "当前出口地区不支持 Gemini"
            } else if isCFChallenged {
                outcome = .challenged
                detail = "触发风控验证"
            } else if status == 403 || status == 451 {
                outcome = .restricted
                detail = "HTTP \(status) 访问受限"
            }

        case .cursor:
            region = traceValue("loc", in: body)?.uppercased()
            if let region, ServiceTarget.aiRestrictedRegions.contains(region) {
                outcome = .restricted
                detail = "出口地区 \(region) 受限（Cursor 底层模型可能拒服）"
            } else if isCFChallenged {
                outcome = .challenged
                detail = "触发 Cloudflare 风控质询"
            } else if status == 403 || status == 451 {
                outcome = .restricted
                detail = "HTTP \(status) 访问被拒"
            }

        case .youtube:
            if text.contains("premium is not available in your country") ||
                text.contains("premium is not available in your region") {
                outcome = .restricted
                detail = "地区不支持 Premium"
            }
            region = match(#"\"(?:GL|countryCode|country_code)\"\s*:\s*\"([A-Za-z]{2})\""#, in: body)

        case .netflix:
            if status == 403 || status == 451 {
                outcome = .restricted
                detail = "代理被 Netflix 拦截"
            }

        case .google:
            break
        }

        return .init(target: target, status: outcome, latency: latency, region: region, detail: detail)
    }

    static func mergeClaudeLoginProbe(
        base: ServiceAvailabilityResult,
        status: Int,
        headers: [String: String],
        body: String
    ) -> ServiceAvailabilityResult {
        let lowerBody = body.lowercased()
        let lowerHeaders = Dictionary(
            uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value.lowercased()) }
        )
        if lowerBody.contains("app-unavailable")
            || lowerBody.contains("unavailable in your country")
            || lowerBody.contains("claude is only available in certain regions") {
            return ServiceAvailabilityResult(
                target: base.target,
                status: .restricted,
                latency: base.latency,
                region: base.region,
                detail: "Claude 登录页提示地区不可用"
            )
        }
        if isCloudflareChallenge(status: status, headers: lowerHeaders, lowerBody: lowerBody) {
            return ServiceAvailabilityResult(
                target: base.target,
                status: .challenged,
                latency: base.latency,
                region: base.region,
                detail: "登录页触发 Cloudflare 人机质询（高风控信号）"
            )
        }
        if status == 403 || status == 451 {
            return ServiceAvailabilityResult(
                target: base.target,
                status: .restricted,
                latency: base.latency,
                region: base.region,
                detail: "登录页返回 HTTP \(status) 拦截"
            )
        }
        return base
    }

    private struct FetchOutcome {
        let status: Int
        let headers: [String: String]
        let body: String
        let latency: Int
    }

    private static func fetch(
        url: URL,
        session: URLSession,
        browserUA: Bool
    ) async throws -> FetchOutcome {
        let start = ContinuousClock.now
        var request = URLRequest(url: url)
        request.setValue(browserUA ? browserUserAgent : "LuckyClash/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // Measure until response headers arrive. Reading a large page to
        // inspect regional markers should not inflate the latency shown.
        let elapsed = start.duration(to: .now)
        let milliseconds = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= 128 * 1024 { break }
        }
        try Task.checkCancellation()
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        return FetchOutcome(
            status: http.statusCode,
            headers: headers,
            body: String(decoding: data, as: UTF8.self),
            latency: milliseconds
        )
    }

    private static func isCloudflareChallenge(
        status: Int,
        headers: [String: String],
        lowerBody: String
    ) -> Bool {
        if let mitigated = headers["cf-mitigated"], mitigated.contains("challenge") {
            return true
        }
        if status == 403 || status == 503 {
            if lowerBody.contains("just a moment...")
                || lowerBody.contains("challenge-platform")
                || lowerBody.contains("cf-turnstile")
                || lowerBody.contains("error 1020")
                || lowerBody.contains("attention required! | cloudflare") {
                return true
            }
        }
        return false
    }

    private static func traceValue(_ key: String, in body: String) -> String? {
        let prefix = key + "="
        return body.split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func match(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(found.range(at: 1), in: text) else { return nil }
        return String(text[range]).uppercased()
    }
}

@MainActor
@Observable
final class ServiceAvailability {
    private(set) var results: [ServiceTarget: ServiceAvailabilityResult] = [:]
    private(set) var isChecking = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
        isChecking = false
        results = [:]
    }

    func refresh(targets: [ServiceTarget] = ServiceTarget.allCases) {
        cancel()
        isChecking = true
        task = Task {
            await withTaskGroup(of: ServiceAvailabilityResult.self) { group in
                for target in targets {
                    group.addTask { await ServiceAvailabilityProbe.check(target) }
                }
                for await result in group {
                    guard !Task.isCancelled else { group.cancelAll(); return }
                    results[result.target] = result
                }
            }
            if !Task.isCancelled { isChecking = false }
        }
    }
}
