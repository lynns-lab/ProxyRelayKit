import AppKit
import Darwin
import Foundation
import LightweightCodeRequirements
import Security
@_spi(ProxyRelayHost) import ProxyRelayKit

/// A per-user launch agent. The GUI and the agent use the same loopback-only listener.
enum ProxymanAgent {
    static func validateApplication(at url: URL) throws {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw RelayError(localized: "Could not read the Proxyman signature (\(String(status))).")
        }
        let requirement = try OnDiskCodeRequirement.allOf {
            TeamIdentifier("3X57WP8E8V")
            SigningIdentifier("com.proxyman.NSProxy")
            ValidationCategory.in(.developerID, .appStore)
        }
        let result = SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: [], requirement: requirement)
        guard result.signatureIsValid && result.requirementMatched else {
            throw RelayError(localized: "Could not verify the Proxyman signature (\(String(result.failureReason))).")
        }
    }

    static var runningApp: URL? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.proxyman.NSProxy").first?.bundleURL
    }
    static let agentEnvironmentKey = "PROXYRELAY_LAUNCH_AGENT"
    static let registration = Registration()
    static let settingsURL = registration.settingsURL

    struct Registration: Sendable {
        private let label = "com.lynns-lab.ProxyRelay.Agent"
        private let domain = "gui/\(getuid())"
        var library: URL = .libraryDirectory
        var applicationSupport: URL = .applicationSupportDirectory
        var source: URL? = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.bundleURL : Bundle.main.executableURL
        var runner: any CommandRunning = CommandRunner(timeout: .seconds(10))
        var checkPort: @Sendable () throws -> Void = { try IPv4Proxy.checkAvailable(on: IPv4Proxy.port) }

        var settingsURL: URL { RelaySettings.file(in: applicationSupport) }
        var folder: URL { settingsURL.deletingLastPathComponent() }
        var bundle: URL { folder.appending(component: "ProxyRelayAgent") }
        private func installedExecutable() throws -> URL {
            guard let source else { throw CocoaError(.fileNoSuchFile) }
            guard source.pathExtension == "app" else { return bundle }
            guard let executable = Bundle(url: source)?.executableURL else { throw CocoaError(.executableNotLoadable) }
            let relativePath = executable.pathComponents.dropFirst(source.pathComponents.count)
            return relativePath.reduce(bundle) { $0.appending(component: $1) }
        }

        var plist: URL { library.appending(path: "LaunchAgents/\(label).plist") }
        var logURL: URL { library.appending(path: "Logs/\(label).log") }

        @concurrent
        func setEnabled(_ enabled: Bool) async throws {
            try await withLock { try await update(enabled) }
        }

        func withLock<T>(_ operation: () async throws -> T) async throws -> T {
            let lock = try await acquireLock()
            defer { withExtendedLifetime(lock) {} }
            return try await operation()
        }

        @concurrent
        func acquireLock() async throws -> FileHandle {
            // The settings window and the installer are separate processes. A rollback
            // must never remove a registration created by the other one.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
                let failure = errno
                close(directory)
                if failure == EWOULDBLOCK {
                    throw RelayError(localized: "Another process is configuring the relay. Try again when it finishes.")
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
            }
            return FileHandle(fileDescriptor: directory, closeOnDealloc: true)
        }

        func update(_ enabled: Bool, verify: () async throws -> Void = {}) async throws {
            let previousJob = try contents(of: plist)
            let backup = folder.appending(component: UUID().uuidString)
            var backedUp = false
            var job: Data?
            if enabled {
                job = try jobData(executable: installedExecutable())
                for directory in [plist.deletingLastPathComponent(), logURL.deletingLastPathComponent()] {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
            }

            let wasLoaded = try isLoaded()
            if enabled && !wasLoaded { try checkPort() }
            var replacing = false
            var jobChanged = false
            var attemptedStart = false
            do {
                if wasLoaded { try stop() }
                try checkForOtherPublisher()
                try removeIfPresent(settingsURL)
                if rename(bundle.path, backup.path) == 0 {
                    backedUp = true
                } else if errno != ENOENT {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                replacing = true
                if enabled {
                    // Copy the entire signed app, or only the executable for a standalone CLI.
                    guard let source else { throw CocoaError(.fileNoSuchFile) }
                    try FileManager.default.copyItem(at: source, to: bundle)
                }
                if job != previousJob {
                    try writeJob(job)
                    jobChanged = true
                }
                if enabled {
                    attemptedStart = true
                    try start()
                    // launchctl can return before the replacement has opened its socket.
                    try await verify()
                }
            } catch {
                let failure = error
                do {
                    if replacing {
                        if attemptedStart, try isLoaded() { try stop() }
                        try removeIfPresent(bundle)
                        if backedUp { try FileManager.default.moveItem(at: backup, to: bundle) }
                        if jobChanged && !wasLoaded { try writeJob(previousJob) }
                    }
                    // launchd can finish a bootout after launchctl times out.
                    if wasLoaded, try replacing || !isLoaded() {
                        if previousJob == nil || jobChanged {
                            // The job in launchd can outlive a damaged or deleted plist.
                            // Rebuild the definition for the restored copy before bootstrap.
                            let executable = Bundle(url: bundle)?.executableURL ?? bundle
                            try writeJob(jobData(executable: executable))
                        }
                        try start()
                    }
                } catch {
                    throw RelayError(localized: "\(failure.localizedDescription) Could not restore the previous relay. \(error.localizedDescription)")
                }
                throw failure
            }
            if backedUp {
                do { try removeIfPresent(backup) }
                catch {
                    throw RelayError(localized: "The relay settings changed, but the previous copy remains at \(backup.path). \(error.localizedDescription)")
                }
            }
        }

        // Neither the launch agent plist nor the simulator settings file has a
        // stable identity over the lifetime of a listener.
        private var listenerLock: URL { folder.appending(component: "Listener.lock") }

        func claimListener(keeping previous: FileHandle? = nil) throws -> FileHandle {
            if let previous {
                var held = stat()
                var current = stat()
                if fstat(previous.fileDescriptor, &held) == 0, stat(listenerLock.path, &current) == 0,
                   held.st_dev == current.st_dev, held.st_ino == current.st_ino {
                    return previous
                }
            }
            let fd = open(listenerLock.path, O_CREAT | O_RDONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let job = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard flock(job.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            return job
        }

        func checkPortOwnership() throws {
            if try isLoaded() {
                do {
                    let job = try FileHandle(forReadingFrom: listenerLock)
                    if flock(job.fileDescriptor, LOCK_SH | LOCK_NB) != 0 {
                        if errno == EWOULDBLOCK { return }
                        throw POSIXError(.init(rawValue: errno) ?? .EIO)
                    }
                } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {}
            }
            try checkForOtherPublisher()
            try checkPort()
        }

        private func checkForOtherPublisher() throws {
            guard try RelaySettings.current(at: settingsURL) == nil else {
                throw RelayError(localized: "A separate listener is still publishing proxy settings.")
            }
        }

        func restart() throws {
            try stop()
            try start()
        }

        func isCurrent() throws -> Bool {
            guard let source, try contents(of: plist) == jobData(executable: installedExecutable()) else { return false }
            return FileManager.default.contentsEqual(atPath: source.path, andPath: bundle.path)
        }

        func isLoaded() throws -> Bool {
            let service = try runner.run("/bin/launchctl", ["print", "\(domain)/\(label)"])
            if service.exitCode == 113 { return false } // launchctl: service not found
            try service.requireSuccess(String(localized: "Could not check the relay registration."))
            return true
        }

        private func stop() throws {
            try runner.run("/bin/launchctl", ["bootout", "--wait", "\(domain)/\(label)"])
                .requireSuccess(String(localized: "Could not stop the relay."))
        }

        private func start() throws {
            try runner.run("/bin/launchctl", ["bootstrap", domain, plist.path])
                .requireSuccess(String(localized: "Could not register the relay."))
        }

        private func contents(of url: URL) throws -> Data? {
            do { return try Data(contentsOf: url) }
            catch CocoaError.fileReadNoSuchFile { return nil }
        }

        private func jobData(executable: URL) throws -> Data {
            let properties: [String: Any] = [
                "Label": label, "KeepAlive": true, "StandardErrorPath": logURL.path,
                "ProgramArguments": [executable.path],
                "EnvironmentVariables": [agentEnvironmentKey: "1"]
            ]
            return try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
        }

        private func writeJob(_ job: Data?) throws {
            if let job {
                try job.write(to: plist, options: .atomic)
            } else {
                try removeIfPresent(plist)
            }
        }
    }

    struct ProxyHost: Sendable {
        let ip: String?
        let port: UInt16
        let localhostOnly: Bool

        init?(status: [String: Any]) throws {
            guard let listening = status["proxyListening"] as? Bool else {
                throw RelayError(localized: "Could not read Proxyman's listener status.")
            }
            guard listening else { return nil }
            guard let port = status["livePort"] as? UInt16, port > 0,
                  let local = status["listenOnLocalhostOnly"] as? Bool else {
                throw RelayError(localized: "Could not read Proxyman's live proxy address.")
            }
            self.port = port
            localhostOnly = local
            ip = status["localIPAddress"] as? String
        }

        func forDevices() throws -> Self {
            guard !localhostOnly else {
                throw RelayError(localized: "Proxyman only accepts local connections. Allow connections from devices in Proxyman's proxy settings.")
            }
            return self
        }
    }

    static func follow() async throws {
        let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { signal.finish() }
                try await IPv4Proxy.run(accepting: { runningApp != nil }) { event in
                    if case .ready = event { signal.yield() }
                }
            }
            group.addTask {
                for await _ in ready {
                    try await followProxyman()
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    @concurrent
    private static func followProxyman() async throws {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { _, _ in
            continuation.yield()
        }
        let refresh = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(5))
                continuation.yield()
            }
        }
        defer {
            observation.invalidate()
            refresh.cancel()
        }
        var listener = Listener()
        var claim = try registration.claimListener()
        var publication = Publication(url: settingsURL)
        var previousFailure: String?
        var retryAt = ContinuousClock.now
        var delay = 5
        var previousApp: NSRunningApplication?
        for await _ in changes {
            claim = try registration.claimListener(keeping: claim)
            let app = NSWorkspace.shared.runningApplications.first {
                $0.bundleIdentifier == "com.proxyman.NSProxy" && $0.bundleURL != nil && !$0.isTerminated
            }
            if previousApp != app {
                previousApp = app
                previousFailure = nil
                delay = 5
            } else if ContinuousClock.now < retryAt { continue }
            do {
                let settings = try listener.settings(in: app?.bundleURL)
                try publication.refresh(app?.isTerminated == false ? settings : nil)
                previousFailure = nil
                retryAt = .now
                delay = 5
            } catch {
                if Task.isCancelled { return }
                try publication.refresh(nil)
                // Keep the socket reserved if MCP is off, without repeatedly starting
                // a bridge or filling the agent log on every workspace notification.
                retryAt = .now + .seconds(delay)
                delay = min(delay * 2, 60)
                let message = error.localizedDescription
                if previousFailure != message {
                    FileHandle.standardError.write(Data((message + "\n").utf8))
                    previousFailure = message
                }
            }
        }
    }

    // Reuse one MCP process for the lifetime of the running Proxyman instance.
    private struct Listener {
        var bridge: ProxymanBridge?
        var application: URL?

        mutating func settings(in app: URL?) throws -> RelaySettings? {
            if application != app {
                bridge?.close()
                bridge = nil
                application = app
            }
            guard let app else { return nil }
            do {
                let session = try bridge ?? ProxymanBridge(app: app)
                bridge = session
                guard let host = try ProxyHost(status: session.call("get_proxy_status")) else { return nil }
                return try readSettings(port: host.port)
            } catch {
                bridge?.close()
                bridge = nil
                throw error
            }
        }
    }

    struct Publication {
        let url: URL
        private var file: FileHandle?

        init(url: URL) { self.url = url }

        mutating func refresh(_ settings: RelaySettings?) throws {
            if let settings, file != nil {
                do {
                    if try RelaySettings.current(at: url) == settings { return }
                } catch is DecodingError {
                    // The agent can reconstruct its own damaged publication.
                }
            }
            if let settings {
                file = try publish(settings, at: url)
            } else {
                // Releasing the lock expires discovery without unlinking a different publisher.
                try file?.close()
                file = nil
            }
        }
    }

    @concurrent
    static func runCLI(in bundle: URL, arguments: [String], timeout: DispatchTimeInterval) async throws -> CommandResult {
        var runner = CommandRunner(timeout: timeout, separateStandardError: true)
        runner.launchRequirement = try .allOf {
            TeamIdentifier("3X57WP8E8V")
            SigningIdentifier("proxyman-cli")
            ValidationCategory.in(.developerID, .appStore)
        }
        let executable = try tool(named: "proxyman-cli", in: bundle)
        return try runner.run(executable.path, arguments)
    }

    static func tool(named name: String, in app: URL) throws -> URL {
        guard let url = Bundle(url: app)?.url(forAuxiliaryExecutable: name) else {
            throw RelayError(localized: "This copy of Proxyman does not include \(name).")
        }
        return url
    }

    @concurrent
    static func currentHost() async throws -> ProxyHost? {
        guard let runningApp else { return nil }
        let bridge = try ProxymanBridge(app: runningApp)
        defer { bridge.close() }
        guard let host = try ProxyHost(status: bridge.call("get_proxy_status")) else {
            throw RelayError(localized: "Proxyman is not listening. Check the proxy port in Proxyman.")
        }
        return try host.forDevices()
    }

    static func readSettings(port: UInt16) throws -> RelaySettings {
        let url = URL.applicationSupportDirectory
            .appending(path: "com.proxyman.NSProxy/app-data/proxyman-ca.pem")
        let pem = try String(contentsOf: url, encoding: .utf8)
        guard let begin = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem[begin.upperBound...].range(of: "-----END CERTIFICATE-----"),
              let der = Data(base64Encoded: pem[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }),
              SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw RelayError(localized: "Could not read Proxyman's public CA certificate.")
        }
        return RelaySettings(port: port, certificate: der)
    }
}

private func removeIfPresent(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) }
    catch CocoaError.fileNoSuchFile {}
}

extension ProxymanAgent {
    // The kernel releases the lock even if the agent exits before removing the file.
    static func publish(_ settings: RelaySettings, at url: URL) throws -> FileHandle {
        let staging = url.deletingLastPathComponent().appending(component: UUID().uuidString)
        try PropertyListEncoder().encode(settings).write(to: staging, options: .atomic)
        do {
            let file = try FileHandle(forWritingTo: staging)
            guard flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0,
                  rename(staging.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return file
        } catch {
            let failure = error
            do { try removeIfPresent(staging) }
            catch { throw RelayError(localized: "\(failure.localizedDescription) Could not remove the temporary file. \(error.localizedDescription)") }
            throw failure
        }
    }
}
