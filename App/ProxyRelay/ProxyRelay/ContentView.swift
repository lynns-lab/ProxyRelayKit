@_spi(AppBootstrap) import ProxyRelayHost
import SwiftUI

private enum Pane: CaseIterable, Identifiable {
    case proxyman
    case devices

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .proxyman: "Proxyman"
        case .devices: "Devices"
        }
    }

    var symbol: String {
        switch self {
        case .proxyman: "network"
        case .devices: "ipad.and.iphone"
        }
    }
}

struct ContentView: View {
    let delegate: ProxyRelayDelegate
    @State private var selection: Pane? = .proxyman

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(Pane.allCases) { pane in
                    Label(pane.title, systemImage: pane.symbol).tag(pane)
                }
                Section {
                    Link(destination: URL(string: "https://github.com/lynns-lab/ProxyRelayKit/blob/main/Documentation/Setup.md")!) {
                        Label("Setup Guide", systemImage: "arrow.up.right.square")
                    }
                    .selectionDisabled()
                    .help("Open the setup guide on GitHub")
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 145, ideal: 170, max: 210)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch selection {
                case .proxyman, nil: RelayView(delegate: delegate)
                case .devices: DevicesView(delegate: delegate)
                }
            }
            .formStyle(.grouped)
            .navigationTitle((selection ?? .proxyman).title)
        }
        .frame(minWidth: 630, minHeight: 360)
    }
}
