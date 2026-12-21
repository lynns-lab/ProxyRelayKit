# ``ProxyRelayKit``

Inspect an app's network traffic in Proxyman while your Mac stays connected to a VPN.

## Overview

ProxyRelayKit targets iOS 27 or later and macOS 27 or later. The package is
in development and doesn't expose any public APIs yet.

### How traffic will reach Proxyman

An app running in iOS Simulator will opt in to proxying at launch. Its requests
will go to Proxyman on the Mac. Other apps on the Mac will keep their existing
proxy settings.

If Proxyman needs a relay to reach an IPv4 destination, the ProxyRelay Mac app
will provide one. The relay will use the Mac's existing network routes.

### Using a physical device

On iPhone and iPad, the planned setup uses the device's Wi-Fi proxy settings.
You won't need to link ProxyRelayKit into the app.
