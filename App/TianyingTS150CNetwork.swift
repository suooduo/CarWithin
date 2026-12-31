extension TianyingTS150COutput {
    convenience init() {
        self.init(locateInstrument: Self.wifiEndpoints)
    }

    private static func wifiEndpoints(configuredLocal: String, configuredTarget: String) throws -> Network {
        guard let local = ReceiverConfiguration.wifiIPv4Address(),
              let gateway = PxcConnection.gateway(for: local),
              gateway == PxcConnection.gateway(for: configuredLocal) else {
            throw TailingError.timeout("等待天鹰仪表 Wi-Fi")
        }
        guard configuredTarget != local else { throw TailingError.protocolFailure("请填写天鹰仪表实际 IP") }
        return Network(local: local, gateway: gateway) {
            let service = EasyConnDiscovery.find(expected: nil)
            guard ReceiverConfiguration.wifiIPv4Address() == local else {
                throw TailingError.timeout("天鹰仪表 Wi-Fi 地址已改变")
            }
            guard let service, PxcConnection.gateway(for: service.address) == gateway else { return nil }
            return (service.address, service.port)
        }
    }
}
