#!/usr/bin/env python3
"""Measure the presenter's skin tone before anything is rendered, and take a yellow cast out of it.

2026-12-15: a recording made under a yellowish light, in front of the green cloth, was edited, rendered and
uploaded before anyone looked at the colour; the presenter saw a yellow face and the whole video had to be
rendered again. The whites in the shot looked neutral, so a white balance would have turned them blue: only the
skin was off. `grade` therefore rotates skin-like Lab hues toward a natural hue and compresses excess chroma.
Lightness is untouched, so shading and texture stay. The result depends on the pixel colour alone: no flicker.

Usage (in the job directory, before the first preview):
  skin_tone.py input/source.mkv [--frames 12] [--sheet work/skin_tone.jpg]
Prints the measured tone and writes a sheet: top row as recorded (green limited as a keyer does), bottom row graded.
Exit 0 = natural, 1 = yellow cast (grade it), 2 = cannot read, or no face found (look at the picture yourself).

In a compositor that has the keyed presenter as RGB uint8:
  LUT = skin_tone.build_lut()             # once, before the worker processes fork (50 MB)
  foreground = skin_tone.apply_lut(LUT, foreground)
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

import cv2
import numpy as np

TARGET_HUE = 55.0    # Lab hue in degrees; smaller is pinker, larger is yellower
KEEP_HUE = 0.30      # share of the distance beyond TARGET_HUE that survives
CHROMA_KNEE = 22.0   # chroma above this is compressed ...
KEEP_CHROMA = 0.60   # ... by this factor
# Measured on 17 recordings: 44-59 deg where the face looks natural, 66-69 deg in the four that look yellow.
MAX_HUE = 63.0       # median skin hue above this is reported as a yellow cast
SAMPLE_HEIGHT = 1080
# Patches of the face box (x0, x1, y0, y1): forehead and both cheeks, clear of eyes, lips and beard.
PATCHES = ((0.30, 0.70, 0.10, 0.22), (0.14, 0.30, 0.52, 0.66), (0.70, 0.86, 0.52, 0.66))


def _ramp(x: np.ndarray, lo: float, hi: float) -> np.ndarray:
    t = np.clip((x - lo) / (hi - lo), 0, 1)
    return t * t * (3 - 2 * t)


def _hue_chroma(a: np.ndarray, b: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    return np.degrees(np.arctan2(b, a)), np.hypot(a, b)


def grade(rgb: np.ndarray, target: float = TARGET_HUE) -> np.ndarray:
    """RGB uint8 HxWx3 -> the same picture with natural skin; neutrals, blues, reds and greens are left alone."""
    lab = cv2.cvtColor(rgb.astype(np.float32) / 255, cv2.COLOR_RGB2LAB)
    hue, chroma = _hue_chroma(lab[..., 1], lab[..., 2])
    weight = _ramp(chroma, 5, 13) * _ramp(hue, 25, 50) * (1 - _ramp(hue, 100, 125))
    new_hue = np.where(hue > target, target + (hue - target) * KEEP_HUE, hue)
    new_chroma = np.where(chroma > CHROMA_KNEE, CHROMA_KNEE + (chroma - CHROMA_KNEE) * KEEP_CHROMA, chroma)
    hue_out = np.radians(hue + (new_hue - hue) * weight)
    chroma_out = chroma + (new_chroma - chroma) * weight
    out = np.stack([lab[..., 0], chroma_out * np.cos(hue_out), chroma_out * np.sin(hue_out)], -1)
    return (cv2.cvtColor(out.astype(np.float32), cv2.COLOR_LAB2RGB) * 255 + 0.5).clip(0, 255).astype(np.uint8)


def build_lut(target: float = TARGET_HUE) -> np.ndarray:
    """`grade` for every RGB value, as a table indexed by r << 16 | g << 8 | b."""
    levels = np.arange(256, dtype=np.uint8)
    green_blue = np.stack(np.meshgrid(levels, levels, indexing="ij"), -1)
    planes = [grade(np.dstack([np.full((256, 256), r, np.uint8), green_blue]), target) for r in range(256)]
    return np.stack(planes).reshape(-1, 3)


def apply_lut(lut: np.ndarray, rgb: np.ndarray) -> np.ndarray:
    i = rgb.astype(np.uint32)
    return lut[(i[..., 0] << 16) | (i[..., 1] << 8) | i[..., 2]]


def limit_green(rgb: np.ndarray) -> np.ndarray:
    """What a green-screen keyer leaves of the spill: green capped at the larger of red and blue."""
    cap = np.maximum(rgb[..., 0], rgb[..., 2])
    return np.dstack([rgb[..., 0], np.minimum(rgb[..., 1], cap), rgb[..., 2]])


def skin_tone(rgb: np.ndarray, face: tuple[float, float, float, float]) -> tuple[float, float]:
    """Median (hue, chroma) of the forehead and cheeks inside a face box x, y, w, h."""
    x, y, w, h = face
    patches = [rgb[int(y + y0 * h):int(y + y1 * h), int(x + x0 * w):int(x + x1 * w)].reshape(-1, 3)
               for x0, x1, y0, y1 in PATCHES]
    pixels = np.concatenate(patches)[None].astype(np.float32) / 255
    if not pixels.size:
        raise ValueError("face box is outside the picture")
    lab = np.median(cv2.cvtColor(pixels, cv2.COLOR_RGB2LAB)[0], axis=0)
    hue, chroma = _hue_chroma(lab[1], lab[2])
    return float(hue), float(chroma)


def sample_frames(video: Path, count: int) -> list[np.ndarray]:
    """`count` RGB frames spread over the recording, the first one near the start."""
    probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "json", str(video)],
                           capture_output=True, text=True, check=True)
    duration = float(json.loads(probe.stdout)["format"]["duration"])
    frames = []
    for i in range(count):
        second = min(2.0, duration / 2) + i * max(0.0, duration - 10) / count
        png = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-ss", f"{second:.2f}", "-i", str(video), "-frames:v",
                              "1", "-vf", f"scale=-2:{SAMPLE_HEIGHT}", "-f", "image2pipe", "-c:v", "png", "-"],
                             capture_output=True, check=True).stdout
        if png:
            bgr = cv2.imdecode(np.frombuffer(png, np.uint8), cv2.IMREAD_COLOR)
            frames.append(cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB))
    return frames


def write_sheet(path: Path, crops: list[np.ndarray]) -> None:
    """Recorded faces on top, graded ones below; at most six columns."""
    tiles = [cv2.resize(c, (300, 360), interpolation=cv2.INTER_AREA) for c in crops[:6]]
    sheet = np.vstack([np.hstack(tiles), np.hstack([grade(t) for t in tiles])])
    path.parent.mkdir(parents=True, exist_ok=True)
    if not cv2.imwrite(str(path), cv2.cvtColor(sheet, cv2.COLOR_RGB2BGR)):
        raise OSError(f"cannot write {path}")


def measure(video: Path, count: int) -> tuple[list[tuple[float, float]], list[np.ndarray]]:
    from check_thumbnail import largest_face  # needs the face model; not needed for grading

    tones, crops = [], []
    for frame in sample_frames(video, count):
        row = largest_face(cv2.cvtColor(frame, cv2.COLOR_RGB2BGR))
        if row is None:
            continue
        x, y, w, h = (float(v) for v in row[:4])
        frame = limit_green(frame)
        tones.append(skin_tone(frame, (x, y, w, h)))
        x0, y0 = max(0, int(x - 0.2 * w)), max(0, int(y - 0.2 * h))
        crops.append(frame[y0:int(y + 1.1 * h), x0:int(x + 1.2 * w)])
    return tones, crops


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("video", type=Path)
    parser.add_argument("--frames", type=int, default=12)
    parser.add_argument("--sheet", type=Path, default=Path("work/skin_tone.jpg"))
    args = parser.parse_args()
    try:
        tones, crops = measure(args.video, args.frames)
        if not tones:
            print("no face found: look at the colour yourself")
            return 2
        write_sheet(args.sheet, crops)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {getattr(exc, 'stderr', None) or exc}")
        return 2
    hue, chroma = (float(v) for v in np.median(np.array(tones), axis=0))
    print(f"skin hue {hue:.1f} deg (natural: up to {MAX_HUE:.0f}), chroma {chroma:.1f}, {len(tones)} frames; "
          f"look at {args.sheet}")
    if hue > MAX_HUE:
        print("YELLOW CAST: grade the presenter (build_lut / apply_lut) before rendering")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
