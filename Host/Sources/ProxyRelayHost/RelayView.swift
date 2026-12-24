import AppKit
import Network
import Observation
import SwiftUI

@MainActor @Observable
final class RelayModel {
    let manual = ManualRelayModel()
    private(set) var snapshot: RelaySnapshot?
    private(set) var loadedWithoutPlist = false
    var automatic: Bool { snapshot?.registered == true || loadedWithoutPlist }
    private(set) var status: MacProxyStatus?
    private(set) var operation: RelayController.Action?
    private(set) var statusError: String?
    var changeError: String?
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var terminationReply: (() -> Void)?

    var title: String {
        if manual.isListening {
            return String(localized: "Listening · Total connections: \(manual.connectionCount)")
        }
        if manual.isActive { return String(localized: "Starting") }
        switch operation {
        case .setup: return String(localized: "Setting Up")
        case .teardown: return String(localized: "Removing")
        case .status, nil: break
        }
        guard let snapshot else { return String(localized: "Checking") }
        if loadedWithoutPlist { return String(localized: "Reinstall Relay") }
        if !snapshot.registered { return String(localized: "Stopped") }
        if !snapshot.proxymanRunning { return String(localized: "Waiting for Proxyman") }
        if status?.externalProxy == .conflict { return String(localized: "External Proxy Conflict") }
        if status?.ready == true { return String(localized: "Listening") }
        if snapshot.port == nil { return String(localized: "Waiting for Relay") }
        return String(localized: "Not Ready")
    }

    var canChange: Bool { (operation == nil || operation == .status) && !manual.isBusy }

    func requestTermination(reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard operation == .setup || operation == .teardown else { return .terminateNow }
        terminationReply = reply
        return .terminateLater
    }

    func observe() async {
        await perform(.status)
        var nextCheck = ContinuousClock.now + .seconds(15)
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            // External Proxy changes don't always change the local publication.
            // Check them less often because each MCP session starts a process.
            let local = await RelaySnapshot.read()
            if local != snapshot || (local.proxymanRunning && ContinuousClock.now >= nextCheck) {
                await perform(.status)
                nextCheck = .now + .seconds(15)
            }
        }
    }

    func perform(
        _ action: RelayController.Action, enableMCP: Bool = false,
        manage: (RelayController.Action, Bool) async throws -> MacProxyStatus = RelayController.manage,
        isLoaded: @Sendable () async throws -> Bool = { @concurrent in
            try ProxymanAgent.registration.isLoaded()
        }
    ) async {
        guard canChange, action == .status ? operation == nil : !manual.inUse else { return }
        // A confirmed change takes precedence over a status check already in flight.
        let id = UUID()
        requestID = id
        operation = action
        let manualReadError = manual.readError
        if action != .status { changeError = nil }
        var current: MacProxyStatus?
        let local: RelaySnapshot
        var checkError: String?
        do {
            let result = try await manage(action, action == .setup && enableMCP)
            current = result
            // Compare future polls with the state that produced this status. The
            // agent can publish a new port while Proxyman is answering the query.
            local = RelaySnapshot(registered: result.registered, proxymanRunning: result.proxymanRunning,
                                  port: result.publishedProxymanPort, systemProxy: result.systemProxy,
                                  certificateChanged: result.certificateChanged)
        } catch {
            if action == .status || error is RelayController.StatusReadError {
                checkError = error.localizedDescription
            } else {
                changeError = error.localizedDescription
            }
            local = await RelaySnapshot.read()
        }
        var loaded = false
        if !local.registered {
            // A loaded job can still own the port after its plist is removed.
            do { loaded = try await isLoaded() }
            catch { checkError = [checkError, error.localizedDescription].compactMap { $0 }.joined(separator: "\n") }
        }
        guard requestID == id else { return }
        status = current
        if current?.externalProxy != nil, let manualReadError {
            manual.clearReadError(manualReadError)
        }
        snapshot = local
        loadedWithoutPlist = loaded
        statusError = checkError
        requestID = nil
        operation = nil
        let reply = terminationReply
        terminationReply = nil
        reply?()
    }

    func openSettings() async {
        do { try await RelayController.openExternalProxySettings() }
        catch { changeError = error.localizedDescription }
    }
}

