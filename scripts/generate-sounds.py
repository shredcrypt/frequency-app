#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11,<3.14"
# dependencies = ["numpy>=2", "scipy>=1.14", "soundfile>=0.12", "pyloudnorm>=0.1.1"]
# ///
"""Builds Frequency's notification sounds from recordings of real instruments.

Source: Versilian Community Sample Library (github.com/sgossner/VCSL), Creative Commons 0 (public domain).
The recordings are fetched once, at a fixed commit, into build/sound-sources/ (not in git).

One family: everything is in D major, played on the same marimba, vibraphone and hand chimes, in the same
small room, and set to the same loudness. Each app has its own shape, so you can tell them apart:

  fq-message.wav    any other app    one soft note with a light pickup
  fq-whatsapp.wav   WhatsApp         two quick wooden notes, going up
  fq-signal.wav     Signal           two chime notes, going down
  fq-mail.wav       email            three slow, wide notes, going up
  fq-attention.wav  "needs you"      a rising question, last note repeated
  fq-call.wav       WhatsApp call    8-second melody that loops without a seam

Run: scripts/generate-sounds.py [output folder]
"""
from __future__ import annotations

import pathlib
import sys
import urllib.parse
import urllib.request
from functools import lru_cache

import numpy as np
import pyloudnorm
import soundfile as sf
from scipy.signal import butter, fftconvolve, resample_poly, sosfiltfilt

SR = 48_000
ROOT = pathlib.Path(__file__).resolve().parent.parent
CACHE = ROOT / "build" / "sound-sources"
COMMIT = "c1ea7bcc3c7309650ab0da9d15c9cd1fbc4a4c7e"
STRUCK = "Idiophones/Struck Idiophones/"

# Sounding pitch (MIDI number, measured to a hundredth of a semitone) -> file.
INSTRUMENTS: dict[str, dict[float, str]] = {
    "marimba": {
        46.98: "Marimba/Marimba_hit_Outrigger_B2_loud_01.wav",
        54.97: "Marimba/Marimba_hit_Outrigger_G2_loud_01.wav",
        64.98: "Marimba/Marimba_hit_Outrigger_F3_loud_01.wav",
        72.04: "Marimba/Marimba_hit_Outrigger_C4_loud_01.wav",
        78.98: "Marimba/Marimba_hit_Outrigger_G4_loud_01.wav",
        83.00: "Marimba/Marimba_hit_Outrigger_B4_loud_01.wav",
        88.97: "Marimba/Marimba_hit_Outrigger_F5_loud_01.wav",
    },
    "vibes": {
        66.99: "Vibraphone/Soft Mallets/Vibes_soft_G3_v2_rr1_Main.wav",
        71.00: "Vibraphone/Soft Mallets/Vibes_soft_B3_v2_rr1_Main.wav",
        74.00: "Vibraphone/Soft Mallets/Vibes_soft_D4_v2_rr1_Main.wav",
        77.00: "Vibraphone/Soft Mallets/Vibes_soft_F4_v2_rr1_Main.wav",
        81.00: "Vibraphone/Soft Mallets/Vibes_soft_A4_v2_rr1_Main.wav",
        84.00: "Vibraphone/Soft Mallets/Vibes_soft_C5_v2_rr1_Main.wav",
        88.00: "Vibraphone/Soft Mallets/Vibes_soft_E5_v2_rr1_Main.wav",
    },
    "chimes": {
        74.01: "Hand Chimes/sus_D4_r01_main.wav",
        78.05: "Hand Chimes/sus_F#4_r01_main.wav",
        80.03: "Hand Chimes/sus_G#4_r01_main.wav",
        84.01: "Hand Chimes/sus_C5_r01_main.wav",
        88.05: "Hand Chimes/sus_E5_r01_main.wav",
        90.01: "Hand Chimes/sus_F#5_r01_main.wav",
    },
}


