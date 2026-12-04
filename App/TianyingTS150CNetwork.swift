extension TianyingTS150COutput {
    convenience init() {
        self.init(locateInstrument: Self.wifiEndpoints)
    }

    private static func wifiEndpoints(configuredLocal: String, configuredTarget: String) throws -> [Endpoint] {
        guard let local = ReceiverConfiguration.wifiIPv4Address(),
              PxcConnection.gateway(for: local) == PxcConnection.gateway(for: configuredLocal) else {
            throw TailingError.timeout("等待天鹰仪表 Wi-Fi")
        }

        let target = configuredTarget.isEmpty ? (PxcConnection.gateway(for: local) ?? "") : configuredTarget
        let direct = Endpoint(local: local, target: target)
        var endpoints: [Endpoint] = []
        if configuredTarget.isEmpty, let service = EasyConnDiscovery.find(expected: nil), service.address != local,
           PxcConnection.gateway(for: service.address) == PxcConnection.gateway(for: local) {
            var discovered = Endpoint(local: local, target: service.address, discovered: true)
            discovered.ports.probe = service.port
            endpoints.append(discovered)
            if discovered.target == direct.target && discovered.ports.probe == direct.ports.probe {
                return endpoints
            }
        }
        if !target.isEmpty && target != local { endpoints.append(direct) }
        return endpoints
    }
}
