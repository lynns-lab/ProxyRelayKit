# ProxyRelayKit

Use Proxyman to inspect and modify HTTP and HTTPS traffic from iOS Simulator,
iPhone, and iPad while your Mac stays connected to a VPN.

This project is in the design stage. The Mac app and proxy features are not
available yet.

## Proposed design

**ProxyRelay** is the planned Mac app. It will manage a local SOCKS5 relay
for Proxyman when Proxyman needs help reaching IPv4 destinations through
the Mac's existing network routes.

**ProxyRelayKit** is the Swift package for apps running in iOS Simulator.
It will let an app send requests to Proxyman without making Proxyman the
system proxy for the entire Mac.

For **iPhone and iPad**, ProxyRelay will show the proxy address and port to
enter in Wi-Fi settings, including an address to use over USB if the device
can't reach the Mac over Wi-Fi. This setup won't require the Swift package.

The design leaves VPN configuration and certificate trust under your control.
