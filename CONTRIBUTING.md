# Contributing to ProxyRelayKit

## Build and test a change

Use a Mac running macOS 27 or later with Xcode 27 or later. Open
`ProxyRelayKit.xcworkspace` to work on the app and both packages together.
Select **ProxyRelay** and run it on **My Mac**.

For SDK tests, open the root `Package.swift` and choose **ProxyRelayKit**.
For simulator changes, use an iOS 17 or later runtime. From the repository
root, `xcodebuild test -workspace . -scheme ProxyRelayKit -destination 'platform=macOS'`
selects the SDK package explicitly.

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
