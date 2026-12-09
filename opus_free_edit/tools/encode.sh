#!/usr/bin/env bash
# Run one ffmpeg encode on the GPU host (NVENC) and fall back to the local CPU (libx264) by itself.
#
# Usage: encode.sh [--quality proxy|preview|final] [--gpu] [--ship FILE]... [--nvdec-vf FILTER] -- <ffmpeg args without -c:v> OUTPUT
#   The ffmpeg args are what you would write between `ffmpeg` and the output file, minus the video codec:
#   inputs (-i), -ss/-t, -vf/-filter_complex, -map, audio options, -movflags ... This script adds the video
#   codec for the quality you ask for and the host it runs on.
#   --ship FILE   extra file the filtergraph reads by a RELATIVE path (e.g. an overlay PNG used via movie=);
#                 it is uploaded to the same relative path. Files given with -i are uploaded automatically.
#   --gpu         send it to the GPU host even if the inputs are small (the output is long: loops, -stream_loop,
#                 still images turned into minutes of video). Still falls back to local by itself.
#   --nvdec-vf F  GPU host only: decode with NVDEC and use the CUDA filtergraph F instead of your -vf
#                 (e.g. "scale_cuda=-2:540,fps=30" for "scale=-2:540,fps=30"). For long single-input encodes
#                 with a simple scale; if it fails there, the host retries with CPU decoding before falling back.
#
# Env:
#   ENCODE_HOST=spark      GPU host reached with ssh (default spark). ENCODE_HOST=local = always CPU (use this
#                          when spark is gone; nothing else has to change).
#   ENCODE_MIN_MB=20       inputs smaller than this stay local (ssh + upload cost more than they save)
#   ENCODE_TIMEOUT=7200    seconds the remote encode may take before it is abandoned (then local)
#   ENCODE_MIN_FREE_GB=4   the GPU host counts as busy (-> local) below this much free RAM (= GPU memory there)
#   ENCODE_LOG=<file>      also append fallback / host lines here (run.sh points it at the job's run.log)
#
# Stays local by itself: ENCODE_HOST=local, input from a pipe, concat lists, small inputs (unless --gpu), and
# filtergraphs that draw text (subtitles/ass/drawtext): the GPU host lacks the fonts this machine renders with.
# Falls back to local when: ssh does not answer in 5 s, NVENC does not start, the host is short of memory,
# upload/download fails, the remote ffmpeg fails or the connection drops mid-encode (keepalive 30 s), or the
# result fails ffprobe. Every fallback is logged as "FALLBACK" (stderr and ENCODE_LOG); the encode still succeeds.
set -uo pipefail

QUALITY=final
SHIP=()
NVDEC_VF=
FORCE_GPU=0
while [[ $# -gt 0 && "$1" != "--" ]]; do
  case "$1" in
    --quality) QUALITY=$2; shift 2 ;;
    --ship) SHIP+=("$2"); shift 2 ;;
    --nvdec-vf) NVDEC_VF=$2; shift 2 ;;
    --gpu) FORCE_GPU=1; shift ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "encode.sh: unknown option $1 (put ffmpeg args after --)" >&2; exit 2 ;;
  esac
done
[[ "${1:-}" == "--" ]] || { echo "usage: encode.sh [--quality proxy|preview|final] [--ship F]... -- <ffmpeg args> OUTPUT" >&2; exit 2; }
shift
[[ $# -ge 2 ]] || { echo "encode.sh: need ffmpeg args and an output file" >&2; exit 2; }
OUTPUT=${!#}
ARGS=("${@:1:$#-1}")

HOST=${ENCODE_HOST:-spark}
MIN_MB=${ENCODE_MIN_MB:-20}
TIMEOUT=${ENCODE_TIMEOUT:-7200}
MIN_FREE_GB=${ENCODE_MIN_FREE_GB:-4}
SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=3)

case "$QUALITY" in
  # proxy/preview: same look as the existing 540p proxy. final: YouTube master, visually transparent.
  proxy|preview)
    LOCAL_V=(-c:v libx264 -preset veryfast -crf 26 -pix_fmt yuv420p)
    NVENC_V=(-c:v h264_nvenc -preset p4 -rc vbr -cq 28 -b:v 0 -pix_fmt yuv420p) ;;
  final)
    LOCAL_V=(-c:v libx264 -preset medium -crf 18 -profile:v high -pix_fmt yuv420p)
    NVENC_V=(-c:v h264_nvenc -preset p5 -tune hq -rc vbr -cq 21 -b:v 0 -maxrate 20M -bufsize 40M
             -spatial-aq 1 -profile:v high -pix_fmt yuv420p) ;;
  *) echo "encode.sh: --quality must be proxy, preview or final" >&2; exit 2 ;;
