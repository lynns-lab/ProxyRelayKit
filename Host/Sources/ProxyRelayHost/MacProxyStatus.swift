import Foundation
import Network
@_spi(ProxyRelayHost) import ProxyRelayKit
import SystemConfiguration

struct RelaySnapshot: Equatable {
    var registered = false
    var proxymanRunning = false
    var port: UInt16?
    var systemProxy: Bool?
    var certificateChanged = false
    var error: String?

    @concurrent
    static func read(checkCertificate: Bool = true) async -> Self {
        var result = Self()
        result.proxymanRunning = ProxymanAgent.runningApp != nil
        result.registered = FileManager.default.fileExists(atPath: ProxymanAgent.registration.plist.path)
        do {
            if let published = try RelaySettings.current(at: ProxymanAgent.settingsURL) {
                result.port = published.port
                if checkCertificate && result.proxymanRunning {
                    result.certificateChanged = try published != ProxymanAgent.readSettings(port: published.port)
                }
            }
        } catch {
            result.error = error.localizedDescription
        }
        if let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] {
            let keys = [kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesSOCKSEnable,
                        kSCPropNetProxiesProxyAutoConfigEnable, kSCPropNetProxiesProxyAutoDiscoveryEnable]
            result.systemProxy = keys.contains { (proxies[$0 as String] as? NSNumber)?.boolValue == true }
        }
        return result
    }
}

struct MacProxyStatus: Encodable {
    enum Route: String, Encodable {
        case inactive, paused, proxyRelay, conflict

        static func settings(enabled: Bool) -> [String: Any] {
            var settings: [String: Any] = ["kind": "socks", "enabled": enabled, "is_feature_enabled": enabled]
            if enabled {
                settings["host"] = "127.0.0.1"
                settings["port"] = Int(IPv4Proxy.port.rawValue)
            }
            return settings
        }

        static func read(_ external: [String: Any]) throws -> (route: Route, targetsRelay: Bool, conflictingSOCKSHost: String?) {
            guard let enabled = external["is_enabled"] as? Bool,
                  let include = external["include_host"] as? String,
                  let bypass = external["bypass_host"] as? String else {
                throw RelayError(localized: "Could not read the External Proxy settings from Proxyman.")
            }
            // Proxyman returns JSON null for profiles that have never been configured.
            let other = ["http", "https", "pac"].contains { key in
                if external[key] is NSNull { return false }
                return (external[key] as? [String: Any])?["isEnabled"] as? Bool != false
            }
            let conflict = other || !include.isEmpty || !bypass.isEmpty
            if external["socks"] is NSNull {
                return (conflict ? .conflict : .inactive, false, nil)
            }
            guard let socks = external["socks"] as? [String: Any],
                  let active = socks["isEnabled"] as? Bool,
                  let auth = socks["isRequireAuth"] as? Bool,
                  let host = socks["host"] as? String, let port = socks["port"] as? Int else {
                throw RelayError(localized: "Could not read the External Proxy settings from Proxyman.")
            }
            let relayPort = port == Int(IPv4Proxy.port.rawValue)
            let ours = host == "127.0.0.1" && relayPort
            // Even an inactive profile may hold settings we cannot recover from a redacted response.
            if conflict || auth || (!host.isEmpty && !ours) {
                return (.conflict, enabled && active && ours, enabled && active && relayPort ? host : nil)
            }
            if active && ours { return (enabled ? .proxyRelay : .paused, enabled, nil) }
            return (.inactive, false, nil)
        }

        // Only the exact SOCKS configuration can be disconnected automatically.
        // Another hostname may reach this listener through Proxyman’s own resolver.
        static func targetsManualRelay(_ external: [String: Any]) throws -> Bool {
            let settings = try read(external)
            guard let host = settings.conflictingSOCKSHost else { return settings.targetsRelay }
            let ipv6 = IPv6Address(host)
            if let ipv6, !ipv6.isIPv4Mapped { return false }
            // macOS can connect an unspecified IPv4 destination to the loopback listener.
            if let address = IPv4Address(host) ?? ipv6?.asIPv4,
               address.rawValue != IPv4Address.loopback.rawValue, address.rawValue != IPv4Address.any.rawValue {
                return false
            }
            throw RelayError(localized: "Another SOCKS configuration uses the relay port. Disconnect it in Proxyman before stopping.")
        }
    }

    let registered: Bool
    let proxymanRunning: Bool
    let proxymanPort: UInt16?
    let publishedProxymanPort: UInt16?
    let certificateChanged: Bool
    let relayPort: UInt16?
    let systemProxy: Bool?
    let proxymanSystemProxy: Bool?
    let overrideAtLaunch: Bool?
    let externalProxy: Route?
    let targetsRelay: Bool?
    var relayListening: Bool {
        registered && proxymanRunning && !certificateChanged && proxymanPort != nil && publishedProxymanPort == proxymanPort
    }

