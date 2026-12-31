// SPDX-License-Identifier: AGPL-3.0-only
// Optional authenticated single-touch input adapter alongside declared-jpeg-v1 output.
// Keeps existing .cwprofile presets strictly output-only: opt-in is stored locally and
// bound to the selected receiver's endpoint.

import CryptoKit
import Foundation

/// Clockwise rotation applied to the JPEG output image on the receiver panel.
public enum DeclaredJPEGTouchRotation: UInt8, Codable, CaseIterable, Equatable, Sendable {
    case degrees0 = 0
    case degrees90 = 1
    case degrees180 = 2
    case degrees270 = 3

    public var degrees: Int { Int(rawValue) * 90 }
    public var swapsAxes: Bool { self == .degrees90 || self == .degrees270 }
}

/// Maps receiver display pixels through inverse rotation and aspect-fit letterboxing
/// back to normalized CarPlay canvas coordinates (0...1).
public struct DeclaredJPEGTouchGeometry: Equatable, Sendable {
    public struct ActiveRect: Equatable, Sendable {
        public let minX: Double
        public let minY: Double
        public let width: Double
        public let height: Double
    }

    public struct GridSample: Equatable, Sendable {
        public let displayX: Int
        public let displayY: Int
        public let normalizedX: Double
        public let normalizedY: Double
    }

    public let outputWidth: Int
    public let outputHeight: Int
    public let sourceWidth: Int
    public let sourceHeight: Int
    public let rotation: DeclaredJPEGTouchRotation

    public var displayWidth: Int { rotation.swapsAxes ? outputHeight : outputWidth }
    public var displayHeight: Int { rotation.swapsAxes ? outputWidth : outputHeight }

    /// Active CarPlay content rectangle inside the JPEG output frame, matching
    /// InstrumentVideoCanvas.fittedCanvas aspect-fit centering.
    public var activeOutputRect: ActiveRect {
        let scale = min(Double(outputWidth) / Double(sourceWidth),
                        Double(outputHeight) / Double(sourceHeight))
        let contentWidth = Double(sourceWidth) * scale
        let contentHeight = Double(sourceHeight) * scale
        return ActiveRect(
            minX: (Double(outputWidth) - contentWidth) / 2,
            minY: (Double(outputHeight) - contentHeight) / 2,
            width: contentWidth,
            height: contentHeight
        )
    }

    public init?(outputWidth: Int, outputHeight: Int,
                 sourceWidth: Int, sourceHeight: Int,
                 rotation: DeclaredJPEGTouchRotation = .degrees0) {
        let valid = 2...65_536
        guard valid.contains(outputWidth), valid.contains(outputHeight),
              valid.contains(sourceWidth), valid.contains(sourceHeight) else { return nil }
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.rotation = rotation
    }

    /// Map a receiver pixel in [0, displayWidth-1] x [0, displayHeight-1] to normalized
    /// CarPlay canvas coordinates. Returns nil when out of display bounds, or when
    /// `clampToActiveArea` is false and the touch lands inside a letterbox/pillarbox bar.
    public func map(x: Int, y: Int, clampToActiveArea: Bool) -> (x: Double, y: Double)? {
        guard (0..<displayWidth).contains(x), (0..<displayHeight).contains(y) else { return nil }
        let rx = Double(x) / Double(displayWidth - 1)
        let ry = Double(y) / Double(displayHeight - 1)
        let ox: Double
        let oy: Double
        switch rotation {
        case .degrees0:
            ox = rx; oy = ry
        case .degrees90:
            ox = ry; oy = 1 - rx
        case .degrees180:
            ox = 1 - rx; oy = 1 - ry
        case .degrees270:
            ox = 1 - ry; oy = rx
        }
        let rect = activeOutputRect
        let activeMinX = rect.minX / Double(outputWidth)
        let activeSpanX = rect.width / Double(outputWidth)
        let activeMinY = rect.minY / Double(outputHeight)
        let activeSpanY = rect.height / Double(outputHeight)
        guard activeSpanX > 0, activeSpanY > 0 else { return nil }
        let nx = (ox - activeMinX) / activeSpanX
        let ny = (oy - activeMinY) / activeSpanY
        let epsilon = 1e-9
        if !clampToActiveArea {
            guard nx >= -epsilon, nx <= 1 + epsilon, ny >= -epsilon, ny <= 1 + epsilon else {
                return nil
            }
        }
        return (min(max(nx, 0), 1), min(max(ny, 0), 1))
    }

