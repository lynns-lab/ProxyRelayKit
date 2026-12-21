import Darwin
@_spi(AppBootstrap) import ProxyRelayHost

exit(await ProxyRelayCLI.run(Array(CommandLine.arguments.dropFirst())))
