import Darwin
import ProxyRelayHost

exit(await ProxyRelayCLI.run(Array(CommandLine.arguments.dropFirst())))
