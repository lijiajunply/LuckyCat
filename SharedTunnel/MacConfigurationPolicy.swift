#if os(macOS)
import Clash
import CryptoKit
import Foundation

/// The system process owns its runtime files. Imported configs cannot select a
/// privileged listener or an arbitrary provider output path.
nonisolated enum MacConfigurationPolicy {
    static func prepare(_ yaml: String, resources: URL, runtime: URL) throws -> String {
        guard let json = ClashYamlToJSON(yaml, nil),
              var document = try JSONSerialization.jsonObject(with: Data(json.value.utf8)) as? [String: Any] else {
            throw PrototypeError.missingConfiguration
        }
        for key in ["port", "socks-port", "mixed-port", "redir-port", "tproxy-port", "listeners",
                    "external-controller", "external-controller-tls", "external-controller-unix", "external-controller-pipe",
                    "external-ui", "external-ui-name", "external-ui-url"] {
            document.removeValue(forKey: key)
        }
        document["allow-lan"] = false
        if var dns = document["dns"] as? [String: Any] {
            dns.removeValue(forKey: "listen")
            document["dns"] = dns
        }
        let working = runtime.appending(path: "working", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(working)
        let providers = working.appending(path: "providers", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(providers)
        for kind in ["proxy-providers", "rule-providers"] {
            guard var entries = document[kind] as? [String: Any] else { continue }
            for (name, value) in entries {
                guard var provider = value as? [String: Any] else { throw PrototypeError.missingConfiguration }
                let digest = SHA256.hash(data: Data((kind + ":" + name + ":" + yaml).utf8)).map { String(format: "%02x", $0) }.joined()
                let target = providers.appending(path: digest)
                if provider["type"] as? String == "file" {
                    guard let path = provider["path"] as? String else { throw PrototypeError.missingConfiguration }
                    let source = path.hasPrefix("/") ? URL(fileURLWithPath: path) : resources.appending(path: path)
                    let root = resources.standardizedFileURL.path + "/"
                    guard source.standardizedFileURL.path.hasPrefix(root),
                          source.resolvingSymlinksInPath().path == source.standardizedFileURL.path else {
                        throw PrototypeError.missingConfiguration
                    }
                    try PlatformEnvironment.write(PlatformEnvironment.read(source, maximumBytes: 64 * 1024 * 1024), to: target)
                }
                provider["path"] = target.path
                entries[name] = provider
            }
            document[kind] = entries
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: document, options: .sortedKeys), as: UTF8.self)
    }

    static func stageGeodata(from resources: URL, runtime: URL) throws {
        let working = runtime.appending(path: "working", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(working)
        for name in ["GeoIP.dat", "GeoSite.dat", "geoip.metadb"] {
            let source = resources.appending(path: name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let data = try PlatformEnvironment.read(source, maximumBytes: 64 * 1024 * 1024)
            try PlatformEnvironment.write(data, to: working.appending(path: name))
        }
    }
}
#endif
