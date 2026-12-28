import CryptoKit
import Foundation
import Security
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

// MARK: - In-Memory Test Keychain Spy

private final class SpyMitMKeychainStorage: MitMKeychainStorage, @unchecked Sendable {
    struct Entry {
        let data: Data
        let accessible: CFString
        let synchronizable: Bool
    }

    private let lock = NSLock()
    private var items: [String: Entry] = [:]

    func save(data: Data, account: String, accessible: CFString, synchronizable: Bool) throws {
        lock.withLock {
            items[account] = Entry(data: data, accessible: accessible, synchronizable: synchronizable)
        }
    }

    func load(account: String) -> Data? {
        lock.withLock { items[account]?.data }
    }

    func delete(account: String) {
        lock.withLock { _ = items.removeValue(forKey: account) }
    }

    func entry(for account: String) -> Entry? {
        lock.withLock { items[account] }
    }
}

// MARK: - 1. MitMCertificateTests

@Suite("MitMCertificateTests")
struct MitMCertificateTests {
    @Test func generatesValidECDSAP256RootCAWithThisDeviceOnlyKeychain() throws {
        let spy = SpyMitMKeychainStorage()
        let store = MitMCertificateStore(keychain: spy)

        let generated = try store.generateRootCA()
        #expect(generated.metadata.validityDays == 825)
        #expect(generated.metadata.organization == "LuckyClash")
        #expect(generated.metadata.commonName.hasPrefix("LuckyClash Local CA ("))
        #expect(generated.metadata.fingerprintHex.count == 8)

        // Root CA DER must be parseable by Apple Security framework.
        let cert = SecCertificateCreateWithData(nil, generated.certificateDER as CFData)
        #expect(cert != nil)

        // Private key must be valid ECDSA P-256 PEM.
        let parsedKey = try P256.Signing.PrivateKey(pemRepresentation: generated.privateKeyPEM)
        #expect(!parsedKey.rawRepresentation.isEmpty)

        // Verify ThisDeviceOnly + non-synchronizable Keychain attributes.
        let keyEntry = try #require(spy.entry(for: MitMKeychainSchema.privateKeyAccount))
        #expect(keyEntry.accessible == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        #expect(keyEntry.synchronizable == false)

        let certEntry = try #require(spy.entry(for: MitMKeychainSchema.certificateAccount))
        #expect(certEntry.accessible == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        #expect(certEntry.synchronizable == false)
    }

    @Test func dynamicLeafCertificateMatchesSANAndChainsToLocalRootCA() throws {
        let spy = SpyMitMKeychainStorage()
        let store = MitMCertificateStore(keychain: spy)
        _ = try store.generateRootCA()

        let leaf = try store.generateLeafCertificate(for: "api.example.com", validityDays: 30)
        #expect(store.verifyLeafAgainstLocalRoot(leaf.certificateDER, host: "api.example.com"))
        #expect(!store.verifyLeafAgainstLocalRoot(leaf.certificateDER, host: "other.example.com"))
    }

    @Test func mobileConfigExportContainsOnlyPublicCertificateNeverPrivateKey() throws {
        let spy = SpyMitMKeychainStorage()
        let store = MitMCertificateStore(keychain: spy)
        let generated = try store.generateRootCA()

        let mobileConfig = try store.exportMobileConfig()
        let xmlText = String(decoding: mobileConfig, as: UTF8.self)
        #expect(xmlText.contains("com.apple.security.root"))
        #expect(xmlText.contains(generated.metadata.commonName))
        #expect(!xmlText.contains("PRIVATE KEY"))
        #expect(!xmlText.contains(generated.privateKeyPEM))

        // Must parse as valid Apple plist.
        let plist = try PropertyListSerialization.propertyList(from: mobileConfig, format: nil) as? [String: Any]
        #expect(plist?["PayloadType"] as? String == "Configuration")
    }