    /// Generate a stationary calibration grid of display pixel coordinates inside the
    /// active area together with their mapped normalized canvas coordinates.
    public func testGrid(columns: Int = 3, rows: Int = 3) -> [GridSample] {
        guard columns >= 2, rows >= 2 else { return [] }
        let rect = activeOutputRect
        let activeMinX = rect.minX / Double(outputWidth)
        let activeSpanX = rect.width / Double(outputWidth)
        let activeMinY = rect.minY / Double(outputHeight)
        let activeSpanY = rect.height / Double(outputHeight)
        var samples: [GridSample] = []
        for row in 0..<rows {
            let sy = Double(row) / Double(rows - 1)
            for col in 0..<columns {
                let sx = Double(col) / Double(columns - 1)
                let ox = activeMinX + sx * activeSpanX
                let oy = activeMinY + sy * activeSpanY
                let rx: Double
                let ry: Double
                switch rotation {
                case .degrees0:
                    rx = ox; ry = oy
                case .degrees90:
                    rx = 1 - oy; ry = ox
                case .degrees180:
                    rx = 1 - ox; ry = 1 - oy
                case .degrees270:
                    rx = oy; ry = 1 - ox
                }
                let px = min(max(0, Int((rx * Double(displayWidth - 1)).rounded())), displayWidth - 1)
                let py = min(max(0, Int((ry * Double(displayHeight - 1)).rounded())), displayHeight - 1)
                if let mapped = map(x: px, y: py, clampToActiveArea: true) {
                    samples.append(GridSample(displayX: px, displayY: py,
                                              normalizedX: mapped.x, normalizedY: mapped.y))
                }
            }
        }
        return samples
    }
}

/// Identifies the selected declared-jpeg-v1 receiver endpoint bound to a local opt-in grant.
public struct DeclaredJPEGTouchBinding: Codable, Equatable, Sendable {
    public let presetID: String
    public let address: String
    public let controlPort: UInt16
    public let videoPort: UInt16
    public let usesH264: Bool

    public init(presetID: String, address: String, controlPort: UInt16, videoPort: UInt16, usesH264: Bool) {
        self.presetID = presetID
        self.address = address
        self.controlPort = controlPort
        self.videoPort = videoPort
        self.usesH264 = usesH264
    }
}

/// Persisted local opt-in state for one receiver. Stored outside .cwprofile files.
public struct DeclaredJPEGTouchConsentRecord: Codable, Equatable, Sendable {
    public let presetID: String
    public let boundAddress: String
    public let boundControlPort: UInt16
    public let boundVideoPort: UInt16
    public var inputPort: UInt16
    public var rotation: DeclaredJPEGTouchRotation
    public var enabled: Bool

    public init(presetID: String, boundAddress: String, boundControlPort: UInt16, boundVideoPort: UInt16,
                inputPort: UInt16, rotation: DeclaredJPEGTouchRotation, enabled: Bool) {
        self.presetID = presetID
        self.boundAddress = boundAddress
        self.boundControlPort = boundControlPort
        self.boundVideoPort = boundVideoPort
        self.inputPort = inputPort
        self.rotation = rotation
        self.enabled = enabled
    }

    public func matches(_ binding: DeclaredJPEGTouchBinding) -> Bool {
        presetID == binding.presetID &&
            boundAddress == binding.address &&
            boundControlPort == binding.controlPort &&
            boundVideoPort == binding.videoPort &&
            !binding.usesH264
    }
}

/// Authorized runtime configuration passed to the touch transport adapter.
public struct DeclaredJPEGTouchGrant: Equatable, Sendable {
    public let presetID: String
    public let address: String
    public let inputPort: UInt16
    public let rotation: DeclaredJPEGTouchRotation
    public let secret: Data

    public init(presetID: String, address: String, inputPort: UInt16,
                rotation: DeclaredJPEGTouchRotation, secret: Data) {
        self.presetID = presetID
        self.address = address
        self.inputPort = inputPort
        self.rotation = rotation
        self.secret = secret
    }
}

