import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class RelayModel {
    private(set) var status: MacProxyStatus?
    private(set) var operation: RelayController.Action?
    private(set) var statusError: String?
    var changeError: String?
    @ObservationIgnored private var terminationReply: (() -> Void)?
    var enableMCP = false

    var title: String {
        switch operation {
        case .setup: return "Setting Up Relay"
        case .teardown: return "Removing Relay"
        case .status: return "Checking Connection"
        case nil: break
        }
        guard let status else { return "Status Unavailable" }
        if status.ready { return "Relay Ready" }
        if status.externalProxy == .conflict { return "External Proxy Conflict" }
        if !status.registered { return "Relay Not Installed" }
        if !status.proxymanRunning { return "Waiting for Proxyman" }
        return "Relay Not Ready"
    }

    func requestTermination(reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard operation == .setup || operation == .teardown else { return .terminateNow }
        terminationReply = reply
        return .terminateLater
    }

    func perform(
        _ action: RelayController.Action,
        manage: @MainActor (RelayController.Action, Bool) async throws -> MacProxyStatus = {
            try await RelayController.manage($0, enableMCP: $1)
        }
    ) async {
        guard operation == nil else { return }
        operation = action
        defer {
            operation = nil
            let reply = terminationReply
            terminationReply = nil
            reply?()
        }
        statusError = nil
        if action != .status { changeError = nil }
        do {
            status = try await manage(action, action == .setup && enableMCP)
            if action == .setup { enableMCP = false }
        } catch {
            status = nil
            if action == .status {
                statusError = error.localizedDescription
            } else {
                changeError = error.localizedDescription
            }
        }
    }
}

/// Keeps the active setup or removal alive when the window closes.
@MainActor
@_spi(AppBootstrap) public final class ProxyRelayDelegate: NSObject, NSApplicationDelegate {
    fileprivate let model = RelayModel()

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.requestTermination { sender.reply(toApplicationShouldTerminate: true) }
    }
}

extension MacProxyStatus.Route {
    var title: String {
        switch self {
        case .inactive: "Off"
        case .paused: "Paused"
        case .proxyRelay: "127.0.0.1:\(IPv4Proxy.port.rawValue)"
        case .conflict: "Other configuration"
        }
    }
}

/// The Mac app's controls for the shared relay.
@_spi(AppBootstrap) public struct RelayView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable private var model: RelayModel

    public init(delegate: ProxyRelayDelegate) {
        model = delegate.model
    }

    public var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    if model.operation != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: model.status?.ready == true ? "checkmark.circle.fill" : "network")
                            .font(.title)
                            .foregroundStyle(model.status?.ready == true ? Color.green : Color.accentColor)
                            .accessibilityHidden(true)
                    }
                    Text(model.title).font(.headline)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await model.perform(.status) }
                    }
                    .keyboardShortcut("r")
                }
                if let error = model.changeError {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .textSelection(.enabled)
                        Spacer()
                        Button("Dismiss") { model.changeError = nil }
                    }
                }
                if let error = model.statusError, error != model.changeError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                }
                if let status = model.status {
                    LabeledContent("Proxyman", value: proxyDescription(status))
                    LabeledContent("External Proxy", value: status.externalProxy?.title ?? "Unavailable")
                    LabeledContent("Mac System Proxy", value: status.systemProxy.map { $0 ? "On" : "Off" } ?? "Unknown")
                }
            }
            Section {
                Toggle("Enable Proxyman’s MCP server during setup", isOn: $model.enableMCP)
                Text("Setup uses MCP to configure Proxyman. Enabling the server keeps it on after you remove the relay.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } header: {
                Text("Setup")
            } footer: {
                Text("Setup turns off Proxyman’s system proxy and launch override. It routes Proxyman through a local IPv4 relay that stays installed when you quit ProxyRelay.")
            }
            HStack {
                Button("Remove Relay", role: .destructive) {
                    Task { await model.perform(.teardown) }
                }
                Spacer()
                Button(model.status?.registered == true ? "Update Relay" : "Set Up Relay") {
                    Task { await model.perform(.setup) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
        .disabled(model.operation != nil)
        .task(id: scenePhase) {
            if scenePhase == .active { await model.perform(.status) }
        }
    }

    private func proxyDescription(_ status: MacProxyStatus) -> String {
        guard status.proxymanRunning else { return "Not running" }
        guard let port = status.proxymanPort else { return "Not listening" }
        return "Port \(port)"
    }
}
