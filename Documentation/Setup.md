# Connect a simulator, iPhone or iPad

Open ProxyRelay on your Mac and choose **Set Up Relay** on the **Relay** tab.
Wait for **Relay Ready**. The status shows the Proxyman HTTP port, the
External Proxy destination and the Mac system proxy setting.

Proxyman sends outbound requests to the SOCKS5 relay at `127.0.0.1:19080`.
The relay opens IPv4 TCP connections using the Mac's existing routes. It
doesn't change VPN routes or add support for IPv6-only destinations or UDP.

## iOS Simulator

1. Install and trust Proxyman's CA certificate in the simulator you use.
2. Add `https://github.com/lynns-lab/ProxyRelayKit.git` as a Swift package
   dependency and link the **ProxyRelayKit** product to your app. The SDK
   supports iOS 17 and later.
3. Call the SDK on the main actor at launch, before creating sessions or web
   views. Limit the call to your debugging configuration.

```swift
import ProxyRelayKit

@MainActor
func prepareNetworking() async throws {
    #if DEBUG && targetEnvironment(simulator)
    try await SimulatorProxy.install()
    #endif
}
```

The SDK applies to the calling app. Without a live relay and a trusted
certificate, it leaves networking unchanged. Restart the app after changing
Proxyman's port. See the [SDK overview](../Sources/ProxyRelayKit/ProxyRelayKit.docc/ProxyRelayKit.md)
for background transfers and WebKit behavior.

## iPhone or iPad

You can use a physical device without adding the SDK to your app.

1. In Proxyman, allow connections from devices on your network. Open
   **Devices** in ProxyRelay and choose **Refresh**.
2. For Wi-Fi, use the server address shown under **Wi-Fi Proxy**. For a
   device connected over USB, use the address next to its name under
   **Wired Devices**. If you don't see an address, check that Xcode can
   communicate with the device and refresh. **Copy Server to Device** puts
   the wired address on that device's clipboard.
3. On the device, open **Settings → Wi-Fi**, tap the info button next to the
   active network, then choose **Configure Proxy → Manual**. Enter the server
   address and the Proxyman port shown on the Mac. Save the change.

To see HTTPS content, trust Proxyman's CA on the device and enable SSL Proxying
for the hosts you want to inspect. ProxyRelay never installs a certificate.

## Disconnect

Turn off the device's manual Wi-Fi proxy. With Proxyman open, choose
**Remove Relay** on the Mac. This disables the relay's External Proxy route
and removes its launch agent. Then restart any simulator app that used the SDK.
The system proxy and launch override stay off. If you enabled MCP during
setup, it stays enabled until you turn it off in Proxyman.
