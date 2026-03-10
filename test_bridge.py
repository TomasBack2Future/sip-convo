#!/usr/bin/env python3
"""
Mock Agora Bridge - Tests UDP communication with FreeSWITCH mod_agora.

This script simulates freeswitch_agora_audio by:
1. Binding a UDP socket on a specified port (the "bridge port")
2. Waiting for PCM audio from mod_agora (discovers mod_agora's address from first packet)
3. Echoing received PCM back to mod_agora (loopback test)
4. Detecting the "END" hangup signal (3 bytes)
5. Logging all activity

Usage:
  python3 test_bridge.py --port 40001
  python3 test_bridge.py --port 40001 --ip 0.0.0.0 --mode echo
  python3 test_bridge.py --port 40001 --mode silence
  python3 test_bridge.py --port 40001 --mode tone

Then originate a call from FreeSWITCH:
  fs_cli -x "originate {agora_token=test,agora_uid=1,agora_channelId=test,\
    agora_bridge_ip=127.0.0.1,agora_bridge_port=40001,agora_prompt=false}\
    sofia/external/sip:+14155551234@trunk.provider.com \
    +14155551234 XML pstn_outbound"
"""

import argparse
import socket
import struct
import math
import time
import sys
import signal

# Protocol constants (from AGORA_BRIDGE_PROTOCOL.md)
SAMPLE_RATE = 16000
CHANNELS = 1
BYTES_PER_SAMPLE = 2
FRAME_DURATION_MS = 10
SAMPLES_PER_FRAME = SAMPLE_RATE * FRAME_DURATION_MS // 1000  # 160
FRAME_SIZE = SAMPLES_PER_FRAME * BYTES_PER_SAMPLE * CHANNELS  # 320 bytes
MAX_BUFFER = 1024
END_SIGNAL = b"END"

running = True

def signal_handler(sig, frame):
    global running
    print(f"\n[SIGNAL] Received {signal.Signals(sig).name}, shutting down...")
    running = False

def generate_tone_frame(frequency, frame_index):
    """Generate a single PCM frame of a sine wave tone."""
    samples = []
    for i in range(SAMPLES_PER_FRAME):
        t = (frame_index * SAMPLES_PER_FRAME + i) / SAMPLE_RATE
        sample = int(16000 * math.sin(2 * math.pi * frequency * t))
        sample = max(-32768, min(32767, sample))
        samples.append(sample)
    return struct.pack(f"<{SAMPLES_PER_FRAME}h", *samples)

def generate_silence_frame():
    """Generate a single PCM frame of silence."""
    return b"\x00" * FRAME_SIZE


def run_bridge(bind_ip, bind_port, mode):
    global running

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.settimeout(1.0)  # 1s timeout for clean shutdown

    try:
        sock.bind((bind_ip, bind_port))
    except OSError as e:
        print(f"[ERROR] Cannot bind to {bind_ip}:{bind_port} - {e}")
        sys.exit(1)

    print(f"[BRIDGE] Mock Agora bridge listening on {bind_ip}:{bind_port}")
    print(f"[BRIDGE] Mode: {mode}")
    print(f"[BRIDGE] Audio: {SAMPLE_RATE}Hz, {CHANNELS}ch, {BYTES_PER_SAMPLE*8}bit, {FRAME_SIZE}B/frame, {FRAME_DURATION_MS}ms")
    print(f"[BRIDGE] Waiting for first packet from mod_agora...")
    print()

    client_addr = None
    frame_count = 0
    tone_frame_index = 0
    start_time = None
    bytes_received = 0
    bytes_sent = 0

    while running:
        try:
            data, addr = sock.recvfrom(MAX_BUFFER)
        except socket.timeout:
            # Send tone frames even when no data received (if we know the client)
            if client_addr and mode == "tone":
                frame = generate_tone_frame(440, tone_frame_index)
                sock.sendto(frame, client_addr)
                tone_frame_index += 1
                bytes_sent += len(frame)
            continue
        except OSError:
            break

        # Detect END signal
        if len(data) == 3 and data == END_SIGNAL:
            elapsed = time.time() - start_time if start_time else 0
            print(f"\n[END] Received hangup signal from {addr}")
            print(f"[STATS] Duration: {elapsed:.1f}s")
            print(f"[STATS] Frames received: {frame_count}")
            print(f"[STATS] Bytes received: {bytes_received}")
            print(f"[STATS] Bytes sent: {bytes_sent}")
            break

        # First packet - discover mod_agora's address
        if client_addr is None:
            client_addr = addr
            start_time = time.time()
            print(f"[CONNECTED] mod_agora at {addr[0]}:{addr[1]}")
            print(f"[AUDIO] Receiving PCM frames ({len(data)} bytes first frame)")
            print()

        frame_count += 1
        bytes_received += len(data)

        # Log every 100 frames (~1 second of audio)
        if frame_count % 100 == 0:
            elapsed = time.time() - start_time
            print(f"[RX] {frame_count} frames, {bytes_received} bytes, {elapsed:.1f}s elapsed")

        # Response based on mode
        if mode == "echo":
            # Echo back the received PCM (caller hears themselves)
            sock.sendto(data, client_addr)
            bytes_sent += len(data)

        elif mode == "tone":
            # Send a 440Hz tone back
            frame = generate_tone_frame(440, tone_frame_index)
            sock.sendto(frame, client_addr)
            tone_frame_index += 1
            bytes_sent += len(frame)

        elif mode == "silence":
            # Send silence back
            frame = generate_silence_frame()
            sock.sendto(frame, client_addr)
            bytes_sent += len(frame)

        elif mode == "listen":
            # Receive only, don't send anything back
            pass

    sock.close()
    print("[BRIDGE] Socket closed, exiting.")


def main():
    parser = argparse.ArgumentParser(
        description="Mock Agora bridge for testing FreeSWITCH mod_agora UDP communication"
    )
    parser.add_argument("--ip", default="0.0.0.0", help="IP to bind (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, required=True, help="UDP port to bind (bridge port)")
    parser.add_argument(
        "--mode",
        choices=["echo", "tone", "silence", "listen"],
        default="echo",
        help="Response mode: echo=loopback, tone=440Hz, silence=zeros, listen=rx only (default: echo)",
    )
    args = parser.parse_args()

    signal.signal(signal.SIGINT, signal_handler)
    signal.signal(signal.SIGTERM, signal_handler)

    print("=" * 60)
    print("  Mock Agora Bridge - FreeSWITCH UDP Test Tool")
    print("=" * 60)
    print()

    run_bridge(args.ip, args.port, args.mode)


if __name__ == "__main__":
    main()
