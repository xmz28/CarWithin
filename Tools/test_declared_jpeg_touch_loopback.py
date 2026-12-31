#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Self-contained loopback verification suite for Tools/declared_jpeg_touch_loopback.py.

Mirrors the exact Swift DeclaredJPEGTouchSession state machine over real 127.0.0.1 TCP
sockets and asserts shared golden crypto vectors so Python and Swift stay bit-compatible.
"""

from __future__ import annotations

import hashlib
import hmac
import socket
import struct
import threading
import time
import unittest
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import declared_jpeg_touch_loopback as proto


class ReferencePhoneSession:
    """Python mirror of Sources/TDSCarKitCore/DeclaredJPEGTouchAdapter.swift for loopback checks."""

    def __init__(self, output_w: int, output_h: int, source_w: int, source_h: int,
                 rotation: int, secret: bytes, phone_nonce: bytes, started_at_ms: int,
                 auth_timeout_ms: int = 2000, hold_timeout_ms: int = 500, max_event_age_ms: int = 350):
        self.secret = secret
        self.phone_nonce = phone_nonce
        self.challenge_raw = proto.make_challenge(output_w, output_h, source_w, source_h, rotation, phone_nonce)
        self.challenge = proto.parse_challenge(self.challenge_raw)
        self.started_at_ms = started_at_ms
        self.auth_timeout_ms = auth_timeout_ms
        self.hold_timeout_ms = hold_timeout_ms
        self.max_event_age_ms = max_event_age_ms
        self.phase = "awaiting_auth"
        self.session_key: bytes | None = None
        self.buf = bytearray()
        self.last_seq = 0
        self.last_peer_time32 = 0
        self.unwrapped_peer_elapsed = 0
        self.cur_min_offset = 0
        self.prev_min_offset = 0
        self.window_start_ms = 0
        self.last_contact_ms: int | None = None
        self.events: list[tuple] = []

    def _close(self, reason: str) -> None:
        self.phase = "closed"
        self.buf.clear()
        if self.last_contact_ms is not None:
            self.last_contact_ms = None
            self.events.append(("release",))
        self.events.append(("disconnect", reason))

    def expire(self, now_ms: int) -> None:
        if self.phase == "awaiting_auth":
            if now_ms - self.started_at_ms >= self.auth_timeout_ms:
                self._close("auth_timeout")
        elif self.phase == "authenticated":
            if self.last_contact_ms is not None and now_ms - self.last_contact_ms >= self.hold_timeout_ms:
                self.last_contact_ms = None
                self.events.append(("release",))

    def disconnect(self) -> None:
        if self.phase != "closed":
            self._close("peer_closed")

    def feed(self, data: bytes, now_ms: int) -> None:
        if self.phase == "closed":
            return
        self.expire(now_ms)
        if self.phase == "closed":
            return
        self.buf.extend(data)
        while self.phase != "closed":
            if self.phase == "awaiting_auth":
                if len(self.buf) < proto.AUTH_RESPONSE_BYTES:
                    return
                pkt = bytes(self.buf[:proto.AUTH_RESPONSE_BYTES])
                del self.buf[:proto.AUTH_RESPONSE_BYTES]
                hdr, tag = pkt[:24], pkt[24:]
                if hdr[:4] != proto.AUTH_RESPONSE_MAGIC:
                    self._close("auth_failed")
                    return
                expected = hmac.new(self.secret, proto.AUTH_DOMAIN + self.challenge_raw + hdr, hashlib.sha256).digest()
                if not hmac.compare_digest(tag, expected):
                    self._close("auth_failed")
                    return
                peer_time = struct.unpack(">I", hdr[4:8])[0]
                peer_nonce = hdr[8:24]
                self.session_key = hashlib.sha256(
                    proto.SESSION_KEY_DOMAIN + self.secret + self.phone_nonce + peer_nonce
                ).digest()
                self.last_peer_time32 = peer_time
                self.unwrapped_peer_elapsed = 0
                self.cur_min_offset = now_ms
                self.prev_min_offset = now_ms
                self.window_start_ms = now_ms
                self.phase = "authenticated"
                self.events.append(("authenticated",))
            elif self.phase == "authenticated":
                if len(self.buf) < proto.FRAME_BYTES:
                    return
                frame = bytes(self.buf[:proto.FRAME_BYTES])
                del self.buf[:proto.FRAME_BYTES]
                body, mac = frame[:20], frame[20:]
                if body[:4] != proto.FRAME_MAGIC:
                    self._close("malformed")
                    return
                action, flags, x, y, seq, ts_ms, reserved = struct.unpack(">BBHHIIH", body[4:])
                if flags != 0 or reserved != 0 or action not in (0, 1, 2):
                    self._close("malformed")
                    return
                assert self.session_key is not None
                expected_mac = hmac.new(self.session_key, body, hashlib.sha256).digest()[:proto.FRAME_MAC_BYTES]
                if not hmac.compare_digest(mac, expected_mac):
                    self._close("auth_failed")
                    return
                if action != proto.ACTION_RELEASE and not (0 <= x < self.challenge.display_width and 0 <= y < self.challenge.display_height):
                    self._close("malformed")
                    return
                if seq == 0 or seq <= self.last_seq:
                    self.events.append(("stale", "non_monotonic_sequence"))
                    continue
                step = (ts_ms - self.last_peer_time32) & 0xFFFFFFFF
                if step >= 0x80000000:
                    self.events.append(("stale", "backwards_timestamp"))
                    continue
                elapsed = self.unwrapped_peer_elapsed + step
                observed_offset = now_ms - elapsed
                baseline = min(self.cur_min_offset, self.prev_min_offset)
                lag = observed_offset - baseline
                self.last_seq = seq
                self.last_peer_time32 = ts_ms
                self.unwrapped_peer_elapsed = elapsed
                if action == proto.ACTION_RELEASE:
                    if self.last_contact_ms is not None:
                        self.last_contact_ms = None
                        self.events.append(("release",))
                    continue
                if lag > self.max_event_age_ms:
                    self.events.append(("stale", "expired_event"))
                    continue
                if now_ms - self.window_start_ms >= 30_000:
                    self.prev_min_offset = self.cur_min_offset
                    self.cur_min_offset = observed_offset
                    self.window_start_ms = now_ms
                elif observed_offset < self.cur_min_offset:
                    self.cur_min_offset = observed_offset
                if action == proto.ACTION_DOWN:
                    mapped = proto.map_display_to_normalized(self.challenge, x, y, clamp_to_active=False)
                    if mapped is None:
                        if self.last_contact_ms is not None:
                            self.last_contact_ms = None
                            self.events.append(("release",))
                        self.events.append(("outside",))
                    else:
                        self.last_contact_ms = now_ms
                        self.events.append(("contact", mapped[0], mapped[1]))
                else:
                    if self.last_contact_ms is None:
                        self.events.append(("stale", "orphan_move"))
                        continue
                    mapped = proto.map_display_to_normalized(self.challenge, x, y, clamp_to_active=True)
                    assert mapped is not None
                    self.last_contact_ms = now_ms
                    self.events.append(("contact", mapped[0], mapped[1]))


class DeclaredJPEGTouchLoopbackTests(unittest.TestCase):
    SECRET = bytes(range(32))
    PHONE_NONCE = bytes(range(0x10, 0x10 + 24))
    PEER_NONCE = bytes(range(0xA0, 0xA0 + 16))

    def test_golden_vectors_match_swift_core(self) -> None:
        challenge = proto.make_challenge(400, 240, 800, 480, 0, self.PHONE_NONCE)
        self.assertEqual(
            challenge.hex(),
            "4357544301000000019000f0032001e0101112131415161718191a1b1c1d1e1f2021222324252627",
        )
        auth_resp, session_key = proto.build_auth_response(self.SECRET, challenge, 1000, self.PEER_NONCE)
        self.assertEqual(
            auth_resp[24:].hex(),
            "ba0d22084ad9e61afaf2b16377a5b817a8315b1f235eb6c0773c8f4b9800f5cf",
        )
        self.assertEqual(
            session_key.hex(),
            "c3667c19467f53ba79784ee4e0b643308833f5d595880a5b281795f0a15e6fd6",
        )
        frame = proto.build_touch_frame(session_key, proto.ACTION_DOWN, 200, 120, 1, 1050)
        self.assertEqual(frame[20:].hex(), "ad4871440ca86c190695b7e0")

    def test_live_tcp_loopback_grid_and_fragmented_reads(self) -> None:
        # Allocate an ephemeral loopback port, then run the actual loopback server with 5-byte chunks.
        probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()

        server_errors: list[BaseException] = []

        def run_server() -> None:
            try:
                proto.run_touch_server(
                    bind_ip="127.0.0.1",
                    touch_port=port,
                    secret=self.SECRET,
                    run_grid=True,
                    dwell_ms=5,
                    chunk_size=5,
                )
            except BaseException as exc:
                server_errors.append(exc)

        thread = threading.Thread(target=run_server, daemon=True)
        thread.start()

        # Connect like CarWithin (with a brief retry while server enters listen()).
        client = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        for _ in range(40):
            try:
                client.connect(("127.0.0.1", port))
                break
            except OSError:
                time.sleep(0.025)
        else:
            self.fail("Could not connect to loopback touch server")

        with client:
            client.settimeout(5.0)
            t0 = time.monotonic()
            now_ms = lambda: int((time.monotonic() - t0) * 1000)
            session = ReferencePhoneSession(400, 240, 800, 480, 0, self.SECRET, self.PHONE_NONCE, started_at_ms=now_ms())
            client.sendall(session.challenge_raw)
            while True:
                chunk = client.recv(13)
                if not chunk:
                    session.disconnect()
                    break
                session.feed(chunk, now_ms=now_ms())

        thread.join(timeout=5.0)
        self.assertEqual(server_errors, [])
        self.assertEqual(session.events[0], ("authenticated",))
        contacts = [e for e in session.events if e[0] == "contact"]
        releases = [e for e in session.events if e[0] == "release"]
        # 9 grid taps + 1 drag down + 4 drag moves = 14 contacts; 9 grid releases + 1 drag release = 10 releases
        self.assertEqual(len(contacts), 14)
        self.assertEqual(len(releases), 10)
        # First grid point is top-left (0, 0), 5th is center (~0.5, 0.5), 9th is bottom-right (1, 1)
        self.assertAlmostEqual(contacts[0][1], 0.0, places=5)
        self.assertAlmostEqual(contacts[0][2], 0.0, places=5)
        self.assertAlmostEqual(contacts[4][1], 0.5, delta=0.01)
        self.assertAlmostEqual(contacts[4][2], 0.5, delta=0.01)
        self.assertAlmostEqual(contacts[8][1], 1.0, places=5)
        self.assertAlmostEqual(contacts[8][2], 1.0, places=5)

    def test_rotation_letterboxing_and_resolution_parity(self) -> None:
        c400 = proto.parse_challenge(proto.make_challenge(400, 240, 800, 480, 0, self.PHONE_NONCE))
        c800 = proto.parse_challenge(proto.make_challenge(800, 480, 800, 480, 0, self.PHONE_NONCE))
        g400 = proto.generate_test_grid(c400)
        g800 = proto.generate_test_grid(c800)
        self.assertEqual(len(g400), 9)
        for (_, _, x1, y1), (_, _, x2, y2) in zip(g400, g800):
            self.assertAlmostEqual(x1, x2, delta=0.006)
            self.assertAlmostEqual(y1, y2, delta=0.006)

        # Letterboxed 400x400 rotated 90 deg CW: top/bottom bars become left/right bars on display
        lb90 = proto.parse_challenge(proto.make_challenge(400, 400, 800, 480, 1, self.PHONE_NONCE))
        self.assertIsNone(proto.map_display_to_normalized(lb90, 20, 200, clamp_to_active=False))
        self.assertIsNone(proto.map_display_to_normalized(lb90, 380, 200, clamp_to_active=False))
        center = proto.map_display_to_normalized(lb90, 200, 200, clamp_to_active=False)
        self.assertIsNotNone(center)
        assert center is not None
        self.assertAlmostEqual(center[0], 0.5, delta=0.01)
        self.assertAlmostEqual(center[1], 0.5, delta=0.01)

    def test_stale_events_auth_failure_and_timeout_release(self) -> None:
        session = ReferencePhoneSession(400, 240, 800, 480, 0, self.SECRET, self.PHONE_NONCE, started_at_ms=1000)
        auth_resp, key = proto.build_auth_response(self.SECRET, session.challenge_raw, 5000, self.PEER_NONCE)
        session.feed(auth_resp, now_ms=1000)
        # Stale delayed down (600 ms old > 350 ms max_event_age_ms)
        session.feed(proto.build_touch_frame(key, proto.ACTION_DOWN, 100, 100, 1, 5020), now_ms=1620)
        self.assertEqual(session.events[-1], ("stale", "expired_event"))
        # Fresh drag, then hold timeout at +500 ms
        session.feed(proto.build_touch_frame(key, proto.ACTION_DOWN, 100, 100, 2, 5630), now_ms=1635)
        session.feed(proto.build_touch_frame(key, proto.ACTION_MOVE, 200, 120, 3, 5680), now_ms=1685)
        session.expire(now_ms=2184)
        self.assertIsNotNone(session.last_contact_ms)
        session.expire(now_ms=2185)
        self.assertIsNone(session.last_contact_ms)
        self.assertEqual(session.events[-1], ("release",))
        # Orphan move after timeout release must be dropped as stale
        session.feed(proto.build_touch_frame(key, proto.ACTION_MOVE, 240, 120, 4, 6190), now_ms=2195)
        self.assertEqual(session.events[-1], ("stale", "orphan_move"))

        # Wrong secret fails authentication immediately
        bad = ReferencePhoneSession(400, 240, 800, 480, 0, self.SECRET, self.PHONE_NONCE, started_at_ms=1000)
        wrong_resp, _ = proto.build_auth_response(bytes([0xFF] * 32), bad.challenge_raw, 1000, self.PEER_NONCE)
        bad.feed(wrong_resp, now_ms=1010)
        self.assertEqual(bad.events, [("disconnect", "auth_failed")])


if __name__ == "__main__":
    unittest.main(verbosity=2)
