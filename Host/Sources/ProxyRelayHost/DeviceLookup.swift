struct DeviceLookup: Encodable, Sendable {
    let devices: [USBDevice]
    let wifiAddress: String?
    let proxymanPort: UInt16?

    static func read(
        host: @Sendable () async throws -> ProxymanAgent.ProxyHost? = ProxymanAgent.currentHost,
        wired: @Sendable () async throws -> [USBDevice] = USBDevice.connected
    ) async -> (result: Self, errors: [String]) {
        async let desktop = host()
        async let connected = wired()
        var endpoint: ProxymanAgent.ProxyHost?
        var devices = [USBDevice]()
        var errors = [String]()
        do { endpoint = try await desktop }
        catch { errors.append(error.localizedDescription) }
        do { devices = try await connected }
        catch { errors.append(error.localizedDescription) }
        return (Self(devices: devices, wifiAddress: endpoint?.ip, proxymanPort: endpoint?.port), errors)
    }
}
