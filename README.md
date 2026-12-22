# ProxyRelay

Inspect traffic from iOS Simulator, iPhone or iPad in Proxyman while your Mac
stays connected to a VPN. ProxyRelay sends Proxyman's outbound TCP connections
through a local IPv4 relay using your Mac's existing routes.

## Install the Mac app

You'll need an Apple silicon Mac running macOS 27 or later and Proxyman for Mac
with its bundled CLI and MCP server. For Simulator or USB connections, install
Xcode 27 or later.

Download the signed and notarized DMG from
[Releases](https://github.com/lynns-lab/ProxyRelayKit/releases), open it and
drag **ProxyRelay.app** to **Applications**. If no DMG is available yet,
[build the app from source](CONTRIBUTING.md#build-and-test-a-change).

## Set up the relay

Setup turns off Proxyman's system proxy and its option to override the system
proxy at launch. The automatic relay stays installed when you quit ProxyRelay.

1. Open ProxyRelay and select **Proxyman** in the sidebar.
2. Turn on **Relay automatically with Proxyman**. Choose **Set Up Relay** or,
   if the MCP server is off, **Enable MCP and Set Up**.
3. Wait for **Listening** next to **IPv4 Relay**, then connect your app or device.

| Where you're testing | How to connect |
| --- | --- |
| [iOS Simulator](Documentation/Setup.md#ios-simulator) | Add the ProxyRelayKit Swift package to your app and call `SimulatorProxy.install()` before the first request. Requires iOS 17 or later. |
| [iPhone or iPad](Documentation/Setup.md#iphone-or-ipad) | Open **Devices** and enter the server and port in the device's Wi-Fi proxy settings. No SDK is required. |

For an iPhone or iPad, you can [start a temporary relay](Documentation/Setup.md#use-a-temporary-relay)
instead of setting up the automatic relay. It runs only while ProxyRelay is open.

After upgrading the app, choose **Update Relay…**. To
[disconnect](Documentation/Setup.md#disconnect), leave Proxyman open and
choose **Remove Relay…**. Restore your previous proxy settings separately.

## Developer resources

- [Swift SDK](Sources/ProxyRelayKit/ProxyRelayKit.docc/ProxyRelayKit.md)
- [Command line](Documentation/CLI.md)
- [Build and contribute](CONTRIBUTING.md)
- [Package and publish a release](Documentation/Releasing.md)

## License

[MIT](LICENSE)
