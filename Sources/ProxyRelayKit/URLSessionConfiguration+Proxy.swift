import Foundation
import Network

extension URLSessionConfiguration {
    /// Replaces the session's proxy settings with a local HTTP CONNECT proxy.
    func useLocalHTTPProxy(on port: NWEndpoint.Port) {
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: endpoint)]
    }
}
