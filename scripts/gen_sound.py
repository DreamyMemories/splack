#!/usr/bin/env python3
"""Make Blood Drop, Splack's original notification effect, with no samples."""

import math
import struct
import wave
from pathlib import Path

RATE = 48_000
LENGTH = 0.54


def bubble(t, start, end, sweep, decay):
    """A shrinking air bubble rings higher as it collapses."""
    if t < 0:
        return 0
    phase = end * t + (end - start) * sweep * math.expm1(-t / sweep)
    pressure = -math.expm1(-t / 0.0018) * math.exp(-t / decay)
    return pressure * (math.sin(math.tau * phase) + 0.10 * math.sin(2.02 * math.tau * phase))


def drop(t):
    # A soft impact, the main plop and a much smaller droplet bouncing back.
    body = 0.47 * bubble(t, 290, 147, 0.009, 0.032)
    body += bubble(t - 0.006, 418, 940, 0.021, 0.043)
    body += 0.35 * bubble(t - 0.078, 740, 1420, 0.012, 0.025)
    # Short, inharmonic glass resonances. Keep the very top end quiet on earbuds.
    glass = 0.0
    for freq, gain, decay in [(1137, 0.105, 0.105), (1876, 0.05, 0.069), (3021, 0.02, 0.036)]:
        glass += gain * math.sin(math.tau * freq * t) * math.exp(-t / decay)
    return body + glass * -math.expm1(-t / 0.005)


def render():
    samples = []
    for i in range(round(RATE * LENGTH)):
        t = i / RATE
        tail = min(1.0, (LENGTH - t) / 0.035)
        samples.append(math.tanh(1.25 * drop(t)) * tail * tail)
    scale = 0.66 * 32767 / max(map(abs, samples))
    return struct.pack(f"<{len(samples)}h", *(round(x * scale) for x in samples))


if __name__ == "__main__":
    target = Path(__file__).resolve().parent.parent / "resources" / "BloodDrop.wav"
    with wave.open(str(target), "wb") as output:
        output.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        output.writeframes(render())
