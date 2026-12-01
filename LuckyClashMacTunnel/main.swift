import Foundation
import NetworkExtension

let macControlServer = MacControlServer()
macControlServer.start()
NEProvider.startSystemExtensionMode()
dispatchMain()
