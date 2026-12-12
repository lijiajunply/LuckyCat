import Clash
import Foundation
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

struct PacketTunnelConfigurationPolicyTests {
    @Test func removesImportedListenersWhilePreservingRouting() throws {
        let yaml = """
        port: 7890
        socks-port: 7891
        mixed-port: 7890
        redir-port: 7892
        tproxy-port: 7893
        allow-lan: true
        listeners:
          - {name: imported, type: mixed, port: 7890}
        tunnels:
          - {network: tcp, address: '0.0.0.0:7890', target: 'example.com:443'}
        proxies:
          - {name: node, type: ss, server: example.com, port: 7890, cipher: aes-128-gcm, password: test}
        proxy-providers:
          subscription: {type: http, url: 'https://example.com/profile', path: providers/profile.yaml}
        proxy-groups:
          - {name: select, type: select, proxies: [node]}
        rules: ['MATCH,select']
        dns: {enable: true, nameserver: [223.5.5.5]}
        """
        let originalJSON = try #require(ClashYamlToJSON(yaml, nil))
        let original = try #require(JSONSerialization.jsonObject(with: Data(originalJSON.value.utf8)) as? [String: Any])
        let prepared = try PacketTunnelConfigurationPolicy.prepare(yaml)
        let document = try #require(JSONSerialization.jsonObject(with: Data(prepared.utf8)) as? [String: Any])
        for key in ["port", "socks-port", "mixed-port", "redir-port", "tproxy-port", "listeners", "tunnels"] {
            #expect(document[key] == nil)
        }
        #expect(document["allow-lan"] as? Bool == false)
        for key in ["proxies", "proxy-providers", "proxy-groups", "rules", "dns"] {
            #expect(NSDictionary(dictionary: [key: try #require(document[key])]) ==
                    NSDictionary(dictionary: [key: try #require(original[key])]))
        }
        // Hot reload applies the same policy, including JSON produced earlier.
        #expect(try PacketTunnelConfigurationPolicy.prepare(prepared) == prepared)
    }

    @Test func rejectsInvalidConfiguration() {
        #expect(throws: (any Error).self) {
            try PacketTunnelConfigurationPolicy.prepare("mixed-port: [")
        }
    }
}
