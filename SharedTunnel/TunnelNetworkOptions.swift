import Foundation

nonisolated enum TunnelNetworkOptions {
    static let ipv6Mode = "tunIPv6Mode"
    static let queryMode = "ipQueryMode"
    static let mtu = "tunMTU"
    static let includeAllNetworks = "includeAllNetworks"
    static let bypassPrivate = "bypassPrivateAddresses"
    static let statisticsProxyOnly = "onlyStatisticsProxy"
    static let onDemand = "onDemandEnabled"
    static let excludedSSIDs = "onDemandExcludedSSIDs"
    static let macTunEnabled = "macTunEnabled"
    static let macSystemProxyEnabled = "macSystemProxyEnabled"
    static let macProxyPort = "macProxyPort"
    static let macSystemProxyBypass = "macSystemProxyBypass"

    static let defaultMacProxyPort = 7890
    static let defaultMacSystemProxyBypass = [
        "localhost",
        "127.0.0.1",
        "::1",
        "*.local",
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "169.254.0.0/16",
        "fc00::/7",
        "fe80::/10"
    ].joined(separator: "\n")

    static func normalizedMacProxyPort(_ port: Int) -> Int {
        (1024...65535).contains(port) ? port : defaultMacProxyPort
    }

    static func parsedBypassDomains(_ value: String) -> [String] {
        var seen: Set<String> = []
        return value
            .components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",;")))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func hasInvalidTrustedSSIDs(_ value: String) -> Bool {
        value.split(whereSeparator: \.isNewline).contains { $0.utf8.count > 32 }
    }

    static var trustedSSIDs: [String] {
        let value = UserDefaults.standard.string(forKey: excludedSSIDs) ?? ""
        var seen: Set<String> = []
        return value.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.isEmpty && $0.utf8.count <= 32 && seen.insert($0).inserted }
    }
}
