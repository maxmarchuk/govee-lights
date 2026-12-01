"""Govee lights that only have Bluetooth (like the H617A strip), from a Mac.

Python can't reach Bluetooth with the standard library, so the bytes travel through a small Mac app,
mac/Govee Bluetooth.app (built by mac/build.sh). This module builds Govee's 20-byte packets and reads the replies:

    33 01 <0|1>                            power
    33 04 <0-100>                          brightness
    33 05 15 01 <r g b> 00*5 ff 7f         color, on every segment (RGBIC strips)
    aa 01 / aa 04                          ask for power / brightness; the light answers aa 01 <0|1>, aa 04 <n>

Each packet is padded to 19 bytes and ends with the XOR of those bytes. Scenes use the same a3 / 33 05 04 packets
that Govee's LAN "ptReal" command carries (see govee_scenes.lan_packets). Tested on an H617A, 2026-11-09, and an
H6076, 2026-12-01. Lights that want encryption (the H6076) get these packets encrypted by the Bluetooth app.

Bluetooth reaches only lights in range of this Mac, and a light takes one connection at a time: while the Govee app
on a phone is connected to it, commands from here can't get in.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.environ.get("GOVEE_BLUETOOTH_APP") or os.path.join(HERE, "..", "mac", "Govee Bluetooth.app")
NAME = re.compile(r"^(?:Govee|ihoment|Minger)_(H[0-9A-Z]{4,6})_([0-9A-F]{4})$|^GV(H[0-9A-Z]{4})([0-9A-F]{4})$",
                  re.IGNORECASE)
LOG = os.path.expanduser("~/Library/Logs/govee-lights-bluetooth.log")  # the staying-connected app's messages
STATE_TTL = 120  # seconds a read state stands in for a fresh one, so a refresh doesn't connect every time
_states: dict[str, tuple[float, dict]] = {}


class BluetoothError(Exception):
    """A Bluetooth problem worth telling the person about, in plain words."""


def available() -> bool:
    return sys.platform == "darwin" and os.path.isdir(APP)


def packet(*body: int) -> bytes:
    """Pad to 19 bytes and add the XOR checksum: one 20-byte Govee packet."""
    data = list(body) + [0] * (19 - len(body))
    check = 0
    for b in data:
        check ^= b
    return bytes(data + [check])


def parse_name(name: str):
    """(model, last four hex digits of its Bluetooth address) from an advertised name like Govee_H617A_0A45 or
    GVH6008EA45, or None for anything else."""
    match = NAME.match(str(name or "").strip())
    if not match:
        return None
    sku, suffix = (match.group(1), match.group(2)) if match.group(1) else (match.group(3), match.group(4))
    return sku.upper(), suffix.upper()


def kelvin_rgb(kelvin: int) -> tuple:
    """An RGB stand-in for white light at this temperature, for strips without a white channel command."""
    warm, cool = (255, 147, 41), (201, 226, 255)  # about 2000K and about 9000K
    t = max(0.0, min(1.0, (kelvin - 2000) / 7000))
    return tuple(round(a + (b - a) * t) for a, b in zip(warm, cool))


# Models with white LEDs, and their white range in kelvin. Their whites go to those LEDs, not to an RGB mix.
WHITE_LEDS = {"H6076": (2700, 6500)}
# The white packet also carries Govee's preview color for the kelvin: 1000 K up, in 100 K steps.
KELVIN_PREVIEW = (
    "ff3300 ff4500 ff5200 ff5d00 ff6600 ff6f00 ff7600 ff7c00 ff8200 ff8700 ff8d0b ff921d ff9829 ff9d33 ffa23c "
    "ffa645 ffaa4d ffae54 ffb25b ffb662 ffb969 ffbd6f ffc076 ffc37c ffc682 ffc987 ffcb8d ffce92 ffd097 ffd39c "
    "ffd5a1 ffd7a6 ffd9ab ffdbaf ffddb4 ffdfb8 ffe1bc ffe2c0 ffe4c4 ffe5c8 ffe7cc ffe8d0 ffead3 ffebd7 ffedda "
    "ffeede ffefe1 fff0e4 fff1e7 fff3ea fff4ed fff5f0 fff6f3 fff7f7 fff8f8 fff9fb fff9fd fefaff fcf8ff faf7ff "
    "f7f5ff f5f4ff f3f3ff f1f1ff eff0ff eeefff eceeff eaedff e9ecff e7eaff e5e9ff e4e9ff e3e8ff e1e7ff e0e6ff "
    "dfe5ff dde4ff dce3ff dbe2ff dae2ff d9e1ff d8e0ff d7dfff d6dfff d5deff d4ddff d3ddff d2dcff d1dcff d0dbff "
    "cfdaff").split()


def white_packet(sku: str, kelvin: int) -> bytes:
    """White from the light's white LEDs (a model in WHITE_LEDS), at the nearest 100 K in its range."""
    low, high = WHITE_LEDS[sku]
    kelvin = max(low, min(high, round(kelvin / 100) * 100))
    r, g, b = bytes.fromhex(KELVIN_PREVIEW[(kelvin - 1000) // 100])
    return packet(0x33, 0x05, 0x15, 0x01, 0xFF, 0xFF, 0xFF, kelvin >> 8, kelvin & 0xFF, r, g, b, 0xFF, 0x7F)


def packets(change: dict, sku: str = "") -> list[bytes]:
    """The packets for a change ({"power", "brightness", "rgb", "kelvin"}, as govee_lan.parse_change makes) to a
    light of this model."""
    if change.get("power") is False:
        return [packet(0x33, 0x01, 0x00)]
    out = [packet(0x33, 0x01, 0x01)]
    if change.get("kelvin") and sku in WHITE_LEDS:
        out.append(white_packet(sku, change["kelvin"]))
    elif change.get("rgb") or change.get("kelvin"):
        r, g, b = change.get("rgb") or kelvin_rgb(change["kelvin"])
        out.append(packet(0x33, 0x05, 0x15, 0x01, r, g, b, 0, 0, 0, 0, 0, 0xFF, 0x7F))
    if change.get("brightness"):
        out.append(packet(0x33, 0x04, max(1, min(100, int(change["brightness"])))))
    return out


def segment_packets(colors: list) -> list[bytes]:
    """One color per segment (section of a strip, head of a lamp), as few packets as possible: segments that share
    a color go in one packet, picked out by a bit mask (bit 0 = the first segment, 15 bits)."""
    masks: dict[tuple, int] = {}
    for index, color in enumerate(colors[:15]):
        masks[tuple(color)] = masks.get(tuple(color), 0) | (1 << index)
    return [packet(0x33, 0x05, 0x15, 0x01, r, g, b, 0, 0, 0, 0, 0, mask & 0xFF, mask >> 8)
            for (r, g, b), mask in masks.items()]


ASK = [packet(0xAA, 0x01), packet(0xAA, 0x04)]
SEGMENT_PAGES = [packet(0xAA, 0xA5, 1), packet(0xAA, 0xA5, 2)]  # four <brightness r g b> records each

# Lamps whose segments each take a brightness, and how many segments (bit 0 = the bottom one). Segment brightness
# works in RGB only: native white ignores it, so the power-up and power-down run in RISE_COLOR at RISE_LEVEL, which
# looks like native 2700 K at 10%. "Down" is FLOOR segment brightness, not off: any packet wakes an off lamp, so an
# off lamp can't be given its settings back.
SEGMENT_BRIGHTNESS = {"H6076": 7}
RISE_COLOR, RISE_LEVEL, FLOOR = (0xFF, 0xBE, 0x3C), 50, 10


def segment_brightness(percent: int, mask: int) -> bytes:
    return packet(0x33, 0x05, 0x15, 0x02, percent, mask & 0xFF, mask >> 8)


def segment_color(rgb, mask: int) -> bytes:
    r, g, b = rgb
    return packet(0x33, 0x05, 0x15, 0x01, r, g, b, 0, 0, 0, 0, 0, mask & 0xFF, mask >> 8)


def _wave(levels: tuple, segments: list[int]) -> list[bytes]:
    """Each segment through the levels, each one packet behind the one before: a soft edge that travels."""
    return [segment_brightness(levels[t - i], 1 << s) for t in range(len(segments) + len(levels))
            for i, s in enumerate(segments) if 0 <= t - i < len(levels)]


def power_up_packets(sku: str, at_floor: bool, kelvin: int, brightness: int) -> list[bytes]:
    """Bottom to top, then native white at this kelvin and brightness. From anything but the floor the lamp goes
    dark first, and powers on only then, so an off lamp shows no old look as it wakes."""
    count = SEGMENT_BRIGHTNESS[sku]
    whole = (1 << count) - 1
    prep = [packet(0x33, 0x04, RISE_LEVEL)] if at_floor else [
        segment_color((0, 0, 0), whole), segment_brightness(0, whole), segment_color(RISE_COLOR, whole),
        packet(0x33, 0x04, RISE_LEVEL), packet(0x33, 0x01, 0x01)]
    return prep + _wave((30, 65, 100), list(range(count))) + [packet(0x33, 0x04, brightness),
                                                               white_packet(sku, kelvin)]


def power_down_packets(sku: str) -> list[bytes]:
    """Top to bottom, down to the floor. Color goes before brightness: the other order shows native white at
    RISE_LEVEL for a moment."""
    count = SEGMENT_BRIGHTNESS[sku]
    whole = (1 << count) - 1
    return ([segment_color(RISE_COLOR, whole), segment_brightness(100, whole), packet(0x33, 0x04, RISE_LEVEL)]
            + _wave((60, 25, FLOOR), list(range(count - 1, -1, -1))))


def fade_packets(start: int, end: int, steps: int = 5) -> list[bytes]:
    """Brightness from start to end in steps of equal ratio, which look even to the eye; the last is end."""
    if start < 1 or end < 1:
        return [packet(0x33, 0x04, max(end, 0))]
    levels = (max(1, round(start * (end / start) ** (i / steps))) for i in range(1, steps + 1))
    return [packet(0x33, 0x04, level) for level in dict.fromkeys(levels) if level != start]


def parse_state(lines: list[str]) -> dict:
    """{"onOff", "brightness"} from the light's replies, as far as they go. Color can't be read back."""
    state: dict = {}
    for line in lines:
        try:
            data = bytes.fromhex(line)
        except ValueError:
            continue
        if len(data) >= 3 and data[0] == 0xAA and data[1] == 0x01:
            state["onOff"] = 1 if data[2] else 0
        elif len(data) >= 3 and data[0] == 0xAA and data[1] == 0x04:
            state["brightness"] = data[2]
    return state


def parse_segments(lines: list[str]) -> list[tuple[int, tuple]]:
    """(brightness, (r, g, b)) of each segment, from the replies to SEGMENT_PAGES, in segment order."""
    pages = {}
    for line in lines:
        try:
            data = bytes.fromhex(line)
        except ValueError:
            continue
        if len(data) >= 19 and data[0] == 0xAA and data[1] == 0xA5:
            pages[data[2]] = [(data[i], tuple(data[i + 1:i + 4])) for i in range(3, 19, 4)]
    return [record for page in sorted(pages) for record in pages[page]]


def _socket_path() -> str:
    """Where the Bluetooth app listens while it stays running (Unix socket paths must be short)."""
    import govee_lan  # here, not at the top: govee_lan imports this module
    path = os.path.join(govee_lan.DATA_DIR, "bluetooth.sock")
    return path if len(path) < 100 else os.path.join(tempfile.gettempdir(), f"govee-lights-{os.getuid()}.sock")


def _ask_server(args: list[str], timeout: float) -> list[str] | None:
    """Send a command to the running Bluetooth app; None if it isn't running."""
    import json
    import socket
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(timeout)
            s.connect(_socket_path())
            s.sendall(json.dumps({"args": args}).encode() + b"\n")
            data = b""
            while not data.endswith(b"\n"):
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
        return [str(line) for line in json.loads(data).get("lines", [])]
    except (OSError, ValueError):
        return None


def _server_lines(args: list[str], timeout: float) -> list[str] | None:
    """The command's output from the staying-connected Bluetooth app, starting it if it isn't running."""
    lines = _ask_server(args, timeout)
    if lines is not None:
        return lines
    subprocess.run(["open", "-g", "-n", "--stderr", LOG, APP, "--args", "serve", _socket_path()], capture_output=True,
                   check=False, timeout=10)
    for _ in range(30):  # it takes a moment to start listening
        time.sleep(0.1)
        if os.path.exists(_socket_path()):
            lines = _ask_server(args, timeout)
            if lines is not None:
                return lines
    return None


def _run(args: list[str], timeout: float = 25) -> list[str]:
    """Run a Bluetooth app command and return its output lines. Through the app staying connected when possible
    (a fraction of a second); otherwise as a one-shot run, whose output comes back in a file because `open` can't
    pass output or an exit code back."""
    if not available():
        raise BluetoothError("Bluetooth lights need the Govee Bluetooth app: run mac/build.sh")
    lines = _server_lines(args, timeout)
    if lines is None:
        lines = _one_shot(args, timeout)
    code = next((line.split(" ", 1)[1] for line in reversed(lines) if line.startswith("exit ")), "?")
    if code != "0":
        problem = next((line[6:] for line in lines if line.startswith("error ")), f"it stopped with code {code}")
        raise BluetoothError(problem)
    return [line for line in lines if not line.startswith(("exit ", "error "))]


def _one_shot(args: list[str], timeout: float) -> list[str]:
    with tempfile.TemporaryDirectory() as folder:
        out = os.path.join(folder, "out.txt")
        try:
            subprocess.run(["open", "-W", "-n", APP, "--args", "--out", out, *args], timeout=timeout,
                           capture_output=True, check=False)
        except subprocess.TimeoutExpired:
            raise BluetoothError("the Bluetooth light took too long to answer") from None
        try:
            with open(out) as f:
                lines = [line.strip() for line in f if line.strip()]
        except OSError:
            raise BluetoothError("the Govee Bluetooth app didn't start") from None
    return lines


def scan(seconds: float = 3) -> list[dict]:
    """The Govee lights heard over Bluetooth: [{"id", "name", "sku", "suffix", "rssi"}]. Every Govee light
    advertises, Wi-Fi ones too, so the caller drops the ones it already reaches over the network."""
    import json
    found = []
    for line in _run(["scan", str(seconds)], timeout=seconds + 20):
        try:
            item = json.loads(line)
        except ValueError:
            continue
        parsed = parse_name(item.get("name", ""))
        if parsed and item.get("id"):
            found.append({**item, "sku": parsed[0], "suffix": parsed[1]})
    return found


def send(device: str, data: list[bytes], read: bool = False) -> dict:
    """Write packets to one light. With read, also ask for its power and brightness and return them."""
    lines = _run(["send", device] + [p.hex() for p in data + (ASK if read else [])] + (["--read"] if read else []))
    state = parse_state(lines) if read else {}
    if state:
        _states[device] = (time.monotonic(), state)
    return state


def apply(device: str, change: dict, sku: str = "") -> dict:
    """Send a change and read back what the light reports (power and brightness)."""
    return send(device, packets(change, sku), read=True)


def state_and_floor(device: str, sku: str) -> tuple[dict, bool]:
    """The lamp's power and brightness, and whether it rests at the power-down floor (on, every segment at FLOOR
    in RISE_COLOR), from one round trip."""
    count = SEGMENT_BRIGHTNESS[sku]
    lines = _run(["send", device] + [p.hex() for p in ASK + SEGMENT_PAGES] + ["--read"])
    state = parse_state(lines)
    return state, state.get("onOff") == 1 and parse_segments(lines)[:count] == [(FLOOR, RISE_COLOR)] * count


def power_up(device: str, sku: str, kelvin: int, brightness: int) -> dict:
    """The bottom-to-top power-up (a SEGMENT_BRIGHTNESS lamp); returns the power and brightness it reports after."""
    _state, floor = state_and_floor(device, sku)
    return send(device, power_up_packets(sku, floor, kelvin, brightness), read=True)


def power_down(device: str, sku: str, low: int = 0) -> dict:
    """The top-to-bottom power-down to the floor. A lamp that is off stays off, and one at the floor or at low
    brightness or less stays as it is: the power-down would first make it brighter."""
    state, floor = state_and_floor(device, sku)
    if state.get("onOff") != 1 or floor or state.get("brightness", 100) <= low:
        return state
    return send(device, power_down_packets(sku), read=True)


def last_state(device: str) -> dict:
    """The last power and brightness read from the light, however old, without connecting; {} if none."""
    seen = _states.get(device)
    return dict(seen[1]) if seen else {}


def state(device: str) -> dict:
    """The light's power and brightness: a recent reading if there is one, else a fresh one; {} if it can't be
    reached."""
    seen = _states.get(device)
    if seen and time.monotonic() - seen[0] < STATE_TTL:
        return dict(seen[1])
    try:
        return send(device, [], read=True)
    except BluetoothError:
        return {}