/// Local opt-in store completely decoupled from VehiclePresetStore and .cwprofile JSON.
/// Importing or updating a profile never writes to this store; endpoint changes revoke prior opt-in.
public struct DeclaredJPEGTouchConsentStore {
    public enum Failure: Error, Equatable {
        case invalidBinding
        case invalidPort
    }

    private let file: URL

    public init(file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DeclaredJPEGTouch/optin-v1.json")) {
        self.file = file
    }

    public func loadAll() throws -> [DeclaredJPEGTouchConsentRecord] {
        do {
            return try JSONDecoder().decode([DeclaredJPEGTouchConsentRecord].self, from: Data(contentsOf: file))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return []
        }
    }

    public func record(for presetID: String) -> DeclaredJPEGTouchConsentRecord? {
        (try? loadAll())?.first { $0.presetID == presetID }
    }

    public func setOptIn(binding: DeclaredJPEGTouchBinding, enabled: Bool,
                         inputPort: UInt16, rotation: DeclaredJPEGTouchRotation) throws {
        guard !binding.presetID.isEmpty, !binding.usesH264,
              Self.isPrivateIPv4(binding.address),
              binding.controlPort > 0, binding.videoPort > 0 else {
            throw Failure.invalidBinding
        }
        guard inputPort > 0 else { throw Failure.invalidPort }
        var records = (try? loadAll()) ?? []
        let updated = DeclaredJPEGTouchConsentRecord(
            presetID: binding.presetID,
            boundAddress: binding.address,
            boundControlPort: binding.controlPort,
            boundVideoPort: binding.videoPort,
            inputPort: inputPort,
            rotation: rotation,
            enabled: enabled
        )
        if let index = records.firstIndex(where: { $0.presetID == binding.presetID }) {
            records[index] = updated
        } else {
            records.append(updated)
        }
        try save(records)
    }

    /// Disables any existing opt-in whose bound endpoint or engine mode no longer matches the preset.
    /// Returns true if an enabled grant was revoked.
    @discardableResult
    public func reconcile(binding: DeclaredJPEGTouchBinding) throws -> Bool {
        var records = (try? loadAll()) ?? []
        guard let index = records.firstIndex(where: { $0.presetID == binding.presetID }) else { return false }
        let existing = records[index]
        guard existing.enabled, !existing.matches(binding) else { return false }
        records[index].enabled = false
        try save(records)
        return true
    }

    public func remove(presetID: String) throws {
        let remaining = ((try? loadAll()) ?? []).filter { $0.presetID != presetID }
        try save(remaining)
    }

    public func authorizedGrant(for binding: DeclaredJPEGTouchBinding,
                                externalMapEnabled: Bool,
                                secret: Data?) -> DeclaredJPEGTouchGrant? {
        guard !externalMapEnabled, !binding.usesH264,
              let secret, secret.count == DeclaredJPEGTouchProtocol.secretBytes,
              let record = record(for: binding.presetID),
              record.enabled, record.inputPort > 0, record.matches(binding),
              Self.isPrivateIPv4(binding.address) else {
            return nil
        }
        return DeclaredJPEGTouchGrant(
            presetID: binding.presetID,
            address: binding.address,
            inputPort: record.inputPort,
            rotation: record.rotation,
            secret: secret
        )
    }

    private func save(_ records: [DeclaredJPEGTouchConsentRecord]) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public static func isPrivateIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, parts.map({ String($0) }).joined(separator: ".") == address,
              parts[3] != 0, parts[3] != 255 else { return false }
        return parts[0] == 10 ||
            (parts[0] == 172 && (16...31).contains(parts[1])) ||
            (parts[0] == 192 && parts[1] == 168)
    }
}

