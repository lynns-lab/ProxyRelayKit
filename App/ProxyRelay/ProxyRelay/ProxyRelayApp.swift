@_spi(AppBootstrap) import ProxyRelayHost
import SwiftUI

@main
enum ProxyRelayEntry {
    @MainActor
    static func main() {
        ProxyRelayCLI.runIfRequested()
        ProxyRelayApp.main()
    }
}

struct ProxyRelayApp: App {
    var body: some Scene {
        Window("ProxyRelay", id: "proxyrelay") {
            ContentView()
        }
        .defaultSize(width: 550, height: 540)
        .windowResizability(.contentMinSize)
    }
}
