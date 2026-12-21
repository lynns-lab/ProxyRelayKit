import Darwin
import Dispatch
import Foundation
import LightweightCodeRequirements

// proxyman-cli can change External Proxy but cannot read the current destination.
// Keep one signed stdio bridge for the read, change and verification.
final class ProxymanBridge {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var requestID = 0

    init(app: URL) throws {
        process.executableURL = try ProxymanAgent.tool(named: "mcp-server", in: app)
        process.launchRequirement = try .allOf {
            TeamIdentifier("3X57WP8E8V")
            SigningIdentifier("mcp-server")
            ValidationCategory.in(.developerID, .appStore)
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        try process.run()
        do {
            let result = try request("initialize", [
                "protocolVersion": "2025-06-18", "capabilities": [:],
                "clientInfo": ["name": "ProxyRelay", "version": "1"]
            ])
            guard result["protocolVersion"] as? String == "2025-06-18" else {
                throw RelayError(localized: "Proxyman returned an unsupported MCP protocol version.")
            }
            try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        } catch {
            close()
            throw error
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    @discardableResult
    func call(_ name: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        let result = try request("tools/call", ["name": name, "arguments": arguments])
        guard result["isError"] as? Bool != true else {
            // Do not echo raw bridge diagnostics: they can contain proxy credentials.
            throw RelayError(localized: "Proxyman could not run \(name). Check that Proxyman is running and its MCP server is enabled.")
        }
        return result["structuredContent"] as? [String: Any] ?? [:]
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0a)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func request(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        requestID += 1
        try send(["jsonrpc": "2.0", "id": requestID, "method": method, "params": params])
        let deadline = DispatchTime.now() + .seconds(10)
        while true {
            if let newline = buffer.firstIndex(of: 0x0a) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                if line.isEmpty { continue }
                let response = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                guard response?["id"] as? Int == requestID else { continue }
                guard let result = response?["result"] as? [String: Any] else {
                    throw RelayError(localized: "The Proxyman MCP server could not handle \(method).")
                }
                return result
            }
            let now = DispatchTime.now()
            guard now < deadline else { throw POSIXError(.ETIMEDOUT) }
            let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let count = poll(&fd, 1, Int32(remaining))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw POSIXError(count == 0 ? .ETIMEDOUT : (.init(rawValue: errno) ?? .EIO))
            }
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else {
                throw RelayError(localized: "Lost the connection to Proxyman. Check the MCP server settings.")
            }
            buffer.append(data)
        }
    }
}