@MainActor @Observable
final class ManualRelayModel {
    private var task: Task<Void, Never>?
    @ObservationIgnored private var startupLock: FileHandle?
    @ObservationIgnored private var waitingForStartup: CheckedContinuation<Void, Never>?
    private(set) var listeningPort: NWEndpoint.Port?
    var isListening: Bool { listeningPort != nil }
    private(set) var connectionCount = 0
    private(set) var isBusy = false
    private enum RouteState { case unmanaged, unverified, enabling, connected, disabling }
    private var route = RouteState.unmanaged
    var needsCleanup: Bool { route == .enabling || route == .connected || route == .disabling }
    var inspectionFailed: Bool { route == .unverified }
    var canApply: Bool { isListening && (route == .unmanaged || route == .connected) && !isBusy }
    private var failure: Error?
    var error: String? { failure?.localizedDescription }
    fileprivate var readError: RelayController.StatusReadError? { failure as? RelayController.StatusReadError }
    private(set) var connectionError: String?

    var isActive: Bool { task != nil }
    var inUse: Bool { isActive || needsCleanup || inspectionFailed }

    isolated deinit { task?.cancel() }

    func start(
        on port: NWEndpoint.Port = IPv4Proxy.port,
        acquireLock: @escaping @Sendable () async throws -> FileHandle = { @concurrent in
            try await ProxymanAgent.registration.acquireLock()
        }
    ) {
        guard !inUse, !isBusy else { return }
        connectionCount = 0
        connectionError = nil
        failure = nil
        task = Task { [weak self] in
            do {
                // Serialize the bind with the CLI's port check. Once bound, the
                // socket itself prevents automatic setup from claiming the port.
                if port == IPv4Proxy.port {
                    self?.startupLock = try await acquireLock()
                    try Task.checkCancellation()
                }
                try await IPv4Proxy.run(on: port) { [weak self] event in
                    await self?.apply(event)
                }
            } catch {
                if !Task.isCancelled { self?.connectionError = error.localizedDescription }
            }
            self?.listeningPort = nil
            self?.task = nil
            self?.finishStartup()
        }
    }

    private func finishStartup() {
        startupLock = nil
        waitingForStartup?.resume()
        waitingForStartup = nil
    }

    private func apply(_ event: IPv4Proxy.Event) {
        guard task?.isCancelled == false else { return }
        switch event {
        case .ready(let port):
            listeningPort = port
            finishStartup()
        case .connected: connectionCount += 1
        case .failure(let message): connectionError = message
        }
    }

    func enableExternalProxy(
        setRoute: (Bool) async throws -> Void = RelayController.setManualRoute
    ) async {
        guard canApply else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await setRoute(true)
            route = .connected
            failure = nil
        } catch {
            if error is RelayController.UnconfirmedRoute { route = .enabling }
            failure = error
        }
    }

    fileprivate func clearReadError(_ previous: RelayController.StatusReadError) {
        // A manual operation can fail while an earlier status check is in flight.
        if readError === previous { failure = nil }
    }

    // The user can also point Proxyman at the listener from its own settings.
    func checkExternalProxy(
        targetsRelay: () async throws -> Bool = RelayController.targetsManualRelay
    ) async {
        guard isActive || inspectionFailed, !needsCleanup, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        if isActive && !isListening {
            await withCheckedContinuation { waitingForStartup = $0 }
        }
        guard isListening else { return }
        do {
            let connected = try await targetsRelay()
            guard isListening else { return }
            if connected {
                route = .connected
                failure = RelayError(localized: "Proxyman is using this relay. Disconnect it before stopping.")
            } else {
                route = .unmanaged
                failure = nil
            }
        } catch {
            route = .unverified
            failure = RelayError(localized: "Check External Proxy before stopping. \(error.localizedDescription)")
        }
    }

    func stop(
        manuallyRestored: Bool = false,
        targetsRelay: () async throws -> Bool = RelayController.targetsManualRelay,
        setRoute: (Bool) async throws -> Void = RelayController.setManualRoute
    ) async {
        guard !isBusy else { return }
        if !needsCleanup && !manuallyRestored {
            await checkExternalProxy(targetsRelay: targetsRelay)
            guard isActive, !needsCleanup, !inspectionFailed else { return }
        }
        isBusy = true
        defer { isBusy = false }
        if needsCleanup && !manuallyRestored {
            do {
                // An inactive route can precede a delayed enable. Keep listening
                // until we see it or the user confirms a manual disconnection.
                if route == .enabling {
                    guard try await targetsRelay() else {
                        failure = RelayError(localized: "The change is still unconfirmed. Retry when Proxyman connects or confirm that you disconnected it manually.")
                        return
                    }
                    route = .connected
                }
                try await setRoute(false)
            } catch {
                if error is RelayController.UnconfirmedRoute { route = .disabling }
                // The listener still needs cleanup even if a later read succeeds.
                failure = RelayError(message: error.localizedDescription)
                return
            }
        }
        route = .unmanaged
        failure = nil
        connectionError = nil
        task?.cancel()
        await task?.value
    }
}

