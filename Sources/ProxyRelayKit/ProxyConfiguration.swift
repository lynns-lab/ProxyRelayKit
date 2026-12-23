import Network

@available(iOS 17, *)
extension ProxyConfiguration {
    static func localHTTPProxy(on port: NWEndpoint.Port) -> Self {
        Self(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: port))
    }
}
