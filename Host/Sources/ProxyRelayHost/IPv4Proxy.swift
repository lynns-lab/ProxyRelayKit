import Darwin
import Foundation
import Network
import Synchronization

/// SOCKS5 CONNECT for Proxyman's External Proxy. Only the outbound connection uses IPv4.
enum IPv4Proxy {
    static let port: NWEndpoint.Port = 19080

    enum Event: Sendable {
        case ready(NWEndpoint.Port)
        case connected
        case failure(String)
    }

    // A manually started listener has no launchd job. Probe the same loopback
    // endpoint before installing a KeepAlive job that would otherwise retry forever.
    static func checkAvailable(on port: NWEndpoint.Port) throws {
        // Allow a restart during TIME_WAIT. With SO_REUSEADDR, a loopback bind
        // alone can succeed over a wildcard listener, so probe both addresses.
        for address in [INADDR_LOOPBACK, INADDR_ANY] {
            try checkAvailable(on: port, address: address)
        }
    }

    private static func checkAvailable(on port: NWEndpoint.Port, address host: in_addr_t) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = host.bigEndian
        address.sin_port = port.rawValue.bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            if errno == EADDRINUSE {
                throw RelayError(localized: "Port \(String(port.rawValue)) is in use. Stop the other listener and try again.")
            }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    @concurrent
    static func run(
        on port: NWEndpoint.Port = port,
        handshakeTimeout: Duration = .seconds(5),
        halfCloseIdleTimeout: Duration = .seconds(300),
        accepting: @escaping @Sendable () -> Bool = { true },
        report: @escaping @Sendable (Event) async -> Void
    ) async throws {
        let parameters = NWParametersBuilder.parameters { TCP() }
            .localEndpoint(.hostPort(host: .ipv4(.loopback), port: port))
        let listener = try NetworkListener(using: parameters)
        listener.onStateUpdate { listener, state in
            if case .ready = state, let port = listener.port {
                Task { await report(.ready(port)) }
            }
        }
        let connections = Mutex(0)
        try await listener.run { client in
            guard accepting() else { return }
            do {
                let admitted = connections.withLock { count in
                    guard count < 64 else { return false }
                    count += 1
                    return true
                }
                guard admitted else { throw POSIXError(.EBUSY) }
                defer { connections.withLock { $0 -= 1 } }
                let destination = try await withThrowingTaskGroup(of: NWEndpoint?.self) { group in
                    defer { group.cancelAll() }
                    group.addTask { try await readDestination(from: client) }
                    group.addTask {
                        try await Task.sleep(for: handshakeTimeout)
                        throw POSIXError(.ETIMEDOUT)
                    }
                    return try await group.next() ?? nil
                }
                if let destination {
                    try await relay(client, to: destination, halfCloseIdleTimeout: halfCloseIdleTimeout, report: report)
                }
            } catch {
                if !Task.isCancelled { await report(.failure(error.localizedDescription)) }
            }
        }
    }

    private static func readDestination(from client: NetworkConnection<TCP>) async throws -> NWEndpoint? {
        let greeting = try await read(2, from: client)
        guard greeting[0] == 5 else { return nil }
        let methods = try await read(Int(greeting[1]), from: client)
        guard methods.contains(0) else {
            try await client.send(Data([5, 255]), endOfStream: true)
            return nil
        }
        try await client.send(Data([5, 0]))

        let request = try await read(4, from: client)
        guard request[0] == 5, request[2] == 0 else { return nil }
        // Consume the address and port even on rejection. Unread request bytes can
        // otherwise cause TCP to reset the connection before the reply arrives.
        let length: Int
        switch request[3] {
        case 1: length = 4
        case 3: length = Int(try await read(1, from: client)[0])
        case 4: length = 16
        default:
            try await reject(8, on: client)
            return nil
        }
        let addressBytes = try await read(length, from: client)
        let bytes = try await read(2, from: client)
        guard request[1] == 1 else {
            try await reject(7, on: client)
            return nil
        }
        let host: NWEndpoint.Host
        switch request[3] {
        case 1:
            guard let address = IPv4Address(Data(addressBytes)) else { return nil }
            host = .ipv4(address)
        case 3:
            guard !addressBytes.isEmpty, !addressBytes.contains(0),
                  let name = String(bytes: addressBytes, encoding: .utf8) else {
                try await reject(4, on: client)
                return nil
            }
            host = NWEndpoint.Host(name)
            if case .ipv6 = host {
                try await reject(8, on: client)
                return nil
            }
        default:
            try await reject(8, on: client)
            return nil
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(bytes[0]) << 8 | UInt16(bytes[1])), port != .any else {
            try await reject(1, on: client)
            return nil
        }
        return .hostPort(host: host, port: port)
    }

