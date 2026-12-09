#!/usr/bin/env python3
"""CPU Whisper for transcribe.sh: faster-whisper (CTranslate2, int8) with word timestamps.

Usage: <faster-whisper python> whisper_cpu.py <audio> <output dir> <model> <initial prompt>

Writes <output dir>/<audio stem>.json in openai-whisper's result shape
({"text", "language", "segments": [{"id", "start", "end", "text", "words": [{"word", "start", "end",
"probability"}], ...}]}) and then lets openai-whisper's own writers (system python3) produce
.srt/.txt/.vtt/.tsv from it, so the files match the GPU host's output format exactly.
"""
import json
import os
import subprocess
import sys
import time

from faster_whisper import WhisperModel

WRITE_OTHERS = r"""
import json, sys
from whisper.utils import get_writer
result = json.load(open(sys.argv[1], encoding="utf-8"))
for fmt in ("srt", "txt", "vtt", "tsv"):
    get_writer(fmt, sys.argv[2])(result, sys.argv[3], {"max_line_width": None, "max_line_count": None,
                                                       "highlight_words": False})
"""


def main() -> int:
    audio, out_dir, model_name, prompt = sys.argv[1:5]
    stem = os.path.splitext(os.path.basename(audio))[0]
    threads = int(os.environ.get("WHISPER_CPU_THREADS", os.cpu_count() or 4))
    t0 = time.time()
    model = WhisperModel(model_name, device="cpu", compute_type="int8", cpu_threads=threads)
    segments, info = model.transcribe(audio, language="ja", word_timestamps=True,
                                      initial_prompt=prompt or None, beam_size=5)
    out = []
    for i, s in enumerate(segments):
        out.append({
            "id": i, "seek": 0, "start": s.start, "end": s.end, "text": s.text,
            "tokens": list(s.tokens), "temperature": s.temperature, "avg_logprob": s.avg_logprob,
            "compression_ratio": s.compression_ratio, "no_speech_prob": s.no_speech_prob,
            "words": [{"word": w.word, "start": w.start, "end": w.end, "probability": w.probability}
                      for w in (s.words or [])],
        })
    result = {"text": "".join(s["text"] for s in out), "segments": out, "language": info.language}
    os.makedirs(out_dir, exist_ok=True)
    json_path = os.path.join(out_dir, stem + ".json")
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump(result, f, ensure_ascii=False)
    subprocess.run(["python3", "-c", WRITE_OTHERS, json_path, out_dir, audio], check=True)
    print(f"faster-whisper {model_name} int8 x{threads}: {info.duration:.0f}s audio in "
          f"{time.time() - t0:.0f}s", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