esac

note() {
  local line
  line="[encode $(date +%H:%M:%S)] $*"
  echo "$line" >&2
  if [[ -n "${ENCODE_LOG:-}" ]]; then echo "$line" >> "$ENCODE_LOG" 2>/dev/null || true; fi
}

valid_output() {  # a readable video stream with a positive duration
  local d
  d=$(ffprobe -v error -select_streams v:0 -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null) || return 1
  [[ -n "$d" ]] && awk -v d="$d" 'BEGIN { exit !(d > 0) }'
}

run_local() {
  local t0=$SECONDS
  ffmpeg -nostdin -v error -y "${ARGS[@]}" "${LOCAL_V[@]}" "$OUTPUT" || { note "local encode failed: $OUTPUT"; return 1; }
  note "local libx264 ($QUALITY) $(basename "$OUTPUT") in $((SECONDS - t0))s"
}

# --- decide whether the GPU host is worth trying --------------------------------------------------------
local_reason=
inputs=(); input_idx=()
for ((i = 0; i < ${#ARGS[@]}; i++)); do
  if [[ "${ARGS[i]}" == -i ]]; then inputs+=("${ARGS[i+1]:-}"); input_idx+=($((i + 1))); fi
done
total_bytes=0
for f in "${inputs[@]}"; do
  if [[ "$f" == - || "$f" == pipe:* || ! -f "$f" ]]; then local_reason="input is not a regular file ($f)"; break; fi
  total_bytes=$((total_bytes + $(stat -L -c %s "$f")))
done
if [[ "$HOST" == local ]]; then local_reason="ENCODE_HOST=local"
elif [[ -z "$local_reason" ]] && printf '%s\n' "${ARGS[@]}" | grep -qx concat; then
  local_reason="concat list (the files it names are not uploaded)"
elif [[ -z "$local_reason" && ${#inputs[@]} -eq 0 ]]; then local_reason="no -i input"
elif [[ -z "$local_reason" ]] && printf '%s\n' "${ARGS[@]}" | grep -Eq '(^|[^a-z_])(subtitles|ass|drawtext)(=|,|;|$)'; then
  local_reason="filtergraph draws text (fonts live on this machine)"
elif [[ -z "$local_reason" && $FORCE_GPU -eq 0 ]] && (( total_bytes < MIN_MB * 1024 * 1024 )); then
  local_reason="small input ($((total_bytes / 1024 / 1024)) MB < ${MIN_MB} MB)"
fi
for f in "${SHIP[@]}"; do
  [[ "$f" != /* && -f "$f" ]] || { echo "encode.sh: --ship needs an existing relative path: $f" >&2; exit 2; }
done

if [[ -n "$local_reason" ]]; then
  run_local; exit $?  # staying local by design is not a fallback
fi

# --- remote encode ---------------------------------------------------------------------------------------
remote=
cleanup() {
  if [[ -n "$remote" ]]; then
    # The pattern is anchored on ffmpeg/timeout so pkill does not match (and kill) this cleanup shell itself.
    timeout 20 ssh "${SSH_OPTS[@]}" "$HOST" \
      "rm -rf $(printf %q "$remote"); pkill -f -- $(printf %q "^(timeout [0-9]+ )?ffmpeg .*$remote/") || true" \
      >/dev/null 2>&1 || true
  fi
  rm -f "$OUTPUT.encode-tmp"* 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 143' TERM INT HUP

try_remote() {
  local t0=$SECONDS t1 ext rargs i k f cmd
  local free_gb
  free_gb=$(timeout 25 ssh "${SSH_OPTS[@]}" "$HOST" \
    'ffmpeg -nostdin -v error -f lavfi -i color=s=256x256:d=0.2 -c:v h264_nvenc -f null - >/dev/null 2>&1 &&
     awk "/MemAvailable/ { print int(\$2 / 1048576) }" /proc/meminfo' 2>/dev/null) && [[ "$free_gb" =~ ^[0-9]+$ ]] \
    || { FAIL="$HOST unreachable or NVENC not working"; return 1; }
  # GPU memory is the host's RAM (unified memory); LLMs and ComfyUI there can take most of it.
  (( free_gb >= MIN_FREE_GB )) || { FAIL="$HOST busy (${free_gb} GB RAM free < ${MIN_FREE_GB} GB)"; return 1; }
  # Also sweep what an earlier run could not remove because the connection was gone (older than a day).
  remote=$(timeout 20 ssh "${SSH_OPTS[@]}" "$HOST" \
    'find /tmp -maxdepth 1 -name "encode-job.*" -mmin +1440 -exec rm -rf {} + 2>/dev/null; mktemp -d /tmp/encode-job.XXXXXX') \
    && [[ -n "$remote" ]] \
    || { FAIL="could not create a temp dir on $HOST"; remote=; return 1; }
  rargs=("${ARGS[@]}")
  for k in "${!inputs[@]}"; do
    f=${inputs[k]}; ext=${f##*.}; [[ "$ext" == "$f" || "$ext" == */* ]] && ext=bin
    i=${input_idx[k]}
    rargs[i]="$remote/in$k.$ext"  # absolute, so cleanup's pkill -f finds a still-running ffmpeg
    scp -q "${SSH_OPTS[@]}" "$f" "$HOST:$remote/in$k.$ext" || { FAIL="upload of $f failed"; return 1; }
  done
  for f in "${SHIP[@]}"; do
    timeout 20 ssh "${SSH_OPTS[@]}" "$HOST" "mkdir -p $(printf %q "$remote/$(dirname "$f")")" \
      && scp -q "${SSH_OPTS[@]}" "$f" "$HOST:$remote/$f" || { FAIL="upload of $f failed"; return 1; }
  done
  t1=$SECONDS
  ext=${OUTPUT##*.}
  cmd="cd $(printf %q "$remote") && $(remote_encode_cmd "$ext")"
  if ! ssh "${SSH_OPTS[@]}" "$HOST" "$cmd"; then
    [[ -n "$NVDEC_VF" ]] || { FAIL="ffmpeg on $HOST failed or the connection dropped"; return 1; }
    note "$HOST: GPU decoding failed, retrying there with CPU decoding"
    NVDEC_VF=
    cmd="cd $(printf %q "$remote") && $(remote_encode_cmd "$ext")"
    ssh "${SSH_OPTS[@]}" "$HOST" "$cmd" || { FAIL="ffmpeg on $HOST failed or the connection dropped"; return 1; }
  fi
  scp -q "${SSH_OPTS[@]}" "$HOST:$remote/out.$ext" "$OUTPUT.encode-tmp.$ext" || { FAIL="download failed"; return 1; }
  valid_output "$OUTPUT.encode-tmp.$ext" || { FAIL="result from $HOST failed ffprobe"; return 1; }
  mv -f "$OUTPUT.encode-tmp.$ext" "$OUTPUT"
  note "$HOST h264_nvenc ($QUALITY) $(basename "$OUTPUT"): upload $((t1 - t0))s, encode+download $((SECONDS - t1))s"
}

q() { local a out=; for a in "$@"; do out+=" $(printf %q "$a")"; done; printf '%s' "$out"; }

remote_encode_cmd() {  # the ffmpeg command run on the GPU host; prints it
  local args=("${rargs[@]}") venc=("${NVENC_V[@]}") i
  if [[ -n "$NVDEC_VF" ]]; then
    # Decode on the GPU too and swap the caller's -vf for the CUDA one: CPU decoding of a 1080p60 recording is
    # what limits a proxy, not NVENC (60 s of 1080p60 -> 540p: 4 s with NVDEC, 9-27 s with CPU decoding).
    for ((i = 0; i < ${#args[@]}; i++)); do
      if [[ "${args[i]}" == -vf || "${args[i]}" == -filter:v ]]; then args[i+1]=$NVDEC_VF; fi
    done
    args=(-hwaccel cuda -hwaccel_output_format cuda "${args[@]}")
    venc=()  # frames stay in GPU memory (NV12 -> yuv420p output); a -pix_fmt here would break the chain
    for ((i = 0; i < ${#NVENC_V[@]}; i++)); do
      if [[ "${NVENC_V[i]}" == -pix_fmt ]]; then i=$((i + 1)); else venc+=("${NVENC_V[i]}"); fi
    done
  fi
  echo "timeout $TIMEOUT ffmpeg -nostdin -v error -y$(q "${args[@]}" "${venc[@]}" "$remote/out.$1")"
}

FAIL=
if try_remote; then exit 0; fi
note "FALLBACK to local CPU for $(basename "$OUTPUT"): $FAIL"
cleanup; remote=
run_local
