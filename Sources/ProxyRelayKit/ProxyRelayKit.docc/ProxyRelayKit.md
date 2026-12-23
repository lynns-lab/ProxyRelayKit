# ``ProxyRelayKit``

Inspect traffic from an iOS Simulator app in Proxyman while your Mac stays connected to a VPN.

## Overview

You can link ProxyRelayKit to apps targeting iOS 16 or later. The package
also builds on macOS 27 or later. Proxying requires an iOS 17 or later
simulator.

Start the relay on your Mac and trust Proxyman's certificate in the simulator.
To inspect HTTPS content, enable SSL Proxying for the hosts you want to inspect.
Call ``SimulatorProxy/install(socksProxyPort:)`` before the first request.

```swift
import ProxyRelayKit

@MainActor
func prepareNetworking() async throws {
    #if DEBUG && targetEnvironment(simulator)
    if #available(iOS 17, *) {
        try await SimulatorProxy.install()
    }
    #endif
}
```

The app reads the HTTP port and public certificate from the active relay.
Installation affects the entire simulator app process. It replaces the default
network proxy settings and uses Objective-C method exchange to configure new
WebKit data stores and background sessions. If the proxy becomes unavailable,
requests can connect directly. Restart the app after changing the proxy port.

On iPhone or iPad, set the device's Wi-Fi proxy instead. You don't need the SDK.

## Topics

### Simulator setup

- ``SimulatorProxy``
