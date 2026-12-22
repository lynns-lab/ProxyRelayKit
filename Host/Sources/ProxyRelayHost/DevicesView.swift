import AppKit
import ImageIO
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
                    throw RelayError(localized: "Could not copy to the Mac clipboard.")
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

@MainActor @Observable
final class DeviceProxyGuideModel {
    private(set) var wifiSettings: CGImage?
    private(set) var wifiProxy: CGImage?
    private(set) var manualProxy: CGImage?

    func load() async {
        (wifiSettings, wifiProxy, manualProxy) = await Self.screenshots()
    }

    @concurrent
    private static func screenshots() async -> (CGImage?, CGImage?, CGImage?) {
        func image(_ name: String) -> CGImage? {
            guard let url = Bundle.module.url(forResource: name, withExtension: "png"),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        return (image("wifi-settings"), image("wifi-proxy"), image("manual-proxy"))
    }
}

private struct DeviceProxyGuide: View {
    @State private var model = DeviceProxyGuideModel()

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Step(title: String(localized: "1. Settings → Wi-Fi"), image: model.wifiSettings,
                     instruction: String(localized: "Tap ⓘ next to your Wi-Fi network."))
                Step(title: String(localized: "2. Configure Proxy"), image: model.wifiProxy,
                     instruction: String(localized: "Scroll down and tap Configure Proxy."))
                Step(title: String(localized: "3. Manual"), image: model.manualProxy,
                     instruction: String(localized: "Note the old settings, enter the server and port, then tap Save."))
            }
            .task { await model.load() }
        } header: {
            Text("Set Up the Wi-Fi Proxy")
        } footer: {
            Text("Restore the device’s previous proxy settings when you finish.")
        }
    }

    private struct Step: View {
        let title: String
        let image: CGImage?
        let instruction: String
        @State private var enlarged = false

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                if let image {
                    let preview = Image(image, scale: 1, label: Text(instruction)).resizable().scaledToFit()
                    Button {
                        enlarged = true
                    } label: {
                        preview.clipShape(.rect(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Enlarge \(title)")
                    .help("Click to enlarge")
                    .popover(isPresented: $enlarged) {
                        preview.frame(maxWidth: 350, maxHeight: 540)
                    }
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
                row(String(localized: "Server"), value: address)
            } else if device != nil {
                Text("Select the device in Xcode, then refresh.").foregroundStyle(.secondary)
            } else {
                LabeledContent("Server", value: String(localized: "Unavailable"))
            }
            if let port { row(String(localized: "Port"), value: String(port)) }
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
        let action = String(localized: "Copy \(field) to \(destination)")
        return HStack {
            Text(field)
            Spacer()
            Text(value).monospaced().foregroundStyle(.secondary).textSelection(.enabled)
            Button(action, systemImage: copiedValue == value ? "checkmark" : "doc.on.doc") {
                copiedValue = nil
                Task {
                    if await model.copy(value, to: device) { copiedValue = value }
                }
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .help(action)
            .disabled(model.copying.contains(device?.id))
        }
        .accessibilityElement(children: .contain)
    }
}
