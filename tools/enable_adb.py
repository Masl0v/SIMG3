#!/usr/bin/env python3
"""Enable ADB (root shell) on a retail DJI Goggles 3 over USB, from macOS/Linux.

The DUML exchange (DJI Assistant's init handshake, then command set 0x07 /
cmd id 0x64 "engpc mode") is the method published by toolya
(https://toolya.dev, grom-labs/toolya). This file is an independent Python
implementation of that published wire protocol, written for SIMG3. Nothing is
written to flash; the adb session ends when the goggles are powered off.

  python3 enable_adb.py            handshake only, print what the goggles report
  python3 enable_adb.py --enable   send 07/64, wait for adb, print identity
  python3 enable_adb.py --enable --wait 60

Requires pyusb and libusb-package (pip install -r requirements.txt).
The goggles must have booted with this cable attached: a host-side
re-enumeration without a reboot can leave the DUML pipe silent.

Protocol attribution: toolya — https://toolya.dev.
SIMG3 is distributed under GNU AGPL v3.0; see LICENSE, NOTICE and
THIRD_PARTY_NOTICES.md.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import time

try:
    import usb.core
    import usb.util
except ImportError:
    sys.exit("pyusb is required: pip install -r requirements.txt")

# ---------------------------------------------------------------- constants

VID = 0x2CA3
PID = 0x0020
BULK_OUT = 0x04
BULK_IN = 0x85

HOST = 0x2A
NETWORK = 0x1B
CMDSET_ENABLE = 0x07
PRIMARY_ENABLE_CMD = 0x64
ENABLE_PAYLOAD = b"\x01"
ENABLE_ACK = 0x40
ENABLE_SEQ = 0x2711
HANDSHAKE_END = b"</dji>"

# Other cmd ids tried with --scan when 07/64 does not re-enumerate the gadget.
SCAN_CMD_IDS = (
    0x65, 0x66, 0x63, 0x67, 0x60, 0x61, 0x62,
    0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F,
)

INIT_BODIES = (
    bytes((0x2A, 0x1F, 0x10, 0x27, 0x40, 0x00, 0x01)),
    bytes((0x2A, 0x5C, 0x11, 0x27, 0x40, 0x00, 0x51, 0x04)),
    bytes((0x2A, 0x9C, 0x12, 0x27, 0x42, 0x00, 0x32, 0x00)),
    bytes((0x2A, 0x9C, 0x13, 0x27, 0x42, 0x00, 0x32, 0x31, 0x31, 0x00, 0x00, 0x00)),
)

# ---------------------------------------------------------------- DUML codec


def _crc8(data: bytes) -> int:
    value = 0x77
    for byte in data:
        value ^= byte
        for _ in range(8):
            value = ((value >> 1) ^ 0x8C) if (value & 1) else (value >> 1)
    return value & 0xFF


def _crc16(data: bytes) -> int:
    value = 0x3692
    for byte in data:
        value ^= byte
        for _ in range(8):
            value = ((value >> 1) ^ 0x8408) if (value & 1) else (value >> 1)
    return value & 0xFFFF


def _encode(body: bytes) -> bytes:
    """Wrap a body in a DUML frame: 0x55 | len | flags | crc8 | body | crc16."""
    total = len(body) + 6
    prefix = bytes((0x55, total & 0xFF, ((total >> 8) & 0x03) | 0x04))
    payload = prefix + bytes((_crc8(prefix),)) + body
    return payload + _crc16(payload).to_bytes(2, "little")


def _packet(dst: int, cmd_set: int, cmd_id: int, data: bytes, ack: int, seq: int) -> bytes:
    body = bytes((HOST, dst, seq & 0xFF, (seq >> 8) & 0xFF, ack, cmd_set, cmd_id)) + data
    return _encode(body)


def _make_handshake() -> tuple[bytes, ...]:
    bodies = list(INIT_BODIES)
    for index in range(24):
        bodies.append(bytes((
            0x2A, 0xBC, 0x14 + index, 0x27, 0x40, 0x00, 0x4F, 0x01,
            0x00, index, 0x00, 0x00, 0xE8, 0x03, 0x00, 0x00,
        )))
    return tuple(_encode(body) for body in bodies)


HANDSHAKE_PACKETS = _make_handshake()


def selftest() -> None:
    assert _packet(NETWORK, CMDSET_ENABLE, PRIMARY_ENABLE_CMD, ENABLE_PAYLOAD,
                   ENABLE_ACK, ENABLE_SEQ).hex() == "550e04662a1b112740076401349d"
    assert _packet(NETWORK, 0x00, 0x01, b"", 0x40, 0x2711).hex() == "550d04332a1b11274000012a51"
    assert HANDSHAKE_PACKETS[0].hex() == "550d04332a1f1027400001c24a"
    assert HANDSHAKE_PACKETS[4].hex() == "551604fc2abc142740004f0100000000e80300005a6f"


def _duml_text(blob: bytes) -> str:
    """Extract the printable text of all DUML payloads in a raw USB blob."""
    payloads = bytearray()
    pos = 0
    size = len(blob)
    while pos + 4 <= size:
        if blob[pos] != 0x55:
            pos += 1
            continue
        declared = blob[pos + 1] | ((blob[pos + 2] & 0x03) << 8)
        if declared < 6:
            pos += 1
            continue
        end = pos + declared
        if end > size:
            pos += 1
            continue
        payloads.extend(blob[pos + 4:end - 2])
        pos = end
    return "".join(chr(byte) if 0x20 <= byte < 0x7F else " " for byte in payloads)


def _attribute(text: str, name: str) -> str | None:
    match = re.search(re.escape(name) + r'"([^"]*)"', text)
    if match is None:
        return None
    value = match.group(1).strip()
    return value or None


# ---------------------------------------------------------------- USB helpers


def _backend():
    try:
        import libusb_package
        from usb.backend import libusb1
        return libusb1.get_backend(find_library=libusb_package.find_library)
    except Exception:
        from usb.backend import libusb1
        return libusb1.get_backend()


def _pipes(bus: int | None, address: int | None) -> list[tuple[object, int]]:
    """All goggles interfaces that expose the bulk pair 0x04 / 0x85."""
    devices = list(usb.core.find(find_all=True, idVendor=VID, idProduct=PID, backend=_backend()) or [])
    found = []
    for device in devices:
        if bus is not None and int(device.bus) != bus:
            continue
        if address is not None and int(device.address) != address:
            continue
        try:
            configuration = device.get_active_configuration()
        except Exception:
            continue
        for interface in configuration:
            endpoints = {entry.bEndpointAddress for entry in interface}
            if BULK_OUT in endpoints and BULK_IN in endpoints:
                found.append((device, interface.bInterfaceNumber))
                break
    return found


def _find_pipe(bus: int | None, address: int | None):
    found = _pipes(bus, address)
    if not found:
        return None
    if len(found) > 1:
        raise SystemExit("more than one pair of goggles on USB — pass --bus/--address")
    return found[0]


def _read(device, count: int, timeout_ms: int) -> bytes | None:
    """Bytes on data, b'' on timeout, None when the device has gone away."""
    try:
        return bytes(device.read(BULK_IN, count, timeout_ms))
    except usb.core.USBError as exc:
        if re.search(r"timeout|timed out", str(exc), re.I):
            return b""
        return None


def _claim(device, interface: int) -> None:
    try:
        if hasattr(usb.util, "detach_kernel_driver"):
            usb.util.detach_kernel_driver(device, interface)
    except Exception:
        pass
    try:
        usb.util.claim_interface(device, interface)
    except usb.core.USBError as exc:
        raise SystemExit(
            f"cannot claim interface {interface}: {exc} "
            "(DJI Assistant or another program holding it?)"
        )


def _drain(device) -> None:
    for _ in range(15):
        if not _read(device, 65536, 100):
            return


def _send_and_read(device, packet: bytes, pause: float, timeout_ms: int) -> bytes | None:
    try:
        device.write(BULK_OUT, packet, 2000)
    except usb.core.USBError as exc:
        print(f"  OUT failed ({exc}) — pipe gone")
        return None
    time.sleep(pause)
    return _read(device, 65536, timeout_ms)


def _handshake(device) -> bytes:
    received = bytearray()
    for index, packet in enumerate(HANDSHAKE_PACKETS):
        chunk = _send_and_read(device, packet, 0.05 if index < 4 else 0.06, 60)
        if chunk is None:
            break
        received.extend(chunk)
        if HANDSHAKE_END in received:
            break
    for _ in range(20):
        if HANDSHAKE_END in received:
            break
        chunk = _read(device, 65536, 50)
        if not chunk:
            break
        received.extend(chunk)
    return bytes(received)


def _disconnected(device, seconds: float) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if _read(device, 1024, 250) is None:
            return True
    return False


def _adb_names(adb_path: str) -> list[str]:
    if shutil.which(adb_path) is None:
        return []
    try:
        result = subprocess.run([adb_path, "devices"], capture_output=True, text=True, timeout=15)
    except Exception:
        return []
    names = []
    for row in result.stdout.splitlines()[1:]:
        columns = row.split()
        if len(columns) >= 2 and columns[1] == "device":
            names.append(columns[0])
    return names


def _wait_for_adb(adb_path: str, seconds: float = 25.0) -> str | None:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        names = _adb_names(adb_path)
        if names:
            return names[0]
        time.sleep(1)
    return None


def _print_root_identity(adb_path: str, serial: str) -> None:
    command = (
        "echo uid=$(id -u); for p in ro.product.device ro.dji.build.version "
        "ro.build.version.incremental ro.boot.slot_suffix sys.usb.config; do "
        "echo $p=$(getprop $p); done"
    )
    try:
        result = subprocess.run(
            [adb_path, "-s", serial, "shell", command],
            capture_output=True, text=True, timeout=40,
        )
    except Exception as exc:
        print(f"adb shell failed: {exc}")
        return
    lines = [row.strip() for row in (result.stdout or result.stderr).strip().splitlines() if row.strip()]
    if lines:
        print("root shell: " + " | ".join(lines))


def _print_handshake(blob: bytes) -> None:
    text = _duml_text(blob)
    status = "seen" if HANDSHAKE_END in blob else "MISSING"
    print(
        f"handshake: {len(blob)} bytes, </dji> {status}, "
        f"dev={_attribute(text, 'id=')!r} "
        f"formal={_attribute(text, 'formal=')!r} "
        f"version={_attribute(text, 'version=')!r}"
    )


# ---------------------------------------------------------------- command line


def _run() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="Protocol attribution: toolya — https://toolya.dev.\n"
               "SIMG3 is AGPL-3.0; see LICENSE and NOTICE.",
    )
    parser.add_argument("--enable", action="store_true", help="send 07/64 after the handshake")
    parser.add_argument("--scan", action="store_true", help="with --enable: try 0x60..0x6F if 0x64 fails")
    parser.add_argument("--wait", type=float, default=0.0, help="poll for the goggles up to N seconds")
    parser.add_argument("--bus", type=int)
    parser.add_argument("--address", type=int)
    parser.add_argument("--adb", help="path to adb (default: $ADB or PATH)")
    parser.add_argument("--version", action="version",
                        version="SIMG3 enable_adb — AGPL-3.0 — toolya — https://toolya.dev")
    args = parser.parse_args()
    if args.scan and not args.enable:
        parser.error("--scan requires --enable")

    adb_path = args.adb or os.environ.get("ADB") or shutil.which("adb") or "adb"
    selftest()

    pair = None
    deadline = time.monotonic() + args.wait
    while True:
        try:
            pair = _find_pipe(args.bus, args.address)
        except SystemExit as exc:
            print(exc, file=sys.stderr)
            return 2
        if pair is not None or time.monotonic() >= deadline:
            break
        time.sleep(2)
    if pair is None:
        print(
            "goggles not found on USB (VID 2CA3:0020, interface 4): "
            "power them on with this cable attached",
            file=sys.stderr,
        )
        return 2

    device, interface = pair
    _claim(device, interface)
    _drain(device)

    blob = _handshake(device)
    _print_handshake(blob)
    if HANDSHAKE_END not in blob:
        print(
            "no </dji> — the DUML pipe did not answer. Power-cycle the goggles "
            "with the cable still attached and run this again.",
            file=sys.stderr,
        )
        return 2
    if not args.enable:
        return 0

    time.sleep(0.2)
    _drain(device)

    candidates = [PRIMARY_ENABLE_CMD]
    if args.scan:
        candidates.extend(cid for cid in SCAN_CMD_IDS if cid != PRIMARY_ENABLE_CMD)

    winner = None
    for offset, cmd_id in enumerate(candidates):
        packet = _packet(NETWORK, CMDSET_ENABLE, cmd_id, ENABLE_PAYLOAD,
                         ENABLE_ACK, ENABLE_SEQ + offset)
        print(f"-> 07/{cmd_id:02x} [01]  {packet.hex()}")
        if shutil.which(adb_path) is None and not os.path.exists(adb_path):
            print("note: adb not found in PATH (USB side still works)")
        try:
            device.write(BULK_OUT, packet, 2000)
        except usb.core.USBError:
            winner = cmd_id
            break
        sent_at = time.monotonic()
        ack = _read(device, 1024, 300)
        if ack:
            print(f"<- ack in {time.monotonic() - sent_at:.2f}s  {ack.hex()}")
        gone = _disconnected(device, 5.0)
        print("   USB torn down" if gone else "   still enumerated after 5s")
        if gone:
            winner = cmd_id
            break
        time.sleep(0.2)

    if winner is None:
        print("FAILED: no command re-enumerated the gadget (try --enable --scan)", file=sys.stderr)
        return 3
    print(f"ADB enabled by 07/{winner:02x}; waiting for adb...")
    serial = _wait_for_adb(adb_path)
    if serial is None:
        print("gadget switched, but adb did not come up within 25 s", file=sys.stderr)
        return 4
    print(f"adb: {serial} device")
    _print_root_identity(adb_path, serial)
    return 0


if __name__ == "__main__":
    sys.exit(_run())
