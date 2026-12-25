import Darwin
import Foundation
import Network
import Observation
import Synchronization
import Testing
@_spi(ProxyRelayHost) import ProxyRelayKit
@_spi(AppBootstrap) @testable import ProxyRelayHost

@Suite(.serialized)
struct RelayControllerTests {
    @Test
    func concurrentRegistrationLeavesTheCurrentJobAlone() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let commands = FailedRegistrationCommands(updating: true)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        )
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }
        let directory = open(registration.folder.path, O_RDONLY | O_DIRECTORY)
        try #require(directory >= 0)
        defer { close(directory) }
        try #require(flock(directory, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: RelayError.self) { try await registration.setEnabled(false) }
        #expect(commands.calls.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [false, true])
    func failedRegistrationRestoresPreviousInstallation(updating: Bool) async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let commands = FailedRegistrationCommands(updating: updating)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        ) {
            try IPv4Proxy.checkAvailable(on: .any)
        }
        let manager = FileManager.default
        let previousBinary = Data("previous relay".utf8)
        let previousJob = Data("previous plist".utf8)
        if updating {
            try manager.createDirectory(at: registration.bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createDirectory(at: registration.plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try previousBinary.write(to: registration.bundle)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: registration.bundle.path)
            try previousJob.write(to: registration.plist)
        }

        await #expect(throws: RelayError.self) { try await registration.setEnabled(true) }
        if updating {
            #expect(try Data(contentsOf: registration.bundle) == previousBinary)
            let job = try PropertyListSerialization.propertyList(from: Data(contentsOf: registration.plist), format: nil)
            #expect((job as? [String: Any])?["ProgramArguments"] as? [String] == [registration.bundle.path])
            #expect(manager.isExecutableFile(atPath: registration.bundle.path))
            #expect(commands.calls.withLock { $0 } == ["print", "bootout", "bootstrap", "print", "bootstrap"])
        } else {
            #expect(!manager.fileExists(atPath: registration.plist.path))
            #expect(!manager.fileExists(atPath: registration.bundle.path))
            #expect(commands.calls.withLock { $0 } == ["print", "bootstrap", "print"])
        }
        try manager.removeItem(at: library)
    }

    @Test
    func readOnlyLaunchAgentsDirectoryDoesNotPreventRestartingPreviousJob() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let commands = FailedRegistrationCommands(updating: true, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        )
        let jobs = registration.plist.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: jobs, withIntermediateDirectories: true)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: jobs.path)
            try? manager.removeItem(at: library)
        }
        try Data("original".utf8).write(to: registration.plist)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: jobs.path)
        await #expect(throws: CocoaError.self) { try await registration.setEnabled(false) }
        #expect(commands.calls.withLock { $0 } == ["print", "bootout", "bootstrap"])
        #expect(try Data(contentsOf: registration.plist) == Data("original".utf8))
    }

    @Test
    func timedOutRemovalRestartsTheAgentOnlyIfUnloaded() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }
        for unloaded in [false, true] {
            let commands = FailedRegistrationCommands(updating: true, timedOutRemoval: unloaded)
            let registration = ProxymanAgent.Registration(
                library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
            )
            try FileManager.default.createDirectory(at: registration.plist.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("original".utf8).write(to: registration.plist)
            await #expect(throws: POSIXError(.ETIMEDOUT)) { try await registration.setEnabled(false) }
            let expected = ["print", "bootout", "print"] + (unloaded ? ["bootstrap"] : [])
            #expect(commands.calls.withLock { $0 } == expected)
            #expect(try Data(contentsOf: registration.plist) == Data("original".utf8))
        }
    }

    @Test
    func publishedSettingsExpireWhenTheListenerReleasesTheFile() throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let settings = RelaySettings(port: 9091, certificate: Data([1, 2]))
        let writer = try ProxymanAgent.publish(settings, at: url)
        #expect(try RelaySettings.current(at: url)?.port == 9091)
        try writer.close()
        #expect(try RelaySettings.current(at: url) == nil)
        try FileManager.default.removeItem(at: url)
    }

    enum FileChange: CaseIterable { case removed, replaced, truncated }

    @Test(arguments: FileChange.allCases)
    func runningSessionRepublishesSettingsAndExpiresOnQuit(change: FileChange) throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = RelaySettings(port: 9090, certificate: Data([1]))
        var publication = ProxymanAgent.Publication(url: url)
        try publication.refresh(settings)
        try publication.refresh(settings)
        switch change {
        case .removed:
            try FileManager.default.removeItem(at: url)
        case .replaced:
            try Data(contentsOf: url).write(to: url, options: .atomic)
        case .truncated:
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: 0)
            try file.close()
        }
        try publication.refresh(settings)
        #expect(try RelaySettings.current(at: url) == settings)
        let changed = RelaySettings(port: 9091, certificate: Data([2]))
        try publication.refresh(changed)
        #expect(try RelaySettings.current(at: url) == changed)
        try publication.refresh(nil)
        #expect(try RelaySettings.current(at: url) == nil)
    }

    @Test
    func onlyAnActiveListenerCanAdvertiseItsPortAndLocalAccessIsSimulatorOnly() throws {
        var status: [String: Any] = ["proxyListening": false, "port": 9090, "listenOnLocalhostOnly": true]
        #expect(try ProxymanAgent.ProxyHost(status: status) == nil)
        status["proxyListening"] = true
        status["livePort"] = 9091 as NSNumber
        let local = try #require(try ProxymanAgent.ProxyHost(status: status))
        #expect(local.port == 9091)
        #expect(throws: RelayError.self) { _ = try local.forDevices() }
        status["listenOnLocalhostOnly"] = false
        #expect(try ProxymanAgent.ProxyHost(status: status)?.forDevices().port == 9091)
    }

    private func proxyStatus(host: String = "", publishedPort: UInt16? = 9090,
                             systemProxy: Bool = false, override: Bool = false,
                             registered: Bool = true, paused: Bool = false, listening: Bool = true,
                             overrideAtLaunch: Bool? = nil, certificateChanged: Bool = false,
                             external: [String: Any]? = nil) throws -> MacProxyStatus {
        let relay = RelaySnapshot(registered: registered, proxymanRunning: true, port: publishedPort, systemProxy: systemProxy,
                                  certificateChanged: certificateChanged)
        return try MacProxyStatus(relay: relay) { name, _ in
            switch name {
            case "get_proxy_status":
                return ["proxyListening": listening, "livePort": 9090 as NSNumber, "listenOnLocalhostOnly": false, "systemProxyEnabled": override]
            case "get_settings":
                return ["settings": [["key": "proxy.override_system_proxy_at_launch", "value": overrideAtLaunch ?? override]]]
            case "get_external_proxy":
                return external ?? externalProxy(host: host, paused: paused)
            default:
                throw RelayError(message: name)
            }
        }
    }

    private func externalProxy(host: String, paused: Bool = false) -> [String: Any] {
        let disabled = ["isEnabled": false]
        return [
            "is_enabled": !host.isEmpty && !paused, "include_host": "", "bypass_host": "",
            "http": disabled, "https": disabled, "pac": disabled,
            "socks": ["isEnabled": !host.isEmpty, "isRequireAuth": false, "host": host, "port": 19080]
        ]
    }

    @Test
    func unconfiguredProxyProfilesAllowStatusAndManualRouting() throws {
        var external = externalProxy(host: "")
        for key in ["http", "https", "pac", "socks"] { external[key] = NSNull() }
        let status = try proxyStatus(publishedPort: nil, systemProxy: true, override: true,
                                     registered: false, external: external)
        #expect(status.proxymanPort == 9090)
        #expect(status.externalProxy == .inactive)
        #expect(!status.ready)
        try status.checkSetup()
        #expect(try !MacProxyStatus.Route.targetsManualRelay(external))

        try RelayController.configureManualRoute(enabled: true) { name, arguments in
            if name == "get_external_proxy" { return external }
            #expect(name == "set_external_proxy")
            let host = try #require(arguments["host"] as? String)
            external["socks"] = externalProxy(host: host)["socks"]
            external["is_enabled"] = true
            return [:]
        }
        #expect(try proxyStatus(external: external).ready)
        #expect(try MacProxyStatus.Route.targetsManualRelay(external))
    }

    @Test
    func unconfiguredSOCKSDoesNotHideOtherSettings() throws {
        var external = externalProxy(host: "")
        external["socks"] = NSNull()
        external["http"] = ["isEnabled": true]
        #expect(try proxyStatus(external: external).externalProxy == .conflict)
        external["http"] = NSNull()
        external["bypass_host"] = "example.org"
        #expect(try proxyStatus(external: external).externalProxy == .conflict)
        external["bypass_host"] = ""
        external["socks"] = [:] as [String: Any]
        #expect(throws: RelayError.self) { try proxyStatus(external: external) }
        external["socks"] = nil
        #expect(throws: RelayError.self) { try proxyStatus(external: external) }
    }

    @Test
    func statusExplainsHowToSetUpProxymanWithoutEnablingTheMacProxy() throws {
        let firstRun = try proxyStatus(publishedPort: nil, systemProxy: true, override: true, registered: false)
        let report = ProxyRelayCLI.StatusReport(status: firstRun)
        let data = try JSONEncoder().encode(report)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["systemProxy"] as? Bool == true)
        #expect(json["overrideAtLaunch"] as? Bool == true)
        #expect(json["ready"] as? Bool == false)
        let guidance = try #require(json["guidance"] as? [String: String])
        #expect(guidance["nextStep"]?.contains("'setup'") == true)
        #expect(guidance["systemProxy"]?.contains("stay off") == true)
        #expect(guidance["capture"]?.contains("SimulatorProxy.install()") == true)
        #expect(guidance["capture"]?.contains("'devices'") == true)

        let launchOnly = try proxyStatus(host: "127.0.0.1", overrideAtLaunch: true)
        #expect(ProxyRelayCLI.Guidance(launchOnly).nextStep?.contains("'setup'") == true)
        let ready = try proxyStatus(host: "127.0.0.1")
        #expect(ProxyRelayCLI.Guidance(ready).nextStep == nil)
    }

    @Test
    func switchingToAutomaticRelayCoversTemporaryListenersBeforeAndAfterRouting() throws {
        for host in ["", "127.0.0.1"] {
            let temporary = try proxyStatus(host: host, publishedPort: nil, registered: false)
            let next = try #require(ProxyRelayCLI.Guidance(temporary).nextStep)
            #expect(next.contains("stop any temporary relay"))
            #expect(next.contains("'setup'"))
        }
    }

    @Test
    func statusDistinguishesAnIdleProxymanFromAStartingRelay() throws {
        let idle = try proxyStatus(publishedPort: nil, systemProxy: true, override: true,
                                   registered: false, listening: false)
        let checkPort = try #require(ProxyRelayCLI.Guidance(idle).nextStep)
        #expect(checkPort == String(localized: "Proxyman is not listening. Check the proxy port in Proxyman."))

        let starting = try proxyStatus(host: "127.0.0.1", publishedPort: nil)
        let retry = try #require(ProxyRelayCLI.Guidance(starting).nextStep)
        #expect(retry.contains("'status'"))
        #expect(retry.contains("'setup'"))
    }

    @Test
    func statusReportsSetupBlockersBeforeSuggestingChanges() throws {
        let other = try proxyStatus(systemProxy: true, overrideAtLaunch: true)
        let conflict = try proxyStatus(host: "proxy.example", systemProxy: true, override: true)
        let stopped = try MacProxyStatus(relay: RelaySnapshot(systemProxy: true), tools: nil)
        for status in [other, conflict, stopped] {
            let warning = try #require(status.setupWarning)
            #expect(ProxyRelayCLI.Guidance(status).nextStep == warning)
            #expect(throws: RelayError.self) {
                try status.configureSystemProxy { name, _ in Issue.record("Unexpected change: \(name)") }
            }
        }
    }

    @Test
    func setupRoutesOnlyProxymanAndRepeatsWithoutChanges() async throws {
        let initial = try proxyStatus(systemProxy: true, override: true)
        #expect(!initial.ready)
        var writes = [(String, [String: Any])]()
        let updated = try proxyStatus()
        try initial.configureSystemProxy { writes.append(($0, $1)) }
        try await updated.configureRoute(read: { updated }) { writes.append(($0, $1)) }
        try #require(writes.map(\.0) == ["set_system_proxy", "update_settings", "set_external_proxy"])
        #expect(writes[0].1["enabled"] as? Bool == false)
        #expect(writes[1].1["settings"] as? [String: Bool] == ["proxy.override_system_proxy_at_launch": false])
        let route = writes[2].1
        #expect(route["kind"] as? String == "socks")
        #expect(route["host"] as? String == "127.0.0.1")
        #expect(route["port"] as? Int == 19080)
        #expect(route["enabled"] as? Bool == true)
        #expect(route["is_feature_enabled"] as? Bool == true)
        let result = try proxyStatus(host: "127.0.0.1")
        #expect(result.ready)
        try result.configureSystemProxy { name, _ in Issue.record("Unexpected change: \(name)") }
        try await result.configureRoute(read: { result }) { name, _ in Issue.record("Unexpected change: \(name)") }
    }

    @Test
    func setupLeavesOtherProxiesAndUnavailableRelaysAlone() async throws {
        let cold = try MacProxyStatus(relay: RelaySnapshot(systemProxy: true), tools: nil)
        #expect(throws: RelayError.self) { try cold.checkSetup() }
        try MacProxyStatus(relay: RelaySnapshot(systemProxy: false), tools: nil).checkSetup()
        for status in try [proxyStatus(host: "proxy.example"), proxyStatus(systemProxy: true),
                           proxyStatus(publishedPort: nil), proxyStatus(publishedPort: 9091)] {
            #expect(!status.ready)
            await #expect(throws: RelayError.self) {
                try await status.configureRoute(read: { status }) { name, _ in Issue.record("Unexpected change: \(name)") }
            }
        }
    }

    @Test
    func wildcardListenerAlsoOccupiesTheLoopbackPort() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(listen(fd, 1) == 0)
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        try #require(result == 0 && address.sin_addr.s_addr == INADDR_ANY)
        let port = try #require(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        #expect(throws: RelayError.self) { try IPv4Proxy.checkAvailable(on: port) }
    }

    @Test
    func teardownChecksRegistrationAndTheSOCKSEntryIndependently() throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        var registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, runner: FailedRegistrationCommands(updating: false)
        ) {
            throw POSIXError(.EADDRINUSE)
        }
        let unregistered = try proxyStatus(host: "127.0.0.1", publishedPort: nil, registered: false)
        #expect(try !unregistered.shouldRemoveRelay(registration))
        let stale = try proxyStatus(host: "127.0.0.1", publishedPort: nil)
        #expect(throws: POSIXError(.EADDRINUSE)) { _ = try stale.shouldRemoveRelay(registration) }
        registration.runner = FailedRegistrationCommands(updating: true)
        registration.checkPort = { try IPv4Proxy.checkAvailable(on: .any) }
        #expect(try unregistered.shouldRemoveRelay(registration))
        let paused = try proxyStatus(host: "127.0.0.1", paused: true)
        #expect(!paused.ready)
        #expect(try paused.shouldRemoveRelay(registration))
        #expect(paused.usesRelay)
        let conflict = try proxyStatus(host: "proxy.example")
        #expect(throws: RelayError.self) { _ = try conflict.shouldRemoveRelay(registration) }
    }

    @Test(arguments: [false, true])
    func startupFailureOnlyRemovesNewRegistrations(installed: Bool) async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: false, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        ) {
            try IPv4Proxy.checkAvailable(on: .any)
        }
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        if installed { try await registration.setEnabled(true) }
        let initial = try proxyStatus(publishedPort: nil, registered: installed)
        await #expect(throws: POSIXError(.EIO)) {
            _ = try await RelayController.configureRelay(initial, registration: registration, removing: false,
                                                       read: { throw POSIXError(.EIO) },
                                                       write: { name, _ in Issue.record("Unexpected change: \(name)") })
        }
        #expect(FileManager.default.fileExists(atPath: registration.plist.path) == installed)
        #expect(FileManager.default.fileExists(atPath: registration.bundle.path) == installed)
        #expect(commands.calls.withLock { $0.contains("bootout") } == !installed)
    }

    @Test
    func setupRejectsAnUnrelatedApplicationBeforeLaunchingIt() {
        #expect(throws: RelayError.self) { try ProxymanAgent.validateApplication(at: Bundle.main.bundleURL) }
    }

    @Test
    func setupRollsBackIfAnotherRouteAppearsDuringStartup() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: false, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        ) {
            try IPv4Proxy.checkAvailable(on: .any)
        }
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        let initial = try proxyStatus(publishedPort: nil, registered: false)
        let conflict = try proxyStatus(host: "proxy.example")
        await #expect(throws: RelayError.self) {
            _ = try await RelayController.configureRelay(initial, registration: registration, removing: false,
                                                       read: { conflict },
                                                       write: { name, _ in Issue.record("Unexpected change: \(name)") })
        }
        #expect(commands.calls.withLock { $0.contains("bootout") })
        #expect(!FileManager.default.fileExists(atPath: registration.plist.path))
    }

    @Test(arguments: [false, true])
    func setupRestartsAStaleRelayOnceTheLivePortIsKnown(installed: Bool) async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: installed, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        ) {
            try IPv4Proxy.checkAvailable(on: .any)
        }
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        if installed {
            var installer = registration
            installer.runner = FailedRegistrationCommands(updating: false, failFirstBootstrap: false)
            try await installer.setEnabled(true)
        }
        let initial = try proxyStatus(publishedPort: installed ? 9091 : nil, registered: installed, listening: false)
        let stale = try proxyStatus(publishedPort: 9091)
        let ready = try proxyStatus(host: "127.0.0.1")
        let status = try await RelayController.configureRelay(initial, registration: registration, removing: false,
            read: { commands.calls.withLock { $0.contains("bootout") } ? ready : stale },
            write: { name, _ in Issue.record("Unexpected change: \(name)") })
        #expect(status.ready)
        #expect(commands.calls.withLock { $0.filter { $0 == "bootout" }.count } == 1)
    }

    @Test
    func listenerKeepsThePortClaimBetweenProxymanSessions() throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, runner: FailedRegistrationCommands(updating: true)
        ) { throw POSIXError(.EADDRINUSE) }
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: registration.plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: registration.plist)
        var claim = try registration.claimListener()
        try Data("new plist".utf8).write(to: registration.plist, options: .atomic)
        try registration.checkPortOwnership()
        try Data().write(to: registration.folder.appending(component: "Listener.lock"), options: .atomic)
        claim = try registration.claimListener(keeping: claim)
        try registration.checkPortOwnership()
        #expect(throws: POSIXError.self) { try registration.claimListener().close() }
        try claim.close()
        #expect(throws: POSIXError(.EADDRINUSE)) { try registration.checkPortOwnership() }
    }

    @Test(arguments: [false, true])
    func setupRefreshesTheCertificateOrInstalledBuildAtTheSamePort(certificateChanged: Bool) async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: true, failFirstBootstrap: false)
        let source = URL(filePath: "/bin/echo")
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: source, runner: commands
        )
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        var installer = registration
        installer.runner = FailedRegistrationCommands(updating: false, failFirstBootstrap: false)
        installer.checkPort = { try IPv4Proxy.checkAvailable(on: .any) }
        if !certificateChanged { installer.source = URL(filePath: "/bin/ls") }
        try await installer.setEnabled(true)
        let initial = try proxyStatus(host: "127.0.0.1", certificateChanged: certificateChanged)
        let ready = try proxyStatus(host: "127.0.0.1")
        for status in [initial, ready] {
            let result = try await RelayController.configureRelay(status, registration: registration, removing: false,
                read: { ready }, write: { name, _ in Issue.record("Unexpected change: \(name)") })
            #expect(result.ready)
            #expect(try registration.isCurrent())
        }
        #expect(commands.calls.withLock { $0.filter { $0 == "bootstrap" }.count } == 1)
        try Data("broken".utf8).write(to: registration.plist, options: .atomic)
        #expect(try !registration.isCurrent())
        _ = try await RelayController.configureRelay(ready, registration: registration, removing: false,
            read: { ready }, write: { _, _ in Issue.record("Unexpected route change") })
        #expect(try registration.isCurrent())
    }

    @Test
    func failedUpgradeRestoresThePreviousAgentAfterBootstrap() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: true, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        )
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        let oldBuild = Data("old build".utf8)
        try oldBuild.write(to: registration.bundle)
        let ready = try proxyStatus(host: "127.0.0.1")
        await #expect(throws: POSIXError(.EIO)) {
            _ = try await RelayController.configureRelay(ready, registration: registration, removing: false,
                read: { throw POSIXError(.EIO) }, write: { _, _ in Issue.record("Unexpected change") })
        }
        #expect(try Data(contentsOf: registration.bundle) == oldBuild)
        let job = try PropertyListSerialization.propertyList(from: Data(contentsOf: registration.plist), format: nil)
        let properties = try #require(job as? [String: Any])
        #expect(properties["ProgramArguments"] as? [String] == [registration.bundle.path])
        #expect(properties["EnvironmentVariables"] as? [String: String] == [ProxymanAgent.agentEnvironmentKey: "1"])
        #expect(commands.calls.withLock { $0.suffix(2) == ["bootout", "bootstrap"] })
    }

    @Test
    func removalPreservesAnotherListenersPublication() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, runner: FailedRegistrationCommands(updating: false)
        )
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        let settings = RelaySettings(port: 9090, certificate: Data([1]))
        let writer = try ProxymanAgent.publish(settings, at: registration.settingsURL)
        let status = try proxyStatus(host: "127.0.0.1")
        await #expect(throws: RelayError.self) {
            _ = try await RelayController.configureRelay(status, registration: registration, removing: true,
                read: { status }, write: { _, _ in Issue.record("Changed another listener's route") })
        }
        await #expect(throws: RelayError.self) { try await registration.setEnabled(false) }
        #expect(try RelaySettings.current(at: registration.settingsURL) == settings)
        try writer.close()
    }

    @Test
    func teardownPreservesARouteChangedDuringTheOwnershipCheck() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, runner: FailedRegistrationCommands(updating: false)
        ) {}
        let initial = try proxyStatus(host: "127.0.0.1")
        let changed = try proxyStatus(host: "proxy.example")
        await #expect(throws: RelayError.self) {
            _ = try await RelayController.configureRelay(initial, registration: registration, removing: true,
                read: { changed }, write: { _, _ in Issue.record("Changed a different proxy route") })
        }
    }

    @Test
    func setupChecksThePortBeforeChangingProxymanSettings() async throws {
        let status = try proxyStatus(publishedPort: nil, systemProxy: true, override: true, registered: false)
        let registration = ProxymanAgent.Registration(runner: FailedRegistrationCommands(updating: false)) {
            throw POSIXError(.EADDRINUSE)
        }
        await #expect(throws: POSIXError(.EADDRINUSE)) {
            _ = try await RelayController.configureRelay(status, registration: registration, removing: false,
                                                       read: { status },
                                                       write: { name, _ in Issue.record("Unexpected change: \(name)") })
        }
    }

    @Test
    func setupDisablesTheSystemProxyBeforeWaitingForTheRelay() async throws {
        let status = try proxyStatus(publishedPort: nil, systemProxy: true, override: true)
        let commands = FailedRegistrationCommands(updating: true)
        let registration = ProxymanAgent.Registration(runner: commands)
        var writes = [String]()
        await #expect(throws: POSIXError(.ETIMEDOUT)) {
            _ = try await RelayController.configureRelay(status, registration: registration, removing: false,
                                                       read: { status }) { name, _ in
                writes.append(name)
                if name == "set_system_proxy" { throw POSIXError(.ETIMEDOUT) }
            }
        }
        #expect(writes == ["set_system_proxy"])
        #expect(commands.calls.withLock { $0 } == ["print"])
    }

    @Test
    func setupRechecksTheRouteAfterChangingSystemSettings() async throws {
        let initial = try proxyStatus()
        for changed in try [proxyStatus(host: "proxy.example"), proxyStatus(overrideAtLaunch: true),
                            proxyStatus(systemProxy: true, override: true),
                            proxyStatus(systemProxy: false, override: true), proxyStatus(systemProxy: true)] {
            await #expect(throws: RelayError.self) {
                try await initial.configureRoute(read: { changed }) { name, _ in
                    Issue.record("Unexpected change: \(name)")
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func rejectedRouteLeavesAnUnloadedInstallationStopped(anotherProxy: Bool) async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: false, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        ) {}
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: registration.plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("unloaded".utf8)
        try original.write(to: registration.plist)
        try Data("previous agent".utf8).write(to: registration.bundle)
        let initial = try proxyStatus(publishedPort: nil)
        let inactive = try proxyStatus()
        let conflict = try proxyStatus(host: "other.example")
        var changed = false
        await #expect(throws: RelayError.self) {
            _ = try await RelayController.configureRelay(initial, registration: registration, removing: false,
                read: { changed ? conflict : inactive }, write: { _, _ in
                    changed = anotherProxy
                    throw RelayError(message: "Rejected")
                })
        }
        #expect(try !registration.isLoaded())
        #expect(try Data(contentsOf: registration.plist) == original)
        #expect(try Data(contentsOf: registration.bundle) == Data("previous agent".utf8))
    }

    enum RouteFailure: CaseIterable { case rejected, timeout, unchanged }

    @Test(arguments: RouteFailure.allCases, [false, true])
    func failedRouteWriteKeepsANewRelayOnlyIfTheOutcomeIsUncertain(failure: RouteFailure, paused: Bool) async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let commands = FailedRegistrationCommands(updating: false, failFirstBootstrap: false)
        let registration = ProxymanAgent.Registration(
            library: library, applicationSupport: library, source: URL(filePath: "/bin/echo"), runner: commands
        ) {
            try IPv4Proxy.checkAvailable(on: .any)
        }
        try FileManager.default.createDirectory(at: registration.folder, withIntermediateDirectories: true)
        let host = paused ? "127.0.0.1" : ""
        let initial = try proxyStatus(host: host, publishedPort: nil, registered: false, paused: paused)
        let inactive = try proxyStatus(host: host, paused: paused)
        await #expect(throws: RelayError.self) {
            _ = try await RelayController.configureRelay(initial, registration: registration, removing: false,
                                                       read: { inactive }) { name, _ in
                #expect(name == "set_external_proxy")
                switch failure {
                case .timeout: throw POSIXError(.ETIMEDOUT)
                case .rejected: throw RelayError(message: "Setting rejected")
                case .unchanged: return
                }
            }
        }
        #expect(commands.calls.withLock { $0.contains("bootout") } == (failure != .timeout))
    }

    @Test
    func structuredOutputExcludesDiagnosticsButRetainsFailureDetails() throws {
        let runner = CommandRunner(separateStandardError: true)
        let success = try runner.run("/bin/sh", ["-c", "echo warning >&2; echo '{}'"])
        #expect(success.output == "{}\n")
        let failure = try runner.run("/bin/sh", ["-c", "echo unavailable >&2; exit 1"])
        #expect(failure.exitCode == 1)
        #expect(failure.output == "unavailable\n")
    }

    @Test @MainActor
    func refreshingAfterMCPRecoversClearsTheFailedStatusRead() async throws {
        let model = RelayModel()
        await model.perform(.setup, enableMCP: true, manage: { _, enableMCP in
            #expect(enableMCP)
            let failure = RelayController.StatusReadError(cause: RelayError(message: "get_proxy_status"))
            throw RelayController.failureAfterEnablingMCP(failure)
        }, isLoaded: { false })
        #expect(model.statusError?.contains("get_proxy_status") == true)
        await model.perform(.status, manage: { _, _ in
            throw RelayError(message: "get_external_proxy")
        }, isLoaded: { false })
        #expect(model.statusError == "get_external_proxy")
        #expect(model.changeError == nil)
        await model.perform(.status, manage: { _, _ in
            try proxyStatus(publishedPort: nil, registered: false)
        }, isLoaded: { false })
        #expect(model.status?.proxymanPort == 9090)
        #expect(model.statusError == nil)
        #expect(model.changeError == nil)
    }

    @Test(arguments: [RelayController.Action.setup, .teardown]) @MainActor
    func quitWaitsForChangesAndRefreshingPreservesFailures(action: RelayController.Action) async throws {
        let model = RelayModel()
        var replied = false
        await model.perform(action) { _, _ in
            let decision = model.requestTermination { replied = true }
            #expect(decision == .terminateLater)
            #expect(!replied)
            throw RelayError(message: "Could not restore the relay")
        }
        #expect(replied)
        let ready = try proxyStatus(host: "127.0.0.1")
        await model.perform(.status) { _, _ in
            let decision = model.requestTermination { Issue.record("Unexpected reply") }
            #expect(decision == .terminateNow)
            return ready
        }
        #expect(model.status?.ready == true)
        #expect(model.snapshot == RelaySnapshot(registered: true, proxymanRunning: true, port: 9090, systemProxy: false))
        #expect(model.changeError == "Could not restore the relay")
        await model.perform(.setup) { _, _ in ready }
        #expect(model.changeError == nil)
    }

    @Test(arguments: [RelayController.Action.setup, .teardown]) @MainActor
    func confirmedChangesSupersedeAnInFlightStatusCheck(action: RelayController.Action) async throws {
        let model = RelayModel()
        let ready = try proxyStatus(host: "127.0.0.1")
        let stopped = try proxyStatus(publishedPort: nil, registered: false)
        let registration = ProxymanAgent.Registration(runner: FailedRegistrationCommands(updating: false))
        await model.perform(.status, manage: { _, _ in
            await model.perform(action, manage: { _, _ in
                action == .setup ? ready : stopped
            }, isLoaded: registration.isLoaded)
            return action == .setup ? stopped : ready
        }, isLoaded: registration.isLoaded)
        #expect(model.automatic == (action == .setup))
        #expect(model.status?.ready == (action == .setup))
        #expect(model.operation == nil)
    }

    @Test @MainActor
    func automaticModeIncludesAnAgentThatOutlivedItsPlist() async throws {
        let model = RelayModel()
        let status = try proxyStatus(host: "127.0.0.1", registered: false)
        for loaded in [true, false] {
            let registration = ProxymanAgent.Registration(runner: FailedRegistrationCommands(updating: loaded))
            await model.perform(.status, manage: { _, _ in status }, isLoaded: registration.isLoaded)
            #expect(model.automatic == loaded)
            #expect(model.snapshot?.registered == false)
        }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func manualStartupHonorsTheAutomaticInstallationLock() async throws {
        let library = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let registration = ProxymanAgent.Registration(library: library, applicationSupport: library)
        let lock = try await registration.acquireLock()
        defer { withExtendedLifetime(lock) {} }
        let manual = ManualRelayModel()
        manual.start(acquireLock: registration.acquireLock)
        await manual.stop(targetsRelay: {
            Issue.record("An unsuccessful bind cannot own the existing External Proxy route")
            return true
        })
        #expect(!manual.needsCleanup)
        #expect(!manual.isActive)
        #expect(manual.connectionError?.contains("Another process") == true)
    }

    @Test @MainActor
    func immediateStopChecksTheRouteBeforeReadiness() async {
        let manual = ManualRelayModel()
        manual.start(on: .any)
        var checked = false
        await manual.stop(targetsRelay: {
            #expect(manual.isListening)
            checked = true
            return true
        })
        #expect(checked)
        #expect(manual.needsCleanup)
        await manual.stop(manuallyRestored: true)
        #expect(!manual.inUse)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func refreshingManualRelayClearsOnlyInitialReadFailures() async throws {
        let model = RelayModel()
        let manual = model.manual
        manual.start(on: .any)
        try await waitForManualRelay { !manual.isActive || manual.isListening }
        try #require(manual.isListening)
        let current = try proxyStatus(publishedPort: nil, registered: false)
        await model.perform(.status, manage: { _, _ in
            // This result predates the failure and must not clear it.
            await manual.enableExternalProxy { enabled in
                try RelayController.configureManualRoute(enabled: enabled) { name, _ in
                    throw RelayError(message: name)
                }
            }
            return current
        }, isLoaded: { false })
        #expect(manual.error == "get_external_proxy")
        await model.perform(.status, manage: { _, _ in current }, isLoaded: { false })
        #expect(manual.error == nil)

        await manual.enableExternalProxy { enabled in
            var wrote = false
            try RelayController.configureManualRoute(enabled: enabled) { name, _ in
                if name == "set_external_proxy" { wrote = true; return [:] }
                if wrote { throw RelayError(message: name) }
                return externalProxy(host: "")
            }
        }
        await model.perform(.status, manage: { _, _ in current }, isLoaded: { false })
        #expect(manual.error != nil)
        #expect(manual.needsCleanup)
        #expect(manual.isListening)
        await manual.stop(manuallyRestored: true)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
    func manualRelayStaysAvailableUntilCleanupSucceeds(timeout: Bool) async throws {
        let model = RelayModel()
        let manual = model.manual
        manual.start(on: .any)
        try await waitForManualRelay { !manual.isActive || manual.isListening }
        let port = try #require(manual.listeningPort)
        await model.perform(.setup) { _, _ in
            Issue.record("Automatic setup would compete with the manual listener.")
            return try proxyStatus()
        }

        var host = ""
        var changes = [Bool]()
        func setRoute(_ enabled: Bool) async throws {
            try RelayController.configureManualRoute(enabled: enabled) { name, arguments in
                if name == "get_external_proxy" { return externalProxy(host: host) }
                #expect(name == "set_external_proxy")
                #expect(arguments["kind"] as? String == "socks")
                #expect(arguments["is_feature_enabled"] as? Bool == enabled)
                #expect(arguments["enabled"] as? Bool == enabled)
                changes.append(enabled)
                if changes == [true, false] { throw POSIXError(.ECONNREFUSED) }
                if enabled && timeout { throw POSIXError(.ETIMEDOUT) }
                host = arguments["host"] as? String ?? ""
                return [:]
            }
        }

        await manual.enableExternalProxy(setRoute: setRoute)
        #expect(manual.needsCleanup)
        #expect((manual.error != nil) == timeout)
        if timeout {
            await manual.enableExternalProxy(setRoute: setRoute)
            #expect(changes == [true])
            await manual.stop(targetsRelay: { false }, setRoute: setRoute)
            #expect(manual.isListening)
            #expect(manual.needsCleanup)
            #expect(changes == [true])
            host = "127.0.0.1"
        }
        await manual.stop(targetsRelay: { host == "127.0.0.1" }, setRoute: setRoute)
        #expect(manual.needsCleanup)
        #expect(manual.error != nil)
        await manual.enableExternalProxy { _ in Issue.record("Unconfirmed disable must finish first") }
        let warning = try #require(manual.error)
        let incomplete = NetworkConnection(to: .hostPort(host: .ipv4(.loopback), port: port)) { TCP() }
        try await incomplete.send(Data([5]), endOfStream: true)
        try await waitForManualRelay { manual.connectionError != nil }
        #expect(manual.error == warning)
        let client = NetworkConnection(to: .hostPort(host: .ipv4(.loopback), port: port)) { TCP() }
        try await client.send(Data([5, 1, 0]))
        #expect(try await client.receive(exactly: 2).content == Data([5, 0]))
        await manual.stop(setRoute: setRoute)
        #expect(changes == [true, false, false])
        #expect(!manual.inUse)
        #expect(manual.error == nil)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func manualStopDetectsAProxyConfiguredOutsideTheApp() async throws {
        let manual = ManualRelayModel()
        manual.start(on: .any)
        try await waitForManualRelay { !manual.isActive || manual.isListening }
        try #require(manual.isListening)
        await manual.stop(targetsRelay: {
            try MacProxyStatus.Route.targetsManualRelay(externalProxy(host: "127.0.0.1"))
        }) { _ in Issue.record("Unexpected change before confirmation") }
        #expect(manual.needsCleanup)
        #expect(manual.isListening)
        await manual.stop(manuallyRestored: true, setRoute: { _ in
            Issue.record("Unexpected change after manual cleanup")
        })
        #expect(!manual.inUse)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func manualStopRetriesAnUnavailableProxyWithoutWritingSettings() async throws {
        let manual = ManualRelayModel()
        manual.start(on: .any)
        try await waitForManualRelay { !manual.isActive || manual.isListening }
        try #require(manual.isListening)
        await manual.stop(targetsRelay: { throw POSIXError(.ECONNREFUSED) }) { _ in
            Issue.record("Unexpected change when Proxyman is unavailable")
        }
        #expect(manual.inspectionFailed)
        #expect(manual.isListening)
        await manual.stop(targetsRelay: { false }) { _ in Issue.record("Unexpected change after retry") }
        #expect(!manual.inUse)
        #expect(manual.error == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "localhost", "LOCALHOST.", "::ffff:127.0.0.1", "relay.test", "0.0.0.0", "::ffff:0.0.0.0",
        "127.0.0.1%lo0", "::ffff:127.0.0.1%lo0", "0.0.0.0%lo0"
    ]) @MainActor
    func manualRelayRecognizesLoopbackAliasesWithoutOwningThem(host: String) async throws {
        let manual = ManualRelayModel()
        manual.start(on: .any)
        try await waitForManualRelay { !manual.isActive || manual.isListening }
        try #require(manual.isListening)
        await manual.stop(targetsRelay: {
            try MacProxyStatus.Route.targetsManualRelay(externalProxy(host: host))
        }) { _ in Issue.record("Unexpected change to an external proxy") }
        #expect(manual.inspectionFailed)
        #expect(!manual.needsCleanup)
        #expect(!manual.canApply)
        #expect(manual.isListening)
        await manual.stop(targetsRelay: {
            try MacProxyStatus.Route.targetsManualRelay(externalProxy(host: host, paused: true))
        }) { _ in Issue.record("Unexpected change after disconnecting in Proxyman") }
        #expect(!manual.inUse)
    }

    @Test
    func manualRelayLeavesOtherProxyDestinationsAlone() throws {
        #expect(try !MacProxyStatus.Route.targetsManualRelay(externalProxy(host: "192.0.2.1")))
        for enabled in [true, false] {
            #expect(throws: RelayError.self) {
                try RelayController.configureManualRoute(enabled: enabled) { name, _ in
                    #expect(name == "get_external_proxy")
                    return externalProxy(host: "192.0.2.1")
                }
            }
        }
    }

    @Test @MainActor
    func deviceProxyGuideLoadsAllScreenshots() async {
        let guide = DeviceProxyGuideModel()
        await guide.load()
        #expect(guide.wifiSettings != nil)
        #expect(guide.wifiProxy != nil)
        #expect(guide.manualProxy != nil)
    }

    @Test @MainActor
    func deviceListPreservesEachAvailableResultAndCanRefreshAfterFailure() async throws {
        let host = try #require(try ProxymanAgent.ProxyHost(status: [
            "proxyListening": true, "livePort": 9090 as NSNumber, "listenOnLocalhostOnly": false,
            "localIPAddress": "192.0.2.1",
        ]))
        let device = USBDevice(id: "a", name: "Phone", proxyAddress: "fd12::2")
        let model = DevicesModel()
        await model.refresh(host: { host }, wired: { throw RelayError(message: "USB unavailable") })
        #expect(model.result?.wifiAddress == "192.0.2.1")
        #expect(model.errors.wired == "USB unavailable")
        await model.refresh(host: { throw RelayError(message: "Proxyman unavailable") }, wired: { [device] })
        #expect(model.result?.wifiAddress == nil)
        #expect(model.result?.devices == [device])
        #expect(model.errors.host == "Proxyman unavailable")
        await model.refresh(host: { host }, wired: { [device] })
        #expect(model.result?.devices == [device])
        #expect(model.result?.proxymanPort == 9090)
        #expect(model.errors.messages.isEmpty)
        #expect(!model.isBusy)
    }

    @Test @MainActor
    func deviceCopiesRemainExclusivePerDeviceAcrossRefreshes() async {
        let model = DevicesModel()
        let phone = USBDevice(id: "a", name: "Phone", proxyAddress: "fd12::2")
        let tablet = USBDevice(id: "b", name: "Tablet", proxyAddress: "fd13::2")
        let copied = await model.copy("9090", to: phone) { device, value in
            #expect(device == phone && value == "9090")
            await model.refresh(host: { nil }, wired: { [phone, tablet] })
            #expect(model.copying.contains(phone.id))
            let duplicate = await model.copy("fd12::2", to: phone) { _, _ in Issue.record("Overlapping copy") }
            #expect(!duplicate)
            let other = await model.copy("9090", to: tablet) { _, _ in throw RelayError(message: "Unavailable") }
            #expect(!other)
        }
        #expect(copied)
        #expect(model.copying.isEmpty)
        #expect(model.copyErrors[phone.id] == nil)
        #expect(model.copyErrors[tablet.id] == "Unavailable")
        let retry = await model.copy("9090", to: tablet) { _, _ in }
        #expect(retry)
        #expect(model.copyErrors.isEmpty)
    }

    @Test
    func usbProxyAddressesFollowEachWiredDeviceAndExcludeTheVPN() throws {
        let listing = Data("""
        {"result":{"devices":[
          {"identifier":"a","properties":{"state":{"name":"Phone"},"hardware":{"deviceType":"iPhone"},
            "connection":{"transportType":"wired","tunnelIPAddressString":"fd12:1234::1"}}},
          {"identifier":"b","properties":{"connection":{"transportType":"localNetwork","tunnelIPAddressString":"fd13::1"}}},
          {"identifier":"c","hardwareProperties":{"deviceType":"iPad"},
            "properties":{"connection":{"transportType":"wired","tunnelIPAddressString":"fd14::1"}}},
          {"identifier":"d","properties":{"connection":{"transportType":"wired"}}},
          {"identifier":"e","properties":{"connection":{"transportType":"wired","state":"disconnected"}}},
          {"identifier":"f","connectionProperties":{"transportType":"wired","tunnelState":"disconnected"}}
        ]}}
        """.utf8)
        let devices = try USBDevice.devices(from: listing, addresses: ["fd12:1234:0:1::2", "fd13::2", "fd12:1234::2"])
        #expect(devices == [
            USBDevice(id: "a", name: "Phone", proxyAddress: "fd12:1234::2", deviceType: "iPhone"),
            USBDevice(id: "c", name: "c", proxyAddress: nil, deviceType: "iPad"),
            USBDevice(id: "d", name: "d", proxyAddress: nil)
        ])
        #expect(devices.map(\.symbol) == ["iphone", "ipad", "cable.connector"])
    }

}

