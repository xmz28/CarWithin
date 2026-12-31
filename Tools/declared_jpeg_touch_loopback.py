#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Reference loopback and bench receiver for the optional declared-jpeg-v1 touch adapter.

Implements the exact wire format verified by Sources/TDSCarKitCore/DeclaredJPEGTouchAdapter.swift:
  1. Receive 40-byte challenge ("CWTC") from CarWithin.
  2. Reply with 56-byte HMAC-SHA256 authenticated response ("CWTR").
  3. Derive 32-byte session key and transmit 32-byte MAC'd touch frames ("CWTP").

Supports stationary test-grid validation (--grid) comparing receiver pixels against expected
normalized CarPlay canvas coordinates across resolutions, rotations, and letterboxing.
Never writes received video frames or credentials to disk.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import ipaddress
import secrets
import socket
import struct
import sys
import threading
import time
from dataclasses import dataclass
from typing import Iterable, List, Optional, Tuple

VERSION = 1
SECRET_BYTES = 32
PHONE_NONCE_BYTES = 24
PEER_NONCE_BYTES = 16
CHALLENGE_BYTES = 40
AUTH_RESPONSE_BYTES = 56
FRAME_BODY_BYTES = 20
FRAME_MAC_BYTES = 12
FRAME_BYTES = 32

CHALLENGE_MAGIC = b"CWTC"
AUTH_RESPONSE_MAGIC = b"CWTR"
FRAME_MAGIC = b"CWTP"
AUTH_DOMAIN = b"CW-JPEG-TOUCH-AUTH-V1"
SESSION_KEY_DOMAIN = b"CW-JPEG-TOUCH-KEY-V1"

ACTION_RELEASE = 0
ACTION_DOWN = 1
ACTION_MOVE = 2


@dataclass(frozen=True)
class Challenge:
    version: int
    rotation: int
    output_width: int
    output_height: int
    source_width: int
    source_height: int
    phone_nonce: bytes
    raw: bytes

    @property
    def swaps_axes(self) -> bool:
        return self.rotation in (1, 3)

    @property
    def display_width(self) -> int:
        return self.output_height if self.swaps_axes else self.output_width

    @property
    def display_height(self) -> int:
        return self.output_width if self.swaps_axes else self.output_height


def decode_secret_hex(text: str) -> bytes:
    cleaned = "".join(ch for ch in text if ch not in " \t\r\n-")
    if len(cleaned) != SECRET_BYTES * 2:
        raise ValueError("Shared secret must be 64 hexadecimal characters (32 bytes)")
    return bytes.fromhex(cleaned)


def parse_challenge(raw: bytes) -> Challenge:
    if len(raw) != CHALLENGE_BYTES:
        raise ValueError(f"Expected {CHALLENGE_BYTES}-byte challenge, got {len(raw)}")
    magic = raw[:4]
    if magic != CHALLENGE_MAGIC:
        raise ValueError(f"Unexpected challenge magic: {magic!r}")
    version, rotation, reserved, out_w, out_h, src_w, src_h = struct.unpack(">BBHHHHH", raw[4:16])
    if version != VERSION or rotation not in (0, 1, 2, 3) or reserved != 0:
        raise ValueError(f"Unsupported challenge header: version={version} rotation={rotation} reserved={reserved}")
    if min(out_w, out_h, src_w, src_h) < 2:
        raise ValueError("Invalid challenge dimensions")
    return Challenge(
        version=version,
        rotation=rotation,
        output_width=out_w,
        output_height=out_h,
        source_width=src_w,
        source_height=src_h,
        phone_nonce=raw[16:40],
        raw=raw,
    )


def make_challenge(output_width: int, output_height: int, source_width: int, source_height: int,
                   rotation: int, phone_nonce: bytes) -> bytes:
    if len(phone_nonce) != PHONE_NONCE_BYTES:
        raise ValueError("phone_nonce must be 24 bytes")
    return CHALLENGE_MAGIC + struct.pack(
        ">BBHHHHH", VERSION, rotation, 0, output_width, output_height, source_width, source_height
    ) + phone_nonce


