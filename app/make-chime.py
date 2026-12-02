#!/usr/bin/env python3
"""Makes app/Resources/zeus-chime.wav, the default sound of the tab notifications (TabNotifier.swift).

A soft two-note chime of 0.45 s: G5, then D6 (a fifth up), each a sine with a quiet octave partial,
a 6 ms attack, and an exponential decay. Mono, 44.1 kHz, 16 bit, peak at -9 dBFS; the app plays it
at the volume of the settings. The output is the same on each run.

Usage: app/make-chime.py [output path]
"""
import math
import struct
import sys
import wave
from pathlib import Path

RATE = 44100
LENGTH = 0.45
PEAK = 10 ** (-9 / 20)
# (start in s, frequency in Hz, level, decay time constant in s)
NOTES = [(0.0, 783.99, 0.85, 0.09), (0.11, 1174.66, 1.0, 0.11)]
ATTACK = 0.006
# The last 40 ms fade to silence, so that the file ends without a click.
TAIL = 0.04


def sample(t: float) -> float:
    value = 0.0
    for start, frequency, level, decay in NOTES:
        local = t - start
        if local < 0:
            continue
        envelope = min(1.0, local / ATTACK) * math.exp(-local / decay)
        tone = math.sin(2 * math.pi * frequency * local) + 0.12 * math.sin(2 * math.pi * 2 * frequency * local)
        value += level * envelope * tone
    fade = min(1.0, (LENGTH - t) / TAIL)
    return value * max(fade, 0.0)


def main() -> None:
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent / "Resources" / "zeus-chime.wav"
    count = int(RATE * LENGTH)
    raw = [sample(i / RATE) for i in range(count)]
    scale = PEAK / max(abs(v) for v in raw)
    with wave.open(str(out), "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(2)
        file.setframerate(RATE)
        file.writeframes(b"".join(struct.pack("<h", round(v * scale * 32767)) for v in raw))
    print(out)


if __name__ == "__main__":
    main()
