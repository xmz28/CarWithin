import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var sessionRequestCount = 0
    private var controlConnected = false
    private var expectsLocalControl = true
    private var carPlayAvailabilitySeen = false
    private var wirelessCarPlayEnabled: Bool?
    private var legacyWiFiSent = false
    private var airPlayPublicKeyHex = ""
    private var airPlayPairingIdentifier = ""
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // 使用 Wi-Fi 配件传输；无线 CarPlay 的识别与会话属性在下方单独声明。
            let airPlay = try AirPlayCredentials()
            airPlayPublicKeyHex = airPlay.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
            airPlayPairingIdentifier = airPlay.identifier
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlConnected else { return }
                self.finish(CWL("CarPlay 控制连接未建立：iOS 未确认无线 CarPlay，或未回连 {1}:{2}。", [String(describing: configuration.address), String(describing: configuration.port)]))
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; sessionRequestCount = 0; controlConnected = false
        carPlayAvailabilitySeen = false; wirelessCarPlayEnabled = nil; legacyWiFiSent = false; airPlayPublicKeyHex = ""; airPlayPairingIdentifier = ""
    }
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }
    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        let usesPairingIdentifier = configuration.carPlayField4UsesPairingID
        let field4Value = usesPairingIdentifier ? airPlayPairingIdentifier : airPlayPublicKeyHex
        let message = try AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, field4Value: field4Value, wifi: wifi)
        sessionRequestCount += 1
        onLog?(CWL("下发 CarPlay 会话（第 {1} 次）：仅无线属性，SSID={2}，信道={3}，配件地址 {4}:{5}，field4={6} {7}", [String(describing: sessionRequestCount), String(describing: configuration.ssid),
            String(describing: configuration.wifiChannel), String(describing: configuration.address), String(describing: configuration.port),
            usesPairingIdentifier ? CWL("配对标识") : CWL("AirPlay 公钥"), String(describing: field4Value.prefix(16))]))
        onLog?(String(format: CWL("0x4301 参数 ID：%@"), message.parameters.map { String(format: "%04X", $0.id) }.joined(separator: ", ")))
        try send(message)
    }
    private func beginSessionIfReady(_ configuration: ReceiverConfiguration) throws {
        guard !requested, !controlConnected else { return }
        guard carPlayAvailabilitySeen, wirelessCarPlayEnabled == true else { return }
        try requestSession(configuration)
        requested = true
        if expectsLocalControl {
            let run = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in
                guard let self, self.active, self.generation == run, !self.controlConnected, self.sessionRequestCount == 1 else { return }
                do { try self.requestSession(configuration) }
                catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
            }
        }
        stage(expectsLocalControl
            ? CWL("iOS 已确认无线 CarPlay，已请求在 {1}:{2} 启动会话", [String(describing: configuration.address), String(describing: configuration.port)])
            : CWL("iOS 已确认无线 CarPlay，已向 {1}（{2}:{3}）请求会话", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00:
            onLog?(CWL("下发无线识别：Bluetooth + WirelessCarPlay（{1}），不声明 USBHost", [String(describing: configuration.ssid)]))
            try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID, ssid: configuration.ssid))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            carPlayAvailabilitySeen = true
            if wirelessCarPlayEnabled == true {
                try beginSessionIfReady(configuration)
            } else {
                stage(CWL("iOS 已报告 CarPlay 可用，等待无线 CarPlay 启用确认（0x4E0D）"))
            }
        case 0x4E0D:
            guard let value = message.parameters.first(where: { $0.id == 0 })?.value.first else {
                throw ProtocolError.malformed(CWL("无线 CarPlay 状态缺少参数 0"))
            }
            wirelessCarPlayEnabled = value == 1
            onLog?(CWL("iOS 无线 CarPlay 状态：{1}", [wirelessCarPlayEnabled == true ? "已启用" : "未启用"]))
            if wirelessCarPlayEnabled == true {
                try beginSessionIfReady(configuration)
            } else if !requested {
                stage(CWL("请在 iPhone 上允许使用无线 CarPlay"))
            }
        case 0x4E0E:
            if let value = message.parameters.first(where: { $0.id == 0 })?.value,
               let text = String(data: value, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) {
                onLog?(CWL("iOS 设备传输标识：{1}", [text]))
            }
        case 0x5702:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 Wi-Fi 配置请求")) }
            let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
            legacyWiFiSent = true
            try send(AccessoryMessages.wifiConfiguration(wifi: wifi))
            stage(CWL("已发送旧版 Wi-Fi 配置（0x5703），继续等待 0x4300 / 0x4E0D 后启动会话"))
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}