    var needsRefresh: Bool {
        certificateChanged || (publishedProxymanPort != nil && proxymanPort != nil && publishedProxymanPort != proxymanPort)
    }

    private(set) var ready = false

    init(relay: RelaySnapshot, tools: ((String, [String: Any]) throws -> [String: Any])?) throws {
        if let error = relay.error { throw RelayError(message: error) }
        registered = relay.registered
        proxymanRunning = relay.proxymanRunning
        systemProxy = relay.systemProxy
        publishedProxymanPort = relay.port
        certificateChanged = relay.certificateChanged
        relayPort = relay.port == nil ? nil : IPv4Proxy.port.rawValue
        guard let tools else {
            proxymanPort = nil
            proxymanSystemProxy = nil
            overrideAtLaunch = nil
            externalProxy = nil
            targetsRelay = nil
            return
        }
        let proxy = try tools("get_proxy_status", [:])
        let key = "proxy.override_system_proxy_at_launch"
        let preferences = try tools("get_settings", ["keys": [key]])
        guard let enabled = proxy["systemProxyEnabled"] as? Bool,
              let settings = preferences["settings"] as? [[String: Any]],
              let auto = settings.first(where: { $0["key"] as? String == key })?["value"] as? Bool else {
            throw RelayError(localized: "Could not read the proxy settings from Proxyman.")
        }
        proxymanPort = try ProxymanAgent.ProxyHost(status: proxy)?.port
        proxymanSystemProxy = enabled
        overrideAtLaunch = auto
        let route = try Route.read(tools("get_external_proxy", [:]))
        externalProxy = route.route
        targetsRelay = route.targetsRelay
        ready = relayListening && systemProxyOff && externalProxy == .proxyRelay
    }

    var systemProxyOff: Bool {
        systemProxy == false && proxymanSystemProxy == false && overrideAtLaunch == false
    }

    var needsProxyChange: Bool {
        proxymanSystemProxy == true || overrideAtLaunch == true
    }

    private var setupBlocker: RelayError? {
        if externalProxy == .conflict {
            return RelayError(localized: "Proxyman already has a different External Proxy configuration. Resolve the conflict before setting up the relay.")
        }
        guard systemProxy == false || proxymanSystemProxy == true else {
            if systemProxy == true {
                return RelayError(localized: "Automatic relay requires the Mac system proxy to be off. Check Network in System Settings. Leave any proxy required by your VPN or organization on.")
            }
            return RelayError(localized: "Could not confirm that the Mac system proxy is off.")
        }
        return nil
    }

    var setupWarning: String? {
        if let setupBlocker { return setupBlocker.message }
        if proxymanRunning && proxymanPort == nil {
            return String(localized: "Proxyman is not listening. Check the proxy port in Proxyman.")
        }
        return nil
    }

    func checkSetup() throws {
        if let setupBlocker { throw setupBlocker }
    }

    var usesRelay: Bool { externalProxy == .proxyRelay || externalProxy == .paused }

    func shouldRemoveRelay(_ registration: ProxymanAgent.Registration) throws -> Bool {
        // Another service can use the same SOCKS endpoint when ProxyRelay isn't installed.
        guard try registered || registration.isLoaded() else { return false }
        guard externalProxy != .conflict else {
            throw RelayError(localized: "A different External Proxy configuration is in use. Resolve the conflict before removing the relay.")
        }
        if usesRelay { try registration.checkPortOwnership() }
        return true
    }

    func checkSystemProxyOff() throws {
        try checkSetup()
        guard systemProxyOff else {
            throw RelayError(localized: "Could not confirm that the Mac system proxy and Proxyman’s launch override are off.")
        }
    }

    private func checkListener() throws {
        try checkSystemProxyOff()
        guard relayListening else {
            throw RelayError(localized: "Proxyman or the relay is not listening.")
        }
    }

    func configureSystemProxy(_ write: (String, [String: Any]) throws -> Void) throws {
        try checkSetup()
        if proxymanSystemProxy == true { try write("set_system_proxy", ["enabled": false]) }
        if overrideAtLaunch == true {
            try write("update_settings", ["settings": ["proxy.override_system_proxy_at_launch": false]])
        }
    }

    func configureRoute(read: () async throws -> MacProxyStatus, write: (String, [String: Any]) throws -> Void) async throws {
        try checkListener()
        if externalProxy != .proxyRelay {
            let latest = try await read()
            try latest.checkListener()
            guard latest.externalProxy != .proxyRelay else { return }
            try write("set_external_proxy", Route.settings(enabled: true))
        }
    }
}