/// Keeps the listener and in-flight changes alive across window and sidebar changes.
@MainActor
@_spi(AppBootstrap) public final class ProxyRelayDelegate: NSObject, NSApplicationDelegate {
    fileprivate let model = RelayModel()
    let devices = DevicesModel()

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let manual = model.manual
        guard !manual.isBusy else { return .terminateCancel }
        guard manual.inUse else {
            return model.requestTermination { sender.reply(toApplicationShouldTerminate: true) }
        }
        Task {
            await manual.checkExternalProxy()
            let quit = await confirmTermination(of: manual)
            sender.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }

    private func confirmTermination(of manual: ManualRelayModel) async -> Bool {
        if manual.inspectionFailed {
            let alert = NSAlert()
            alert.messageText = String(localized: "Quit without disconnecting External Proxy?")
            alert.informativeText = manual.error ?? String(localized: "Proxyman may still point to the relay.")
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.addButton(withTitle: String(localized: "Quit Anyway"))
            return alert.runModal() == .alertSecondButtonReturn
        }
        guard manual.needsCleanup else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Turn off External Proxy and quit?")
        alert.informativeText = String(localized: "Proxyman can’t reach the manual relay after ProxyRelay quits.")
        alert.addButton(withTitle: String(localized: "Turn Off and Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "I Already Disconnected"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            await manual.stop()
            if let message = manual.error {
                let failure = NSAlert()
                failure.messageText = message
                failure.runModal()
            }
            return !manual.needsCleanup
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }
}

extension MacProxyStatus.Route {
    var title: String {
        switch self {
        case .inactive: String(localized: "Off")
        case .paused: String(localized: "Paused")
        case .proxyRelay: "127.0.0.1:\(IPv4Proxy.port.rawValue)"
        case .conflict: String(localized: "Other configuration")
        }
    }
}

/// Controls for Proxyman's automatic and temporary IPv4 relays.
@_spi(AppBootstrap) public struct RelayView: View {
    @Environment(\.scenePhase) private var scenePhase
    private let model: RelayModel
    @State private var confirmSetup = false
    @State private var confirmStop = false

    public init(delegate: ProxyRelayDelegate) {
        model = delegate.model
    }

    private var registered: Bool { model.automatic }
    private var active: Bool { model.manual.isListening || model.status?.ready == true }
    private var port: UInt16? {
        if let status = model.status { return status.proxymanPort }
        return model.snapshot?.proxymanRunning == true ? model.snapshot?.port : nil
    }

    private func proxySetting(_ title: LocalizedStringKey, enabled: Bool?, warning: LocalizedStringKey) -> some View {
        LabeledContent {
            if let enabled {
                if enabled {
                    Label("On", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Label("Off", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            } else {
                Text("Unknown")
            }
        } label: {
            Text(title)
            if enabled == true { Text(warning) }
        }
    }

    @ViewBuilder
    private var proxyGuidance: some View {
        if let warning = model.status?.setupWarning {
            Text(warning)
        } else if model.status == nil, model.statusError != nil, model.snapshot?.proxymanRunning == true {
            let action = registered ? String(localized: "Enable MCP and Update") : String(localized: "Enable MCP and Set Up")
            Text("If Proxyman’s MCP server is off, choose “\(action)” when setting up the relay.")
        } else if registered && model.status?.needsProxyChange == true {
            Text("Choose “Update Relay…” to turn off Proxyman’s system proxy and launch override.")
        } else if model.status?.systemProxyOff == true {
            Text("With both settings off, other Mac apps can use the VPN without going through Proxyman.")
        }
    }

    public var body: some View {
        let setupTitle: LocalizedStringKey = registered ? "Update the automatic relay?" : "Set up the automatic relay?"
        Form {
            Section {
                LabeledContent("IPv4 Relay") {
                    HStack(spacing: 6) {
                        Circle().fill(active ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(model.title)
                    }
                }
                .accessibilityValue(model.title)
                proxySetting("Mac System Proxy", enabled: model.snapshot?.systemProxy,
                             warning: "Other Mac apps may also use this proxy.")
                if model.status?.proxymanSystemProxy == true, model.snapshot?.systemProxy != true {
                    proxySetting("Proxyman System Proxy", enabled: model.status?.proxymanSystemProxy,
                                 warning: "Other Mac apps may also use this proxy.")
                }
                proxySetting("Override at Proxyman Launch", enabled: model.status?.overrideAtLaunch,
                             warning: "Proxyman turns the system proxy back on when it starts.")
                Toggle(isOn: Binding(
                    get: { registered },
                    set: { enabled in
                        if enabled { confirmSetup = true }
                        else { confirmStop = true }
                    }
                )) {
                    Text("Relay automatically with Proxyman")
                    if !registered, !model.manual.inUse, model.status?.setupWarning == nil,
                       model.status?.needsProxyChange == true {
                        Text("Turn this on and choose “Set Up Relay”. ProxyRelay turns off both Proxyman settings for you.")
                    }
                }
                .toggleStyle(.switch)
                .disabled(model.snapshot == nil || !model.canChange || model.manual.inUse)
                .confirmationDialog("Remove the automatic relay?", isPresented: $confirmStop) {
                    Button("Open External Proxy…") { Task { await model.openSettings() } }
                    Button("Remove Relay", role: .destructive) { Task { await model.perform(.teardown) } }
                } message: {
                    Text("This disconnects Proxyman from the relay and removes its launch agent. This leaves the Mac system proxy unchanged.")
                }
                if registered && !model.manual.inUse {
                    HStack {
                        if model.status?.ready != true && model.snapshot?.proxymanRunning == true {
                            Button("Show Log") {
                                NSWorkspace.shared.activateFileViewerSelecting([ProxymanAgent.registration.logURL])
                            }
                        }
                        Spacer()
                        Button("Update Relay…") { confirmSetup = true }
                        Button("Remove Relay…", role: .destructive) { confirmStop = true }
                    }
                    .disabled(!model.canChange)
                } else if model.snapshot != nil {
                    ManualRelay(model: model.manual).disabled(!model.canChange)
                }
            } header: {
                Text("Relay")
            } footer: {
                if !model.manual.inUse { proxyGuidance }
            }
            Section("Endpoints") {
                LabeledContent("Proxyman", value: port.map { "127.0.0.1:\($0)" } ?? "—")
                LabeledContent("SOCKS5", value: "127.0.0.1:\(IPv4Proxy.port.rawValue)")
                if let route = model.status?.externalProxy, !model.manual.inUse, route != (registered ? .proxyRelay : .inactive) {
                    LabeledContent("External Proxy", value: route.title)
                }
            }
            .textSelection(.enabled)
            if let error = model.changeError {
                HStack {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { model.changeError = nil }
                }
            }
            if let error = model.statusError ?? model.snapshot?.error, error != model.changeError {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .confirmationDialog(setupTitle, isPresented: $confirmSetup) {
            let setup: LocalizedStringKey = registered ? "Update Relay" : "Set Up Relay"
            let enableMCP: LocalizedStringKey = registered ? "Enable MCP and Update" : "Enable MCP and Set Up"
            Button(setup) { Task { await model.perform(.setup) } }
            Button(enableMCP) { Task { await model.perform(.setup, enableMCP: true) } }
        } message: {
            Text("Setup turns off Proxyman’s system proxy and launch override, routes External Proxy through the relay, and keeps the relay installed after you quit. If you enable the MCP server, it stays on until you turn it off in Proxyman.")
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("External Proxy…") { Task { await model.openSettings() } }
                    .disabled(!model.canChange)
            }
        }
        .onChange(of: model.manual.inUse) {
            if !model.manual.inUse { Task { await model.perform(.status) } }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await model.observe() }
        }
    }
}

private struct ManualRelay: View {
    let model: ManualRelayModel
    @State private var confirmSettings = false

    var body: some View {
        HStack {
            Text("Manual Relay")
            Spacer()
            if !model.inUse {
                Button("Start Relay") { model.start() }
            }
            if model.canApply {
                let apply: LocalizedStringKey = model.needsCleanup ? "Reapply…" : "Apply to Proxyman…"
                Button(apply) { confirmSettings = true }
            }
            if model.inUse {
                let stop: LocalizedStringKey = model.needsCleanup ? "Disconnect and Stop" : "Stop Relay"
                Button(stop) {
                    Task { await model.stop() }
                }
            }
        }
        .confirmationDialog("Change Proxyman’s External Proxy?", isPresented: $confirmSettings) {
            Button("Enable SOCKS") { Task { await model.enableExternalProxy() } }
        } message: {
            Text("Proxyman will use SOCKS5 at 127.0.0.1:\(String(IPv4Proxy.port.rawValue)). Stopping this relay turns off External Proxy.")
        }
        if model.needsCleanup || model.inspectionFailed {
            let stop: LocalizedStringKey = model.inspectionFailed
                ? "Stop Without Disconnecting" : "I Already Disconnected — Stop Relay"
            Button(stop) {
                Task { await model.stop(manuallyRestored: true) }
            }
        }
        if let error = model.error {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
        }
        if let error = model.connectionError {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
        }
    }
}
