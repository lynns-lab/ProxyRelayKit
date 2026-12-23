import CFNetwork
import Foundation
import Network
import WebKit
import os

/// Routes network requests from an iOS Simulator app through Proxyman.
@available(iOS 17, *)
public enum SimulatorProxy {
    /// Installs the active Mac proxy for the lifetime of the simulator app.
    ///
    /// Call this once at launch, before creating sessions or web views.
    /// Installation replaces proxy configurations on the default Network
    /// privacy context and WebKit data store. It also intercepts creation of
    /// nonpersistent and named WebKit stores and background sessions.
    ///
    /// Requests can fall back to a direct connection if the proxy goes away.
    /// Background transfers may retain their settings after the app exits.
    /// Restart the app to pick up a new proxy port.
    ///
    /// This method has no effect outside iOS Simulator, when the relay is
    /// inactive, or when the simulator doesn't trust the proxy certificate.
    /// It never changes certificate trust or the Mac's system proxy.
    ///
    /// - Parameter socksProxyPort: An optional SOCKS5 port enabled in Proxyman.
    ///   By default, and always for background transfers, the app uses
    ///   Proxyman's HTTP port.
    /// - Throws: An error if the relay settings can't be read or applied.
    @MainActor
    public static func install(socksProxyPort: NWEndpoint.Port? = nil) async throws {
        #if os(iOS) && targetEnvironment(simulator)
        guard httpPort == nil, let port = try await discoverPort() else { return }
        try install(httpPort: port, socksProxyPort: socksProxyPort)
        #endif
    }

    #if os(iOS) && targetEnvironment(simulator)
    @concurrent
    private static func discoverPort() async throws -> NWEndpoint.Port? {
        guard let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] else { return nil }
        let url = try RelaySettings.fileOnHost(home: URL(filePath: home, directoryHint: .isDirectory))
        return try RelaySettings.current(at: url)?.trustedPort()
    }

    // Background session configurations can be created off the main actor.
    private static let installedPort = OSAllocatedUnfairLock<NWEndpoint.Port?>(initialState: nil)
    fileprivate static var httpPort: NWEndpoint.Port? { installedPort.withLock { $0 } }

    @MainActor @discardableResult
    static func install(
        httpPort: NWEndpoint.Port, socksProxyPort: NWEndpoint.Port? = nil
    ) throws -> (@MainActor () -> Void)? {
        // Another call may have finished installing while trust was evaluated.
        guard self.httpPort == nil else { return nil }
        var proxy: ProxyConfiguration
        if let socksProxyPort {
            guard socksProxyPort != .any else { throw POSIXError(.EINVAL) }
            proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: socksProxyPort))
        } else {
            proxy = .localHTTPProxy(on: httpPort)
        }
        proxy.allowFailover = true
        let hooks = try [
            classMethods(
                on: WKWebsiteDataStore.self,
                original: #selector(WKWebsiteDataStore.nonPersistent),
                replacement: #selector(WKWebsiteDataStore.proxyRelayKit_nonPersistent)
            ),
            classMethods(
                on: WKWebsiteDataStore.self,
                original: #selector(WKWebsiteDataStore.init(forIdentifier:)),
                replacement: #selector(WKWebsiteDataStore.proxyRelayKit_dataStore(forIdentifier:))
            ),
            classMethods(
                on: URLSessionConfiguration.self,
                original: #selector(URLSessionConfiguration.background(withIdentifier:)),
                replacement: #selector(URLSessionConfiguration.proxyRelayKit_background(withIdentifier:))
            )
        ]

        let context = NWParameters.PrivacyContext.default
        let store = WKWebsiteDataStore.default()
        let previousContextProxies = context.proxyConfigurations
        let previousWebProxies = store.proxyConfigurations
        context.proxyConfigurations = [proxy]
        store.proxyConfigurations = [proxy]
        installedPort.withLock { $0 = httpPort }
        for (original, replacement) in hooks {
            method_exchangeImplementations(original, replacement)
        }

        // Tests restore process-wide settings after each installation.
        return {
            for (original, replacement) in hooks.reversed() {
                method_exchangeImplementations(original, replacement)
            }
            installedPort.withLock { $0 = nil }
            store.proxyConfigurations = previousWebProxies
            context.proxyConfigurations = previousContextProxies
        }
    }

    private static func classMethods(
        on type: AnyClass, original: Selector, replacement: Selector
    ) throws -> (Method, Method) {
        guard let first = class_getClassMethod(type, original),
              let second = class_getClassMethod(type, replacement) else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "\(type).\(NSStringFromSelector(original)) cannot be configured for proxying."
            ])
        }
        return (first, second)
    }
    #endif
}

#if os(iOS) && targetEnvironment(simulator)
// After installation the dynamic calls below invoke the original factories.
@available(iOS 17, *)
private extension WKWebsiteDataStore {
    @objc dynamic class func proxyRelayKit_nonPersistent() -> WKWebsiteDataStore {
        let store = proxyRelayKit_nonPersistent()
        store.proxyConfigurations = NWParameters.PrivacyContext.default.proxyConfigurations
        return store
    }

    @objc dynamic class func proxyRelayKit_dataStore(forIdentifier identifier: UUID) -> WKWebsiteDataStore {
        let store = proxyRelayKit_dataStore(forIdentifier: identifier)
        // Reconfiguring a reused store can interrupt a load in progress.
        if store.proxyConfigurations.isEmpty {
            store.proxyConfigurations = NWParameters.PrivacyContext.default.proxyConfigurations
        }
        return store
    }
}

@available(iOS 17, *)
private extension URLSessionConfiguration {
    @objc dynamic class func proxyRelayKit_background(withIdentifier identifier: String) -> URLSessionConfiguration {
        let configuration = proxyRelayKit_background(withIdentifier: identifier)
        // The background transfer process does not inherit the app's privacy context.
        if let port = SimulatorProxy.httpPort {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesProxyAutoConfigEnable as String: 1,
                kCFNetworkProxiesProxyAutoConfigJavaScript as String: """
                    function FindProxyForURL(url, host) { return 'PROXY 127.0.0.1:\(port.rawValue); DIRECT'; }
                    """
            ]
        }
        return configuration
    }
}
#endif
