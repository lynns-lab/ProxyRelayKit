import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class DevicesModel {
    private(set) var result: DeviceLookup?
    private(set) var errors = DeviceLookup.Errors()
    private(set) var isBusy = false
    private(set) var copying = Set<USBDevice.ID?>()
    private(set) var copyErrors: [USBDevice.ID?: String] = [:]

    func copy(
        _ value: String, to device: USBDevice?,
        write: (USBDevice, String) async throws -> Void = { try await $0.copyToPasteboard($1) }
    ) async -> Bool {
        let id = device?.id
        guard copying.insert(id).inserted else { return false }
        defer { copying.remove(id) }
        copyErrors[id] = nil
        do {
            if let device {
                try await write(device, value)
            } else {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard pasteboard.setString(value, forType: .string) else {
                    throw RelayError(message: "Could not copy to the Mac clipboard.")
                }
            }
            return true
        } catch {
            copyErrors[id] = error.localizedDescription
            return false
        }
    }

    func refresh(
        host: @Sendable () async throws -> ProxymanAgent.ProxyHost? = ProxymanAgent.currentHost,
        wired: @Sendable () async throws -> [USBDevice] = USBDevice.connected
    ) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        (result, errors) = await DeviceLookup.read(host: host, wired: wired)
    }
}

/// Wi-Fi and wired server addresses for the device's manual HTTP proxy.
@_spi(AppBootstrap) public struct DevicesView: View {
    @Environment(\.scenePhase) private var scenePhase
    private let model: DevicesModel

    public init(delegate: ProxyRelayDelegate) {
        model = delegate.devices
    }

    public var body: some View {
        Form {
            Section("Proxyman") {
                if let error = model.errors.host {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                } else if let port = model.result?.proxymanPort {
                    DeviceProxySettings(model: model, address: model.result?.wifiAddress, port: port, device: nil)
                } else if model.isBusy {
                    ProgressView("Checking Proxyman").controlSize(.small)
                } else {
                    Text("Open Proxyman and refresh to see its address and port.").foregroundStyle(.secondary)
                }
            }
            DeviceProxyGuide()
            Section {
                if let error = model.errors.wired {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                } else if let devices = model.result?.devices {
                    if devices.isEmpty {
                        Text("No devices connected.").foregroundStyle(.secondary)
                    }
                    ForEach(devices) { device in
                        Label(device.name, systemImage: device.symbol)
                        DeviceProxySettings(model: model, address: device.proxyAddress, port: model.result?.proxymanPort, device: device)
                    }
                } else {
                    ProgressView("Checking devices").controlSize(.small)
                }
            } header: {
                Text("Connected USB Devices")
            } footer: {
                Text("If your device can’t reach the Mac over Wi-Fi, connect it by USB and use the address shown here. Copy buttons in this section send values to the device.")
            }
        }
        .disabled(model.isBusy)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .disabled(model.isBusy)
                    .keyboardShortcut("r")
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await model.refresh() }
        }
    }
}

private struct DeviceProxyGuide: View {
    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Step(title: "1. Settings → Wi-Fi", instruction: "Tap ⓘ next to your network.") {
                    Label("Wi-Fi", systemImage: "wifi")
                    Divider()
                    HStack {
                        Image(systemName: "checkmark").foregroundStyle(.blue)
                        Text("Network")
                        Spacer()
                        Image(systemName: "info.circle").foregroundStyle(.blue)
                    }
                }
                Step(title: "2. Configure Proxy", instruction: "Scroll down and tap Configure Proxy.") {
                    Text("HTTP Proxy").foregroundStyle(.secondary)
                    Divider()
                    HStack {
                        Text("Configure Proxy")
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                }
                Step(title: "3. Manual", instruction: "Note the old settings, enter the server and port, then tap Save.") {
                    HStack {
                        Text("Manual")
                        Spacer()
                        Image(systemName: "checkmark").foregroundStyle(.blue)
                    }
                    Divider()
                    Text("Server").foregroundStyle(.secondary)
                    Text("Port").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Set Up the Wi-Fi Proxy")
        } footer: {
            Text("Restore the device’s previous proxy settings when you finish.")
        }
    }

    private struct Step<Content: View>: View {
        let title: String
        let instruction: String
        @ViewBuilder let content: Content
        @State private var enlarged = false

        private var preview: some View {
            VStack(alignment: .leading, spacing: 8) { content }
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 100)
                .background(.background, in: .rect(cornerRadius: 10))
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                Button { enlarged = true } label: {
                    preview.font(.caption).minimumScaleFactor(0.8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Enlarge " + title)
                .help("Click to enlarge")
                .popover(isPresented: $enlarged) {
                    preview.font(.title2).frame(width: 300).padding()
                        .accessibilityLabel(instruction)
                }
                Text(instruction).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DeviceProxySettings: View {
    let model: DevicesModel
    let address: String?
    let port: UInt16?
    let device: USBDevice?
    private var destination: String { device?.name ?? "Mac" }
    @State private var copiedValue: String?

    var body: some View {
        Group {
            if let address, !address.isEmpty {
                row("Server", value: address)
            } else if device != nil {
                Text("Select the device in Xcode, then refresh.").foregroundStyle(.secondary)
            } else {
                LabeledContent("Server", value: "Unavailable")
            }
            if let port { row("Port", value: String(port)) }
            if let copyError = model.copyErrors[device?.id] {
                Text(copyError).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .task(id: copiedValue) {
            guard copiedValue != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            copiedValue = nil
        }
    }

    private func row(_ field: String, value: String) -> some View {
        HStack {
            Text(field)
            Spacer()
            Text(value).monospaced().foregroundStyle(.secondary).textSelection(.enabled)
            Button("Copy \(field) to \(destination)", systemImage: copiedValue == value ? "checkmark" : "doc.on.doc") {
                copiedValue = nil
                Task {
                    if await model.copy(value, to: device) { copiedValue = value }
                }
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .help("Copy \(field) to \(destination)")
            .disabled(model.copying.contains(device?.id))
        }
        .accessibilityElement(children: .contain)
    }
}
