import AppKit

enum RelayController {
    enum Action: String { case setup, status, teardown }

    // A later status check can replace an initial read failure, but cannot
    // confirm the result of a write, a rollback, or a failed cleanup.
    final class StatusReadError: LocalizedError {
        let cause: Error
        init(cause: Error) { self.cause = cause }
        var errorDescription: String? { cause.localizedDescription }
    }

    private static func readBeforeChange<T>(_ read: () throws -> T) throws -> T {
        do { return try read() }
        catch { throw StatusReadError(cause: error) }
    }

    @concurrent
    private static func openProxyman(enableMCP: Bool) async throws -> (app: URL, launched: Bool) {
        let workspace = NSWorkspace.shared
        let running = ProxymanAgent.runningApp
        guard let url = running ?? workspace.urlForApplication(withBundleIdentifier: "com.proxyman.NSProxy") else {
            throw RelayError(localized: "Proxyman is not installed.")
        }
        if running == nil {
            // Proxyman may override a different system proxy as soon as it starts.
            try await MacProxyStatus(relay: RelaySnapshot.read(), tools: nil).checkSetup()
            try ProxymanAgent.validateApplication(at: url)
        }
        if enableMCP {
            let result = try await ProxymanAgent.runCLI(in: url, arguments: ["mcp", "on"], timeout: .seconds(10))
            guard result.exitCode == 0 else { throw RelayError(localized: "Could not enable the Proxyman MCP server.") }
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
    static func openExternalProxySettings() async throws {
        guard let app = ProxymanAgent.runningApp else {
            throw RelayError(localized: "Open Proxyman and try again.")
        }
        let result = try await ProxymanAgent.runCLI(
            in: app, arguments: ["external-proxy", "open"], timeout: .seconds(10)
        )
        try result.requireSuccess(String(localized: "Could not open External Proxy settings."))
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
                    throw RelayError(localized: "Open Proxyman before removing the relay.")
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
                if enableMCP { throw failureAfterEnablingMCP(failure) }
                throw failure
            }
        }
    }

    static func failureAfterEnablingMCP(_ failure: Error) -> Error {
        let message = RelayError(localized: "\(failure.localizedDescription) The MCP server is still enabled.")
        if failure is StatusReadError { return StatusReadError(cause: message) }
        return message
    }

    private static func disableLaunchProxy(in app: URL) async throws {
        guard await RelaySnapshot.read().systemProxy == true else { return }
        let result = try await ProxymanAgent.runCLI(in: app, arguments: ["proxy", "off"], timeout: .seconds(10))
        try result.requireSuccess(String(localized: "Could not turn the Mac system proxy back off."))
    }

    private static func configure(_ action: Action, app: URL, starting: Bool, launched: Bool = false) async throws -> MacProxyStatus {
        let bridge = try readBeforeChange { try ProxymanBridge(app: app) }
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
                guard starting && ContinuousClock.now < deadline else { throw StatusReadError(cause: error) }
                if launched { try await disableLaunchProxy(in: app) }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        return try await configureRelay(current, registration: ProxymanAgent.registration,
                                        removing: action == .teardown, read: read) { name, values in
            try bridge.call(name, values)
        }
    }

    struct UnconfirmedRoute: LocalizedError {
        let cause: Error
        var errorDescription: String? {
            String(localized: "Could not confirm the External Proxy change. \(cause.localizedDescription)")
        }
    }

    @concurrent
    static func targetsManualRelay() async throws -> Bool {
        guard let app = ProxymanAgent.runningApp else {
            throw RelayError(localized: "Open Proxyman to check its saved External Proxy settings.")
        }
        let bridge = try ProxymanBridge(app: app)
        defer { bridge.close() }
        return try MacProxyStatus.Route.targetsManualRelay(bridge.call("get_external_proxy"))
    }

    @concurrent
    static func setManualRoute(enabled: Bool) async throws {
        guard let app = ProxymanAgent.runningApp else {
            throw RelayError(localized: "Open Proxyman and try again.")
        }
        try await ProxymanAgent.registration.withLock {
            let bridge = try readBeforeChange { try ProxymanBridge(app: app) }
            defer { bridge.close() }
            try configureManualRoute(enabled: enabled, call: bridge.call)
        }
    }

