import Observation
import SwiftUI

@MainActor @Observable
final class DevicesModel {
    private(set) var result: DeviceLookup?
    private(set) var errors: [String] = []
    private(set) var isBusy = false
    private(set) var copyMessage: String?

    func refresh(
        host: @Sendable () async throws -> ProxymanAgent.ProxyHost? = ProxymanAgent.currentHost,
        wired: @Sendable () async throws -> [USBDevice] = USBDevice.connected
    ) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        copyMessage = nil
        (result, errors) = await DeviceLookup.read(host: host, wired: wired)
    }

    func copy(_ address: String, to device: USBDevice) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await device.copyToPasteboard(address)
            copyMessage = "Copied the server address to \(device.name)."
        } catch {
            copyMessage = error.localizedDescription
        }
    }
}

/// Wi-Fi and wired server addresses for the device's manual HTTP proxy.
@_spi(AppBootstrap) public struct DevicesView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = DevicesModel()

    public init() {}

    public var body: some View {
        Form {
            Section {
                HStack {
                    Label("Wi-Fi Proxy", systemImage: "wifi").font(.headline)
                    Spacer()
                    if model.isBusy { ProgressView().controlSize(.small) }
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await model.refresh() }
                    }
                    .keyboardShortcut("r")
                }
                LabeledContent("Server", value: model.result?.wifiAddress ?? "Unavailable")
                LabeledContent("Port", value: model.result?.proxymanPort?.description ?? "Unavailable")
                if !model.errors.isEmpty {
                    Label(model.errors.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                } else if let result = model.result, result.proxymanPort == nil {
                    Text("Open Proxyman and refresh to see its address and port.")
                }
            } footer: {
                Text("On your iPhone or iPad, open Settings → Wi-Fi, tap the info button next to your network, then choose Configure Proxy → Manual.")
            }
            Section {
                if let result = model.result {
                    if result.devices.isEmpty {
                        Text("Connect your device by USB and refresh. Xcode must be able to see the device.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(result.devices) { device in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(device.name, systemImage: device.symbol).font(.headline)
                            if let address = device.proxyAddress {
                                Text(address).monospaced()
                                Button("Copy Server to Device", systemImage: "doc.on.doc") {
                                    Task { await model.copy(address, to: device) }
                                }
                                .disabled(result.proxymanPort == nil)
                            } else {
                                Text("No wired address yet. Check the connection in Xcode, then refresh.")
                            }
                        }
                    }
                    if let message = model.copyMessage { Text(message) }
                }
            } header: {
                Text("Wired Devices")
            } footer: {
                Text("For a wired device, use its server address with the same Proxyman port. Turn off the device proxy when you finish.")
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
        .disabled(model.isBusy)
        .task(id: scenePhase) {
            if scenePhase == .active { await model.refresh() }
        }
    }
}
