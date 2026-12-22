struct DeviceLookup: Encodable, Sendable {
    let devices: [USBDevice]
    let wifiAddress: String?
    let proxymanPort: UInt16?

    struct Errors {
        var host: String?
        var wired: String?
        var messages: [String] { [host, wired].compactMap { $0 } }
    }

    @concurrent
    static func read(
        host: @Sendable () async throws -> ProxymanAgent.ProxyHost? = ProxymanAgent.currentHost,
        wired: @Sendable () async throws -> [USBDevice] = USBDevice.connected
    ) async -> (result: Self, errors: Errors) {
        async let desktop = host()
        async let connected = wired()
        var endpoint: ProxymanAgent.ProxyHost?
        var devices = [USBDevice]()
        var errors = Errors()
        do { endpoint = try await desktop }
        catch { errors.host = error.localizedDescription }
        do { devices = try await connected }
        catch { errors.wired = error.localizedDescription }
        return (Self(devices: devices, wifiAddress: endpoint?.ip, proxymanPort: endpoint?.port), errors)
    }
}
