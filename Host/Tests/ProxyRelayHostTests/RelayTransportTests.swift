import Darwin
import Foundation
import Network
import Testing
@testable import ProxyRelayHost

@MainActor
struct RelayTransportTests {
    @Test(.timeLimit(.minutes(1)))
    func proxymanConnectUsesIPv4AndPreservesTheResponseAfterHalfClose() async throws {
        let server = try NetworkListener(using: .parameters { TCP() }
            .localEndpoint(.hostPort(host: .ipv4(.loopback), port: .any)))
        let started = AsyncStream<NWEndpoint.Port>.makeStream()
        server.onStateUpdate { listener, state in
            if state == .ready, let port = listener.port { started.continuation.yield(port) }
        }
        let echo = Task {
            defer { started.continuation.finish() }
            try await server.run { connection in
                var received = Data()
                while true {
                    let (data, metadata) = try await connection.receive(atMost: 4096)
                    received.append(data)
                    if metadata.endOfStream { break }
                }
                if received.isEmpty {
                    // The client sent a FIN, but its peer neither responds nor closes.
                    try await Task.sleep(for: .seconds(60))
                }
                try await connection.send(received, endOfStream: true)
            }
        }
        defer { echo.cancel() }
        var ports = started.stream.makeAsyncIterator()
        let target = try #require(await ports.next()).rawValue
        let proxy = Task {
            defer { started.continuation.finish() }
            try await IPv4Proxy.run(on: .any, handshakeTimeout: .seconds(1), halfCloseIdleTimeout: .seconds(1)) { event in
                if case .ready(let port) = event { started.continuation.yield(port) }
            }
        }
        defer { proxy.cancel() }
        let port = try #require(await ports.next())
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        let stalled = NetworkConnection(to: endpoint) { TCP() }
        try await stalled.send(Data([5]))

        let client = NetworkConnection(to: endpoint) { TCP() }
        try await client.send(Data([5, 1]))
        try await client.send(Data([0]))
        #expect(try await client.receive(exactly: 2).content == Data([5, 0]))
        let payload = Data(repeating: 0xA5, count: 70_000)
        var request = Data([5, 1, 0, 3, 9]) + Data("localhost".utf8)
        request.append(contentsOf: [UInt8(target >> 8), UInt8(truncatingIfNeeded: target)])
        try await client.send(request + payload, endOfStream: true)
        let reply = try await client.receive(exactly: 10).content
        #expect(reply.prefix(8) == Data([5, 0, 0, 1, 127, 0, 0, 1]))
        #expect(try await client.receive(exactly: payload.count).content == payload)

        let noReply = NetworkConnection(to: endpoint) { TCP() }
        try await noReply.send(Data([5, 1, 0]) + request, endOfStream: true)
        #expect(try await noReply.receive(exactly: 12).content.prefix(4) == Data([5, 0, 5, 0]))
        do {
            #expect(try await noReply.receive(atMost: 1).metadata.endOfStream)
        } catch NWError.posix(.ECONNRESET) {}

        // A refused connection to a hostname can enter Network.framework's waiting state.
        echo.cancel()
        _ = await echo.result
        let refused = NetworkConnection(to: endpoint) { TCP() }
        try await refused.send(Data([5, 1, 0]) + request)
        #expect(try await refused.receive(exactly: 12).content.prefix(4) == Data([5, 0, 5, 5]))

        let ipv6 = NetworkConnection(to: endpoint) { TCP() }
        try await ipv6.send(Data([5, 1, 0, 5, 1, 0, 4]) + IPv6Address.loopback.rawValue + Data([1, 187]))
        #expect(try await ipv6.receive(exactly: 12).content.prefix(4) == Data([5, 0, 5, 8]))

        do {
            #expect(try await stalled.receive(atMost: 1).metadata.endOfStream)
        } catch NWError.posix(.ECONNRESET) {}

        let pending = NetworkConnection(to: endpoint) { TCP() }
        try await pending.send(Data([5, 1, 0]))
        #expect(try await pending.receive(exactly: 2).content == Data([5, 0]))
        proxy.cancel()
        _ = await proxy.result
        do {
            #expect(try await pending.receive(atMost: 1).metadata.endOfStream)
        } catch NWError.posix(.ECONNRESET) {}
    }
}
