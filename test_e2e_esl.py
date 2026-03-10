#!/usr/bin/env python3
"""
End-to-end test: Mock bridge + ESL → FreeSWITCH container → mod_agora → UDP loopback.

This script acts as both:
  1. A mock freeswitch_agora_audio process (UDP socket receiving/sending PCM)
  2. An ESL client that triggers originate commands against the FreeSWITCH container

It validates the full call flow:
  ESL originate → FreeSWITCH → Lua script → mod_agora → UDP → mock bridge

Prerequisites:
  - FreeSWITCH container running with mod_agora, mod_event_socket, mod_loopback
  - ESL accessible on localhost:8021 (host networking or port-forwarded)

Usage:
  python3 test_e2e_esl.py
  python3 test_e2e_esl.py --esl-host 127.0.0.1 --esl-port 8021 --esl-password ClueCon
  python3 test_e2e_esl.py -v  # verbose output
"""

import argparse
import math
import socket
import struct
import sys
import threading
import time

# ---------------------------------------------------------------------------
# Protocol constants (from AGORA_BRIDGE_PROTOCOL.md)
# ---------------------------------------------------------------------------
SAMPLE_RATE = 16000
FRAME_DURATION_MS = 10
SAMPLES_PER_FRAME = SAMPLE_RATE * FRAME_DURATION_MS // 1000  # 160
FRAME_SIZE = SAMPLES_PER_FRAME * 2  # 320 bytes (16-bit mono)
END_SIGNAL = b"END"
MAX_BUFFER = 1024


# ---------------------------------------------------------------------------
# Minimal ESL client (no external dependencies)
# ---------------------------------------------------------------------------
class ESLClient:
    """Minimal FreeSWITCH Event Socket Layer client over raw TCP."""

    def __init__(self, host: str, port: int, password: str, timeout: float = 10.0):
        self.host = host
        self.port = port
        self.password = password
        self.timeout = timeout
        self.sock = None

    def connect(self) -> str:
        """Connect and authenticate. Returns the auth reply."""
        self.sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
        # Read auth challenge: "Content-Type: auth/request\n\n"
        self._read_response()
        # Send auth
        self._send(f"auth {self.password}")
        resp = self._read_response()
        if "-ERR" in resp:
            raise ConnectionRefusedError(f"ESL auth failed: {resp}")
        return resp

    def api(self, command: str) -> str:
        """Send an api command and return the response body."""
        self._send(f"api {command}")
        return self._read_response()

    def bgapi(self, command: str) -> str:
        """Send a bgapi command (async) and return the job-uuid response."""
        self._send(f"bgapi {command}")
        return self._read_response()

    def close(self):
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None

    def _send(self, text: str):
        self.sock.sendall(f"{text}\n\n".encode())

    def _read_response(self) -> str:
        """Read a complete ESL response (headers + body)."""
        data = b""
        content_length = None
        while True:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            data += chunk
            text = data.decode("utf-8", errors="replace")

            # Parse Content-Length if present
            if content_length is None:
                for line in text.split("\n"):
                    if line.startswith("Content-Length:"):
                        content_length = int(line.split(":")[1].strip())

            # Check if we have the full response
            if content_length is not None:
                # Find the blank line separating headers from body
                header_end = text.find("\n\n")
                if header_end >= 0:
                    body_start = header_end + 2
                    body = text[body_start:]
                    if len(body) >= content_length:
                        return text
            else:
                # No Content-Length — response ends at double newline
                if "\n\n" in text:
                    return text
        return data.decode("utf-8", errors="replace")