def fetch(rel: str) -> pathlib.Path:
    path = CACHE / rel.replace("/", "__")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        url = f"https://raw.githubusercontent.com/sgossner/VCSL/{COMMIT}/" + urllib.parse.quote(STRUCK + rel)
        part = path.with_suffix(".part")
        urllib.request.urlretrieve(url, part)
        part.rename(path)
    return path


def highpass(x: np.ndarray, hz: float) -> np.ndarray:
    return sosfiltfilt(butter(2, hz, "highpass", fs=SR, output="sos"), x, axis=0)


def lowpass(x: np.ndarray, hz: float) -> np.ndarray:
    return sosfiltfilt(butter(1, hz, "lowpass", fs=SR, output="sos"), x, axis=0)


@lru_cache(maxsize=None)
def sample(instrument: str, pitch: float) -> np.ndarray:
    """One recorded note, retuned to `pitch`, trimmed to its first moment, peak 1.

    Only the louder microphone is used: the recordings are spaced pairs whose sides partly cancel on a
    single speaker. Width comes from panning and the room instead.
    """
    notes = INSTRUMENTS[instrument]
    base = min(notes, key=lambda p: abs(p - pitch))
    x, rate = sf.read(fetch(notes[base]), always_2d=True)
    x = x[:, int(np.argmax((x**2).sum(0)))]
    ratio = SR / rate / 2 ** ((pitch - base) / 12)
    up = 2000
    x = resample_poly(np.concatenate([np.zeros(64), x]), up, round(up / ratio))
    # Below the note there is only stand and room rumble.
    x = highpass(x, max(45.0, 0.55 * 440 * 2 ** ((pitch - 69) / 12)))
    peak = np.abs(x).max()
    first = int(np.argmax(np.abs(x) > peak * 0.02))
    x = x[max(0, first - int(0.002 * SR)):]
    lead = int(0.0015 * SR)
    x[:lead] *= np.sin(np.linspace(0, np.pi / 2, lead)) ** 2
    return x / np.abs(x).max()


@lru_cache(maxsize=None)
def room(seconds: float) -> np.ndarray:
    """Small warm room: a few early reflections, then a smooth tail whose highs fade first."""
    rng = np.random.default_rng(75)  # of 300 tried, the one that treats left and right most evenly on these notes
    n = int(seconds * 1.3 * SR)
    t = np.arange(n) / SR
    tail = np.zeros((n, 2))
    edges = [180, 400, 900, 2000, 4200, 9000]
    for i, (lo, hi) in enumerate(zip(edges, edges[1:])):
        band = butter(2, [lo, hi], "bandpass", fs=SR, output="sos")
        rt = seconds * (1.0, 1.0, 0.85, 0.6, 0.38)[i]
        tail += sosfiltfilt(band, rng.standard_normal((n, 2)), axis=0) * np.exp(-6.91 * t / rt)[:, None] * (1, 1, 0.8, 0.5, 0.25)[i]
    tail *= (1 - np.exp(-t / 0.012))[:, None]
    tail /= np.sqrt((tail**2).sum(0))
    out = np.concatenate([np.zeros((int(0.014 * SR), 2)), tail])
    for ms, left, right in ((7.1, 0.20, 0.09), (11.3, 0.08, 0.18), (17.9, 0.13, 0.07), (23.6, 0.06, 0.12)):
        i = int(ms / 1000 * SR)
        out[i, 0] += left
        out[i, 1] += right
    return out


class Take:
    def __init__(self, seconds: float):
        self.dry = np.zeros((int(seconds * SR), 2))

    def play(self, instrument: str, at: float, pitch: float, level: float, ring: float, pan: float = 0.0, soft: float | None = None) -> None:
        """`ring`: seconds until the note has fallen a further 60 dB (hand damping). `soft`: tone cut in Hz."""
        x = sample(instrument, pitch)
        start = int(at * SR)
        x = x[: len(self.dry) - start]
        x = x * np.exp(-6.91 * np.arange(len(x)) / SR / ring) * 10 ** (level / 20)
        if soft:
            x = lowpass(x, soft)
        angle = (pan + 1) * np.pi / 4
        self.dry[start:start + len(x)] += x[:, None] * np.array([np.cos(angle), np.sin(angle)])

    def mix(self, wet: float, seconds: float) -> np.ndarray:
        ir = room(seconds)
        gain = 10 ** (wet / 20)
        full = np.stack([fftconvolve(self.dry[:, c], ir[:, c]) for c in (0, 1)], axis=1) * gain
        full[: len(self.dry)] += self.dry
        return full


