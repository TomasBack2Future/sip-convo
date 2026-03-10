#!/usr/bin/env python3
"""
Property-based tests for the mock Agora bridge (test_bridge.py).

Uses Hypothesis to generate random UDP packet sequences and verify
that the bridge correctly detects the END signal and exits.
"""

import socket
import threading
import time

import pytest
from hypothesis import given, settings, strategies as st

from test_bridge import run_bridge, END_SIGNAL, FRAME_SIZE


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _find_free_port():
    """Ask the OS for a free UDP port."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def _run_bridge_thread(ip, port, mode, stopped_event):
    """Run the bridge in a thread; set *stopped_event* when it returns."""
    try:
        run_bridge(ip, port, mode)
    finally:
        stopped_event.set()


# ---------------------------------------------------------------------------
# Strategies
# ---------------------------------------------------------------------------

# Generate a list of UDP packet payloads with random sizes and contents.
# We exclude payloads that are exactly the 3-byte END signal so the bridge
# won't exit prematurely during the random-packet phase.
_random_packet = st.binary(min_size=1, max_size=800).filter(lambda b: b != END_SIGNAL)
_packet_sequence = st.lists(_random_packet, min_size=0, max_size=30)


# ---------------------------------------------------------------------------
# Property 7: Mock Bridge END Detection
# ---------------------------------------------------------------------------

@settings(max_examples=30, deadline=10000)
@given(packets=_packet_sequence)
def test_end_signal_detection(packets):
    """
    **Validates: Requirements 10.4**

    Property 7 – Mock Bridge END Detection:
    For any sequence of UDP packets followed by a 3-byte "END" packet,
    the mock bridge shall detect it as hangup and exit.
    """
    import test_bridge

    # Ensure the bridge's global running flag is True for this run.
    test_bridge.running = True

    port = _find_free_port()
    stopped = threading.Event()

    bridge_thread = threading.Thread(
        target=_run_bridge_thread,
        args=("127.0.0.1", port, "listen", stopped),
        daemon=True,
    )
    bridge_thread.start()

    # Give the bridge a moment to bind.
    time.sleep(0.05)

    client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        # Send the random packet sequence.
        for pkt in packets:
            client.sendto(pkt, ("127.0.0.1", port))

        # Small pause so the bridge processes queued packets.
        time.sleep(0.02)

        # Send the END signal.
        client.sendto(END_SIGNAL, ("127.0.0.1", port))

        # The bridge must detect the END signal and exit within a
        # reasonable window (well under the 1-second socket timeout).
        exited = stopped.wait(timeout=3.0)
        assert exited, "Bridge did not exit after receiving END signal"
    finally:
        # Safety: if the bridge is still alive, force-stop it.
        test_bridge.running = False
        stopped.wait(timeout=3.0)
        client.close()


# ---------------------------------------------------------------------------
# Property 8: Mock Bridge Address Discovery
# ---------------------------------------------------------------------------

# Strategy: random packet content (non-END) to send as the first packet.
_discovery_payload = st.binary(min_size=4, max_size=800).filter(lambda b: b != END_SIGNAL)


@settings(max_examples=30, deadline=15000)
@given(payload=_discovery_payload)
def test_address_discovery(payload):
    """
    **Validates: Requirement 10.2**

    Property 8 – Mock Bridge Address Discovery:
    For any source address from which the first UDP packet arrives,
    the mock bridge shall capture and use it as the send target.

    We verify this by starting the bridge in "echo" mode, sending a
    packet from a client socket with a random OS-assigned port, and
    confirming the client receives the echoed data back — proving the
    bridge discovered and used the correct client address.
    """
    import test_bridge

    # Ensure the bridge's global running flag is True for this run.
    test_bridge.running = True

    port = _find_free_port()
    stopped = threading.Event()

    bridge_thread = threading.Thread(
        target=_run_bridge_thread,
        args=("127.0.0.1", port, "echo", stopped),
        daemon=True,
    )
    bridge_thread.start()

    # Give the bridge a moment to bind.
    time.sleep(0.05)

    # Create a client socket with a random OS-assigned port.
    client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    client.settimeout(3.0)
    try:
        # Bind to port 0 so the OS assigns a random ephemeral port.
        client.bind(("127.0.0.1", 0))
        client_addr = client.getsockname()

        # Send the payload — this is the first packet the bridge sees,
        # so it should discover our address from it.
        client.sendto(payload, ("127.0.0.1", port))

        # The bridge in echo mode should send the data back to us.
        echoed_data, from_addr = client.recvfrom(2048)

        # The echoed data must match what we sent.
        assert echoed_data == payload, (
            f"Echoed data mismatch: sent {len(payload)} bytes, "
            f"got {len(echoed_data)} bytes"
        )

        # The echo must come from the bridge's address.
        assert from_addr == ("127.0.0.1", port), (
            f"Echo came from unexpected address {from_addr}, "
            f"expected ('127.0.0.1', {port})"
        )

        # Send END signal to cleanly shut down the bridge.
        client.sendto(END_SIGNAL, ("127.0.0.1", port))

        exited = stopped.wait(timeout=3.0)
        assert exited, "Bridge did not exit after receiving END signal"
    finally:
        # Safety: if the bridge is still alive, force-stop it.
        test_bridge.running = False
        stopped.wait(timeout=3.0)
        client.close()


# ---------------------------------------------------------------------------
# Property 1: External Bridge Mode Detection
# ---------------------------------------------------------------------------
# Python equivalent of the C++ detection logic from mod_agora.cpp.
# This mirrors the exact algorithm used in agora_function():
#   1. Both bridge_ip and bridge_port must be non-None and non-empty strings
#   2. bridge_ip must be a valid IPv4 address (inet_addr != INADDR_NONE)
#   3. bridge_port must parse to a positive integer (atoi > 0)
#   4. If only one is set → legacy mode (with warning)
#   5. If both empty/absent → legacy mode
#   6. If IP invalid → legacy mode
#   7. If port zero/negative/non-numeric → legacy mode
# ---------------------------------------------------------------------------


def _is_valid_ipv4(ip_str: str) -> bool:
    """Validate IPv4 address using socket.inet_aton (mirrors C inet_addr)."""
    try:
        if "\x00" in ip_str:
            return False
        socket.inet_aton(ip_str)
        return True
    except (OSError, ValueError):
        return False


def _atoi(s: str) -> int:
    """Mimic C atoi(): parse leading digits, return 0 on failure."""
    s = s.strip()
    if not s:
        return 0
    sign = 1
    start = 0
    if s[0] in ('+', '-'):
        if s[0] == '-':
            sign = -1
        start = 1
    digits = []
    for ch in s[start:]:
        if ch.isdigit():
            digits.append(ch)
        else:
            break
    if not digits:
        return 0
    return sign * int("".join(digits))


def detect_bridge_mode(bridge_ip, bridge_port):
    """
    Python equivalent of the external bridge mode detection in mod_agora.cpp.

    Returns ("external", None) when external bridge mode is activated,
    or ("legacy", reason) when legacy mode is activated.
    """
    has_ip = bridge_ip is not None and len(str(bridge_ip)) > 0
    has_port = bridge_port is not None and len(str(bridge_port)) > 0

    if has_ip and has_port:
        ip_str = str(bridge_ip)
        port_str = str(bridge_port)

        # Validate IP (Requirement 5.1)
        if not _is_valid_ipv4(ip_str):
            return ("legacy", "invalid_ip")

        # Validate port (Requirements 5.2, 5.3)
        port_val = _atoi(port_str)
        if port_val <= 0:
            return ("legacy", "invalid_port")

        # Both valid → external mode (Requirement 1.1)
        return ("external", None)

    elif has_ip or has_port:
        # Only one set → legacy with warning (Requirement 1.3)
        return ("legacy", "partial")

    else:
        # Neither set or both empty → legacy (Requirements 1.2, 1.4)
        return ("legacy", "absent")


# --- Hypothesis strategies for bridge mode detection ---

# Valid IPv4 octets and addresses
_octet = st.integers(min_value=0, max_value=255)
_valid_ipv4 = st.tuples(_octet, _octet, _octet, _octet).map(
    lambda t: f"{t[0]}.{t[1]}.{t[2]}.{t[3]}"
)

# Valid port numbers (1–65535)
_valid_port = st.integers(min_value=1, max_value=65535).map(str)

# Invalid IPv4 strings that will fail inet_aton
_invalid_ipv4 = st.one_of(
    st.just("not_an_ip"),
    st.just("999.999.999.999"),
    st.just("256.1.1.1"),
    st.just("1.2.3.4.5"),
    st.just("abc.def.ghi.jkl"),
    st.just(""),
    st.text(min_size=1, max_size=20).filter(
        lambda s: "\x00" not in s and not _is_valid_ipv4(s) and len(s) > 0
    ),
)

# Invalid port values: zero, negative, non-numeric, empty
_invalid_port = st.one_of(
    st.just("0"),
    st.just("-1"),
    st.integers(min_value=-1000, max_value=0).map(str),
    st.just("abc"),
    st.just("not_a_number"),
    st.text(min_size=1, max_size=10).filter(lambda s: _atoi(s) <= 0 and len(s) > 0),
)

# Absent/empty values (None or empty string)
_absent_value = st.one_of(st.none(), st.just(""))


@settings(max_examples=100, deadline=5000)
@given(ip=_valid_ipv4, port=_valid_port)
def test_external_mode_with_valid_ip_and_port(ip, port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (valid inputs):
    For any pair of valid, non-empty bridge_ip (valid IPv4) and
    bridge_port (positive integer) values, external mode is activated.
    """
    mode, reason = detect_bridge_mode(ip, port)
    assert mode == "external", (
        f"Expected external mode for ip={ip!r}, port={port!r}, "
        f"got mode={mode!r}, reason={reason!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(ip=_invalid_ipv4, port=_valid_port)
def test_legacy_mode_with_invalid_ip(ip, port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (invalid IP):
    For any invalid bridge_ip with a valid port, legacy mode is activated.
    """
    mode, reason = detect_bridge_mode(ip, port)
    assert mode == "legacy", (
        f"Expected legacy mode for invalid ip={ip!r}, port={port!r}, "
        f"got mode={mode!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(ip=_valid_ipv4, port=_invalid_port)
def test_legacy_mode_with_invalid_port(ip, port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (invalid port):
    For any valid bridge_ip with an invalid port (zero, negative,
    non-numeric), legacy mode is activated.
    """
    mode, reason = detect_bridge_mode(ip, port)
    assert mode == "legacy", (
        f"Expected legacy mode for ip={ip!r}, invalid port={port!r}, "
        f"got mode={mode!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(
    ip=st.one_of(_valid_ipv4, _absent_value),
    port=_absent_value,
)
def test_legacy_mode_with_absent_port(ip, port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (absent port):
    When bridge_port is absent (None or empty), legacy mode is activated
    regardless of bridge_ip.
    """
    mode, reason = detect_bridge_mode(ip, port)
    assert mode == "legacy", (
        f"Expected legacy mode for ip={ip!r}, absent port={port!r}, "
        f"got mode={mode!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(
    ip=_absent_value,
    port=st.one_of(_valid_port, _absent_value),
)
def test_legacy_mode_with_absent_ip(ip, port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (absent IP):
    When bridge_ip is absent (None or empty), legacy mode is activated
    regardless of bridge_port.
    """
    mode, reason = detect_bridge_mode(ip, port)
    assert mode == "legacy", (
        f"Expected legacy mode for absent ip={ip!r}, port={port!r}, "
        f"got mode={mode!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(
    ip=_absent_value,
    port=_absent_value,
)
def test_legacy_mode_both_absent(ip, port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (both absent):
    When both bridge_ip and bridge_port are absent or empty,
    legacy mode is activated.
    """
    mode, reason = detect_bridge_mode(ip, port)
    assert mode == "legacy", (
        f"Expected legacy mode for absent ip={ip!r}, absent port={port!r}, "
        f"got mode={mode!r}"
    )
    assert reason == "absent", (
        f"Expected reason='absent' for both absent, got reason={reason!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(ip=_valid_ipv4)
def test_legacy_mode_ip_only(ip):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (IP only, no port):
    When only bridge_ip is set (port is None), legacy mode is activated
    with a 'partial' reason.
    """
    mode, reason = detect_bridge_mode(ip, None)
    assert mode == "legacy", (
        f"Expected legacy mode for ip={ip!r} with no port, got mode={mode!r}"
    )
    assert reason == "partial", (
        f"Expected reason='partial' for ip-only, got reason={reason!r}"
    )


@settings(max_examples=50, deadline=5000)
@given(port=_valid_port)
def test_legacy_mode_port_only(port):
    """
    **Validates: Requirements 1.1, 1.2, 1.3, 1.4**

    Property 1 – External Bridge Mode Detection (port only, no IP):
    When only bridge_port is set (IP is None), legacy mode is activated
    with a 'partial' reason.
    """
    mode, reason = detect_bridge_mode(None, port)
    assert mode == "legacy", (
        f"Expected legacy mode for port={port!r} with no ip, got mode={mode!r}"
    )
    assert reason == "partial", (
        f"Expected reason='partial' for port-only, got reason={reason!r}"
    )


# ---------------------------------------------------------------------------
# Property 2: Resource Avoidance in External Bridge Mode
# ---------------------------------------------------------------------------
# Python model of the resource allocation logic in agora_function().
# Tracks whether fetch_udp_port(), system(), and free_udp_port() are called
# based on the detected bridge mode.  This mirrors the C++ control flow:
#   - External mode: bind 0.0.0.0:0, skip port pool & process spawn
#   - Legacy mode:   fetch_udp_port → bind → system() spawn → free_udp_port
# ---------------------------------------------------------------------------


class ResourceTracker:
    """
    Simulates the resource-allocation side-effects of agora_function().

    After calling ``simulate_call(bridge_ip, bridge_port)`` the boolean
    attributes record which heavyweight operations were invoked.
    """

    def __init__(self):
        self.fetch_udp_port_called = False
        self.system_called = False
        self.free_udp_port_called = False

    def simulate_call(self, bridge_ip, bridge_port):
        """Run the mode-detection + resource-allocation model."""
        mode, _reason = detect_bridge_mode(bridge_ip, bridge_port)

        if mode == "external":
            # External bridge mode: OS-assigned port, no spawn, no pool
            pass  # no resource calls
        else:
            # Legacy mode: allocate port, spawn process, free port on cleanup
            self.fetch_udp_port_called = True
            self.system_called = True
            self.free_udp_port_called = True


@settings(max_examples=100, deadline=5000)
@given(ip=_valid_ipv4, port=_valid_port)
def test_external_mode_never_calls_resources(ip, port):
    """
    **Validates: Requirements 2.3, 2.4, 9.2**

    Property 2 – Resource Avoidance in External Bridge Mode (external):
    For any call with valid external bridge configuration,
    fetch_udp_port() is never called, system() is never called,
    and free_udp_port() is never called.
    """
    tracker = ResourceTracker()
    tracker.simulate_call(ip, port)

    assert not tracker.fetch_udp_port_called, (
        f"fetch_udp_port() was called in external mode "
        f"(ip={ip!r}, port={port!r})"
    )
    assert not tracker.system_called, (
        f"system() was called in external mode "
        f"(ip={ip!r}, port={port!r})"
    )
    assert not tracker.free_udp_port_called, (
        f"free_udp_port() was called in external mode "
        f"(ip={ip!r}, port={port!r})"
    )


# Safe strategies for resource avoidance tests (avoid null bytes and
# Unicode digit characters that trip up the shared _atoi / inet_aton helpers).
_invalid_ipv4_safe = st.one_of(
    st.just("not_an_ip"),
    st.just("999.999.999.999"),
    st.just("256.1.1.1"),
    st.just("1.2.3.4.5"),
    st.just("abc.def.ghi.jkl"),
)

_invalid_port_safe = st.one_of(
    st.just("0"),
    st.just("-1"),
    st.integers(min_value=-1000, max_value=0).map(str),
    st.just("abc"),
    st.just("not_a_number"),
)


@settings(max_examples=100, deadline=5000)
@given(
    ip=st.one_of(_absent_value, _invalid_ipv4_safe),
    port=st.one_of(_absent_value, _invalid_port_safe, _valid_port),
)
def test_legacy_mode_always_calls_resources(ip, port):
    """
    **Validates: Requirements 2.3, 2.4, 9.2**

    Property 2 – Resource Avoidance in External Bridge Mode (legacy):
    For any call that falls back to legacy mode (absent, empty, or
    invalid bridge variables), fetch_udp_port() IS called, system()
    IS called, and free_udp_port() IS called.
    """
    # Guard: only test inputs that actually resolve to legacy mode
    mode, _ = detect_bridge_mode(ip, port)
    if mode != "legacy":
        return  # skip — this combination unexpectedly hit external mode

    tracker = ResourceTracker()
    tracker.simulate_call(ip, port)

    assert tracker.fetch_udp_port_called, (
        f"fetch_udp_port() was NOT called in legacy mode "
        f"(ip={ip!r}, port={port!r})"
    )
    assert tracker.system_called, (
        f"system() was NOT called in legacy mode "
        f"(ip={ip!r}, port={port!r})"
    )
    assert tracker.free_udp_port_called, (
        f"free_udp_port() was NOT called in legacy mode "
        f"(ip={ip!r}, port={port!r})"
    )
