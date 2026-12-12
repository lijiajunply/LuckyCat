import Foundation
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

struct ProxyShareCredentialsTests {
    @Test func explainsUnavailablePortWithoutHidingOtherErrors() {
        let conflict = NSError(domain: "clash", code: 409, userInfo: [
            NSLocalizedDescriptionKey: "clash: Clash API PUT /clash/v1/proxy-share: HTTP 409: clash: proxy-share port 7890 is unavailable"
        ])
        #expect(ProxyShareFailure.startMessage(for: conflict, port: 7890) ==
                "无法使用共享端口 7890，可能已被占用。请更换端口后重试。")
        let other = NSError(domain: "clash", code: 500, userInfo: [NSLocalizedDescriptionKey: "控制通道断开"])
        #expect(ProxyShareFailure.startMessage(for: other, port: 7890) == "控制通道断开")
    }

    @Test func validatesUTF8LengthAndForbiddenCharacters() {
        #expect(ProxyShareCredentials.validUsername("代理用户"))
        #expect(!ProxyShareCredentials.validUsername(" user"))
        #expect(!ProxyShareCredentials.validUsername("user:name"))
        #expect(!ProxyShareCredentials.validUsername("user\nname"))
        #expect(!ProxyShareCredentials.validUsername(String(repeating: "中", count: 86)))
        #expect(ProxyShareCredentials.validPassword(" "))
        #expect(!ProxyShareCredentials.validPassword(""))
        #expect(!ProxyShareCredentials.validPassword("pass\nword"))
        #expect(!ProxyShareCredentials.validPassword(String(repeating: "a", count: 256)))
    }
}
