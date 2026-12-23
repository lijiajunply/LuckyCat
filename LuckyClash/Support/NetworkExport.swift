import CoreTransferable
import Foundation

/// Plain-text export rendered when the user shares it. Building the text in a
/// view body would format the whole history on every refresh.
nonisolated struct NetworkExport: Transferable, Sendable {
    let render: @MainActor @Sendable () -> String

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: { (item: NetworkExport) async -> String in await item.render() })
    }
}
