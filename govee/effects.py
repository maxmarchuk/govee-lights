"""Animated looks for the lamps whose segments each take a brightness (govee_ble.SEGMENT_BRIGHTNESS), sent over
Bluetooth while the hub runs. A lamp takes about 8 updates a second, so the looks move slowly on purpose."""

from __future__ import annotations

import random
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import govee_ble

TICK = 0.09  # shortest time between frames; a send of n packets takes about 0.05 * n + 0.05 s on its own


def _mix(one: tuple, two: tuple, t: float) -> tuple:
    return tuple(round(x + (y - x) * t) for x, y in zip(one, two))


def _bits(segments) -> int:
    return sum(1 << s for s in segments)


POWER_ON = govee_ble.packet(0x33, 0x01, 0x01)


class Snow:
    """White flakes fall from the top segment to the bottom through a warm base, each with a fading trail."""

    def __init__(self, count: int, rng: random.Random, base=(255, 170, 64), flake=(255, 255, 255), rate=0.6,
                 fall=0.3, brightness=30):
        self.count, self.rng, self.base, self.rate = count, rng, base, rate
        self.fall, self.brightness = fall, brightness
        self.trail = [flake, _mix(flake, base, 0.55), _mix(flake, base, 0.85)]  # the flake, then fading above it
        self.flakes: list[int] = []  # each flake's segment; count - 1 is the top
        self.shown = [base] * count
        self.next_start = time.monotonic() + rng.uniform(0, 1.5)  # two lamps start out of step

    def setup(self) -> list[bytes]:
        whole = _bits(range(self.count))
        return [POWER_ON, govee_ble.segment_color(self.base, whole), govee_ble.segment_brightness(100, whole),
                govee_ble.packet(0x33, 0x04, self.brightness)]

    def frame(self, now: float) -> tuple[list[bytes], float]:
        """This frame's packets, and the seconds until the next frame."""
        if now >= self.next_start and (not self.flakes or self.flakes[-1] <= self.count - 1 - len(self.trail)):
            self.flakes.append(self.count - 1)  # only once the last one has moved clear, so they don't blur
            self.next_start = now + self.rng.expovariate(self.rate)
        want = [self.base] * self.count
        for k, color in enumerate(self.trail):  # flakes before trails, so a trail never covers a flake
            for head in self.flakes:
                if 0 <= head + k < self.count and want[head + k] == self.base:
                    want[head + k] = color
        changed: dict[tuple, int] = {}
        for segment, color in enumerate(want):
            if color != self.shown[segment]:
                changed[color] = changed.get(color, 0) | 1 << segment
        self.shown = want
        self.flakes = [head - 1 for head in self.flakes if head - 1 + len(self.trail) > 0]
        return [govee_ble.segment_color(color, bits) for color, bits in changed.items()], self.fall

    def finish(self) -> list[bytes]:
        return [govee_ble.segment_color(self.base, _bits(range(self.count)))]


