// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation
import XCTest
@testable import TDSCarKitCore

final class DeclaredJPEGTouchAdapterTests: XCTestCase {
    private let secret = Data(UInt8(0)..<UInt8(32))
    private let phoneNonce = Data(UInt8(0x10)..<UInt8(0x28))
    private let peerNonce = Data(UInt8(0xA0)..<UInt8(0xB0))

    private func makeSession(outputWidth: Int = 400, outputHeight: Int = 240,
                             sourceWidth: Int = 800, sourceHeight: Int = 480,
                             rotation: DeclaredJPEGTouchRotation = .degrees0,
                             startedAtMs: UInt64 = 1_000,
                             authTimeoutMs: UInt64 = 2_000,
                             holdTimeoutMs: UInt64 = 500,
                             maxEventAgeMs: UInt64 = 350) -> DeclaredJPEGTouchSession {
        let geometry = DeclaredJPEGTouchGeometry(
            outputWidth: outputWidth, outputHeight: outputHeight,
            sourceWidth: sourceWidth, sourceHeight: sourceHeight,
            rotation: rotation
        )!
        return DeclaredJPEGTouchSession(
            geometry: geometry,
            secret: secret,
            phoneNonce: phoneNonce,
            startedAtMs: startedAtMs,
            authTimeoutMs: authTimeoutMs,
            holdTimeoutMs: holdTimeoutMs,
            maxEventAgeMs: maxEventAgeMs
        )!
    }

    private func authenticate(_ session: inout DeclaredJPEGTouchSession,
                              peerTimeMs: UInt32 = 1_000,
                              nowMs: UInt64 = 1_020) -> SymmetricKey {
        let response = DeclaredJPEGTouchProtocol.makeAuthResponse(
            secret: secret, challenge: session.challenge,
            peerTimeMs: peerTimeMs, peerNonce: peerNonce)!
        var events: [DeclaredJPEGTouchSession.Event] = []
        session.feed(response, nowMs: nowMs) { events.append($0) }
        XCTAssertEqual(events, [.authenticated])
        XCTAssertTrue(session.isAuthenticated)
        return DeclaredJPEGTouchProtocol.deriveSessionKey(
            secret: secret, phoneNonce: phoneNonce, peerNonce: peerNonce)
    }

