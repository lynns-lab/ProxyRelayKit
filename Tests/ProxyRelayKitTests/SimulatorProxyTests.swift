import CFNetwork
import Darwin
import Foundation
import Network
import Testing
import WebKit

@_spi(ProxyRelayHost) @testable import ProxyRelayKit

@Suite(.serialized)
struct SimulatorProxyTests {
    @Test
    func discoveryUsesTheHostApplicationSupportDirectory() throws {
        #if os(macOS)
        let hostHome = FileManager.default.homeDirectoryForCurrentUser
        #else
        let hostHome = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        #endif
        #expect(try RelaySettings.fileOnHost(home: hostHome) == RelaySettings.file(in: .applicationSupportDirectory))
    }

    @Test
    func settingsRequireALivePublisher() throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
        #expect(try RelaySettings.current(at: url) == nil)
        let data = try PropertyListEncoder().encode(RelaySettings(port: 9090, certificate: Data([0])))
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let publisher = try FileHandle(forWritingTo: url)
        try #require(flock(publisher.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let settings = try #require(try RelaySettings.current(at: url))
        #expect(throws: CocoaError(.fileReadCorruptFile)) { try settings.trustedPort() }
        try publisher.close()
        #expect(try RelaySettings.current(at: url) == nil)
    }

    #if os(iOS) && targetEnvironment(simulator)
    @available(iOS 17, *)
    @Test @MainActor
    func installationAppliesOnceToWebKitAndBackgroundTransfers() async throws {
        let restore = try #require(try SimulatorProxy.install(httpPort: 9090))
        defer { restore() }
        #expect(try SimulatorProxy.install(httpPort: 9091) == nil)
        let identifier = UUID()
        autoreleasepool {
            let stores = [
                WKWebsiteDataStore.default(), .nonPersistent(),
                WKWebsiteDataStore(forIdentifier: identifier),
            ]
            for store in stores {
                #expect(store.proxyConfigurations.count == 1)
                #expect(store.proxyConfigurations.first?.allowFailover == true)
            }
        }
        _ = await WKWebsiteDataStore(forIdentifier: identifier).httpCookieStore.allCookies()
        try await WKWebsiteDataStore.remove(forIdentifier: identifier)
        let background = URLSessionConfiguration.background(withIdentifier: UUID().uuidString)
        let key = kCFNetworkProxiesProxyAutoConfigJavaScript as String
        let script = try #require(background.connectionProxyDictionary?[key] as? String)
        #expect(script.contains("PROXY 127.0.0.1:9090; DIRECT"))
    }
    #else
    @available(iOS 17, *)
    @Test @MainActor
    func installationIsInertOutsideSimulator() async throws {
        try await SimulatorProxy.install()
        #expect(NWParameters.PrivacyContext.default.proxyConfigurations.isEmpty)
        #expect(WKWebsiteDataStore.default().proxyConfigurations.isEmpty)
    }
    #endif

    @available(iOS 17, *)
    @Test(.timeLimit(.minutes(1))) @MainActor
    func httpsRequestReachesTheLocalProxy() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let (ports, ready) = AsyncThrowingStream<NWEndpoint.Port, Error>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port { ready.yield(port) }
                ready.finish()
            case .failed(let error), .waiting(let error):
                ready.finish(throwing: error)
            default:
                break
            }
        }

        let expected = Data("CONNECT proxyrelaykit.invalid:443 ".utf8)
        let (requests, recorder) = AsyncStream<Data>.makeStream()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(
                minimumIncompleteLength: expected.count, maximumLength: expected.count
            ) { data, _, _, _ in
                if let data { recorder.yield(data) }
                connection.cancel()
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }

        var iterator = ports.makeAsyncIterator()
        let port = try #require(await iterator.next())
        #if os(iOS) && targetEnvironment(simulator)
        let restore = try #require(try SimulatorProxy.install(httpPort: port))
        defer { restore() }
        let session = URLSession.shared
        #else
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [.localHTTPProxy(on: port)]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        #endif

        // The listener closes the connection after CONNECT, before TLS starts.
        let url = try #require(URL(string: "https://proxyrelaykit.invalid/"))
        _ = try? await session.data(for: URLRequest(url: url, timeoutInterval: 5))
        recorder.finish()
        #expect(await requests.contains(expected))
    }
}
