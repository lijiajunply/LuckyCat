import Foundation
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

@MainActor
struct BackgroundWorkTests {
    @Test func batchesUpdatesAndKeepsTheNewest() async throws {
        var batches: [[Int]] = []
        let batcher = UpdateBatcher<Int>(interval: .milliseconds(50), limit: 3) { batches.append($0) }
        for value in 0..<10 { batcher.append(value) }
        #expect(batches.isEmpty)
        batcher.flush()
        #expect(batches == [[7, 8, 9]])
        batcher.flush()
        #expect(batches.count == 1)

        batcher.append(10)
        batcher.discard()
        batcher.append(11)
        let deadline = ContinuousClock.now + .seconds(5)
        while batches.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(batches.last == [11])
    }

    /// The parse must yield the main actor; run inline, nothing else could
    /// execute there until it finished.
    @Test func parsingLeavesTheMainActorFree() async throws {
        var yaml = "proxies:\n  - {name: Node, type: socks5, server: 192.0.2.1, port: 1080}\nrules:\n"
        for index in 0..<20_000 { yaml += "  - DOMAIN-SUFFIX,host\(index).example.com,DIRECT\n" }
        yaml += "  - MATCH,Node\n"
        var finished = false
        var ranDuringParse = false
        let observer = Task { @MainActor in ranDuringParse = !finished }
        let document = try await ConfigurationWorker.parse(Data(yaml.utf8))
        finished = true
        await observer.value
        #expect(document.nodes.count == 1)
        #expect(ranDuringParse)
    }
}
