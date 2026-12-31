// SPDX-License-Identifier: AGPL-3.0-only
// App-side TCP transport and Keychain secret store for the optional declared-jpeg-v1 touch adapter.

import Foundation
import Network
import Security

extension VehiclePreset {
    var declaredJPEGTouchBinding: DeclaredJPEGTouchBinding? {
        guard engine == .declaredJPEGV1, let rules = protocolRules,
              let controlPort, let videoPort else { return nil }
        return DeclaredJPEGTouchBinding(presetID: id, address: address, controlPort: controlPort,
                                        videoPort: videoPort, usesH264: rules.usesH264)
    }
}

/// Stores per-preset 256-bit peer authentication secrets in the local Keychain.
/// Secrets are generated locally on device and never included in .cwprofile files.
struct DeclaredJPEGTouchSecretStore {
    enum Failure: LocalizedError {
        case system(OSStatus)
        case invalidSecret
        var errorDescription: String? {
            switch self {
            case .system(let code): return CWL("钥匙串无法访问（{1}）；请先解锁 iPhone。", [String(code)])
            case .invalidSecret: return CWL("触控认证密钥无效。")
            }
        }
    }

    private let service: String

    init(service: String = "local.tds.carkit.declared-jpeg-touch-v1") {
        self.service = service
    }

    func load(for presetID: String) throws -> Data? {
        var query = baseQuery(presetID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.system(status) }
        guard let data = result as? Data, data.count == DeclaredJPEGTouchProtocol.secretBytes else {
            throw Failure.invalidSecret
        }
        return data
    }

    func ensureSecret(for presetID: String) throws -> Data {
        if let existing = try load(for: presetID) { return existing }
        return try rotateSecret(for: presetID)
    }

    func rotateSecret(for presetID: String) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: DeclaredJPEGTouchProtocol.secretBytes)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw Failure.system(status) }
        let secret = Data(bytes)
        try save(secret, for: presetID)
        return secret
    }

    func remove(for presetID: String) throws {
        let status = SecItemDelete(baseQuery(presetID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.system(status) }
    }

    private func baseQuery(_ presetID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: presetID]
    }

    private func save(_ secret: Data, for presetID: String) throws {
        let query = baseQuery(presetID)
        let update: [String: Any] = [
            kSecValueData as String: secret,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            let insertion = query.merging(update) { _, new in new }
            let addStatus = SecItemAdd(insertion as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw Failure.system(addStatus) }
        } else if status != errSecSuccess {
            throw Failure.system(status)
        }
    }
}

/// Optional TCP single-touch input adapter running alongside DeclaredJPEGOutput.
final class DeclaredJPEGTouchInput {
    private let queue = DispatchQueue(label: "CarWithin.DeclaredJPEGTouch")
    private var connection: NWConnection?
    private var timer: DispatchSourceTimer?
    private var session: DeclaredJPEGTouchSession?
    private var onTouch: (([TouchPoint]) -> Void)?
    private var onLog: ((String) -> Void)?
    private var staleDropCount = 0

    func start(grant: DeclaredJPEGTouchGrant,
               geometry: DeclaredJPEGTouchGeometry,
               onTouch: @escaping ([TouchPoint]) -> Void,
               onLog: @escaping (String) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            guard let port = NWEndpoint.Port(rawValue: grant.inputPort) else {
                onLog("declared-jpeg touch: invalid port \(grant.inputPort)")
                return
            }
            var nonceBytes = [UInt8](repeating: 0, count: DeclaredJPEGTouchProtocol.phoneNonceBytes)
            guard SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) == errSecSuccess else {
                onLog("declared-jpeg touch: random nonce generation failed")
                return
            }
            let phoneNonce = Data(nonceBytes)
            guard DeclaredJPEGTouchProtocol.makeChallenge(geometry: geometry, phoneNonce: phoneNonce) != nil,
                  grant.secret.count == DeclaredJPEGTouchProtocol.secretBytes else {
                onLog("declared-jpeg touch: invalid geometry or secret")
                return
            }