    private static func relay(
        _ client: NetworkConnection<TCP>,
        to destination: NWEndpoint,
        halfCloseIdleTimeout: Duration,
        report: @escaping @Sendable (Event) async -> Void
    ) async throws {
        let parameters = NWParametersBuilder.parameters {
            TCP { IP().version(.v4) }
        }.noProxiesPreferred(true)
        try await withNetworkConnection(to: destination, using: parameters) { server in
            do {
                try await connect(server)
            } catch {
                let code: UInt8 = (error as? NWError) == .posix(.ECONNREFUSED) ? 5 : 4
                try await reject(code, on: client)
                throw error
            }
            guard case let .hostPort(.ipv4(address), port) = server.localEndpoint else {
                try await reject(1, on: client)
                return
            }
            var reply = Data([5, 0, 0, 1])
            reply.append(address.rawValue)
            reply.append(UInt8(port.rawValue >> 8))
            reply.append(UInt8(truncatingIfNeeded: port.rawValue))
            try await client.send(reply)
            await report(.connected)
            let lastTransfer = Mutex(ContinuousClock.now)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await copy(from: client, to: server, lastTransfer: lastTransfer) }
                group.addTask { try await copy(from: server, to: client, lastTransfer: lastTransfer) }
                defer { group.cancelAll() }
                _ = try await group.next()
                // A FIN can precede a delayed reply. Only time out a stalled reverse stream.
                lastTransfer.withLock { $0 = .now }
                group.addTask {
                    while true {
                        let deadline = lastTransfer.withLock { $0 + halfCloseIdleTimeout }
                        try await Task.sleep(until: deadline, clock: .continuous)
                        if lastTransfer.withLock({ $0 + halfCloseIdleTimeout <= .now }) {
                            throw POSIXError(.ETIMEDOUT)
                        }
                    }
                }
                _ = try await group.next()
            }
        }
    }

    private static func connect(_ server: NetworkConnection<TCP>) async throws {
        // A failed lookup or a refused TCP connection may leave the first send waiting for
        // a path change. The SOCKS client needs the failure now so it can close or retry.
        let (errors, continuation) = AsyncStream<NWError>.makeStream()
        server.onStateUpdate { _, state in
            if case .waiting(let error) = state { continuation.yield(error) }
        }
        defer { continuation.finish() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Start I/O without sending any application bytes before CONNECT succeeds.
            group.addTask { try await server.send(Data()) }
            group.addTask { for await error in errors { throw error } }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw POSIXError(.ETIMEDOUT)
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private static func read(_ count: Int, from client: NetworkConnection<TCP>) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        let data = try await client.receive(exactly: count).content
        guard data.count == count else { throw POSIXError(.ECONNRESET) }
        return Array(data)
    }

    private static func reject(_ code: UInt8, on client: NetworkConnection<TCP>) async throws {
        try await client.send(Data([5, code, 0, 1, 0, 0, 0, 0, 0, 0]), endOfStream: true)
    }

    private static func copy(
        from source: NetworkConnection<TCP>,
        to destination: NetworkConnection<TCP>,
        lastTransfer: borrowing Mutex<ContinuousClock.Instant>
    ) async throws {
        while true {
            let (data, metadata) = try await source.receive(atMost: 65_536)
            do {
                try await destination.send(data, endOfStream: metadata.endOfStream)
                if !data.isEmpty { lastTransfer.withLock { $0 = .now } }
            } catch NWError.posix(.EPIPE) where data.isEmpty && metadata.endOfStream {
                // Proxyman can close both halves before the server's final FIN arrives.
                return
            }
            if metadata.endOfStream { return }
        }
    }
}
