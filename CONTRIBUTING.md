# Contributing to ProxyRelayKit

## Build and test a change

Use a Mac running macOS 27 or later with Xcode 27 or later. Open
`Package.swift` in Xcode and run the relevant tests in the **ProxyRelayKit**
scheme. For simulator changes, use an iOS 17 or later runtime.

For Mac relay and CLI changes, open `Host/Package.swift` and use the
**ProxyRelayHost-Package** scheme. The tests use loopback connections,
temporary files and simulated responses from Proxyman and launchctl.

The routing test uses a local listener to check the HTTP `CONNECT` request
from `URLSession`. You can run it without Proxyman, a VPN, or a trusted
test certificate.

For documentation changes, choose **Product → Build Documentation** in Xcode.

## Open a pull request

Describe the change and how you tested it. If you tested on a simulator or
physical device, include the OS version.
