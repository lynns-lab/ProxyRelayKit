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
    @NSApplicationDelegateAdaptor(ProxyRelayDelegate.self) private var delegate

    var body: some Scene {
        Window("ProxyRelay", id: "proxyrelay") {
            ContentView(delegate: delegate)
        }
        .defaultSize(width: 550, height: 540)
        .windowResizability(.contentMinSize)
    }
}
