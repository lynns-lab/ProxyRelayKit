import AppKit

enum RelayController {
    enum Action: String { case setup, status, teardown }

    @MainActor
    private static func openProxyman(enableMCP: Bool) async throws -> (app: URL, launched: Bool) {
        let workspace = NSWorkspace.shared
        let running = ProxymanAgent.runningApp
        guard let url = running ?? workspace.urlForApplication(withBundleIdentifier: "com.proxyman.NSProxy") else {
            throw RelayError(message: "Proxyman is not installed.")
        }
        if running == nil {
            // Proxyman may override a different system proxy as soon as it starts.
            try await MacProxyStatus(relay: RelaySnapshot.read(), tools: nil).checkSetup()
            try ProxymanAgent.validateApplication(at: url)
        }
        if enableMCP {
            let result = try await ProxymanAgent.runCLI(in: url, arguments: ["mcp", "on"], timeout: .seconds(10))
            guard result.exitCode == 0 else { throw RelayError(message: "Could not enable the Proxyman MCP server.") }
        }
        if running == nil {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            _ = try await workspace.openApplication(at: url, configuration: config)
            return (url, true)
        }
        return (url, false)
    }

    @concurrent
    static func manage(_ action: Action, enableMCP: Bool = false) async throws -> MacProxyStatus {
        if action == .status {
            let initial = await RelaySnapshot.read()
            guard let app = ProxymanAgent.runningApp else {
                return try MacProxyStatus(relay: initial, tools: nil)
            }
            let bridge = try ProxymanBridge(app: app)
            defer { bridge.close() }
            return try MacProxyStatus(relay: initial, tools: bridge.call)
        }
        return try await ProxymanAgent.registration.withLock {
            if action == .teardown {
                guard let app = ProxymanAgent.runningApp else {
                    let current = try await MacProxyStatus(relay: RelaySnapshot.read(), tools: nil)
                    if try !current.shouldRemoveRelay(ProxymanAgent.registration) {
                        return current
                    }
                    throw RelayError(message: "Open Proxyman before removing the relay.")
                }
                return try await configure(action, app: app, starting: false)
            }
            try ProxymanAgent.registration.checkPortOwnership()
            let (app, launched) = try await openProxyman(enableMCP: enableMCP)
            do {
                if launched { try await disableLaunchProxy(in: app) }
                return try await configure(action, app: app, starting: launched || enableMCP, launched: launched)
            } catch {
                // A normal Proxyman launch can enable the system proxy even when MCP is unavailable.
                let failure = error
                if launched {
                    do { try await disableLaunchProxy(in: app) }
                    catch {
                        throw RelayError(message: "\(failure.localizedDescription) \(error.localizedDescription)")
                    }
                }
                if enableMCP { throw RelayError(message: "\(failure.localizedDescription) The MCP server is still enabled.") }
                throw failure
            }
        }
    }

    private static func disableLaunchProxy(in app: URL) async throws {
        guard await RelaySnapshot.read().systemProxy == true else { return }
        let result = try await ProxymanAgent.runCLI(in: app, arguments: ["proxy", "off"], timeout: .seconds(10))
        try result.requireSuccess("Could not turn the Mac system proxy back off.")
    }

