import Clash
import Foundation

/// Packet-flow traffic needs no standalone proxy listeners. Only the explicit
/// LAN sharing API should open these ports, with its own authentication policy.
nonisolated enum PacketTunnelConfigurationPolicy {
    static func prepare(_ yaml: String) throws -> String {
        var error: NSError?
        guard let json = ClashYamlToJSON(yaml, &error),
              var document = try JSONSerialization.jsonObject(with: Data(json.value.utf8)) as? [String: Any] else {
            throw error ?? PrototypeError.missingConfiguration
        }
        for key in ["port", "socks-port", "mixed-port", "redir-port", "tproxy-port", "listeners", "tunnels"] {
            document.removeValue(forKey: key)
        }
        document["allow-lan"] = false
        return String(decoding: try JSONSerialization.data(
            withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes]
        ), as: UTF8.self)
    }
}