def build_auth_response(secret: bytes, challenge_raw: bytes, peer_time_ms: int,
                        peer_nonce: Optional[bytes] = None) -> Tuple[bytes, bytes]:
    if len(secret) != SECRET_BYTES or len(challenge_raw) != CHALLENGE_BYTES:
        raise ValueError("Invalid secret or challenge length")
    nonce = secrets.token_bytes(PEER_NONCE_BYTES) if peer_nonce is None else peer_nonce
    if len(nonce) != PEER_NONCE_BYTES:
        raise ValueError("peer_nonce must be 16 bytes")
    header = AUTH_RESPONSE_MAGIC + struct.pack(">I", peer_time_ms & 0xFFFFFFFF) + nonce
    tag = hmac.new(secret, AUTH_DOMAIN + challenge_raw + header, hashlib.sha256).digest()
    session_key = hashlib.sha256(
        SESSION_KEY_DOMAIN + secret + challenge_raw[16:40] + nonce
    ).digest()
    return header + tag, session_key


def build_touch_frame(session_key: bytes, action: int, x: int, y: int,
                      sequence: int, timestamp_ms: int) -> bytes:
    body = FRAME_MAGIC + struct.pack(
        ">BBHHIIH", action & 0xFF, 0, x & 0xFFFF, y & 0xFFFF,
        sequence & 0xFFFFFFFF, timestamp_ms & 0xFFFFFFFF, 0
    )
    mac = hmac.new(session_key, body, hashlib.sha256).digest()[:FRAME_MAC_BYTES]
    return body + mac


def active_output_rect(output_width: int, output_height: int,
                       source_width: int, source_height: int) -> Tuple[float, float, float, float]:
    scale = min(output_width / source_width, output_height / source_height)
    content_w = source_width * scale
    content_h = source_height * scale
    inset_x = (output_width - content_w) / 2.0
    inset_y = (output_height - content_h) / 2.0
    return inset_x, inset_y, content_w, content_h


def map_display_to_normalized(challenge: Challenge, x: int, y: int,
                              clamp_to_active: bool = False) -> Optional[Tuple[float, float]]:
    dw, dh = challenge.display_width, challenge.display_height
    if not (0 <= x < dw and 0 <= y < dh):
        return None
    rx = x / (dw - 1)
    ry = y / (dh - 1)
    if challenge.rotation == 0:
        ox, oy = rx, ry
    elif challenge.rotation == 1:
        ox, oy = ry, 1.0 - rx
    elif challenge.rotation == 2:
        ox, oy = 1.0 - rx, 1.0 - ry
    else:
        ox, oy = 1.0 - ry, rx

    inset_x, inset_y, content_w, content_h = active_output_rect(
        challenge.output_width, challenge.output_height,
        challenge.source_width, challenge.source_height,
    )
    min_x = inset_x / challenge.output_width
    span_x = content_w / challenge.output_width
    min_y = inset_y / challenge.output_height
    span_y = content_h / challenge.output_height
    nx = (ox - min_x) / span_x
    ny = (oy - min_y) / span_y
    eps = 1e-9
    if not clamp_to_active and (nx < -eps or nx > 1.0 + eps or ny < -eps or ny > 1.0 + eps):
        return None
    return min(max(nx, 0.0), 1.0), min(max(ny, 0.0), 1.0)


def generate_test_grid(challenge: Challenge, columns: int = 3, rows: int = 3) -> List[Tuple[int, int, float, float]]:
    inset_x, inset_y, content_w, content_h = active_output_rect(
        challenge.output_width, challenge.output_height,
        challenge.source_width, challenge.source_height,
    )
    min_x = inset_x / challenge.output_width
    span_x = content_w / challenge.output_width
    min_y = inset_y / challenge.output_height
    span_y = content_h / challenge.output_height
    dw, dh = challenge.display_width, challenge.display_height
    points: List[Tuple[int, int, float, float]] = []
    for row in range(rows):
        sy = row / (rows - 1)
        for col in range(columns):
            sx = col / (columns - 1)
            ox = min_x + sx * span_x
            oy = min_y + sy * span_y
            if challenge.rotation == 0:
                rx, ry = ox, oy
            elif challenge.rotation == 1:
                rx, ry = 1.0 - oy, ox
            elif challenge.rotation == 2:
                rx, ry = 1.0 - ox, 1.0 - oy
            else:
                rx, ry = oy, 1.0 - ox
            px = min(max(0, round(rx * (dw - 1))), dw - 1)
            py = min(max(0, round(ry * (dh - 1))), dh - 1)
            mapped = map_display_to_normalized(challenge, px, py, clamp_to_active=True)
            assert mapped is not None
            points.append((px, py, mapped[0], mapped[1]))
    return points