    @Test func localProfileServerServesOnLoopbackAndEnforcesToken() async throws {
        let spy = SpyMitMKeychainStorage()
        let store = MitMCertificateStore(keychain: spy)
        _ = try store.generateRootCA()
        let profileData = try store.exportMobileConfig()
        let cerData = try store.exportCER()

        let server = LocalProfileServer()
        defer { server.stop() }

        let url = try await server.start(mobileConfig: profileData, cerData: cerData, lifetimeSeconds: 15)
        #expect(url.host() == "127.0.0.1")
        #expect(url.path() == "/ca.mobileconfig")

        let (fetchedData, response) = try await URLSession.shared.data(from: url)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(fetchedData == profileData)

        // Wrong token must be rejected with 403 Forbidden.
        let badURL = URL(string: "http://127.0.0.1:\(url.port ?? 0)/ca.mobileconfig?t=invalid")!
        let (_, badResp) = try await URLSession.shared.data(from: badURL)
        let badHTTP = try #require(badResp as? HTTPURLResponse)
        #expect(badHTTP.statusCode == 403)
    }
}

// MARK: - 2. ModuleParserTests

@Suite("ModuleParserTests")
struct ModuleParserTests {
    static let sampleModule = """
    #!name=示例：自定义地区与接口改写模块
    #!desc=演示 URL Rewrite、Header Rewrite、Script 与 MITM 白名单
    #!author=LuckyClash
    #!version=1.0.0
    #!arguments=region:US,enableLog:true
    #!arguments-desc=region: 目标地区代码; enableLog: 是否输出调试日志

    [Rule]
    DOMAIN-SUFFIX,openai.com,AI-Proxy
    DOMAIN-SUFFIX,chatgpt.com,AI-Proxy

    [URL Rewrite]
    ^https?://example\\.com/old-path https://example.com/new-path 302
    ^https?://ads\\.example\\.com/ - reject-200

    [Header Rewrite]
    http-request ^https?://api\\.example\\.com/ header-replace Accept-Language "en-US,en;q=0.9"
    http-response ^https?://api\\.example\\.com/ header-del X-Region-Block

    [Map Local]
    ^https?://api\\.example\\.com/v1/flags data-type=text data="{\\"region\\":\\"{{{region}}}\\"}" status-code=200 header="Content-Type: application/json"

    [Script]
    config-rewrite = type=http-response,pattern=^https?://api\\.example\\.com/v1/config,requires-body=1,max-size=1048576,timeout=3,script-path=https://example.com/scripts/rewrite.js,argument=[{"region":"{{{region}}}"}]

    [MITM]
    hostname = %APPEND% api.example.com, *.chatgpt.com, -appleid.apple.com, *, *.com
    """

    @Test func parsesFullSgModuleAndSubstitutesArguments() {
        let parsed = ModuleParser.parse(Self.sampleModule, argumentOverrides: ["region": "JP"])

        #expect(parsed.name == "示例：自定义地区与接口改写模块")
        #expect(parsed.version == "1.0.0")
        #expect(parsed.author == "LuckyClash")
        #expect(parsed.defaultArguments["region"] == "US")
        #expect(parsed.argumentDescriptions["region"] == "目标地区代码")

        #expect(parsed.rules == [
            "DOMAIN-SUFFIX,openai.com,AI-Proxy",
            "DOMAIN-SUFFIX,chatgpt.com,AI-Proxy",
        ])
        #expect(parsed.urlRewrites.count == 2)
        #expect(parsed.urlRewrites[0].action == .redirect302)
        #expect(parsed.urlRewrites[1].action == .reject200)

        #expect(parsed.headerRewrites.count == 2)
        #expect(parsed.headerRewrites[0].scope == .httpRequest)
        #expect(parsed.headerRewrites[0].action == .replace)
        #expect(parsed.headerRewrites[0].headerName == "Accept-Language")
        #expect(parsed.headerRewrites[0].replacementValue == "en-US,en;q=0.9")
        #expect(parsed.headerRewrites[1].scope == .httpResponse)
        #expect(parsed.headerRewrites[1].action == .delete)
        #expect(parsed.headerRewrites[1].headerName == "X-Region-Block")

        #expect(parsed.mapLocals.count == 1)
        #expect(parsed.mapLocals[0].statusCode == 200)
        #expect(parsed.mapLocals[0].data == #"{"region":"JP"}"#)
        #expect(parsed.mapLocals[0].headers["Content-Type"] == "application/json")

        #expect(parsed.scripts.count == 1)
        #expect(parsed.scripts[0].name == "config-rewrite")
        #expect(parsed.scripts[0].type == .httpResponse)
        #expect(parsed.scripts[0].requiresBody == true)
        #expect(parsed.scripts[0].maxSize == 1_048_576)
        #expect(parsed.scripts[0].timeout == 3.0)
        #expect(parsed.scripts[0].argument == #"[{"region":"JP"}]"#)

        // Valid hostnames kept; bare '*' and '*.com' rejected with warnings!
        #expect(parsed.mitm.mode == .append)
        #expect(parsed.mitm.hostnames == ["api.example.com", "*.chatgpt.com", "-appleid.apple.com"])
        #expect(parsed.mitm.rejectedHostnames.contains("*"))
        #expect(parsed.mitm.rejectedHostnames.contains("*.com"))
        #expect(parsed.warnings.count >= 2)
    }

    @Test func mergesModuleRulesIntoClashOverridePipeline() throws {
        let baseYAML = """
        mixed-port: 7890
        mode: rule
        proxies:
          - name: AI-Proxy
            type: ss
            server: 1.2.3.4
            port: 8388
            cipher: aes-128-gcm
            password: secret
        rules:
          - MATCH,DIRECT
        """

        let composed = try ClashOverridePipeline.compose(
            baseYAML,
            global: .empty,
            profile: .empty,
            moduleRules: ["DOMAIN-SUFFIX,openai.com,AI-Proxy"]
        )
        #expect(composed.contains("DOMAIN-SUFFIX,openai.com,AI-Proxy"))
    }
}

