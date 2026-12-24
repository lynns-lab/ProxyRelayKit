import Foundation

@_spi(AppBootstrap) public enum ProxyRelayCLI {
    /// Handles the background job or an explicit command without opening a window.
    @MainActor
    public static func runIfRequested() {
        let arguments = CommandLine.arguments.dropFirst()
        guard arguments.first == "--cli" || isAgent else { return }
        Task { exit(await run(Array(arguments.dropFirst()))) }
        dispatchMain()
    }

    private static var isAgent: Bool {
        ProcessInfo.processInfo.environment[ProxymanAgent.agentEnvironmentKey] == "1"
    }

    struct Guidance: Encodable {
        let systemProxy = "Automatic relay requires the Mac system proxy and Proxyman's launch override to stay off so other Mac apps can use the VPN without going through Proxyman."
        let capture = "Use SimulatorProxy.install() in the simulator app or set the device's Wi-Fi proxy to Proxyman using the address and port from 'devices'."
        let nextStep: String?

        init(_ status: MacProxyStatus) {
            if let warning = status.setupWarning {
                nextStep = warning
            } else if !status.registered {
                nextStep = "To use automatic relay, stop any temporary relay in ProxyRelay, then run 'setup'. It turns off Proxyman's system proxy and launch override for you."
            } else if status.needsProxyChange {
                nextStep = "Run 'setup' again to turn off Proxyman's system proxy and launch override automatically."
            } else if !status.proxymanRunning {
                nextStep = "Open Proxyman and check 'status' again."
            } else if status.needsRefresh || status.externalProxy != .proxyRelay {
                nextStep = "Run 'setup' again to update the relay and reconnect Proxyman."
            } else if status.publishedProxymanPort == nil {
                nextStep = "Wait for the relay to start and check 'status' again. If the relay stays 'Not ready', rerun 'setup'."
            } else {
                nextStep = nil
            }
        }
    }

    struct StatusReport: Encodable {
        let status: MacProxyStatus

        private enum CodingKeys: String, CodingKey { case guidance }

        func encode(to encoder: Encoder) throws {
            try status.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(Guidance(status), forKey: .guidance)
        }
    }

    private static let help = """
        Usage: proxyrelay <command>
          status [--json]               Check settings and next steps without making changes.
          setup [--enable-mcp] [--json] Start Proxyman and the relay, turn off Proxyman's
                                        system proxy and route External Proxy through ProxyRelay.
          teardown [--json]             Disconnect ProxyRelay and unregister the relay.
          devices [--json]              Show Proxyman and wired device addresses and port.

        Run setup to turn off Proxyman's system proxy and its launch override.
        Keep both off to avoid routing other Mac apps through Proxyman.
        Use SimulatorProxy.install() in the simulator or 'devices' for iPhone and iPad.
        --enable-mcp enables Proxyman's MCP server persistently. No certificates are installed.
        """

    private static func json(_ result: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(result) + Data([10])
    }

    package static func run(_ arguments: [String]) async -> Int32 {
        let machine = arguments.contains("--json")
        do {
            if isAgent {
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
                    let data = action == .status ? try json(StatusReport(status: status)) : try json(status)
                    FileHandle.standardOutput.write(data)
                } else {
                    func state(_ value: Bool?) -> String { value.map { $0 ? "on" : "off" } ?? "unknown" }
                    print(status.ready ? "Ready" : "Not ready")
                    print("Relay: \(status.registered ? "registered" : "not registered")")
                    print("Proxyman: \(status.proxymanPort.map(String.init) ?? "not listening")")
                    print("External Proxy: \(status.externalProxy?.rawValue ?? "unknown")")
                    print("System Proxy: \(state(status.systemProxy))")
                    print("Proxyman System Proxy: \(state(status.proxymanSystemProxy))")
                    print("Override at Launch: \(state(status.overrideAtLaunch))")
                    if action == .status {
                        let guidance = Guidance(status)
                        if let next = guidance.nextStep { print(next) }
                        print(guidance.systemProxy)
                        print(guidance.capture)
                    }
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
        let (result, errors) = await DeviceLookup.read()
        if machine {
            FileHandle.standardOutput.write(try json(result))
        } else {
            print("Proxyman host: \(result.wifiAddress ?? "unavailable")")
            print("Proxyman port: \(result.proxymanPort?.description ?? "unavailable")")
            for device in result.devices {
                print("\(device.name)\t\(device.id)\t\(device.proxyAddress ?? "unavailable")")
            }
        }
        if !errors.messages.isEmpty { throw RelayError(message: errors.messages.joined(separator: "\n")) }
    }
}