def loudest(x: np.ndarray) -> float:
    """Loudest 400 ms, in LUFS (how loud a short sound feels)."""
    window, step = int(0.4 * SR), int(0.05 * SR)
    x = np.concatenate([np.zeros((window // 2, 2)), x, np.zeros((window, 2))])
    meter = pyloudnorm.Meter(SR)
    return max(meter.integrated_loudness(x[i:i + window]) for i in range(0, len(x) - window, step)
               if np.abs(x[i:i + window]).max() > 1e-3)


def true_peak(x: np.ndarray) -> float:
    return 20 * np.log10(np.abs(resample_poly(x, 4, 1, axis=0)).max())


def finish(x: np.ndarray, lufs: float, seconds: float | None, ceiling: float = -3.0) -> np.ndarray:
    """Trim, fade to true silence, set loudness. Gain only: no limiter, so the attacks stay natural."""
    x = highpass(x, 90)
    if seconds:
        x = x[: int(seconds * SR)].copy()
        fade = int(0.35 * seconds * SR)
        x[-fade:] *= (np.cos(np.linspace(0, np.pi / 2, fade)) ** 2)[:, None]
    x = x * 10 ** ((lufs - loudest(x)) / 20)
    over = true_peak(x) - ceiling
    if over > 0:
        raise SystemExit(f"peak is {over:.1f} dB above {ceiling} dBTP: turn this sound down or soften its attack")
    return x


def save(folder: pathlib.Path, name: str, x: np.ndarray) -> None:
    dither = np.random.default_rng(1).triangular(-1, 0, 1, x.shape) / 32768
    active = np.abs(x).max(1) > 1e-5
    pcm = np.round(np.where(active[:, None], x + dither, 0) * 32767).astype(np.int16)
    sf.write(folder / name, pcm, SR, subtype="PCM_16")
    print(f"{name:18s} {len(x) / SR:5.2f} s  loudness {loudest(x):6.1f} LUFS  peak {true_peak(x):5.1f} dBTP")


D4, Fs4, G4, A4, B4 = 62, 66, 67, 69, 71
D5, E5, Fs5, G5, A5, B5, Cs6, D6, E6, Fs6 = 74, 76, 78, 79, 81, 83, 85, 86, 88, 90
CHAT, CALL = -19.0, -16.0


def message() -> np.ndarray:
    t = Take(1.2)
    t.play("marimba", 0.000, D5, -9, 0.7, -0.15, 3500)
    t.play("vibes", 0.000, D5, -15, 0.7, -0.15)
    t.play("marimba", 0.085, A5, -3, 0.9, 0.10, 4200)
    t.play("vibes", 0.085, A5, -7, 1.1, 0.10)
    return finish(t.mix(-18, 0.7), CHAT, 1.0)


def whatsapp() -> np.ndarray:
    t = Take(1.0)
    t.play("marimba", 0.000, A5, -4, 0.8, -0.18, 5000)
    t.play("marimba", 0.000, A4, -14, 0.5, -0.10, 2500)
    t.play("marimba", 0.105, D6, 0, 1.0, 0.18, 5500)
    t.play("marimba", 0.105, D5, -12, 0.6, 0.10, 2500)
    return finish(t.mix(-19, 0.55), CHAT, 0.8)


def signal() -> np.ndarray:
    t = Take(1.6)
    t.play("vibes", 0.000, B5, -3, 0.9, 0.18)
    t.play("chimes", 0.000, B5, -10, 0.8, 0.18)
    t.play("vibes", 0.140, Fs5, 0, 1.6, -0.12)
    t.play("chimes", 0.140, Fs5, -10, 1.4, -0.12)
    return finish(t.mix(-18, 0.9), CHAT, 1.3)


def mail() -> np.ndarray:
    t = Take(2.4)
    t.play("vibes", 0.000, D5, -3, 2.0, -0.25)
    t.play("vibes", 0.150, A5, -3, 2.0, 0.05)
    t.play("vibes", 0.300, Fs6, -5, 2.0, 0.25)
    t.play("chimes", 0.300, Fs6, -9, 1.6, 0.25)
    return finish(t.mix(-17, 1.2), CHAT, 2.0)


def attention() -> np.ndarray:
    t = Take(1.8)
    for at, pitch, level, pan in ((0.0, D5, -5, -0.2), (0.14, Fs5, -3, 0.0), (0.28, B5, -1, 0.2), (0.56, B5, -4, 0.2)):
        t.play("marimba", at, pitch, level, 0.9, pan, 4500)
        t.play("vibes", at, pitch, level - 4, 1.0, pan)
    return finish(t.mix(-18, 0.8), CHAT + 1, 1.6)


def call() -> np.ndarray:
    beat, bars = 0.5, 4
    seconds = bars * 4 * beat
    t = Take(seconds + 3)
    # (beat in the bar, note, level)
    melody = [
        [(0.0, D5, -3), (0.5, A5, -2), (1.0, D6, 0), (2.0, Fs6, 0), (3.0, E6, -2), (3.5, D6, -3)],
        [(0.5, A5, -2), (1.0, B5, -1), (2.0, D6, 0), (3.0, A5, -2)],
        [(0.0, G5, -3), (0.5, B5, -2), (1.0, D6, 0), (2.0, Fs6, 0), (3.0, E6, -2), (3.5, D6, -3)],
        [(0.0, E6, 0), (1.0, A5, -3)],
    ]
    chords = [(50, D4, A4, E5), (47, D4, Fs4, D5), (55, B4, D5, Fs5), (57, A4, D5, E5)]
    for bar in range(bars):
        for n, (b, pitch, level) in enumerate(melody[bar]):
            at, pan = (bar * 4 + b) * beat, 0.22 * (-1) ** n
            t.play("marimba", at, pitch, level, 1.3, pan, 5500)
            t.play("vibes", at, pitch, level - 9, 1.2, pan)
        bass, *upper = chords[bar]
        t.play("marimba", bar * 4 * beat, bass, -9, 2.0, 0.0, 1800)
        t.play("marimba", (bar * 4 + 2.5) * beat, bass, -14, 1.4, 0.0, 1800)
        for n, pitch in enumerate(upper):
            t.play("vibes", bar * 4 * beat + 0.012 * n, pitch, -17, 3.0, (-0.35, 0.0, 0.35)[n], 3000)
    x = t.mix(-19, 1.1)
    # Whatever still rings after the last bar is laid over the first one, so the loop has no seam.
    size = int(seconds * SR)
    loop = np.zeros((size, 2))
    for i in range(0, len(x), size):
        loop[: len(x[i:i + size])] += x[i:i + size]
    wide = highpass(np.concatenate([loop] * 3), 70)[size:2 * size]
    return finish_loop(wide)


def finish_loop(x: np.ndarray, ceiling: float = -2.0) -> np.ndarray:
    x = x * 10 ** ((CALL - loudest(x)) / 20)
    if true_peak(x) > ceiling:
        raise SystemExit(f"call peak {true_peak(x):.1f} dBTP is above {ceiling}")
    return x


SOUNDS = {
    "fq-message.wav": message, "fq-whatsapp.wav": whatsapp, "fq-signal.wav": signal,
    "fq-mail.wav": mail, "fq-attention.wav": attention, "fq-call.wav": call,
}

if __name__ == "__main__":
    folder = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "App" / "Sounds"
    folder.mkdir(parents=True, exist_ok=True)
    for name, make in SOUNDS.items():
        save(folder, name, make())