class Twinkle:
    """Bands of color, bottom to top, whose segments dip in brightness at random, several at once."""

    SHAPE = (0.45, 0.85, 1.0, 0.75, 0.4, 0.0)  # how far down, through one twinkle

    def __init__(self, count: int, rng: random.Random, layout="GGGRRWW", colors=None, rate=2.0, depth=35,
                 brightness=30):
        colors = colors or {"G": (30, 140, 0), "R": (230, 8, 0), "W": (255, 215, 170)}
        self.count, self.rng, self.rate, self.brightness = count, rng, rate, brightness
        self.colors = [colors[layout[i * len(layout) // count]] for i in range(count)]
        self.levels = [round(100 - (100 - depth) * f) for f in self.SHAPE]
        self.active: dict[int, int] = {}  # segment: its next step in levels
        self.next_start = time.monotonic() + rng.uniform(0, 0.5)

    def setup(self) -> list[bytes]:
        packets = [POWER_ON]
        for color in dict.fromkeys(self.colors):  # one packet per color, its segments in the mask
            packets.append(govee_ble.segment_color(color, _bits(i for i, c in enumerate(self.colors) if c == color)))
        return packets + [govee_ble.segment_brightness(100, _bits(range(self.count))),
                          govee_ble.packet(0x33, 0x04, self.brightness)]

    def frame(self, now: float) -> tuple[list[bytes], float]:
        free = [s for s in range(self.count) if s not in self.active]
        if free and now >= self.next_start:
            self.active[self.rng.choice(free)] = 0
            self.next_start = now + self.rng.expovariate(self.rate)
        if not self.active:
            return [], min(0.5, max(0.0, self.next_start - now))
        levels: dict[int, int] = {}
        for segment in list(self.active):
            level = self.levels[self.active[segment]]
            levels[level] = levels.get(level, 0) | 1 << segment
            self.active[segment] += 1
            if self.active[segment] == len(self.levels):
                del self.active[segment]
        return [govee_ble.segment_brightness(level, bits) for level, bits in levels.items()], TICK

    def finish(self) -> list[bytes]:
        return [govee_ble.segment_brightness(100, _bits(range(self.count)))]


EFFECTS = {"snowfall": ("Snowfall", Snow), "christmas-twinkle": ("Christmas Twinkle", Twinkle)}


class Runner:
    """Runs one effect at a time, a loop per lamp, until stopped."""

    def __init__(self, send=None):
        self.send_with = send  # for tests; else govee_ble.send, looked up at each call
        self.running: str | None = None
        self._stop = threading.Event()
        self._threads: list[threading.Thread] = []
        self._lock = threading.Lock()

    def send(self, device: str, packets: list[bytes], read: bool = False) -> dict:
        return (self.send_with or govee_ble.send)(device, packets, read=read)

    def list(self) -> list[dict]:
        return [{"id": key, "name": name} for key, (name, _kind) in EFFECTS.items()]

    def start(self, key: str, lights: list) -> dict:
        """Set up the effect on each lamp in lights that can show it, then animate them: {"text", "failed"}."""
        name, kind = EFFECTS[key]
        lamps = [light for light in lights if light.bluetooth and light.sku in govee_ble.SEGMENT_BRIGHTNESS]
        if not lamps:
            return {"text": f"None of these lights can show {name}: it needs a lamp like the H6076.", "failed": []}
        self.stop()
        animations = {light.device: kind(govee_ble.SEGMENT_BRIGHTNESS[light.sku], random.Random()) for light in lamps}

        def setup(light) -> str:
            """Empty if it took, else why not."""
            try:
                state = self.send(light.device, animations[light.device].setup(), read=True)
            except govee_ble.BluetoothError as e:
                return str(e)
            return "" if state.get("onOff") == 1 else "didn't answer"

        with ThreadPoolExecutor(max_workers=len(lamps)) as pool:  # every lamp at the same moment
            problems = dict(zip([light.label for light in lamps], pool.map(setup, lamps)))
        started = [light for light in lamps if not problems[light.label]]
        with self._lock:
            self._stop = threading.Event()
            self._threads = [threading.Thread(target=self._loop, args=(light.device, animations[light.device],
                                                                         self._stop), daemon=True) for light in started]
            for thread in self._threads:
                thread.start()
            self.running = key if started else None
        count = f"{len(started)} lamp" + ("" if len(started) == 1 else "s")
        text = f"{name} on {count}."
        failed = [label for label, problem in problems.items() if problem]
        if failed:
            text += " Not confirmed: " + "; ".join(f"{label} ({problems[label]})" for label in failed) + "."
        return {"text": text, "failed": failed}

    def stop(self) -> bool:
        """Stop the running effect, leaving each lamp in its base look. True if one was running."""
        with self._lock:
            threads, self._threads = self._threads, []
            self._stop.set()
            was = self.running
            self.running = None
        for thread in threads:
            thread.join(timeout=3)
        return was is not None

    def _loop(self, device: str, animation, stop: threading.Event) -> None:
        while not stop.is_set():
            began = time.monotonic()
            packets, wait = animation.frame(began)
            if packets:
                try:
                    self.send(device, packets)
                except govee_ble.BluetoothError:
                    stop.wait(1)  # a dropped link or Bluetooth waking: the app reconnects, so keep going
            stop.wait(max(0.0, wait - (time.monotonic() - began)))
        try:
            self.send(device, animation.finish())
        except govee_ble.BluetoothError:
            pass