            self.onTouch = onTouch
            self.onLog = onLog
            self.staleDropCount = 0

            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: tcp)
            let link = NWConnection(host: NWEndpoint.Host(grant.address), port: port, using: parameters)
            self.connection = link

            link.stateUpdateHandler = { [weak self, weak link] state in
                guard let self, let link, self.connection === link else { return }
                switch state {
                case .ready:
                    guard let liveSession = DeclaredJPEGTouchSession(
                        geometry: geometry,
                        secret: grant.secret,
                        phoneNonce: phoneNonce,
                        startedAtMs: Self.uptimeMs()
                    ) else {
                        self.stopOnQueue()
                        return
                    }
                    self.session = liveSession
                    self.startWatchdog(for: link)
                    link.send(content: liveSession.challenge, completion: .contentProcessed { [weak self, weak link] error in
                        guard let self, let link, self.connection === link else { return }
                        if let error {
                            self.onLog?("declared-jpeg touch: challenge send failed (\(error.localizedDescription))")
                            self.stopOnQueue()
                        } else {
                            self.receiveNext(from: link)
                        }
                    })
                case .failed(let error):
                    self.onLog?("declared-jpeg touch: connection failed (\(error.localizedDescription))")
                    self.stopOnQueue()
                case .cancelled:
                    self.stopOnQueue()
                case .waiting(let error):
                    self.onLog?("declared-jpeg touch: waiting (\(error.localizedDescription))")
                default:
                    break
                }
            }
            link.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    deinit {
        connection?.cancel()
        timer?.cancel()
    }

    private func startWatchdog(for link: NWConnection) {
        timer?.cancel()
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        watchdog.setEventHandler { [weak self, weak link] in
            guard let self, let link, self.connection === link else { return }
            let nowMs = Self.uptimeMs()
            var events: [DeclaredJPEGTouchSession.Event] = []
            self.session?.expire(nowMs: nowMs) { events.append($0) }
            self.handle(events)
        }
        timer = watchdog
        watchdog.resume()
    }

    private func receiveNext(from link: NWConnection) {
        link.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self, weak link] data, _, isComplete, error in
            guard let self, let link, self.connection === link else { return }
            if let data, !data.isEmpty {
                let nowMs = Self.uptimeMs()
                var events: [DeclaredJPEGTouchSession.Event] = []
                self.session?.feed(data, nowMs: nowMs) { events.append($0) }
                self.handle(events)
            }
            guard self.connection === link else { return }
            if isComplete || error != nil {
                if let error {
                    self.onLog?("declared-jpeg touch: receive error (\(error.localizedDescription))")
                }
                self.stopOnQueue()
            } else {
                self.receiveNext(from: link)
            }
        }
    }

    private func handle(_ events: [DeclaredJPEGTouchSession.Event]) {
        for event in events {
            switch event {
            case .authenticated:
                onLog?("declared-jpeg touch: peer authenticated")
            case .contact(let x, let y):
                onTouch?([TouchPoint(id: 1, x: x, y: y)])
            case .release:
                onTouch?([])
            case .ignoredOutsideActiveArea:
                break
            case .ignoredStale(let reason):
                staleDropCount += 1
                if staleDropCount == 1 || staleDropCount.isMultiple(of: 25) {
                    onLog?("declared-jpeg touch: ignored stale event (\(reason), total=\(staleDropCount))")
                }
            case .disconnect(let reason):
                onLog?("declared-jpeg touch: disconnected (\(reason))")
                stopOnQueue()
                return
            }
        }
    }

    private func stopOnQueue() {
        timer?.cancel()
        timer = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        var events: [DeclaredJPEGTouchSession.Event] = []
        session?.disconnect { events.append($0) }
        session = nil
        for event in events {
            if case .release = event { onTouch?([]) }
        }
        onTouch = nil
        onLog = nil
    }

    private static func uptimeMs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }
}
