#!/usr/bin/env python3
"""Find stretches of the presenter's parts that carry no caption — usually a pause the cut kept.

check_silence.py measures the audio, so it misses a pause that has room noise in it: on 2026-12-09
Whisper stretched 「構」 over a 14 s pause, the cut kept 5 s of it, and the noise there was about
20 dB below speech. After loudness normalisation it sat at -30..-38 dB, above check_silence's
threshold, and the check passed. The burned-in captions come from the words, so a gap between two
consecutive cues shows the same pause however loud the room was.

Usage:
  check_caption_gaps.py out/captions.srt [--max 2.5] [--ignore 176.0-710.5 ...]
  (--ignore: ranges in the output timeline that are not the presenter talking, e.g. inserted clips,
   stingers, the end card — the same ranges you give check_silence.py)
Cues starting with 「えびフライ：」 are the cameo's lines; they count as covered like any other cue.
Exit 0 = no gap longer than --max, 1 = found (listed), 2 = cannot read.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

TIME = re.compile(r"(\d+):(\d+):(\d+)[,.](\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.](\d+)")


def _sec(h: str, m: str, s: str, ms: str) -> float:
    return int(h) * 3600 + int(m) * 60 + int(s) + int(ms) / 10 ** len(ms)


def parse_srt(text: str) -> list[tuple[float, float, str]]:
    """(start, end, text) of every cue, sorted by start."""
    cues = []
    for block in re.split(r"\n\s*\n", text.replace("\r\n", "\n")):
        lines = block.strip().split("\n")
        for i, line in enumerate(lines):
            m = TIME.search(line)
            if m:
                g = m.groups()
                cues.append((_sec(*g[:4]), _sec(*g[4:]), "\n".join(lines[i + 1:])))
                break
    return sorted(cues)


def parse_range(s: str) -> tuple[float, float]:
    a, b = s.split("-", 1)
    a_f, b_f = float(a), float(b)
    if b_f < a_f:
        raise argparse.ArgumentTypeError(f"range end before start: {s}")
    return a_f, b_f


def gaps(cues: list[tuple[float, float, str]], max_gap: float,
         ignore: list[tuple[float, float]]) -> list[tuple[float, float, str, str]]:
    """Gaps longer than max_gap between consecutive cues that no ignored range touches."""
    found = []
    for (_, e0, t0), (s1, _, t1) in zip(cues, cues[1:]):
        if s1 - e0 <= max_gap:
            continue
        if any(a < s1 + 0.5 and e0 - 0.5 < b for a, b in ignore):
            continue
        found.append((e0, s1, t0.split("\n")[-1], t1.split("\n")[0]))
    return found


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("srt", type=Path)
    ap.add_argument("--max", type=float, default=2.5, help="longest allowed gap between cues (s)")
    ap.add_argument("--ignore", nargs="*", type=parse_range, default=[])
    args = ap.parse_args(argv)
    try:
        cues = parse_srt(args.srt.read_text(encoding="utf-8"))
    except OSError as e:
        print(f"cannot read {args.srt}: {e}", file=sys.stderr)
        return 2
    if not cues:
        print(f"no cues in {args.srt}", file=sys.stderr)
        return 2
    found = gaps(cues, args.max, args.ignore)
    if not found:
        print(f"ok: {len(cues)} cues, no caption gap over {args.max:.1f} s outside the ignored ranges")
        return 0
    print(f"{len(found)} caption gap(s) over {args.max:.1f} s — check the audio; cut the pause if he is not talking:")
    for e0, s1, before, after in found:
        print(f"  {e0:8.2f}-{s1:8.2f} s ({s1 - e0:4.1f} s)  「{before}」 … 「{after}」")
    return 1


if __name__ == "__main__":
    sys.exit(main())