    private static func configure(_ action: Action, app: URL, starting: Bool, launched: Bool = false) async throws -> MacProxyStatus {
        let bridge = try ProxymanBridge(app: app)
        defer { bridge.close() }
        let deadline = ContinuousClock.now + .seconds(15)
        func read() async throws -> MacProxyStatus {
            let snapshot = await RelaySnapshot.read(checkCertificate: action != .teardown)
            return try MacProxyStatus(relay: snapshot, tools: bridge.call)
        }
        var current: MacProxyStatus
        while true {
            do { current = try await read(); break }
            catch {
                guard starting && ContinuousClock.now < deadline else { throw error }
                if launched { try await disableLaunchProxy(in: app) }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        return try await configureRelay(current, registration: ProxymanAgent.registration,
                                        removing: action == .teardown, read: read) { name, values in
            try bridge.call(name, values)
        }
    }

    static func configureRelay(
        _ initial: MacProxyStatus, registration: ProxymanAgent.Registration, removing: Bool,
        read: () async throws -> MacProxyStatus, write: (String, [String: Any]) throws -> Void
    ) async throws -> MacProxyStatus {
        var current = initial
        var changes = [String]()
        var rollbackRegistration = false
        do {
            if removing {
                guard try current.shouldRemoveRelay(registration) else { return current }
                current = try await read()
                guard current.externalProxy == initial.externalProxy else {
                    throw RelayError(message: "External Proxy changed while checking the relay. Review the settings and try again.")
                }
                if current.usesRelay {
                    try write("set_external_proxy", [
                        "kind": "socks", "enabled": false, "is_feature_enabled": false
                    ])
                    changes.append("External Proxy")
                    current = try await read()
                    guard current.externalProxy == .inactive else {
                        throw RelayError(message: "Could not confirm that External Proxy is off. The relay is still installed.")
                    }
                }
                try await registration.update(false)
                changes.append("LaunchAgent")
                return try await read()
            }
            let loaded = try registration.isLoaded()
            if !loaded { try registration.checkPort() }
            try current.configureSystemProxy { name, values in
                try write(name, values)
                changes.append(name)
            }
            if !changes.isEmpty { current = try await read() }
            let deadline = ContinuousClock.now + .seconds(15)
            let installed = initial.registered && loaded && registration.hasCurrentBuild
            func waitForChange() async throws -> MacProxyStatus {
                guard ContinuousClock.now < deadline else {
                    throw RelayError(message: "Relay startup timed out. Check \(registration.logURL.path).")
                }
                try await Task.sleep(for: .milliseconds(250))
                return try await read()
            }
            try current.checkSystemProxyOff()
            while installed && !current.relayListening && !current.needsRefresh {
                current = try await waitForChange()
                try current.checkSystemProxyOff()
            }
            if !installed || current.needsRefresh {
                try await registration.update(true) {
                    current = try await read()
                    var restarted = false
                    while !current.relayListening {
                        try current.checkSystemProxyOff()
                        if current.needsRefresh && !restarted {
                            try registration.restart()
                            restarted = true
                        }
                        current = try await waitForChange()
                    }
                    try current.checkSystemProxyOff()
                }
                rollbackRegistration = !loaded
                changes.append("LaunchAgent")
            }
            if current.ready { return current }
            var writingRoute = false
            do {
                try await current.configureRoute(read: read) { name, values in
                    writingRoute = name == "set_external_proxy"
                    try write(name, values)
                    changes.append(name)
                }
            } catch {
                // A timeout may occur before a pending write takes effect.
                if rollbackRegistration && writingRoute {
                    rollbackRegistration = false
                    if (error as? POSIXError)?.code != .ETIMEDOUT {
                        let failure = error
                        do { rollbackRegistration = try await read().routeDisabled }
                        catch {
                            throw RelayError(message: "\(failure.localizedDescription) Could not recheck External Proxy. \(error.localizedDescription)")
                        }
                    }
                }
                throw error
            }
            // Keep a listener for an uncertain write, but undo a confirmed failure.
            let newRegistration = rollbackRegistration
            rollbackRegistration = false
            let result = try await read()
            guard result.ready else {
                if result.routeDisabled {
                    rollbackRegistration = newRegistration
                    changes.removeAll { $0 == "set_external_proxy" }
                }
                throw RelayError(message: "Could not verify the connection. Run proxyrelay status --json to check the settings.")
            }
            return result
        } catch {
            if rollbackRegistration {
                let failure = error
                do {
                    if initial.registered {
                        try registration.stop()
                    } else {
                        try await registration.update(false)
                    }
                    changes.removeAll { $0 == "LaunchAgent" }
                } catch {
                    throw RelayError(message: "\(failure.localizedDescription) Could not remove the new relay. \(error.localizedDescription) Changes applied: \(changes.joined(separator: ", "))")
                }
            }
            if changes.isEmpty { throw error }
            throw RelayError(message: "\(error.localizedDescription) Changes applied: \(changes.joined(separator: ", "))")
        }
    }
}