/// Wire framing and HMAC-SHA256 peer authentication for the optional declared-jpeg-v1 touch channel.
///
/// 1. Phone -> Peer: 40-byte challenge ("CWTC" | version=1 | rotation | reserved=0 |
///    u16be outW | u16be outH | u16be srcW | u16be srcH | 24-byte phoneNonce)
/// 2. Peer -> Phone: 56-byte auth response ("CWTR" | u32be peerTimeMs | 16-byte peerNonce |
///    32-byte HMAC-SHA256(secret, "CW-JPEG-TOUCH-AUTH-V1" || challenge || response[0..<24]))
/// 3. Session key = SHA-256("CW-JPEG-TOUCH-KEY-V1" || secret || phoneNonce || peerNonce)
/// 4. Peer -> Phone: 32-byte touch frame ("CWTP" | u8 action | u8 flags=0 | u16be x | u16be y |
///    u32be seq | u32be peerTimeMs | u16be reserved=0 | 12-byte HMAC-SHA256(sessionKey, frame[0..<20]))
public enum DeclaredJPEGTouchProtocol {
    public enum Action: UInt8, Equatable, Sendable {
        case release = 0
        case down = 1
        case move = 2
    }

    public static let version: UInt8 = 1
    public static let secretBytes = 32
    public static let phoneNonceBytes = 24
    public static let peerNonceBytes = 16
    public static let challengeBytes = 40
    public static let authResponseBytes = 56
    public static let frameBodyBytes = 20
    public static let frameMacBytes = 12
    public static let frameBytes = 32
    public static let defaultInputPort: UInt16 = 18113
    public static let defaultAuthTimeoutMs: UInt64 = 2000
    public static let defaultHoldTimeoutMs: UInt64 = 500
    public static let defaultMaxEventAgeMs: UInt64 = 350

    public static let challengeMagic = Data([0x43, 0x57, 0x54, 0x43]) // CWTC
    public static let authResponseMagic = Data([0x43, 0x57, 0x54, 0x52]) // CWTR
    public static let frameMagic = Data([0x43, 0x57, 0x54, 0x50]) // CWTP
    public static let authDomain = Data("CW-JPEG-TOUCH-AUTH-V1".utf8)
    public static let sessionKeyDomain = Data("CW-JPEG-TOUCH-KEY-V1".utf8)

    public static func makeChallenge(geometry: DeclaredJPEGTouchGeometry, phoneNonce: Data) -> Data? {
        guard phoneNonce.count == phoneNonceBytes,
              geometry.outputWidth <= Int(UInt16.max), geometry.outputHeight <= Int(UInt16.max),
              geometry.sourceWidth <= Int(UInt16.max), geometry.sourceHeight <= Int(UInt16.max) else {
            return nil
        }
        var data = Data()
        data.reserveCapacity(challengeBytes)
        data.append(challengeMagic)
        data.append(version)
        data.append(geometry.rotation.rawValue)
        data.append(contentsOf: [0, 0])
        appendBE16(UInt16(geometry.outputWidth), to: &data)
        appendBE16(UInt16(geometry.outputHeight), to: &data)
        appendBE16(UInt16(geometry.sourceWidth), to: &data)
        appendBE16(UInt16(geometry.sourceHeight), to: &data)
        data.append(phoneNonce)
        return data
    }