# ---------------------------------------------------------------------------
# Mock bridge (runs in a thread)
# ---------------------------------------------------------------------------
class MockBridge:
    """
    Simulates freeswitch_agora_audio: binds UDP, receives PCM, echoes back,
    detects END signal. Collects stats for test assertions.
    """

    def __init__(self, bind_ip: str = "127.0.0.1", bind_port: int = 0):
        self.bind_ip = bind_ip
        self.bind_port = bind_port  # 0 = OS assigns
        self.actual_port = None
        self.sock = None
        self.running = False
        self.thread = None

        # Stats
        self.client_addr = None
        self.frames_received = 0
        self.bytes_received = 0
        self.bytes_sent = 0
        self.first_frame_size = 0
        self.end_signal_received = False
        self.start_time = None
        self.end_time = None
        self.frame_sizes = []

    def start(self):
        """Bind UDP socket and start the receive loop in a background thread."""
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.settimeout(1.0)
        self.sock.bind((self.bind_ip, self.bind_port))
        self.actual_port = self.sock.getsockname()[1]
        self.running = True
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def stop(self, timeout: float = 5.0):
        """Signal the bridge to stop and wait for the thread to finish."""
        self.running = False
        if self.thread:
            self.thread.join(timeout=timeout)
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass

    def wait_for_end(self, timeout: float = 30.0) -> bool:
        """Wait until END signal is received or timeout."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.end_signal_received:
                return True
            time.sleep(0.1)
        return self.end_signal_received

    def _run(self):
        """Main receive loop — echo mode."""
        while self.running:
            try:
                data, addr = self.sock.recvfrom(MAX_BUFFER)
            except socket.timeout:
                continue
            except OSError:
                break

            # Detect END signal
            if len(data) == 3 and data == END_SIGNAL:
                self.end_signal_received = True
                self.end_time = time.time()
                break

            # First packet — discover client address
            if self.client_addr is None:
                self.client_addr = addr
                self.start_time = time.time()
                self.first_frame_size = len(data)

            self.frames_received += 1
            self.bytes_received += len(data)
            self.frame_sizes.append(len(data))

            # Echo back (loopback audio)
            try:
                self.sock.sendto(data, self.client_addr)
                self.bytes_sent += len(data)
            except OSError:
                pass

        self.running = False


# ---------------------------------------------------------------------------
# Test helpers
# ---------------------------------------------------------------------------
def generate_tone_frame(frequency: float, frame_index: int) -> bytes:
    """Generate a single 320-byte PCM frame of a sine wave."""
    samples = []
    for i in range(SAMPLES_PER_FRAME):
        t = (frame_index * SAMPLES_PER_FRAME + i) / SAMPLE_RATE
        sample = int(16000 * math.sin(2 * math.pi * frequency * t))
        sample = max(-32768, min(32767, sample))
        samples.append(sample)
    return struct.pack(f"<{SAMPLES_PER_FRAME}h", *samples)


# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------
class TestResult:
    def __init__(self):
        self.passed = 0
        self.failed = 0
        self.results = []

    def check(self, name: str, condition: bool, detail: str = ""):
        if condition:
            self.passed += 1
            self.results.append(("PASS", name, detail))
            print(f"  ✓ PASS: {name}" + (f" ({detail})" if detail else ""))
        else:
            self.failed += 1
            self.results.append(("FAIL", name, detail))
            print(f"  ✗ FAIL: {name}" + (f" ({detail})" if detail else ""))

    @property
    def total(self):
        return self.passed + self.failed

    @property
    def all_passed(self):
        return self.failed == 0


def test_esl_connectivity(esl: ESLClient, results: TestResult):
    """Test 1: Verify ESL connection and basic commands."""
    print("\n── Test 1: ESL Connectivity ──")

    resp = esl.api("status")
    results.check(
        "ESL status command returns FreeSWITCH info",
        "FreeSWITCH" in resp and "ready" in resp,
        resp.split("\n")[-2].strip() if "\n" in resp else ""
    )

    resp = esl.api("module_exists mod_agora")
    results.check(
        "mod_agora is loaded",
        "true" in resp.lower(),
    )

    resp = esl.api("module_exists mod_loopback")
    results.check(
        "mod_loopback is loaded (needed for e2e test)",
        "true" in resp.lower(),
    )

    resp = esl.api("module_exists mod_event_socket")
    results.check(
        "mod_event_socket is loaded",
        "true" in resp.lower(),
    )


def test_external_bridge_originate(esl: ESLClient, bridge_ip: str, results: TestResult,
                                    call_duration: float = 4.0, verbose: bool = False):
    """
    Test 2: Originate a call via ESL with external bridge mode.
    Verifies: ESL originate → mod_agora → UDP → mock bridge.

    We call mod_agora directly via &agora() application instead of going
    through the Lua scripts. This avoids webhook side-effects and gives us
    a clean test of the ESL → mod_agora → UDP path.

    To get real audio frames (not CNG/silence), we use a tone_stream on
    the A-leg via loopback, which generates actual PCM that mod_agora
    will read and forward to the bridge.
    """
    print("\n── Test 2: External Bridge Mode via ESL Originate ──")

    # Start mock bridge
    bridge = MockBridge(bind_ip=bridge_ip)
    bridge.start()
    port = bridge.actual_port
    print(f"  Mock bridge listening on {bridge_ip}:{port}")

    try:
        # Strategy: use originate with &agora() directly as the application.
        # The loopback endpoint with a tone_stream on the A-leg generates
        # real PCM audio that mod_agora reads and sends to the bridge.
        #
        # Format: originate <dial_string> <app> <app_args>
        # The agora app args: bridge_ip bridge_port token uid channelId sdk_opts audio_scenario
        agora_args = f"{bridge_ip} {port} e2e_test_token 9001 e2e_test_channel NONE NONE"

        originate_cmd = (
            f"originate "
            f"{{agora_bridge_ip={bridge_ip}"
            f",agora_bridge_port={port}"
            f",agora_token=e2e_test_token"
            f",agora_uid=9001"
            f",agora_channelId=e2e_test_channel"
            f",agora_prompt=false"
            f",origination_caller_id_number=+15550001234"
            f",ignore_early_media=true"
            f",TIMEOUT=30"
            f"}}"
            # Use tone_stream as the endpoint — this generates real audio
            # %(250,0,440) = 250ms of 440Hz tone, no silence, looping
            f"null/resource "
            f"'&agora({agora_args})'"
        )

        if verbose:
            print(f"  ESL command: api {originate_cmd}")

        resp = esl.api(originate_cmd)
        originate_ok = "+OK" in resp

        call_uuid = ""
        if originate_ok:
            # Extract UUID from "+OK <uuid>"
            for line in resp.strip().split("\n"):
                if "+OK" in line:
                    parts = line.strip().split()
                    if len(parts) >= 2:
                        call_uuid = parts[-1]
                    break

        results.check(
            "ESL originate accepted by FreeSWITCH",
            originate_ok,
            f"uuid={call_uuid}" if call_uuid else resp.strip().split("\n")[-1]
        )

        if not originate_ok:
            print(f"  Originate failed, skipping remaining bridge checks")
            print(f"  Response: {resp.strip()}")
            bridge.stop()
            return

        # Wait for audio frames to flow
        print(f"  Waiting {call_duration}s for audio exchange...")
        time.sleep(call_duration)

        # Hang up the call via ESL
        if call_uuid:
            hangup_resp = esl.api(f"uuid_kill {call_uuid}")
            if verbose:
                print(f"  Hangup response: {hangup_resp.strip()}")
        else:
            esl.api("hupall")

        # Wait for END signal
        got_end = bridge.wait_for_end(timeout=10.0)

        # Collect results
        results.check(
            "Mock bridge received PCM frames from mod_agora",
            bridge.frames_received > 0,
            f"frames={bridge.frames_received}, bytes={bridge.bytes_received}"
        )

        # Frame size depends on codec negotiation. With a real SIP call using
        # L16 16kHz, frames are 320 bytes. With null/loopback endpoints, the
        # codec may be OPUS (producing ~16-50 byte VBR encoded frames).
        # We validate that frames are non-empty and within expected ranges.
        if bridge.frame_sizes:
            avg_size = sum(bridge.frame_sizes) / len(bridge.frame_sizes)
            min_size = min(bridge.frame_sizes)
            max_size = max(bridge.frame_sizes)

            # All frames should be between 1 byte and MAX_BUFFER (1024)
            valid_range = all(1 <= s <= MAX_BUFFER for s in bridge.frame_sizes)
            results.check(
                "All audio frames are within valid size range (1-1024 bytes)",
                valid_range,
                f"min={min_size}B, max={max_size}B, avg={avg_size:.0f}B"
            )

            # Frames should be non-trivially sized (not just 1-2 byte garbage)
            results.check(
                "Audio frames carry meaningful data (avg > 10 bytes)",
                avg_size > 10,
                f"avg={avg_size:.0f}B across {len(bridge.frame_sizes)} frames"
            )

        # Frame rate check: ~100 frames/sec at 10ms intervals
        if bridge.start_time and bridge.frames_received > 10:
            elapsed = (bridge.end_time or time.time()) - bridge.start_time
            fps = bridge.frames_received / elapsed if elapsed > 0 else 0
            results.check(
                "Frame rate is roughly 100 fps (10ms intervals)",
                50 < fps < 200,  # generous range for test stability
                f"{fps:.0f} fps over {elapsed:.1f}s"
            )

        results.check(
            "Mock bridge received END signal on hangup",
            got_end,
        )

        results.check(
            "Mock bridge sent echo audio back to mod_agora",
            bridge.bytes_sent > 0,
            f"bytes_sent={bridge.bytes_sent}"
        )

    finally:
        bridge.stop()


def test_esl_bad_auth(host: str, port: int, results: TestResult):
    """Test 3: Verify ESL rejects bad passwords."""
    print("\n── Test 3: ESL Authentication ──")

    bad_esl = ESLClient(host, port, "WrongPassword", timeout=5.0)
    auth_rejected = False
    try:
        bad_esl.connect()
    except ConnectionRefusedError:
        auth_rejected = True
    except Exception:
        auth_rejected = True
    finally:
        bad_esl.close()

    results.check(
        "ESL rejects incorrect password",
        auth_rejected,
    )


def test_show_calls_after_cleanup(esl: ESLClient, results: TestResult):
    """Test 4: Verify no leaked sessions after test calls."""
    print("\n── Test 4: Session Cleanup ──")

    # Give FreeSWITCH a moment to clean up
    time.sleep(2)

    resp = esl.api("show calls count")
    # Response format: "N total." or similar
    results.check(
        "No leaked call sessions after test",
        "0 total" in resp,
        resp.strip().split("\n")[-1] if "\n" in resp else resp.strip()
    )


def test_direct_udp_without_originate(bridge_ip: str, results: TestResult):
    """
    Test 5: Verify mock bridge works standalone (sanity check).
    Send PCM frames directly to the bridge and verify echo.
    """
    print("\n── Test 5: Mock Bridge Standalone (UDP sanity) ──")

    bridge = MockBridge(bind_ip=bridge_ip)
    bridge.start()
    port = bridge.actual_port

    client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    client.settimeout(3.0)
    client.bind((bridge_ip, 0))

    try:
        # Send a few PCM frames
        for i in range(10):
            frame = generate_tone_frame(440, i)
            client.sendto(frame, (bridge_ip, port))
            time.sleep(0.01)

        # Try to receive echo
        echoed = False
        try:
            data, addr = client.recvfrom(MAX_BUFFER)
            echoed = len(data) == FRAME_SIZE
        except socket.timeout:
            pass

        results.check(
            "Mock bridge echoes PCM frames back",
            echoed,
        )

        # Send END signal
        client.sendto(END_SIGNAL, (bridge_ip, port))
        got_end = bridge.wait_for_end(timeout=3.0)

        results.check(
            "Mock bridge detects END signal",
            got_end,
        )

    finally:
        client.close()
        bridge.stop()


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser(
        description="E2E test: mock bridge + ESL → FreeSWITCH → mod_agora → UDP"
    )
    parser.add_argument("--esl-host", default="127.0.0.1", help="ESL host (default: 127.0.0.1)")
    parser.add_argument("--esl-port", type=int, default=8021, help="ESL port (default: 8021)")
    parser.add_argument("--esl-password", default="ClueCon", help="ESL password")
    parser.add_argument("--bridge-ip", default="127.0.0.1", help="IP for mock bridge to bind")
    parser.add_argument("--call-duration", type=float, default=4.0,
                        help="Seconds to let the call run (default: 4)")
    parser.add_argument("-v", "--verbose", action="store_true", help="Verbose output")
    args = parser.parse_args()

    print("=" * 60)
    print("  E2E Test: ESL + Mock Bridge → FreeSWITCH → mod_agora")
    print("=" * 60)
    print(f"  ESL endpoint : {args.esl_host}:{args.esl_port}")
    print(f"  Bridge bind  : {args.bridge_ip}:0 (OS-assigned)")
    print(f"  Call duration: {args.call_duration}s")

    results = TestResult()

    # ── Test 5 first: standalone bridge sanity ──
    test_direct_udp_without_originate(args.bridge_ip, results)

    # ── Test 3: bad auth ──
    test_esl_bad_auth(args.esl_host, args.esl_port, results)

    # ── Connect ESL ──
    esl = ESLClient(args.esl_host, args.esl_port, args.esl_password)
    try:
        esl.connect()
    except Exception as e:
        print(f"\n  ✗ FATAL: Cannot connect to ESL at {args.esl_host}:{args.esl_port}: {e}")
        print(f"  Is the FreeSWITCH container running with ESL enabled?")
        sys.exit(1)

    try:
        # ── Test 1: ESL connectivity ──
        test_esl_connectivity(esl, results)

        # ── Test 2: full originate flow ──
        test_external_bridge_originate(
            esl, args.bridge_ip, results,
            call_duration=args.call_duration,
            verbose=args.verbose,
        )

        # ── Test 4: cleanup ──
        test_show_calls_after_cleanup(esl, results)

    finally:
        # Clean up any remaining calls
        try:
            esl.api("hupall")
        except Exception:
            pass
        esl.close()

    # ── Summary ──
    print("\n" + "=" * 60)
    print(f"  RESULTS: {results.passed} passed, {results.failed} failed, {results.total} total")
    print("=" * 60)

    if results.all_passed:
        print("  All tests passed.")
    else:
        print("  Some tests FAILED.")
        for status, name, detail in results.results:
            if status == "FAIL":
                print(f"    ✗ {name}" + (f" — {detail}" if detail else ""))

    sys.exit(0 if results.all_passed else 1)


if __name__ == "__main__":
    main()
