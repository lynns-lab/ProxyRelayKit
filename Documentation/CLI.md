# Using the command line

The [Mac app](../README.md#install-the-mac-app) includes the CLI. If you
installed ProxyRelay in Applications, run the executable with `--cli`.

```sh
/Applications/ProxyRelay.app/Contents/MacOS/ProxyRelay --cli status --json
/Applications/ProxyRelay.app/Contents/MacOS/ProxyRelay --cli setup
/Applications/ProxyRelay.app/Contents/MacOS/ProxyRelay --cli devices
```

To run the same commands from source, use Xcode 27 or later and run these
commands from the repository root.

```sh
swift run --package-path Host proxyrelay status --json
swift run --package-path Host proxyrelay setup
swift run --package-path Host proxyrelay devices
```

If Proxyman's MCP server is off, turn it on in Proxyman or run `setup` with
`--enable-mcp`. This keeps the server enabled after teardown.

## What setup changes

Setup opens Proxyman if needed. It turns off Proxyman's system proxy and the
option to override the system proxy at launch. It registers a per-user launch
agent and points Proxyman's External Proxy at its SOCKS5 listener on
`127.0.0.1:19080`. The listener connects to IPv4 destinations over TCP. It
can't reach IPv6-only destinations or forward UDP.

The agent reserves the loopback port until teardown. While Proxyman runs,
the agent accepts connections and publishes the HTTP proxy port and public
CA certificate to the SDK. It doesn't install certificates. Run setup again
after upgrading ProxyRelay or changing Proxyman's port or certificate.

If another process owns the relay port or Proxyman has a conflicting External
Proxy configuration, resolve the conflict before running setup again.

## Inspect the connection

Use `status --json` to check the `ready` field. A successful status command
means the check completed. The relay may still be waiting for Proxyman.

Read `guidance.nextStep` when present. If Proxyman has turned on the system
proxy, `setup` turns it off and disables the launch override. If another app
controls the proxy, check the Mac’s network settings first. Leave any proxy
required by your VPN or organization in place.

For automatic relay, keep `systemProxy`, `proxymanSystemProxy` and
`overrideAtLaunch` off. The `guidance.systemProxy` and `guidance.capture`
fields explain why and how to connect the simulator app or device directly
to Proxyman. A missing setting means its value is unknown.

Use `devices` to find the Mac address and Proxyman port to enter on an iPhone
or iPad. The wired address is available when Xcode has a connection to the
device. Both commands leave the settings unchanged.

All four commands accept `--json` as the last argument. Errors go to standard
error with a nonzero exit status. If only one address lookup fails, `devices`
still prints the available results on standard output.

## Remove the relay

Keep Proxyman open and run `teardown`.

```sh
/Applications/ProxyRelay.app/Contents/MacOS/ProxyRelay --cli teardown
```

From source, run `swift run --package-path Host proxyrelay teardown`.

Teardown disables the relay's External Proxy route and removes the launch
agent. It leaves the system proxy and launch override unchanged. Restore
your previous preferences in Proxyman and remove any manual proxy on your
device.