    public static func authTag(secret: Data, challenge: Data, responseHeader: Data) -> Data {
        var message = Data()
        message.reserveCapacity(authDomain.count + challenge.count + responseHeader.count)
        message.append(authDomain)
        message.append(challenge)
        message.append(responseHeader)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret))
        return Data(mac)
    }

    public static func makeAuthResponse(secret: Data, challenge: Data,
                                        peerTimeMs: UInt32, peerNonce: Data) -> Data? {
        guard secret.count == secretBytes, challenge.count == challengeBytes,
              peerNonce.count == peerNonceBytes else { return nil }
        var header = Data()
        header.reserveCapacity(24)
        header.append(authResponseMagic)
        appendBE32(peerTimeMs, to: &header)
        header.append(peerNonce)
        let tag = authTag(secret: secret, challenge: challenge, responseHeader: header)
        var full = Data()
        full.reserveCapacity(authResponseBytes)
        full.append(header)
        full.append(tag)
        return full
    }

    public static func deriveSessionKey(secret: Data, phoneNonce: Data, peerNonce: Data) -> SymmetricKey {
        var material = Data()
        material.reserveCapacity(sessionKeyDomain.count + secret.count + phoneNonce.count + peerNonce.count)
        material.append(sessionKeyDomain)
        material.append(secret)
        material.append(phoneNonce)
        material.append(peerNonce)
        let digest = SHA256.hash(data: material)
        return SymmetricKey(data: Data(digest))
    }

    public static func frameMac(sessionKey: SymmetricKey, frameBody: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: frameBody, using: sessionKey)
        return Data(mac).prefix(frameMacBytes)
    }

    public static func makeTouchFrame(sessionKey: SymmetricKey, action: Action,
                                      x: UInt16, y: UInt16,
                                      sequence: UInt32, timestampMs: UInt32) -> Data {
        var body = Data()
        body.reserveCapacity(frameBodyBytes)
        body.append(frameMagic)
        body.append(action.rawValue)
        body.append(0)
        appendBE16(x, to: &body)
        appendBE16(y, to: &body)
        appendBE32(sequence, to: &body)
        appendBE32(timestampMs, to: &body)
        appendBE16(0, to: &body)
        var frame = Data()
        frame.reserveCapacity(frameBytes)
        frame.append(body)
        frame.append(frameMac(sessionKey: sessionKey, frameBody: body))
        return frame
    }

    public static func encodeSecretHex(_ secret: Data) -> String {
        secret.map { String(format: "%02x", $0) }.joined()
    }

    public static func decodeSecretHex(_ text: String) -> Data? {
        let hex = text.utf8.filter { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 && $0 != 45 }
        guard hex.count == secretBytes * 2 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(secretBytes)
        for i in stride(from: 0, to: hex.count, by: 2) {
            guard let hi = nibble(hex[i]), let lo = nibble(hex[i + 1]) else { return nil }
            bytes.append((hi << 4) | lo)
        }
        return Data(bytes)
    }

    public static func secretFingerprint(_ secret: Data) -> String {
        SHA256.hash(data: secret).prefix(4).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= a ^ b }
        return diff == 0
    }

    fileprivate static func appendBE16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    fileprivate static func appendBE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    fileprivate static func readBE16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    fileprivate static func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) |
            (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }
}

/// Pure, deterministic state machine for one authenticated TCP touch connection.
/// Handles partial/coalesced reads, HMAC-SHA256 auth + per-frame verification, rotation and
/// letterboxing, stale event rejection, and drag release on timeout or disconnect.
public struct DeclaredJPEGTouchSession {
    public enum StaleReason: Equatable, Sendable {
        case nonMonotonicSequence
        case backwardsTimestamp
        case expiredEvent
        case orphanMove
    }

    public enum DisconnectReason: Equatable, Sendable {
        case authTimeout
        case authFailed
        case malformed
        case peerClosed
    }

    public enum Event: Equatable, Sendable {
        case authenticated
        case contact(x: Double, y: Double)
        case release
        case ignoredOutsideActiveArea
        case ignoredStale(StaleReason)
        case disconnect(DisconnectReason)
    }

    private enum Phase {
        case awaitingAuth(startedAtMs: UInt64)
        case authenticated(SymmetricKey)
        case closed
    }

    public let geometry: DeclaredJPEGTouchGeometry
    public let challenge: Data

    private let secret: Data
    private let phoneNonce: Data
    private let authTimeoutMs: UInt64
    private let holdTimeoutMs: UInt64
    private let maxEventAgeMs: UInt64
    private let driftWindowMs: UInt64 = 30_000

    private var phase: Phase
    private var buffer: [UInt8] = []
    private var lastSequence: UInt32 = 0
    private var lastPeerTime32: UInt32 = 0
    private var unwrappedPeerElapsedMs: UInt64 = 0
    private var currentWindowMinOffsetMs: Int64 = 0
    private var previousWindowMinOffsetMs: Int64 = 0
    private var driftWindowStartMs: UInt64 = 0
    private var lastContactMs: UInt64?

