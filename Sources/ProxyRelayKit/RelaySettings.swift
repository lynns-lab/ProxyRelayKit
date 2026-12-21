import Darwin
import Foundation
import Network
import Security

package struct RelaySettings: Codable, Sendable {
    package static let path = "Application Support/ProxyRelay/SimulatorProxy.plist"

    package let port: UInt16
    package let certificate: Data

    package init(port: UInt16, certificate: Data) {
        self.port = port
        self.certificate = certificate
    }

    package static func current(at url: URL) throws -> Self? {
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
