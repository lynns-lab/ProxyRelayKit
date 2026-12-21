import Foundation
import Network
import Testing

@testable import ProxyRelayKit

struct SessionProxyTests {
    @Test(.timeLimit(.minutes(1)))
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
        let configuration = URLSessionConfiguration.ephemeral
        configuration.useLocalHTTPProxy(on: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        // The listener closes the connection after CONNECT, before TLS starts.
        let url = try #require(URL(string: "https://proxyrelaykit.invalid/"))
        _ = try? await session.data(for: URLRequest(url: url, timeoutInterval: 5))
        recorder.finish()
        #expect(await requests.contains(expected))
    }
}
