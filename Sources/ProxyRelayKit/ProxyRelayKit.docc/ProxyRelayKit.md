# ``ProxyRelayKit``

Inspect traffic from an iOS Simulator app in Proxyman while your Mac stays connected to a VPN.

## Overview

Add the ProxyRelayKit product to an app targeting iOS 27 or later. The package
also builds on macOS 27 or later. Only iOS Simulator installs the proxy.

Start the relay on your Mac and trust Proxyman's certificate in the simulator.
To inspect HTTPS content, enable SSL Proxying for the hosts you want to inspect.
Call ``SimulatorProxy/install(socksProxyPort:)`` before the first request.

```swift
import ProxyRelayKit

func prepareNetworking() async throws {
    try await SimulatorProxy.install()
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
