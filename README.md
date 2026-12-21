# ProxyRelayKit

Use Proxyman to inspect and modify HTTP and HTTPS traffic from iOS Simulator,
iPhone, and iPad while your Mac stays connected to a VPN.

This project is in the design stage. The Mac app and proxy features are not
available yet.

## Proposed design

**ProxyRelay** is the planned Mac app. It will provide a local SOCKS5 relay
that Proxyman can use to reach IPv4 destinations over the Mac's existing
network routes.

**ProxyRelayKit** is the Swift package for apps running in iOS Simulator.
It will let an app send requests to Proxyman without making Proxyman the
system proxy for the entire Mac.

For **iPhone and iPad**, ProxyRelay will show the proxy address and port to
enter in Wi-Fi settings, including an address to use over USB if the device
can't reach the Mac over Wi-Fi. This setup won't require the Swift package.

The design leaves VPN configuration and certificate trust under your control.

## Build the package

The package requires Swift 6.3 or later and targets iOS 17 and macOS 14 or later.

```sh
swift build --configuration release
xcodebuild build -scheme ProxyRelayKit -destination 'generic/platform=iOS Simulator'
```

## Test without Proxyman

```sh
xcodebuild test -scheme ProxyRelayKit -destination 'platform=macOS'
```

The routing test starts a listener on an available loopback port. It uses
a real `URLSession` and checks that the listener receives the expected HTTP
`CONNECT` request. The listener closes the connection before TLS starts.
You don't need Proxyman, a VPN, or a trusted test certificate to run the test.

## Build the documentation

Write comments and documentation in English. Document public APIs with
`///` comments so DocC can include them in the reference. Keep the
[module overview](Sources/ProxyRelayKit/ProxyRelayKit.docc/ProxyRelayKit.md)
in sync with the API.

```sh
xcodebuild docbuild \
  -scheme ProxyRelayKit \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/docc \
  OTHER_DOCC_FLAGS=--warnings-as-errors
```

## License

[MIT](LICENSE)
