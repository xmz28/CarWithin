// SPDX-License-Identifier: AGPL-3.0-only
// App-layer smoke test: verifies VehiclePreset import/update cannot enable touch input,
// endpoint updates revoke opt-in, and DeclaredJPEGTouchInput authenticates and tracks
// fragmented packets + timeout/disconnect release over a real 127.0.0.1 TCP loopback.

import CryptoKit
import Darwin
import Foundation

@main struct DeclaredJPEGTouchSmoke {
    static func main() throws {
        try verifyPresetImportAndUpdateCannotEnableTouch()
        try verifyLiveLoopbackAdapter()
        print("PASS: VehiclePreset opt-in isolation + live DeclaredJPEGTouchInput TCP loopback")
    }

    private static func verifyPresetImportAndUpdateCannotEnableTouch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let presetStore = VehiclePresetStore(file: dir.appendingPathComponent("presets.json"))
        let consentStore = DeclaredJPEGTouchConsentStore(file: dir.appendingPathComponent("optin.json"))
        let secret = Data(UInt8(0)..<UInt8(32))

        let rawSample = try Data(contentsOf: URL(fileURLWithPath:
            "Examples/VehiclePresets/example.declared-jpeg.cwprofile"))
        var json = try JSONSerialization.jsonObject(with: rawSample) as! [String: Any]
        // Inject unauthorized touch keys into an imported .cwprofile payload.
        json["touchEnabled"] = true
        json["inputPort"] = 18113
        json["touchInput"] = ["enabled": true, "port": 18113, "rotation": 90]
        let importedData = try JSONSerialization.data(withJSONObject: json)
        let imported = try VehiclePreset.decode(importedData)
        try presetStore.install(imported, source: "https://github.com/example/profiles")
        let bindingV1 = imported.declaredJPEGTouchBinding!
        precondition(consentStore.authorizedGrant(for: bindingV1, externalMapEnabled: false, secret: secret) == nil)

        // Update revision with the same injected keys: still must remain disabled.
        json["revision"] = 2
        let updated = try VehiclePreset.decode(try JSONSerialization.data(withJSONObject: json))
        try presetStore.install(updated, source: "https://github.com/example/profiles")
        let bindingV2 = updated.declaredJPEGTouchBinding!
        precondition(consentStore.authorizedGrant(for: bindingV2, externalMapEnabled: false, secret: secret) == nil)

        // User explicitly opts in locally.
        try consentStore.setOptIn(binding: bindingV2, enabled: true, inputPort: 18113, rotation: .degrees0)
        precondition(consentStore.authorizedGrant(for: bindingV2, externalMapEnabled: false, secret: secret) != nil)

        // Profile update moves address -> opt-in must be revoked!
        json["revision"] = 3
        json["address"] = "192.168.50.99"
        let moved = try VehiclePreset.decode(try JSONSerialization.data(withJSONObject: json))
        try presetStore.install(moved, source: "https://github.com/example/profiles")
        let bindingV3 = moved.declaredJPEGTouchBinding!
        precondition(consentStore.authorizedGrant(for: bindingV3, externalMapEnabled: false, secret: secret) == nil)
        precondition(try consentStore.reconcile(binding: bindingV3))
        precondition(consentStore.record(for: moved.id)?.enabled == false)
    }

    private static func verifyLiveLoopbackAdapter() throws {
        let secret = Data(UInt8(0)..<UInt8(32))
        let peerNonce = Data(UInt8(0xA0)..<UInt8(0xB0))
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0)
        defer { Darwin.close(listener) }
        var reuse: Int32 = 1
        _ = setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, len) == 0 && getsockname(listener, $0, &len) == 0
            }
        }
        precondition(bound && Darwin.listen(listener, 1) == 0)
        let port = UInt16(bigEndian: addr.sin_port)

        let peerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { peerDone.signal() }
            let client = Darwin.accept(listener, nil, nil)
            precondition(client >= 0)
            defer { Darwin.close(client) }
            var challenge = Data(count: DeclaredJPEGTouchProtocol.challengeBytes)
            var got = 0
            while got < challenge.count {
                let n = challenge.withUnsafeMutableBytes { buf in
                    Darwin.recv(client, buf.baseAddress!.advanced(by: got), challenge.count - got, 0)
                }
                precondition(n > 0)
                got += n
            }
            let challengeData = challenge
            let phoneNonce = challengeData.subdata(in: 16..<40)
            let authResp = DeclaredJPEGTouchProtocol.makeAuthResponse(
                secret: secret, challenge: challengeData, peerTimeMs: 1_000, peerNonce: peerNonce)!
            let key = DeclaredJPEGTouchProtocol.deriveSessionKey(
                secret: secret, phoneNonce: phoneNonce, peerNonce: peerNonce)
            let down = DeclaredJPEGTouchProtocol.makeTouchFrame(
                sessionKey: key, action: .down, x: 0, y: 0, sequence: 1, timestampMs: 1_010)
            let move = DeclaredJPEGTouchProtocol.makeTouchFrame(
                sessionKey: key, action: .move, x: 399, y: 239, sequence: 2, timestampMs: 1_040)
            let payload = authResp + down + move
            // Send in deliberately fragmented 7-byte chunks, then close without explicit release
            // to verify disconnect-releases-drag.
            var offset = 0
            while offset < payload.count {
                let end = min(offset + 7, payload.count)
                let slice = Data(payload[offset..<end])
                let sent = slice.withUnsafeBytes { buf in
                    Darwin.send(client, buf.baseAddress!, slice.count, 0)
                }
                precondition(sent == slice.count)
                offset = end
                usleep(5_000)
            }
            usleep(120_000)
        }

        let lock = NSLock()
        var received: [[TouchPoint]] = []
        let finished = DispatchSemaphore(value: 0)
        let input = DeclaredJPEGTouchInput()
        let grant = DeclaredJPEGTouchGrant(
            presetID: "smoke.loopback", address: "127.0.0.1",
            inputPort: port, rotation: .degrees0, secret: secret)
        let geometry = DeclaredJPEGTouchGeometry(
            outputWidth: 400, outputHeight: 240, sourceWidth: 800, sourceHeight: 480)!

        input.start(grant: grant, geometry: geometry, onTouch: { points in
            lock.lock()
            received.append(points)
            let count = received.count
            lock.unlock()
            if count >= 3 { finished.signal() }
        }, onLog: { _ in })

        precondition(peerDone.wait(timeout: .now() + 5) == .success)
        precondition(finished.wait(timeout: .now() + 5) == .success)
        input.stop()

        lock.lock()
        let snapshot = received
        lock.unlock()
        precondition(snapshot.count == 3)
        precondition(snapshot[0] == [TouchPoint(id: 1, x: 0, y: 0)])
        precondition(snapshot[1] == [TouchPoint(id: 1, x: 1, y: 1)])
        precondition(snapshot[2].isEmpty) // Released on disconnect!
    }
}
