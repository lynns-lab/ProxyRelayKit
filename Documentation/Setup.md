# Connect a simulator, iPhone or iPad

Open ProxyRelay on your Mac and select **Proxyman** in the sidebar.
Turn on **Relay automatically with Proxyman** and choose **Set Up Relay**.
If Proxyman's MCP server is off, choose **Enable MCP and Set Up**.

If Proxyman has turned on the Mac system proxy, setup turns it off and
disables the launch override for you. This keeps other Mac apps from routing
through Proxyman. If either setting turns back on, choose **Update Relay…**.
If the Mac uses a proxy that Proxyman doesn't control, check **System Settings
→ Network** first. Leave any proxy required by your VPN or organization on.

Wait for **Listening** next to **IPv4 Relay**. **Endpoints** shows both
proxy addresses.

ProxyRelay checks the relay status automatically. Choose **Update Relay**
below the switch after upgrading ProxyRelay or changing Proxyman's port or
certificate.

Proxyman sends outbound requests to the SOCKS5 relay at `127.0.0.1:19080`.
The relay opens IPv4 TCP connections using the Mac's existing routes. It
doesn't change VPN routes or add support for IPv6-only destinations or UDP.

## iOS Simulator

1. Install and trust Proxyman's CA certificate in the simulator you use.
2. Add `https://github.com/lynns-lab/ProxyRelayKit.git` as a Swift package
   dependency and link the **ProxyRelayKit** product to your app. The package
   supports deployment targets of iOS 16 and later.
3. Call `SimulatorProxy.install()` on the main actor at launch, before creating
   sessions or web views. Proxying requires an iOS 17 or later simulator.
   If your app supports iOS 16, guard the call with `if #available`.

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

The SDK applies to the calling app. Without a live relay and a trusted
certificate, it leaves networking unchanged. Restart the app after changing
Proxyman's port. See the [SDK overview](../Sources/ProxyRelayKit/ProxyRelayKit.docc/ProxyRelayKit.md)
for background transfers and WebKit behavior.

## iPhone or iPad

You can use a physical device without adding the SDK to your app.

1. In Proxyman, allow connections from devices on your network. Open
   **Devices** in ProxyRelay and choose **Refresh**.
2. For Wi-Fi, use the server and port under **Proxyman**. The copy buttons
   put each value on the Mac clipboard. For USB, use the values under
   **Connected USB Devices**. The copy buttons there send each value to the
   selected device's clipboard. If the address is missing, select the device
   in Xcode and refresh.
3. On the device, open **Settings → Wi-Fi**, tap the info button next to the
   active network, then choose **Configure Proxy → Manual**. Enter the server
   address and the Proxyman port shown on the Mac. Save the change.

To see HTTPS content, trust Proxyman's CA on the device and enable SSL Proxying
for the hosts you want to inspect. ProxyRelay never installs a certificate.

### Use a temporary relay

For a physical device, you can run the relay just while ProxyRelay is open.
With automatic relay off, select **Proxyman** and choose **Start Relay**,
then **Apply to Proxyman…** and **Enable SOCKS**. Choose **Disconnect and
Stop** when you finish. The simulator SDK requires the automatic relay.

## Disconnect

Restore the device's Wi-Fi proxy settings. To remove the automatic relay,
leave Proxyman open and choose **Remove Relay** below the switch.
This disables the relay's External Proxy route
and removes its launch agent. Then restart any simulator app that used the SDK.
Removal leaves the system proxy and launch override unchanged. If you enabled
MCP during setup, it stays enabled until you turn it off in Proxyman.