// MARK: - 3. RewriteEngineTests

@Suite("RewriteEngineTests")
struct RewriteEngineTests {
    @Test func evaluatesURLRewritesCaptureGroupsAndRejectVariants() {
        let rules: [ParsedRewriteRule.URLRewrite] = [
            .init(pattern: #"^https://example\.com/v1/item/(\d+)$"#, replacement: "https://example.com/v2/item/$1", action: .redirect302),
            .init(pattern: #"^https://example\.com/temp$"#, replacement: "https://example.com/moved", action: .redirect307),
            .init(pattern: #"^https://ads\.example\.com/dict$"#, replacement: "-", action: .rejectDict),
            .init(pattern: #"^https://ads\.example\.com/arr$"#, replacement: "-", action: .rejectArray),
            .init(pattern: #"^https://ads\.example\.com/img$"#, replacement: "-", action: .rejectImg),
            .init(pattern: #"^https://ads\.example\.com/ok$"#, replacement: "-", action: .reject200),
            .init(pattern: #"^https://ads\.example\.com/deny$"#, replacement: "-", action: .reject),
        ]

        if case .shortCircuit(let r) = NativeRewriteEngine.evaluateRequest(
            url: "https://example.com/v1/item/99",
            headers: [:],
            urlRewrites: rules,
            mapLocals: [],
            headerRewrites: []
        ) {
            #expect(r.statusCode == 302)
            #expect(r.headers["Location"] == "https://example.com/v2/item/99")
        } else {
            Issue.record("Expected 302 short-circuit")
        }

        if case .shortCircuit(let r) = NativeRewriteEngine.evaluateRequest(
            url: "https://example.com/temp",
            headers: [:],
            urlRewrites: rules,
            mapLocals: [],
            headerRewrites: []
        ) {
            #expect(r.statusCode == 307)
            #expect(r.headers["Location"] == "https://example.com/moved")
        } else {
            Issue.record("Expected 307 short-circuit")
        }

        if case .shortCircuit(let r) = NativeRewriteEngine.evaluateRequest(
            url: "https://ads.example.com/dict",
            headers: [:],
            urlRewrites: rules,
            mapLocals: [],
            headerRewrites: []
        ) {
            #expect(r.statusCode == 200)
            #expect(String(decoding: r.body, as: UTF8.self) == "{}")
        } else {
            Issue.record("Expected reject-dict")
        }

        if case .shortCircuit(let r) = NativeRewriteEngine.evaluateRequest(
            url: "https://ads.example.com/img",
            headers: [:],
            urlRewrites: rules,
            mapLocals: [],
            headerRewrites: []
        ) {
            #expect(r.statusCode == 200)
            #expect(r.headers["Content-Type"] == "image/gif")
            #expect(r.body.starts(with: Data("GIF89a".utf8)))
        } else {
            Issue.record("Expected reject-img")
        }
    }

    @Test func evaluatesHeaderRewritesAndMapLocalPriority() {
        let mapLocals: [ParsedRewriteRule.MapLocal] = [
            .init(
                pattern: #"^https://api\.example\.com/flags$"#,
                dataType: "text",
                data: #"{"enabled":true}"#,
                statusCode: 201,
                headers: ["Content-Type": "application/json"]
            )
        ]
        let headerRules: [ParsedRewriteRule.HeaderRewrite] = [
            .init(scope: .httpRequest, pattern: #"^https://api\.example\.com/"#, action: .add, headerName: "X-Custom", replacementValue: "1"),
            .init(scope: .httpRequest, pattern: #"^https://api\.example\.com/"#, action: .replace, headerName: "Accept-Language", replacementValue: "en-US"),
            .init(scope: .httpRequest, pattern: #"^https://api\.example\.com/"#, action: .replaceRegex, headerName: "User-Agent", matchValue: #"OldAgent/(\d+)"#, replacementValue: "NewAgent/$1"),
            .init(scope: .httpResponse, pattern: #"^https://api\.example\.com/"#, action: .delete, headerName: "X-Region-Block"),
        ]

        // Map Local short-circuits before forwarding
        if case .shortCircuit(let ml) = NativeRewriteEngine.evaluateRequest(
            url: "https://api.example.com/flags",
            headers: [:],
            urlRewrites: [],
            mapLocals: mapLocals,
            headerRewrites: headerRules
        ) {
            #expect(ml.statusCode == 201)
            #expect(String(decoding: ml.body, as: UTF8.self) == #"{"enabled":true}"#)
        } else {
            Issue.record("Expected Map Local short-circuit")
        }

        // Request Header Rewrite
        if case .forward(_, let headers, _) = NativeRewriteEngine.evaluateRequest(
            url: "https://api.example.com/v1/profile",
            headers: ["Accept-Language": "zh-CN", "User-Agent": "OldAgent/42"],
            urlRewrites: [],
            mapLocals: mapLocals,
            headerRewrites: headerRules
        ) {
            #expect(headers["X-Custom"] == "1")
            #expect(headers["Accept-Language"] == "en-US")
            #expect(headers["User-Agent"] == "NewAgent/42")
        } else {
            Issue.record("Expected forwarded request")
        }

        // Response Header Rewrite
        var respHeaders = ["Content-Type": "application/json", "X-Region-Block": "CN"]
        _ = NativeRewriteEngine.evaluateResponseHeaders(
            url: "https://api.example.com/v1/profile",
            headers: &respHeaders,
            rules: headerRules
        )
        #expect(respHeaders["X-Region-Block"] == nil)
        #expect(respHeaders["Content-Type"] == "application/json")
    }
}

// MARK: - 4. JSScriptRuntimeTests

@Suite("JSScriptRuntimeTests")
struct JSScriptRuntimeTests {
    @Test func rewritesResponseJSONAndPassesArgumentAndEnvironment() {
        let runtime = JSScriptRuntime(persistentStore: MitMPersistentStore(baseDirectory: nil))
        let script = """
        let data = JSON.parse($response.body);
        data.region = $argument;
        data.app = $environment.app;
        console.log("updated region for", $request.url, "Bearer sk-supersecret123456");
        $done({ status: 200, headers: { "X-Rewritten": "yes" }, body: JSON.stringify(data) });
        """

        let result = runtime.evaluateResponseScript(
            source: script,
            scriptName: "region-rewrite",
            moduleID: "mod-a",
            argument: "US",
            request: .init(method: "GET", url: "https://api.example.com/v1/config"),
            response: .init(status: 200, headers: [:], body: Data(#"{"region":"CN"}"#.utf8))
        )

        #expect(result.error == nil)
        #expect(result.modified == true)
        #expect(result.headers?["X-Rewritten"] == "yes")
        let bodyText = result.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        #expect(bodyText.contains(#""region":"US""#))
        #expect(bodyText.contains(#""app":"LuckyClash""#))

        // Secret in console.log must be redacted!
        let combinedLogs = result.logs.map(\.message).joined(separator: "\n")
        #expect(!combinedLogs.contains("sk-supersecret123456"))
        #expect(combinedLogs.contains("[REDACTED]"))
    }

    @Test func requestScriptCanShortCircuitResponse() {
        let runtime = JSScriptRuntime(persistentStore: MitMPersistentStore(baseDirectory: nil))
        let script = """
        $done({
            response: {
                status: 418,
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({ blocked: true, url: $request.url })
            }
        });
        """

        let result = runtime.evaluateRequestScript(
            source: script,
            request: .init(method: "POST", url: "https://api.example.com/v1/test")
        )
        #expect(result.modified == true)
        #expect(result.shortCircuitResponse?.status == 418)
        let body = result.shortCircuitResponse.map { String(decoding: $0.body, as: UTF8.self) } ?? ""
        #expect(body.contains(#""blocked":true"#))
    }

    @Test func persistentStoreIsIsolatedPerModuleAndEnforces256KBLimit() {
        let store = MitMPersistentStore(baseDirectory: nil)
        let runtime = JSScriptRuntime(persistentStore: store)

        let writeScript = """
        const ok = $persistentStore.write("secret-value-A", "token");
        $done({ body: String(ok) });
        """
        let writeRes = runtime.evaluateGenericScript(source: writeScript, moduleID: "module-A")
        #expect(writeRes.body.flatMap { String(data: $0, encoding: .utf8) } == "true")

        // Module B MUST NOT see Module A's keys.
        let readFromB = """
        const v = $persistentStore.read("token");
        $done({ body: v === null ? "NULL" : String(v) });
        """
        let readBRes = runtime.evaluateGenericScript(source: readFromB, moduleID: "module-B")
        #expect(readBRes.body.flatMap { String(data: $0, encoding: .utf8) } == "NULL")

        // Module A reads its own value back.
        let readARes = runtime.evaluateGenericScript(source: readFromB, moduleID: "module-A")
        #expect(readARes.body.flatMap { String(data: $0, encoding: .utf8) } == "secret-value-A")

        // Exceeding 256 KB must fail cleanly.
        let oversized = String(repeating: "X", count: 270 * 1024)
        #expect(store.write(moduleID: "module-A", key: "big", value: oversized) == false)
    }

    @Test func httpClientAddsAntiLoopHeader() {
        var capturedHeaders: [String: String] = [:]
        let runtime = JSScriptRuntime(
            persistentStore: MitMPersistentStore(baseDirectory: nil),
            subrequestHandler: { _, _, headers, _, _ in
                capturedHeaders = headers
                return .init(error: nil, status: 200, headers: [:], body: "pong")
            }
        )

        let script = """
        $httpClient.get({ url: "https://api.example.com/ping" }, function(err, resp, body) {
            $done({ body: body });
        });
        """
        let result = runtime.evaluateGenericScript(source: script)
        #expect(result.body.flatMap { String(data: $0, encoding: .utf8) } == "pong")
        #expect(capturedHeaders[MitMJSScriptExecutor.antiLoopHeader] == "1")
    }

    @Test func infiniteLoopTimesOutAndFailsOpen() {
        let runtime = JSScriptRuntime(persistentStore: MitMPersistentStore(baseDirectory: nil))
        let start = Date()
        let result = runtime.evaluateRequestScript(
            source: "while (true) { let x = 1 + 1; }",
            timeoutSeconds: 0.25,
            request: .init(url: "https://api.example.com/hang")
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(result.modified == false)
        #expect(result.error != nil)
        #expect(elapsed < 2.0)
    }

    @Test func syntaxErrorAndMissingDoneFailOpen() {
        let runtime = JSScriptRuntime(persistentStore: MitMPersistentStore(baseDirectory: nil))

        let syntaxErr = runtime.evaluateRequestScript(
            source: "function broken( { return ;;",
            request: .init(url: "https://api.example.com/syntax")
        )
        #expect(syntaxErr.modified == false)
        #expect(syntaxErr.error != nil)

        let noDone = runtime.evaluateRequestScript(
            source: "const a = 1 + 2;",
            request: .init(url: "https://api.example.com/nodone")
        )
        #expect(noDone.modified == false)
        #expect(noDone.error == nil)
    }
}

// MARK: - 5. PinningGuard & Security Regression Tests

@Suite("PinningGuardTests")
struct PinningGuardTests {
    @Test func rejectsBareWildcardsAndProtectsHighRiskDomains() {
        if case .rejected = PinningGuard.validateHostnamePattern("*") {
            // expected
        } else {
            Issue.record("Bare '*' must be rejected")
        }

        if case .rejected = PinningGuard.validateHostnamePattern("*.com") {
            // expected
        } else {
            Issue.record("Single-TLD wildcard '*.com' must be rejected")
        }

        if case .valid(let normalized, let isExclusion) = PinningGuard.validateHostnamePattern("*.example.com") {
            #expect(normalized == "*.example.com")
            #expect(isExclusion == false)
        } else {
            Issue.record("*.example.com should be accepted")
        }

        let guardObj = PinningGuard()
        // Built-in protected Apple PCC / Apple ID / payment hosts MUST NEVER be intercepted.
        #expect(!guardObj.shouldIntercept(host: "appleid.apple.com", configuredHostnames: ["*.apple.com"]))
        #expect(!guardObj.shouldIntercept(host: "private-cloud-compute.apple.com", configuredHostnames: ["*.apple.com"]))
        #expect(!guardObj.shouldIntercept(host: "node.pcc.apple.com", configuredHostnames: ["*.pcc.apple.com"]))
        #expect(!guardObj.shouldIntercept(host: "pay.weixin.qq.com", configuredHostnames: ["*.weixin.qq.com"]))
    }

    @Test func autoBypassesHostAfterTwoPinningTLSAlerts() {
        let guardObj = PinningGuard(failureThreshold: 2)
        let hosts = ["pinned.example.com"]

        #expect(guardObj.shouldIntercept(host: "pinned.example.com", configuredHostnames: hosts) == true)

        let firstTriggered = guardObj.recordTLSFailure(
            host: "pinned.example.com",
            reason: "remote error: tls: bad certificate"
        )
        #expect(firstTriggered == false)
        #expect(guardObj.shouldIntercept(host: "pinned.example.com", configuredHostnames: hosts) == true)

        let secondTriggered = guardObj.recordTLSFailure(
            host: "pinned.example.com",
            reason: "remote error: tls: unknown certificate authority"
        )
        #expect(secondTriggered == true)
        #expect(guardObj.shouldIntercept(host: "pinned.example.com", configuredHostnames: hosts) == false)
        #expect(guardObj.allBypassedHosts().contains("pinned.example.com"))

        // Manual restore re-enables interception.
        guardObj.removeBypass(host: "pinned.example.com")
        #expect(guardObj.shouldIntercept(host: "pinned.example.com", configuredHostnames: hosts) == true)
    }

    @Test func securityRegressionsForRedactionAndMCPReadOnly() {
        // 1. Sensitive HTTP headers masked
        let redacted = MitMHeaderRedactor.redactHeaders([
            "Authorization": "Bearer sk-1234567890abcdef",
            "Cookie": "session_id=topsecretcookie",
            "Accept": "application/json",
        ])
        #expect(redacted["Authorization"]?.contains("1234567890abcdef") == false)
        #expect(redacted["Cookie"]?.contains("topsecretcookie") == false)
        #expect(redacted["Accept"] == "application/json")

        // 2. Diagnostic report redacts PEM private keys & cookies
        let raw = "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEG\n-----END PRIVATE KEY-----\nCookie: sid=secret123"
        let safeDiag = DiagnosticReportBuilder.redact(raw)
        #expect(!safeDiag.contains("MIGHAgEAMBMGByqGSM49AgEG"))
        #expect(!safeDiag.contains("secret123"))

        #if os(macOS)
        // 3. MCP tool catalog NEVER exposes MitM enable or CA export tools
        let mitmTools = AIControlTools.catalog.filter {
            let tokens = Set($0.name.split(separator: "_").map(String.init))
            return tokens.contains("mitm") || tokens.contains("ca") || tokens.contains("cert") || tokens.contains("certificate")
        }
        #expect(mitmTools.allSatisfy { $0.riskLevel == .readOnly })
        #expect(mitmTools.contains { $0.name == "list_mitm_modules" })
        #expect(mitmTools.contains { $0.name == "get_mitm_script_logs" })
        #endif
    }
}
