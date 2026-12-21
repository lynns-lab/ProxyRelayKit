import Foundation

package enum ProxyRelayCLI {
    private static let help = """
        Usage: proxyrelay <command>
          status [--json]               Inspect the Mac without changing settings.
          setup [--enable-mcp] [--json] Start Proxyman and the relay, turn off Proxyman's
                                        system proxy and route External Proxy through ProxyRelay.
          teardown [--json]             Disconnect ProxyRelay and unregister the relay.
          devices [--json]              Show Proxyman and wired device addresses and port.

        --enable-mcp enables Proxyman's MCP server persistently. No certificates are installed.
        """

    private struct Devices: Encodable {
        let devices: [USBDevice]
        let wifiAddress: String?
        let proxymanPort: UInt16?
    }

    private static func json(_ result: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(result) + Data([10])
    }

    package static func run(_ arguments: [String]) async -> Int32 {
        let machine = arguments.contains("--json")
        do {
            if ProcessInfo.processInfo.environment[ProxymanAgent.agentEnvironmentKey] == "1" {
                try await ProxymanAgent.follow()
                return 0
            }
            var args = arguments
            if args.last == "--json" { args.removeLast() }
            switch args {
            case [], ["--help"], ["-h"], ["help"]:
                guard !machine else { throw RelayError(message: help) }
                print(help)
            case ["devices"]:
                try await listDevices(machine: machine)
            default:
                guard let command = args.first, let action = RelayController.Action(rawValue: command),
                      args.count == 1 || args == ["setup", "--enable-mcp"] else {
                    throw RelayError(message: help)
                }
                let status = try await RelayController.manage(action, enableMCP: args.contains("--enable-mcp"))
                if machine {
                    FileHandle.standardOutput.write(try json(status))
                } else {
                    print(status.ready ? "Ready" : "Not ready")
                    print("Relay: \(status.registered ? "registered" : "not registered")")
                    print("Proxyman: \(status.proxymanPort.map(String.init) ?? "not listening")")
                    print("External Proxy: \(status.externalProxy?.rawValue ?? "unknown")")
                    print("System Proxy: \(status.systemProxy.map { $0 ? "on" : "off" } ?? "unknown")")
                }
            }
            return 0
        } catch {
            let message = error.localizedDescription
            if machine, let data = try? json(["error": message]) {
                FileHandle.standardError.write(data)
            } else {
                FileHandle.standardError.write(Data((message + "\n").utf8))
            }
            return message == help ? EX_USAGE : 1
        }
    }

    private static func listDevices(machine: Bool) async throws {
        var host: ProxymanAgent.ProxyHost?
        var devices = [USBDevice]()
        var errors = [String]()
        do { host = try await ProxymanAgent.currentHost() }
        catch { errors.append(error.localizedDescription) }
        do { devices = try await USBDevice.connected() }
        catch { errors.append(error.localizedDescription) }
        if machine {
            let result = Devices(devices: devices, wifiAddress: host?.ip, proxymanPort: host?.port)
            FileHandle.standardOutput.write(try json(result))
        } else {
            print("Proxyman host: \(host?.ip ?? "unavailable")")
            print("Proxyman port: \(host?.port.description ?? "unavailable")")
            for device in devices {
                print("\(device.name)\t\(device.id)\t\(device.proxyAddress ?? "unavailable")")
            }
        }
        if !errors.isEmpty { throw RelayError(message: errors.joined(separator: "\n")) }
    }
}
