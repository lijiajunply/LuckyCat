import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

struct ServiceAvailabilityTests {
    @Test func identifiesExplicitRegionRestrictions() {
        let openAI = ServiceAvailabilityProbe.interpret(
            .chatGPT, status: 403, body: #"{"error":"unsupported_country"}"#, latency: 40
        )
        let claude = ServiceAvailabilityProbe.interpret(
            .claude, status: 200, body: "loc=HK\n", latency: 20
        )
        let youtube = ServiceAvailabilityProbe.interpret(
            .youtube, status: 200,
            body: #"Premium is not available in your country {"countryCode":"SG"}"#, latency: 30
        )
        #expect(openAI.status == .restricted)
        #expect(claude.status == .restricted)
        #expect(claude.region == "HK")
        #expect(youtube.status == .restricted)
        #expect(youtube.region == "SG")
    }

    @Test func uncertainResponsesDoNotClaimUnlock() {
        let netflix = ServiceAvailabilityProbe.interpret(.netflix, status: 404, body: "", latency: 10)
        #expect(netflix.status == .unknown)
        #expect(netflix.region == nil)
        let google = ServiceAvailabilityProbe.interpret(.google, status: 204, body: "", latency: 12)
        #expect(google.status == .reachable)
        #expect(google.latency == 12)
    }

    @Test func detectsCloudflareChallengeAndAPIAvailability() {
        let baseClaude = ServiceAvailabilityProbe.interpret(.claude, status: 200, body: "loc=US\n", latency: 35)
        #expect(baseClaude.status == .reachable)

        let challenged = ServiceAvailabilityProbe.mergeClaudeLoginProbe(
            base: baseClaude,
            status: 403,
            headers: ["cf-mitigated": "challenge"],
            body: "<title>Just a moment...</title>"
        )
        #expect(challenged.status == .challenged)

        let claudeAPI = ServiceAvailabilityProbe.interpret(.claudeAPI, status: 401, body: #"{"type":"error"}"#, latency: 42)
        #expect(claudeAPI.status == .reachable)

        let openAIRestricted = ServiceAvailabilityProbe.interpret(
            .openAIAPI, status: 403, body: #"{"error":{"code":"unsupported_country_region_territory"}}"#, latency: 50
        )
        #expect(openAIRestricted.status == .restricted)

        let geminiRestricted = ServiceAvailabilityProbe.interpret(
            .gemini, status: 200, body: "Gemini isn't currently supported in your country", latency: 60
        )
        #expect(geminiRestricted.status == .restricted)
    }
}
