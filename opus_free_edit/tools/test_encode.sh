#!/usr/bin/env bash
# Smoke test for tools/encode.sh: GPU host, ENCODE_HOST=local, unreachable host (fallback), a remote encode
# that dies mid-way (fallback), and GPU decoding (--nvdec-vf). Each output must pass ffprobe with the expected
# size and duration.
# Usage: tools/test_encode.sh [work dir]   (default: a fresh temp dir; needs ssh access to ENCODE_HOST)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${1:-$(mktemp -d /tmp/test-encode.XXXXXX)}
mkdir -p "$W"; cd "$W"
export ENCODE_LOG="$W/encode.log"; : > "$ENCODE_LOG"
fail=0

# 20 s of 1080p60 with motion and a tone, like a short recording.
ffmpeg -nostdin -v error -y -f lavfi -i testsrc2=s=1920x1080:r=60:d=20 -f lavfi -i sine=frequency=440:duration=20 \
  -c:v libx264 -preset ultrafast -crf 18 -c:a aac -shortest src.mp4

check() {  # name file expected_width
  local w d
  w=$(ffprobe -v error -select_streams v:0 -show_entries stream=width -of csv=p=0 "$2" 2>/dev/null || true)
  d=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$2" 2>/dev/null || true)
  if [[ "$w" == "$3" ]] && awk -v d="${d:-0}" 'BEGIN { exit !(d > 19.5 && d < 20.5) }'; then
    echo "PASS $1: ${w}px ${d}s"
  else
    echo "FAIL $1: width=$w duration=$d"; fail=1
  fi
}

run() {  # name env... -- encode args
  local name=$1 t0; shift
  t0=$(date +%s.%N)
  env "$@"
  printf '     %s took %.1f s\n' "$name" "$(echo "$(date +%s.%N) - $t0" | bc)"
}

run a_gpu ENCODE_HOST="${ENCODE_HOST:-spark}" "$HERE/encode.sh" --gpu --quality final -- -i src.mp4 -vf fps=30 -c:a copy a_gpu.mp4
check a_gpu a_gpu.mp4 1920
run b_local ENCODE_HOST=local "$HERE/encode.sh" --quality final -- -i src.mp4 -vf fps=30 -c:a copy b_local.mp4
check b_local b_local.mp4 1920
run c_unreachable ENCODE_HOST=no-such-host.invalid "$HERE/encode.sh" --gpu --quality proxy -- -i src.mp4 -vf scale=-2:540 -c:a copy c_fallback.mp4
check c_unreachable c_fallback.mp4 960
run d_dies ENCODE_HOST="${ENCODE_HOST:-spark}" ENCODE_TIMEOUT=1 "$HERE/encode.sh" --gpu --quality final -- -i src.mp4 -vf fps=30 -c:a copy d_dies.mp4
check d_dies d_dies.mp4 1920
run e_nvdec ENCODE_HOST="${ENCODE_HOST:-spark}" "$HERE/encode.sh" --gpu --quality proxy --nvdec-vf scale_cuda=-2:540,fps=30 \
  -- -i src.mp4 -vf scale=-2:540,fps=30 -c:a aac e_nvdec.mp4
check e_nvdec e_nvdec.mp4 960

echo "--- encode log"; cat "$ENCODE_LOG"
grep -q 'FALLBACK.*c_fallback' "$ENCODE_LOG" || { echo "FAIL: unreachable host was not logged as FALLBACK"; fail=1; }
grep -q 'FALLBACK.*d_dies' "$ENCODE_LOG" || { echo "FAIL: remote failure was not logged as FALLBACK"; fail=1; }
# A healthy host must really be used: a silent fallback would still produce valid files.
for f in a_gpu e_nvdec; do
  grep -q "h264_nvenc.*$f" "$ENCODE_LOG" || { echo "FAIL: $f did not run on the GPU host"; fail=1; }
done
exit $fail
