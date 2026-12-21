import Foundation
import Network

struct USBDevice: Identifiable, Equatable, Sendable, Encodable {
    let id: String
    let name: String
    let proxyAddress: String?
    var deviceType: String?

    var symbol: String {
        switch deviceType {
        case "iPhone": "iphone"
        case "iPad": "ipad"
        case "iPod", "iPod touch": "ipodtouch"
        case "Apple Watch", "appleWatch": "applewatch"
        case "Apple TV", "appleTV": "appletv"
        case "Apple Vision Pro", "visionPro": "visionpro"
        default: "cable.connector"
        }
    }

    @concurrent
    static func connected() async throws -> [USBDevice] {
        let result = try CommandRunner(separateStandardError: true).run("/usr/bin/xcrun", [
            "devicectl", "list", "devices", "--quiet", "--timeout", "10", "--json-output", "/dev/stdout"
        ])
        let guidance = String(localized: "Could not list devices. Select Xcode in Settings → Locations → Command Line Tools and try again.")
        try result.requireSuccess(guidance)
        let addresses = try localAddresses()
        do {
            return try devices(from: Data(result.output.utf8), addresses: addresses)
        } catch {
            throw RelayError(message: "\(guidance) \(error.localizedDescription)")
        }
    }

    private static func localAddresses() throws -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { freeifaddrs(head) }
        var addresses = [String]()
        var cursor = head
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP),
                  let address = entry.ifa_addr, Int32(address.pointee.sa_family) == AF_INET6 else { continue }
            var bytes = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            guard withUnsafeBytes(of: bytes, { $0[0] & 0xfe == 0xfc }) else { continue }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &bytes, &text, socklen_t(text.count)) != nil else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            addresses.append(String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        return addresses
    }

    static func devices(from data: Data, addresses: [String]) throws -> [USBDevice] {
        struct Listing: Decodable {
            struct Result: Decodable { let devices: [Device] }
            struct Device: Decodable {
                struct Properties: Decodable {
                    struct State: Decodable { let name: String? }
                    let state: State?
                    let connection: Connection?
                    let hardware: Hardware?
                }
                struct Hardware: Decodable { let deviceType: String? }
                struct Connection: Decodable {
                    let transportType: String?
                    let state: String?
                    let tunnelState: String?
                    let tunnelIPAddressString: String?
                    let tunnelIPAddress: String?
                }
                let identifier: String
                let properties: Properties?
                let deviceProperties: Properties.State?
                let hardwareProperties: Hardware?
                let connectionProperties: Connection?
            }
            let result: Result
        }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        return listing.result.devices.compactMap { device in
            guard let connection = device.properties?.connection ?? device.connectionProperties,
                  connection.transportType == "wired",
                  (connection.state ?? connection.tunnelState) != "disconnected" else { return nil }
            let peer = connection.tunnelIPAddressString ?? connection.tunnelIPAddress
            // Match the Mac's address on this CoreDevice tunnel, never the VPN's address.
            let address = peer.flatMap { IPv6Address($0) }.flatMap { remote in
                addresses.first { address in
                    guard let local = IPv6Address(address) else { return false }
                    return local != remote && local.rawValue.prefix(8) == remote.rawValue.prefix(8)
                }
            }
            let name = device.properties?.state?.name ?? device.deviceProperties?.name
            let type = device.properties?.hardware?.deviceType ?? device.hardwareProperties?.deviceType
            return USBDevice(id: device.identifier, name: name ?? device.identifier, proxyAddress: address, deviceType: type)
        }
    }

    @concurrent
    func copyToPasteboard(_ value: String) async throws {
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data(value.utf8))
        try input.fileHandleForWriting.close()
        let runner = CommandRunner(standardInput: input.fileHandleForReading)
        let result = try runner.run("/usr/bin/xcrun", [
            "devicectl", "device", "pasteboard", "copy", "--device", id, "--timeout", "10"
        ])
        try result.requireSuccess(String(localized: "Could not copy to the device. Check your Xcode command line tools or enter the value manually."))
    }
}
