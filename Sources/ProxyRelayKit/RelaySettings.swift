import Darwin
import Foundation
import Network
import Security

@_spi(ProxyRelayHost) public struct RelaySettings: Codable, Equatable, Sendable {
    public static func file(in applicationSupport: URL) -> URL {
        applicationSupport.appending(component: "ProxyRelay", directoryHint: .isDirectory)
            .appending(component: "SimulatorProxy.plist", directoryHint: .notDirectory)
    }

    // Expanding "~" in the simulator would resolve the app's container, not the Mac user's home.
    static func fileOnHost(home: URL) throws -> URL {
        let directories = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, false)
        guard let directory = directories.first, directory.hasPrefix("~/") else {
            throw CocoaError(.fileReadUnknown)
        }
        return file(in: home.appending(path: directory.dropFirst(2), directoryHint: .isDirectory))
    }

    public let port: UInt16
    let certificate: Data

    public init(port: UInt16, certificate: Data) {
        self.port = port
        self.certificate = certificate
    }

    public static func current(at url: URL) throws -> Self? {
        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: url)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return nil
        }
        // A file left after a crash has no live publisher holding its exclusive lock.
        if flock(file.fileDescriptor, LOCK_SH | LOCK_NB) == 0 { return nil }
        guard errno == EWOULDBLOCK else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return try PropertyListDecoder().decode(Self.self, from: file.readToEnd() ?? Data())
    }

    func trustedPort() throws -> NWEndpoint.Port? {
        guard let port = NWEndpoint.Port(rawValue: port), port != .any,
              let certificate = SecCertificateCreateWithData(nil, certificate as CFData) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, nil), &trust)
        guard status == errSecSuccess, let trust else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let fetchStatus = SecTrustSetNetworkFetchAllowed(trust, false)
        guard fetchStatus == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(fetchStatus))
        }
        return SecTrustEvaluateWithError(trust, nil) ? port : nil
    }
}
