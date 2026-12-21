@_spi(AppBootstrap) import ProxyRelayHost
import SwiftUI

struct ContentView: View {
    let delegate: ProxyRelayDelegate

    var body: some View {
        TabView {
            Tab("Relay", systemImage: "arrow.triangle.swap") {
                RelayView(delegate: delegate)
            }
            Tab("Devices", systemImage: "iphone.and.ipad") {
                DevicesView()
            }
        }
        .frame(minWidth: 460, minHeight: 430)
    }
}