    public var isAuthenticated: Bool {
        if case .authenticated = phase { return true }
        return false
    }
    public var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }
    public var isHeld: Bool { lastContactMs != nil }

    public init?(geometry: DeclaredJPEGTouchGeometry,
                 secret: Data,
                 phoneNonce: Data,
                 startedAtMs: UInt64,
                 authTimeoutMs: UInt64 = DeclaredJPEGTouchProtocol.defaultAuthTimeoutMs,
                 holdTimeoutMs: UInt64 = DeclaredJPEGTouchProtocol.defaultHoldTimeoutMs,
                 maxEventAgeMs: UInt64 = DeclaredJPEGTouchProtocol.defaultMaxEventAgeMs) {
        guard secret.count == DeclaredJPEGTouchProtocol.secretBytes,
              let challenge = DeclaredJPEGTouchProtocol.makeChallenge(geometry: geometry, phoneNonce: phoneNonce),
              authTimeoutMs > 0, holdTimeoutMs > 0, maxEventAgeMs > 0 else { return nil }
        self.geometry = geometry
        self.challenge = challenge
        self.secret = secret
        self.phoneNonce = phoneNonce
        self.authTimeoutMs = authTimeoutMs
        self.holdTimeoutMs = holdTimeoutMs
        self.maxEventAgeMs = maxEventAgeMs
        self.phase = .awaitingAuth(startedAtMs: startedAtMs)
    }

    public mutating func feed<S: Sequence>(_ bytes: S, nowMs: UInt64,
                                           emit: (Event) -> Void) where S.Element == UInt8 {
        guard !isClosed else { return }
        expire(nowMs: nowMs, emit: emit)
        guard !isClosed else { return }
        buffer.append(contentsOf: bytes)

        while !isClosed {
            switch phase {
            case .closed:
                return
            case .awaitingAuth:
                guard buffer.count >= DeclaredJPEGTouchProtocol.authResponseBytes else { return }
                let packet = Array(buffer.prefix(DeclaredJPEGTouchProtocol.authResponseBytes))
                buffer.removeFirst(DeclaredJPEGTouchProtocol.authResponseBytes)
                handleAuthResponse(packet, nowMs: nowMs, emit: emit)
            case .authenticated(let sessionKey):
                guard buffer.count >= DeclaredJPEGTouchProtocol.frameBytes else { return }
                let frame = Array(buffer.prefix(DeclaredJPEGTouchProtocol.frameBytes))
                buffer.removeFirst(DeclaredJPEGTouchProtocol.frameBytes)
                handleTouchFrame(frame, sessionKey: sessionKey, nowMs: nowMs, emit: emit)
            }
        }
    }

    public mutating func expire(nowMs: UInt64, emit: (Event) -> Void) {
        switch phase {
        case .closed:
            return
        case .awaitingAuth(let startedAtMs):
            if nowMs >= startedAtMs, nowMs - startedAtMs >= authTimeoutMs {
                close(reason: .authTimeout, emit: emit)
            }
        case .authenticated:
            if let last = lastContactMs, nowMs >= last, nowMs - last >= holdTimeoutMs {
                lastContactMs = nil
                emit(.release)
            }
        }
    }

    public mutating func disconnect(emit: (Event) -> Void) {
        guard !isClosed else { return }
        close(reason: .peerClosed, emit: emit)
    }

    private mutating func handleAuthResponse(_ packet: [UInt8], nowMs: UInt64, emit: (Event) -> Void) {
        let header = Data(packet.prefix(24))
        let receivedTag = Data(packet.suffix(32))
        guard header.prefix(4) == DeclaredJPEGTouchProtocol.authResponseMagic else {
            close(reason: .authFailed, emit: emit)
            return
        }
        let expectedTag = DeclaredJPEGTouchProtocol.authTag(secret: secret, challenge: challenge, responseHeader: header)
        guard DeclaredJPEGTouchProtocol.constantTimeEqual(receivedTag, expectedTag) else {
            close(reason: .authFailed, emit: emit)
            return
        }
        let peerTimeMs = DeclaredJPEGTouchProtocol.readBE32(packet, at: 4)
        let peerNonce = Data(packet[8..<24])
        let sessionKey = DeclaredJPEGTouchProtocol.deriveSessionKey(
            secret: secret, phoneNonce: phoneNonce, peerNonce: peerNonce)
        lastPeerTime32 = peerTimeMs
        unwrappedPeerElapsedMs = 0
        let baseline = Int64(bitPattern: nowMs)
        currentWindowMinOffsetMs = baseline
        previousWindowMinOffsetMs = baseline
        driftWindowStartMs = nowMs
        phase = .authenticated(sessionKey)
        emit(.authenticated)
    }

    private mutating func handleTouchFrame(_ frame: [UInt8], sessionKey: SymmetricKey,
                                           nowMs: UInt64, emit: (Event) -> Void) {
        let body = Data(frame.prefix(DeclaredJPEGTouchProtocol.frameBodyBytes))
        let receivedMac = Data(frame.suffix(DeclaredJPEGTouchProtocol.frameMacBytes))
        guard body.prefix(4) == DeclaredJPEGTouchProtocol.frameMagic,
              frame[5] == 0,
              DeclaredJPEGTouchProtocol.readBE16(frame, at: 18) == 0,
              let action = DeclaredJPEGTouchProtocol.Action(rawValue: frame[4]) else {
            close(reason: .malformed, emit: emit)
            return
        }
        let expectedMac = DeclaredJPEGTouchProtocol.frameMac(sessionKey: sessionKey, frameBody: body)
        guard DeclaredJPEGTouchProtocol.constantTimeEqual(receivedMac, expectedMac) else {
            close(reason: .authFailed, emit: emit)
            return
        }
        let x = Int(DeclaredJPEGTouchProtocol.readBE16(frame, at: 6))
        let y = Int(DeclaredJPEGTouchProtocol.readBE16(frame, at: 8))
        let sequence = DeclaredJPEGTouchProtocol.readBE32(frame, at: 10)
        let timestampMs = DeclaredJPEGTouchProtocol.readBE32(frame, at: 14)

        if action != .release {
            guard x < geometry.displayWidth, y < geometry.displayHeight else {
                close(reason: .malformed, emit: emit)
                return
            }
        }
        guard sequence > 0, sequence > lastSequence else {
            emit(.ignoredStale(.nonMonotonicSequence))
            return
        }

        let step = Int32(bitPattern: timestampMs &- lastPeerTime32)
        if step < 0 {
            emit(.ignoredStale(.backwardsTimestamp))
            return
        }

        let candidatePeerElapsed = unwrappedPeerElapsedMs &+ UInt64(UInt32(bitPattern: step))
        let observedOffset = Int64(bitPattern: nowMs) &- Int64(bitPattern: candidatePeerElapsed)
        let baselineOffset = min(currentWindowMinOffsetMs, previousWindowMinOffsetMs)
        let lagMs = observedOffset &- baselineOffset

        lastSequence = sequence
        lastPeerTime32 = timestampMs
        unwrappedPeerElapsedMs = candidatePeerElapsed

        // Releases are never dropped for age so a delayed finger-up always ends an active drag.
        if action == .release {
            if lastContactMs != nil {
                lastContactMs = nil
                emit(.release)
            }
            return
        }

        if lagMs > Int64(maxEventAgeMs) {
            emit(.ignoredStale(.expiredEvent))
            return
        }

        // Track minimum arrival offset across a sliding 30 s window to tolerate long-session clock drift
        // without allowing buffered stale bursts to poison the baseline.
        if nowMs >= driftWindowStartMs, nowMs - driftWindowStartMs >= driftWindowMs {
            previousWindowMinOffsetMs = currentWindowMinOffsetMs
            currentWindowMinOffsetMs = observedOffset
            driftWindowStartMs = nowMs
        } else if observedOffset < currentWindowMinOffsetMs {
            currentWindowMinOffsetMs = observedOffset
        }

        switch action {
        case .down:
            guard let mapped = geometry.map(x: x, y: y, clampToActiveArea: false) else {
                if lastContactMs != nil {
                    lastContactMs = nil
                    emit(.release)
                }
                emit(.ignoredOutsideActiveArea)
                return
            }
            lastContactMs = nowMs
            emit(.contact(x: mapped.x, y: mapped.y))
        case .move:
            guard lastContactMs != nil else {
                emit(.ignoredStale(.orphanMove))
                return
            }
            guard let mapped = geometry.map(x: x, y: y, clampToActiveArea: true) else {
                close(reason: .malformed, emit: emit)
                return
            }
            lastContactMs = nowMs
            emit(.contact(x: mapped.x, y: mapped.y))
        case .release:
            break
        }
    }

    private mutating func close(reason: DisconnectReason, emit: (Event) -> Void) {
        phase = .closed
        buffer.removeAll()
        if lastContactMs != nil {
            lastContactMs = nil
            emit(.release)
        }
        emit(.disconnect(reason))
    }
}