    func testGoldenCryptoVectorsMatchLoopbackReference() {
        let geometry = DeclaredJPEGTouchGeometry(
            outputWidth: 400, outputHeight: 240, sourceWidth: 800, sourceHeight: 480)!
        let challenge = DeclaredJPEGTouchProtocol.makeChallenge(geometry: geometry, phoneNonce: phoneNonce)!
        XCTAssertEqual(
            challenge.map { String(format: "%02x", $0) }.joined(),
            "4357544301000000019000f0032001e0101112131415161718191a1b1c1d1e1f2021222324252627"
        )
        let authResponse = DeclaredJPEGTouchProtocol.makeAuthResponse(
            secret: secret, challenge: challenge, peerTimeMs: 1_000, peerNonce: peerNonce)!
        XCTAssertEqual(
            authResponse.suffix(32).map { String(format: "%02x", $0) }.joined(),
            "ba0d22084ad9e61afaf2b16377a5b817a8315b1f235eb6c0773c8f4b9800f5cf"
        )
        let sessionKey = DeclaredJPEGTouchProtocol.deriveSessionKey(
            secret: secret, phoneNonce: phoneNonce, peerNonce: peerNonce)
        let frame = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: sessionKey, action: .down, x: 200, y: 120, sequence: 1, timestampMs: 1_050)
        XCTAssertEqual(
            frame.suffix(12).map { String(format: "%02x", $0) }.joined(),
            "ad4871440ca86c190695b7e0"
        )
        XCTAssertEqual(DeclaredJPEGTouchProtocol.secretFingerprint(secret), "63:0D:CD:29")
        XCTAssertEqual(DeclaredJPEGTouchProtocol.decodeSecretHex(DeclaredJPEGTouchProtocol.encodeSecretHex(secret)), secret)
    }

    func testPeerAuthRejectsWrongSecretTamperedTagAndTimeout() {
        // Wrong shared secret
        var wrongSecret = makeSession()
        let badResp = DeclaredJPEGTouchProtocol.makeAuthResponse(
            secret: Data(repeating: 0xEE, count: 32),
            challenge: wrongSecret.challenge, peerTimeMs: 100, peerNonce: peerNonce)!
        var events: [DeclaredJPEGTouchSession.Event] = []
        wrongSecret.feed(badResp, nowMs: 1_050) { events.append($0) }
        XCTAssertEqual(events, [.disconnect(.authFailed)])
        XCTAssertTrue(wrongSecret.isClosed)

        // Tampered auth tag bit
        var tampered = makeSession()
        var resp = DeclaredJPEGTouchProtocol.makeAuthResponse(
            secret: secret, challenge: tampered.challenge, peerTimeMs: 100, peerNonce: peerNonce)!
        resp[55] ^= 0x01
        events.removeAll()
        tampered.feed(resp, nowMs: 1_050) { events.append($0) }
        XCTAssertEqual(events, [.disconnect(.authFailed)])
        XCTAssertTrue(tampered.isClosed)

        // Auth timeout before response finishes
        var slow = makeSession(startedAtMs: 5_000, authTimeoutMs: 2_000)
        events.removeAll()
        slow.expire(nowMs: 6_999) { events.append($0) }
        XCTAssertTrue(events.isEmpty)
        slow.expire(nowMs: 7_000) { events.append($0) }
        XCTAssertEqual(events, [.disconnect(.authTimeout)])
        XCTAssertTrue(slow.isClosed)
    }

    func testTamperedTouchFrameReleasesActiveDragAndCloses() {
        var session = makeSession()
        let key = authenticate(&session)
        let down = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 200, y: 120, sequence: 1, timestampMs: 1_020)
        var move = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .move, x: 250, y: 120, sequence: 2, timestampMs: 1_040)
        move[31] ^= 0x80 // Corrupt per-frame MAC

        var events: [DeclaredJPEGTouchSession.Event] = []
        session.feed(down, nowMs: 1_030) { events.append($0) }
        XCTAssertTrue(session.isHeld)
        events.removeAll()
        session.feed(move, nowMs: 1_050) { events.append($0) }
        XCTAssertEqual(events, [.release, .disconnect(.authFailed)])
        XCTAssertTrue(session.isClosed)
        XCTAssertFalse(session.isHeld)
    }

    func testPartialAndCoalescedPacketsAcrossArbitrarySplits() {
        let base = makeSession()
        let auth = DeclaredJPEGTouchProtocol.makeAuthResponse(
            secret: secret, challenge: base.challenge, peerTimeMs: 1_000, peerNonce: peerNonce)!
        let key = DeclaredJPEGTouchProtocol.deriveSessionKey(
            secret: secret, phoneNonce: phoneNonce, peerNonce: peerNonce)
        let down = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 0, y: 0, sequence: 1, timestampMs: 1_010)
        let drag = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .move, x: 399, y: 239, sequence: 2, timestampMs: 1_020)
        let up = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .release, x: 0, y: 0, sequence: 3, timestampMs: 1_030)
        let stream = auth + down + drag + up

        let expected: [DeclaredJPEGTouchSession.Event] = [
            .authenticated,
            .contact(x: 0, y: 0),
            .contact(x: 1, y: 1),
            .release
        ]

        // 1. Single coalesced write containing auth + 3 frames
        var coalesced = makeSession()
        var events: [DeclaredJPEGTouchSession.Event] = []
        coalesced.feed(stream, nowMs: 1_040) { events.append($0) }
        XCTAssertEqual(events, expected)

        // 2. One byte at a time
        var byteByByte = makeSession()
        events.removeAll()
        for (i, byte) in stream.enumerated() {
            byteByByte.feed([byte], nowMs: 1_040 + UInt64(i / 32)) { events.append($0) }
        }
        XCTAssertEqual(events, expected)

        // 3. Every two-way split boundary across auth and frames
        for split in stride(from: 1, to: stream.count, by: 7) {
            var session = makeSession()
            events.removeAll()
            session.feed(stream.prefix(split), nowMs: 1_035) { events.append($0) }
            session.feed(stream.dropFirst(split), nowMs: 1_045) { events.append($0) }
            XCTAssertEqual(events, expected, "Failed at split \(split)")
        }
    }

    func testRotationAllFourOrientations() {
        // 400x240 output on 800x480 source (exact 5:3, no letterboxing)
        let g0 = DeclaredJPEGTouchGeometry(outputWidth: 400, outputHeight: 240,
                                           sourceWidth: 800, sourceHeight: 480, rotation: .degrees0)!
        XCTAssertEqual(g0.displayWidth, 400)
        XCTAssertEqual(g0.displayHeight, 240)
        assertPoint(g0.map(x: 0, y: 0, clampToActiveArea: false), 0, 0)
        assertPoint(g0.map(x: 399, y: 239, clampToActiveArea: false), 1, 1)

        // 90 degrees CW: display is 240x400. Top-right (239, 0) -> JPEG top-left (0, 0).
        let g90 = DeclaredJPEGTouchGeometry(outputWidth: 400, outputHeight: 240,
                                            sourceWidth: 800, sourceHeight: 480, rotation: .degrees90)!
        XCTAssertEqual(g90.displayWidth, 240)
        XCTAssertEqual(g90.displayHeight, 400)
        assertPoint(g90.map(x: 239, y: 0, clampToActiveArea: false), 0, 0)
        assertPoint(g90.map(x: 239, y: 399, clampToActiveArea: false), 1, 0)
        assertPoint(g90.map(x: 0, y: 399, clampToActiveArea: false), 1, 1)
        assertPoint(g90.map(x: 0, y: 0, clampToActiveArea: false), 0, 1)

        // 180 degrees: display is 400x240. Bottom-right (399, 239) -> JPEG top-left (0, 0).
        let g180 = DeclaredJPEGTouchGeometry(outputWidth: 400, outputHeight: 240,
                                             sourceWidth: 800, sourceHeight: 480, rotation: .degrees180)!
        XCTAssertEqual(g180.displayWidth, 400)
        XCTAssertEqual(g180.displayHeight, 240)
        assertPoint(g180.map(x: 399, y: 239, clampToActiveArea: false), 0, 0)
        assertPoint(g180.map(x: 0, y: 0, clampToActiveArea: false), 1, 1)

        // 270 degrees CW: display is 240x400. Bottom-left (0, 399) -> JPEG top-left (0, 0).
        let g270 = DeclaredJPEGTouchGeometry(outputWidth: 400, outputHeight: 240,
                                             sourceWidth: 800, sourceHeight: 480, rotation: .degrees270)!
        XCTAssertEqual(g270.displayWidth, 240)
        XCTAssertEqual(g270.displayHeight, 400)
        assertPoint(g270.map(x: 0, y: 399, clampToActiveArea: false), 0, 0)
        assertPoint(g270.map(x: 0, y: 0, clampToActiveArea: false), 1, 0)
        assertPoint(g270.map(x: 239, y: 0, clampToActiveArea: false), 1, 1)
        assertPoint(g270.map(x: 239, y: 399, clampToActiveArea: false), 0, 1)
    }

    func testLetterboxingPillarboxingAndCombinedRotation() {
        // Top/bottom letterboxing: 800x480 source inside 400x400 output -> active Y is [80, 320).
        var session = makeSession(outputWidth: 400, outputHeight: 400, sourceWidth: 800, sourceHeight: 480)
        let key = authenticate(&session)
        var events: [DeclaredJPEGTouchSession.Event] = []

        // Tap in top black bar (y=40) must be ignored and must not start a drag.
        let topBarDown = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 200, y: 40, sequence: 1, timestampMs: 1_020)
        session.feed(topBarDown, nowMs: 1_030) { events.append($0) }
        XCTAssertEqual(events, [.ignoredOutsideActiveArea])
        XCTAssertFalse(session.isHeld)

        // Tap inside active area (y=200 -> center), then drag into bottom black bar (y=360 -> clamps to y=1.0).
        events.removeAll()
        let centerDown = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 200, y: 200, sequence: 2, timestampMs: 1_040)
        let dragIntoBar = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .move, x: 200, y: 360, sequence: 3, timestampMs: 1_060)
        session.feed(centerDown + dragIntoBar, nowMs: 1_070) { events.append($0) }
        XCTAssertEqual(events.count, 2)
        if case let .contact(x1, y1) = events[0], case let .contact(x2, y2) = events[1] {
            XCTAssertEqual(x1, 0.5, accuracy: 0.01)
            XCTAssertEqual(y1, 0.5, accuracy: 0.01)
            XCTAssertEqual(x2, 0.5, accuracy: 0.01)
            XCTAssertEqual(y2, 1.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected contact events, got \(events)")
        }

        // Left/right pillarboxing + 90-degree rotation: 800x600 (4:3) inside 400x240 output -> active X is [40, 360).
        // Rotated 90 deg CW -> display is 240x400, active Y on display is [40, 360).
        let pillarRot = DeclaredJPEGTouchGeometry(
            outputWidth: 400, outputHeight: 240, sourceWidth: 800, sourceHeight: 600, rotation: .degrees90)!
        XCTAssertNil(pillarRot.map(x: 120, y: 15, clampToActiveArea: false)) // Left pillar bar rotated to top
        XCTAssertNil(pillarRot.map(x: 120, y: 385, clampToActiveArea: false)) // Right pillar bar rotated to bottom
        assertPoint(pillarRot.map(x: 120, y: 200, clampToActiveArea: false), 0.5, 0.5, accuracy: 0.01)
    }

    func testStationaryTestGridMatchesAcrossBothResolutions() {
        let lowRes = DeclaredJPEGTouchGeometry(
            outputWidth: 400, outputHeight: 240, sourceWidth: 800, sourceHeight: 480, rotation: .degrees0)!
        let highRes = DeclaredJPEGTouchGeometry(
            outputWidth: 800, outputHeight: 480, sourceWidth: 800, sourceHeight: 480, rotation: .degrees0)!
        let lowGrid = lowRes.testGrid(columns: 3, rows: 3)
        let highGrid = highRes.testGrid(columns: 3, rows: 3)
        XCTAssertEqual(lowGrid.count, 9)
        XCTAssertEqual(highGrid.count, 9)
        for (a, b) in zip(lowGrid, highGrid) {
            XCTAssertEqual(a.normalizedX, b.normalizedX, accuracy: 0.006)
            XCTAssertEqual(a.normalizedY, b.normalizedY, accuracy: 0.006)
        }

        // Also check rotated + letterboxed 3x3 grid stays within active bounds and hits expected targets.
        let letterboxRot = DeclaredJPEGTouchGeometry(
            outputWidth: 400, outputHeight: 400, sourceWidth: 800, sourceHeight: 480, rotation: .degrees90)!
        let rotGrid = letterboxRot.testGrid(columns: 3, rows: 3)
        XCTAssertEqual(rotGrid.count, 9)
        for (index, sample) in rotGrid.enumerated() {
            let expectedX = Double(index % 3) / 2.0
            let expectedY = Double(index / 3) / 2.0
            XCTAssertEqual(sample.normalizedX, expectedX, accuracy: 0.01)
            XCTAssertEqual(sample.normalizedY, expectedY, accuracy: 0.01)
        }
    }

    func testStaleEventsAreIgnoredWithoutCorruptingFreshInput() {
        var session = makeSession(maxEventAgeMs: 350)
        let key = authenticate(&session, peerTimeMs: 5_000, nowMs: 1_000)
        var events: [DeclaredJPEGTouchSession.Event] = []

        // 1. Orphan move before any down -> stale
        let orphanMove = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .move, x: 100, y: 100, sequence: 1, timestampMs: 5_010)
        session.feed(orphanMove, nowMs: 1_015) { events.append($0) }
        XCTAssertEqual(events, [.ignoredStale(.orphanMove)])

        // 2. Duplicate / non-monotonic sequence -> stale
        events.removeAll()
        let dupSeq = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 100, y: 100, sequence: 1, timestampMs: 5_020)
        session.feed(dupSeq, nowMs: 1_025) { events.append($0) }
        XCTAssertEqual(events, [.ignoredStale(.nonMonotonicSequence)])

        // 3. Backwards timestamp -> stale
        events.removeAll()
        let backwards = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 100, y: 100, sequence: 2, timestampMs: 5_005)
        session.feed(backwards, nowMs: 1_030) { events.append($0) }
        XCTAssertEqual(events, [.ignoredStale(.backwardsTimestamp)])

        // 4. Buffered old event arriving 600 ms late (> 350 ms maxEventAgeMs) -> expiredEvent
        events.removeAll()
        let delayed = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 100, y: 100, sequence: 3, timestampMs: 5_050)
        session.feed(delayed, nowMs: 1_650) { events.append($0) }
        XCTAssertEqual(events, [.ignoredStale(.expiredEvent)])
        XCTAssertFalse(session.isHeld)

        // 5. Fresh event right after the delayed burst succeeds normally!
        events.removeAll()
        let fresh = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 200, y: 120, sequence: 4, timestampMs: 5_660)
        session.feed(fresh, nowMs: 1_670) { events.append($0) }
        XCTAssertEqual(events.count, 1)
        if case .contact = events[0] {} else { XCTFail("Expected fresh contact, got \(events)") }
        XCTAssertTrue(session.isHeld)
    }

    func testDragReleasedOnTimeoutAndDisconnect() {
        // Timeout release mid-drag
        var session = makeSession(holdTimeoutMs: 500)
        let key = authenticate(&session, peerTimeMs: 1_000, nowMs: 1_000)
        var events: [DeclaredJPEGTouchSession.Event] = []

        let down = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .down, x: 100, y: 100, sequence: 1, timestampMs: 1_010)
        let drag = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .move, x: 180, y: 120, sequence: 2, timestampMs: 1_110)
        session.feed(down, nowMs: 1_010) { events.append($0) }
        session.feed(drag, nowMs: 1_110) { events.append($0) }
        XCTAssertTrue(session.isHeld)

        events.removeAll()
        session.expire(nowMs: 1_609) { events.append($0) }
        XCTAssertTrue(events.isEmpty)
        session.expire(nowMs: 1_610) { events.append($0) }
        XCTAssertEqual(events, [.release])
        XCTAssertFalse(session.isHeld)

        // Subsequent move without a fresh down must be ignored as orphanMove
        events.removeAll()
        let lateMove = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key, action: .move, x: 220, y: 120, sequence: 3, timestampMs: 1_620)
        session.feed(lateMove, nowMs: 1_620) { events.append($0) }
        XCTAssertEqual(events, [.ignoredStale(.orphanMove)])

        // Disconnect mid-drag releases once and stays closed
        var disconnected = makeSession()
        let key2 = authenticate(&disconnected, peerTimeMs: 2_000, nowMs: 2_000)
        let down2 = DeclaredJPEGTouchProtocol.makeTouchFrame(
            sessionKey: key2, action: .down, x: 50, y: 50, sequence: 1, timestampMs: 2_010)
        events.removeAll()
        disconnected.feed(down2, nowMs: 2_010) { events.append($0) }
        XCTAssertTrue(disconnected.isHeld)
        events.removeAll()
        disconnected.disconnect { events.append($0) }
        XCTAssertEqual(events, [.release, .disconnect(.peerClosed)])
        events.removeAll()
        disconnected.disconnect { events.append($0) }
        XCTAssertTrue(events.isEmpty)
    }

    func testImportAndProfileUpdateCannotEnableInputAndEndpointChangeRevokesGrant() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeclaredJPEGTouchConsentStore(file: dir.appendingPathComponent("optin.json"))

        // Simulated imported .cwprofile payload attempting to sneak in touch enable flags.
        let profileJSON = """
        {
          "schemaVersion": 1,
          "id": "bench.jpeg-panel",
          "revision": 1,
          "name": "Bench JPEG Panel",
          "engine": "declared-jpeg-v1",
          "address": "192.168.50.20",
          "controlPort": 18111,
          "videoPort": 18112,
          "touchEnabled": true,
          "touchInput": { "enabled": true, "port": 18113 },
          "inputPort": 18113
        }
        """
        struct SimulatedProfile: Decodable {
            let id: String
            let revision: Int
            let address: String
            let controlPort: UInt16
            let videoPort: UInt16
        }
        let imported = try JSONDecoder().decode(SimulatedProfile.self, from: Data(profileJSON.utf8))
        let bindingV1 = DeclaredJPEGTouchBinding(
            presetID: imported.id, address: imported.address,
            controlPort: imported.controlPort, videoPort: imported.videoPort, usesH264: false)

        // Importing the profile (even with extra JSON fields) never enables touch.
        XCTAssertNil(store.record(for: bindingV1.presetID))
        XCTAssertNil(store.authorizedGrant(for: bindingV1, externalMapEnabled: false, secret: secret))

        // A profile revision update also never enables touch.
        let updatedProfileJSON = profileJSON.replacingOccurrences(of: "\"revision\": 1", with: "\"revision\": 2")
        let updated = try JSONDecoder().decode(SimulatedProfile.self, from: Data(updatedProfileJSON.utf8))
        let bindingV2 = DeclaredJPEGTouchBinding(
            presetID: updated.id, address: updated.address,
            controlPort: updated.controlPort, videoPort: updated.videoPort, usesH264: false)
        XCTAssertFalse(try store.reconcile(binding: bindingV2))
        XCTAssertNil(store.authorizedGrant(for: bindingV2, externalMapEnabled: false, secret: secret))

        // Explicit local opt-in bound to this receiver enables touch only when secret is present
        // and external map is off.
        try store.setOptIn(binding: bindingV2, enabled: true, inputPort: 18113, rotation: .degrees90)
        XCTAssertNil(store.authorizedGrant(for: bindingV2, externalMapEnabled: false, secret: nil))
        XCTAssertNil(store.authorizedGrant(for: bindingV2, externalMapEnabled: true, secret: secret))
        let grant = store.authorizedGrant(for: bindingV2, externalMapEnabled: false, secret: secret)
        XCTAssertEqual(grant, DeclaredJPEGTouchGrant(
            presetID: bindingV2.presetID, address: "192.168.50.20",
            inputPort: 18113, rotation: .degrees90, secret: secret))

        // If a profile update changes the receiver IP or ports, authorization is immediately denied
        // and reconcile() revokes the stored toggle.
        let movedHost = DeclaredJPEGTouchBinding(
            presetID: bindingV2.presetID, address: "192.168.50.99",
            controlPort: bindingV2.controlPort, videoPort: bindingV2.videoPort, usesH264: false)
        XCTAssertNil(store.authorizedGrant(for: movedHost, externalMapEnabled: false, secret: secret))
        XCTAssertTrue(try store.reconcile(binding: movedHost))
        XCTAssertEqual(store.record(for: bindingV2.presetID)?.enabled, false)

        // Switching a profile to H.264 is rejected for both opt-in and authorization.
        let h264Binding = DeclaredJPEGTouchBinding(
            presetID: bindingV2.presetID, address: bindingV2.address,
            controlPort: bindingV2.controlPort, videoPort: bindingV2.videoPort, usesH264: true)
        XCTAssertThrowsError(try store.setOptIn(binding: h264Binding, enabled: true, inputPort: 18113, rotation: .degrees0))
        XCTAssertNil(store.authorizedGrant(for: h264Binding, externalMapEnabled: false, secret: secret))
    }

    private func assertPoint(_ actual: (x: Double, y: Double)?, _ expectedX: Double, _ expectedY: Double,
                             accuracy: Double = 1e-6, file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else {
            XCTFail("Expected (\(expectedX), \(expectedY)), got nil", file: file, line: line)
            return
        }
        XCTAssertEqual(actual.x, expectedX, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.y, expectedY, accuracy: accuracy, file: file, line: line)
    }
}