def recv_exact(sock: socket.socket, count: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < count:
        chunk = sock.recv(count - len(chunks))
        if not chunk:
            raise ConnectionError("Peer closed connection early")
        chunks.extend(chunk)
    return bytes(chunks)


def send_chunked(sock: socket.socket, payload: bytes, chunk_size: int = 0) -> None:
    if chunk_size <= 0 or chunk_size >= len(payload):
        sock.sendall(payload)
        return
    for offset in range(0, len(payload), chunk_size):
        sock.sendall(payload[offset:offset + chunk_size])


def _validate_bind_address(address: str) -> str:
    ip = ipaddress.IPv4Address(address)
    if not (ip.is_loopback or ip.is_private) or ip.is_unspecified:
        raise ValueError("Bind address must be a loopback or private IPv4 address")
    return str(ip)


def run_udp_video_counter(bind_ip: str, control_port: int, video_port: int,
                          heartbeat_hex: Optional[str], stop: threading.Event) -> None:
    """Optional declared-jpeg-v1 UDP heartbeat responder and packet counter (no frames saved)."""
    ctl = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    vid = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ctl.bind((bind_ip, control_port))
    vid.bind((bind_ip, video_port))
    ctl.settimeout(0.2)
    vid.settimeout(0.2)
    expected = bytes.fromhex(heartbeat_hex) if heartbeat_hex else None
    packets = 0
    heartbeats = 0
    try:
        while not stop.is_set():
            if expected:
                try:
                    data, addr = ctl.recvfrom(512)
                    if data == expected:
                        ctl.sendto(expected, addr)
                        heartbeats += 1
                except socket.timeout:
                    pass
            try:
                data, _ = vid.recvfrom(2048)
                if data:
                    packets += 1
            except socket.timeout:
                pass
    finally:
        ctl.close()
        vid.close()
        print(f"[video] stopped (heartbeats={heartbeats}, udp_packets={packets})", flush=True)


def run_touch_server(bind_ip: str, touch_port: int, secret: bytes,
                     run_grid: bool = True, dwell_ms: int = 120,
                     chunk_size: int = 0) -> None:
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((bind_ip, touch_port))
    srv.listen(1)
    print(f"[touch] listening on {bind_ip}:{touch_port} (auth required)", flush=True)
    try:
        conn, peer = srv.accept()
        with conn:
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn.settimeout(5.0)
            print(f"[touch] peer connected from {peer[0]}:{peer[1]}", flush=True)
            challenge = parse_challenge(recv_exact(conn, CHALLENGE_BYTES))
            print(
                f"[touch] challenge: output={challenge.output_width}x{challenge.output_height} "
                f"source={challenge.source_width}x{challenge.source_height} "
                f"rotation={challenge.rotation * 90}deg display={challenge.display_width}x{challenge.display_height}",
                flush=True,
            )
            t0 = time.monotonic()
            now_ms = lambda: int((time.monotonic() - t0) * 1000)
            auth_resp, session_key = build_auth_response(secret, challenge.raw, peer_time_ms=now_ms())
            send_chunked(conn, auth_resp, chunk_size=chunk_size)
            print("[touch] sent authenticated CWTR response", flush=True)

            seq = 0
            if run_grid:
                grid = generate_test_grid(challenge, columns=3, rows=3)
                for idx, (px, py, nx, ny) in enumerate(grid, 1):
                    src_x = round(nx * (challenge.source_width - 1))
                    src_y = round(ny * (challenge.source_height - 1))
                    seq += 1
                    send_chunked(conn, build_touch_frame(session_key, ACTION_DOWN, px, py, seq, now_ms()), chunk_size)
                    print(
                        f"[grid {idx}/{len(grid)}] display=({px},{py}) -> "
                        f"norm=({nx:.4f},{ny:.4f}) -> source=({src_x},{src_y})",
                        flush=True,
                    )
                    time.sleep(dwell_ms / 1000.0)
                    seq += 1
                    send_chunked(conn, build_touch_frame(session_key, ACTION_RELEASE, 0, 0, seq, now_ms()), chunk_size)
                    time.sleep(dwell_ms / 1000.0)
                # Center-to-right drag followed by clean release.
                c_x, c_y = grid[4][0], grid[4][1]
                r_x, r_y = grid[5][0], grid[5][1]
                seq += 1
                send_chunked(conn, build_touch_frame(session_key, ACTION_DOWN, c_x, c_y, seq, now_ms()), chunk_size)
                for step in range(1, 5):
                    time.sleep(0.05)
                    ix = round(c_x + (r_x - c_x) * (step / 4.0))
                    iy = round(c_y + (r_y - c_y) * (step / 4.0))
                    seq += 1
                    send_chunked(conn, build_touch_frame(session_key, ACTION_MOVE, ix, iy, seq, now_ms()), chunk_size)
                time.sleep(0.05)
                seq += 1
                send_chunked(conn, build_touch_frame(session_key, ACTION_RELEASE, 0, 0, seq, now_ms()), chunk_size)
                print(f"[touch] stationary grid + drag finished (frames={seq})", flush=True)
            else:
                print("[touch] interactive mode: enter 'D x y', 'M x y', 'U', or 'Q'", flush=True)
                for line in sys.stdin:
                    parts = line.strip().split()
                    if not parts:
                        continue
                    cmd = parts[0].upper()
                    if cmd == "Q":
                        break
                    if cmd == "U":
                        seq += 1
                        send_chunked(conn, build_touch_frame(session_key, ACTION_RELEASE, 0, 0, seq, now_ms()), chunk_size)
                    elif cmd in ("D", "M") and len(parts) == 3:
                        px, py = int(parts[1]), int(parts[2])
                        action = ACTION_DOWN if cmd == "D" else ACTION_MOVE
                        seq += 1
                        send_chunked(conn, build_touch_frame(session_key, action, px, py, seq, now_ms()), chunk_size)
    finally:
        srv.close()


def main(argv: Optional[Iterable[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Loopback / bench receiver for CarWithin declared-jpeg-v1 touch")
    parser.add_argument("--bind", default="127.0.0.1", help="Private/loopback IPv4 address to bind")
    parser.add_argument("--touch-port", type=int, default=18113, help="TCP port for authenticated touch adapter")
    parser.add_argument("--secret-hex", required=True, help="64-hex-character shared secret copied from CarWithin")
    parser.add_argument("--grid", action="store_true", help="Run stationary 3x3 calibration grid and drag sequence")
    parser.add_argument("--dwell-ms", type=int, default=150, help="Delay between grid points in milliseconds")
    parser.add_argument("--chunk-size", type=int, default=0, help="Optional TCP split chunk size for fragmentation tests")
    parser.add_argument("--udp-control-port", type=int, default=0, help="Optional declared-jpeg UDP control port")
    parser.add_argument("--udp-video-port", type=int, default=0, help="Optional declared-jpeg UDP video port")
    parser.add_argument("--heartbeat-hex", default="45474541", help="Optional UDP heartbeat hex echo payload")
    args = parser.parse_args(list(argv) if argv is not None else None)

    bind_ip = _validate_bind_address(args.bind)
    secret = decode_secret_hex(args.secret_hex)
    stop = threading.Event()
    video_thread = None
    if args.udp_control_port and args.udp_video_port:
        video_thread = threading.Thread(
            target=run_udp_video_counter,
            args=(bind_ip, args.udp_control_port, args.udp_video_port, args.heartbeat_hex, stop),
            daemon=True,
        )
        video_thread.start()
    try:
        run_touch_server(
            bind_ip=bind_ip,
            touch_port=args.touch_port,
            secret=secret,
            run_grid=args.grid,
            dwell_ms=args.dwell_ms,
            chunk_size=args.chunk_size,
        )
    finally:
        stop.set()
        if video_thread:
            video_thread.join(timeout=1.0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
