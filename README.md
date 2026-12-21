# ProxyRelayKit

ProxyRelay lets you inspect traffic from iOS Simulator, iPhone and iPad in
Proxyman while your Mac stays connected to a VPN. It routes Proxyman's
outbound TCP connections through a local IPv4 relay.

## Installation

You'll need macOS 27 or later, Xcode 27 or later and Proxyman for Mac with
its bundled CLI and MCP server.

Open [ProxyRelayKit.xcworkspace](ProxyRelayKit.xcworkspace), select
**ProxyRelay** and run it on **My Mac**. In **Proxyman**, turn on
**Relay automatically with Proxyman** and choose **Set Up Relay**. If the
MCP server is off, choose **Enable MCP and Set Up**.

Setup turns off Proxyman's system proxy and launch override. The relay stays
installed when you quit the app. To remove it, leave Proxyman open, turn off
the switch and choose **Remove Relay**.

## Documentation

- [Connect a simulator, iPhone or iPad](Documentation/Setup.md)
- [Use the Swift SDK](Sources/ProxyRelayKit/ProxyRelayKit.docc/ProxyRelayKit.md)
- [Use the command line](Documentation/CLI.md)
- [Contribute](CONTRIBUTING.md)

## License

[MIT](LICENSE)
