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
            throw RelayError(message: "Could not read the Proxyman signature (\(status)).")
        }
        let requirement = try OnDiskCodeRequirement.allOf {
            TeamIdentifier("3X57WP8E8V")
            SigningIdentifier("com.proxyman.NSProxy")
            ValidationCategory.in(.developerID, .appStore)
        }
        let result = SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: [], requirement: requirement)
        guard result.signatureIsValid && result.requirementMatched else {
            throw RelayError(message: "Could not verify the Proxyman signature (\(result.failureReason)).")
        }
    }

    static var runningApp: URL? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.proxyman.NSProxy").first?.bundleURL
    }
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
            try await withLock { try update(enabled) }
        }

        func withLock<T>(_ operation: () async throws -> T) async throws -> T {
            // The settings window and the installer are separate processes. A rollback
            // must never remove a registration created by the other one.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(directory) }
            guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK {
                    throw RelayError(message: "Another process is configuring the relay. Try again when it finishes.")
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return try await operation()
        }

        func update(_ enabled: Bool) throws {
            let previousJob = try contents(of: plist)
            let backup = folder.appending(component: UUID().uuidString)
            var backedUp = false
            var job: Data?
            if enabled {
                let properties: [String: Any] = [
                    "Label": label, "KeepAlive": true, "StandardErrorPath": logURL.path,
                    "ProgramArguments": [try installedExecutable().path, "--follow-proxyman"]
                ]
                job = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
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
                }
            } catch {
                let failure = error
                do {
                    if replacing {
                        // File operations cannot start the job. Only a failed bootstrap
                        // may require stopping a replacement before restoring files.
                        if attemptedStart, try isLoaded() { try stop() }
                        try removeIfPresent(bundle)
                        if backedUp { try FileManager.default.moveItem(at: backup, to: bundle) }
                        if jobChanged { try writeJob(previousJob) }
                        if wasLoaded { try start() }
                    } else if wasLoaded, try !isLoaded() {
                        // launchd can finish a bootout after launchctl times out.
                        try start()
                    }
                } catch {
                    throw RelayError(message: "\(failure.localizedDescription) Could not restore the previous relay. \(error.localizedDescription)")
                }
                throw failure
            }
            if backedUp {
                do { try removeIfPresent(backup) }
                catch {
                    throw RelayError(message: "The relay settings changed, but the previous copy remains at \(backup.path). \(error.localizedDescription)")
                }
            }
        }

        func checkPortBeforeLaunch() throws {
            if try !isLoaded() || RelaySettings.current(at: settingsURL) == nil {
                try checkPort()
            }
        }

        var hasCurrentBuild: Bool {
            guard let source else { return false }
            return FileManager.default.contentsEqual(atPath: source.path, andPath: bundle.path)
        }

        func isLoaded() throws -> Bool {
            let service = try runner.run("/bin/launchctl", ["print", "\(domain)/\(label)"])
            if service.exitCode == 113 { return false } // launchctl: service not found
            try service.requireSuccess("Could not check the relay registration.")
            return true
        }

        private func stop() throws {
            try runner.run("/bin/launchctl", ["bootout", "--wait", "\(domain)/\(label)"])
                .requireSuccess("Could not stop the relay.")
        }

        private func start() throws {
            try runner.run("/bin/launchctl", ["bootstrap", domain, plist.path])
                .requireSuccess("Could not register the relay.")
        }

        private func contents(of url: URL) throws -> Data? {
            do { return try Data(contentsOf: url) }
            catch CocoaError.fileReadNoSuchFile { return nil }
        }

        private func writeJob(_ job: Data?) throws {
            if let job {
                try job.write(to: plist, options: .atomic)
            } else {
                try removeIfPresent(plist)
            }
        }
    }

    struct ProxyHost: Decodable, Sendable {
        let ip: String?
        let port: UInt16
    }

    @MainActor
    static func follow() async throws {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { _, _ in
            continuation.yield()
        }
        // Recheck even without another workspace change if a launch was missed.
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
        var currentApp: NSRunningApplication?
        var relay: Task<Void, Never>?
        for await _ in changes {
            if let currentApp, !currentApp.isTerminated { continue }
            let app = NSWorkspace.shared.runningApplications.first {
                $0.bundleIdentifier == "com.proxyman.NSProxy" && $0.bundleURL != nil && !$0.isTerminated
            }
            guard app != nil || currentApp != nil else { continue }
            relay?.cancel()
            await relay?.value
            currentApp = app
            guard let bundle = app?.bundleURL else { continue }
            relay = Task {
                do {
                    try await serve(proxyman: bundle)
                } catch {
                    guard !Task.isCancelled else { return }
                    // launchd retries after a startup race with the CLI or a busy port.
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                    exit(1)
                }
            }
        }
        relay?.cancel()
        await relay?.value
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
            throw RelayError(message: "This copy of Proxyman does not include \(name).")
        }
        return url
    }

    static func currentHost() async throws -> ProxyHost? {
        guard let runningApp else { return nil }
        return try await proxyHost(in: runningApp)
    }

    @concurrent
    private static func proxyHost(in proxyman: URL) async throws -> ProxyHost {
        let result = try await runCLI(in: proxyman, arguments: ["proxy-host"], timeout: .seconds(5))
        try result.requireSuccess("Could not read the Proxyman address.")
        return try JSONDecoder().decode(ProxyHost.self, from: Data(result.output.utf8))
    }

    @concurrent
    private static func serve(proxyman: URL) async throws {
        let port = try await proxyHost(in: proxyman).port
        let settings = try readSettings(port: port)
        try Task.checkCancellation()
        try await withThrowingTaskGroup(of: Void.self) { group in
            let (ready, signal) = AsyncStream<Void>.makeStream()
            group.addTask {
                defer { signal.finish() }
                try await IPv4Proxy.run { event in
                    if case .ready = event { signal.yield() }
                }
            }
            // Releasing the lock expires this publication. Only the listener that
            // binds successfully may replace it, even if two agents start together.
            var published: FileHandle?
            defer { withExtendedLifetime(published) {} }
            for await _ in ready {
                try Task.checkCancellation()
                published = try publish(settings, at: settingsURL)
            }
            try await group.waitForAll()
        }
    }

    static func readSettings(port: UInt16) throws -> RelaySettings {
        let url = URL.applicationSupportDirectory
            .appending(path: "com.proxyman.NSProxy/app-data/proxyman-ca.pem")
        let pem = try String(contentsOf: url, encoding: .utf8)
        guard let begin = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem[begin.upperBound...].range(of: "-----END CERTIFICATE-----"),
              let der = Data(base64Encoded: pem[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }),
              SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw RelayError(message: "Could not read Proxyman's public CA certificate.")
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
            catch { throw RelayError(message: "\(failure.localizedDescription) Could not remove the temporary file. \(error.localizedDescription)") }
            throw failure
        }
    }
}