    static func configureManualRoute(
        enabled: Bool, call: (String, [String: Any]) throws -> [String: Any]
    ) throws {
        typealias Route = MacProxyStatus.Route
        func read() throws -> Route {
            let external = try call("get_external_proxy", [:])
            let settings = try Route.read(external)
            return settings.route
        }
        let current = try readBeforeChange { try read() }
        guard current != .conflict else {
            throw RelayError(localized: "Another External Proxy configuration is in use. Review it in Proxyman.")
        }
        let destination: Route = enabled ? .proxyRelay : .inactive
        guard current != destination else { return }
        do {
            _ = try call("set_external_proxy", Route.settings(enabled: enabled))
            guard try read() == destination else {
                throw RelayError(localized: "Check the SOCKS settings in Proxyman.")
            }
        } catch {
            // Proxyman can save the route before it acknowledges the write.
            throw UnconfirmedRoute(cause: error)
        }
    }

    static func configureRelay(
        _ initial: MacProxyStatus, registration: ProxymanAgent.Registration, removing: Bool,
        read: () async throws -> MacProxyStatus, write: (String, [String: Any]) throws -> Void
    ) async throws -> MacProxyStatus {
        var current = initial
        var changes = [String]()
        do {
            if removing {
                guard try current.shouldRemoveRelay(registration) else { return current }
                current = try await read()
                guard current.externalProxy == initial.externalProxy else {
                    throw RelayError(localized: "External Proxy changed while checking the relay. Review the settings and try again.")
                }
                if current.usesRelay {
                    try write("set_external_proxy", MacProxyStatus.Route.settings(enabled: false))
                    changes.append("External Proxy")
                    current = try await read()
                    guard current.externalProxy == .inactive else {
                        throw RelayError(localized: "Could not confirm that External Proxy is off. The relay is still installed.")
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
            let installed = try initial.registered && loaded && registration.isCurrent()
            func waitForChange() async throws -> MacProxyStatus {
                guard ContinuousClock.now < deadline else {
                    throw RelayError(localized: "Relay startup timed out. Check \(registration.logURL.path).")
                }
                try await Task.sleep(for: .milliseconds(250))
                return try await read()
            }
            try current.checkSystemProxyOff()
            if installed && !current.relayListening && !current.needsRefresh {
                current = try await waitForChange()
                try current.checkSystemProxyOff()
            }
            var pendingError: Error?
            func finishSetup() async throws {
                guard !current.ready else { return }
                var attemptedWrite = false
                do {
                    try await current.configureRoute(read: read) { name, values in
                        attemptedWrite = true
                        try write(name, values)
                        changes.append(name)
                    }
                } catch {
                    guard attemptedWrite else { throw error }
                    // A timed-out write can still reach Proxyman. Keep its destination
                    // available unless we can confirm the route is disabled.
                    if (error as? POSIXError)?.code == .ETIMEDOUT {
                        pendingError = error
                        return
                    }
                    let original = error
                    do { current = try await read() }
                    catch {
                        pendingError = RelayError(localized: "\(original.localizedDescription) Could not recheck External Proxy. \(error.localizedDescription)")
                        return
                    }
                    if current.targetsRelay == false { throw original }
                    pendingError = original
                    return
                }
                do { current = try await read() }
                catch {
                    pendingError = error
                    return
                }
                guard !current.ready else { return }
                let failure = RelayError(localized: "Could not verify the connection. Run proxyrelay status --json to check the settings.")
                if current.targetsRelay == false {
                    changes.removeAll { $0 == "set_external_proxy" }
                    throw failure
                }
                pendingError = failure
            }
            if !installed || !current.relayListening {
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
                    try await finishSetup()
                }
                changes.append("LaunchAgent")
            } else {
                try await finishSetup()
            }
            if let pendingError { throw pendingError }
            return current
        } catch {
            if changes.isEmpty { throw error }
            throw RelayError(localized: "\(error.localizedDescription) Changes applied: \(changes.joined(separator: ", "))")
        }
    }
}