@MainActor
private func waitForManualRelay(_ predicate: @escaping @MainActor @Sendable () -> Bool) async throws {
    for await ready in Observations(predicate) {
        if ready { return }
    }
    try Task.checkCancellation()
}

private final class FailedRegistrationCommands: CommandRunning {
    let calls = Mutex<[String]>([])
    let updating: Bool
    let timedOutRemoval: Bool?
    let failFirstBootstrap: Bool

    init(updating: Bool, timedOutRemoval: Bool? = nil, failFirstBootstrap: Bool = true) {
        self.updating = updating
        self.timedOutRemoval = timedOutRemoval
        self.failFirstBootstrap = failFirstBootstrap
    }

    func run(_ executable: String, _ arguments: [String]) throws -> CommandResult {
        try calls.withLock { calls in
            guard executable == "/bin/launchctl", let command = arguments.first else {
                throw RelayError(message: "Unexpected command")
            }
            let firstBootstrap = command == "bootstrap" && !calls.contains("bootstrap")
            calls.append(command)
            if let timedOutRemoval {
                if command == "bootout" { throw POSIXError(.ETIMEDOUT) }
                let absent = command == "print" && calls.contains("bootout") && timedOutRemoval
                return CommandResult(exitCode: absent ? 113 : 0, output: "")
            }
            if failFirstBootstrap && firstBootstrap { return CommandResult(exitCode: 5, output: "Bootstrap failed") }
            if !failFirstBootstrap, command == "print",
               let last = calls.last(where: { $0 == "bootstrap" || $0 == "bootout" }) {
                return CommandResult(exitCode: last == "bootstrap" ? 0 : 113, output: "")
            }
            let absent = command == "print" && (!updating || calls.contains("bootout"))
            return CommandResult(exitCode: absent ? 113 : 0, output: "")
        }
    }
}
