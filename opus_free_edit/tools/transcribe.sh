#!/usr/bin/env bash
# Whisper with word timestamps on the GPU host, and on this machine's CPU when that host is gone or fails.
#
# Usage: transcribe.sh <audio.wav> <output prefix> [log file]
#   Writes <prefix>.json/.srt/.txt/.vtt/.tsv (openai-whisper's result shape and writers, word timestamps in the
#   json), the same files whichever host ran it, so fix_transcript.py works unchanged. Wording can differ a
#   little between the GPU run (openai-whisper) and the CPU run (faster-whisper, int8).
#
# Env:
#   WHISPER_HOST=spark         GPU host reached with ssh (default spark). WHISPER_HOST=local = always the CPU
#                              (use this when spark is gone; nothing else has to change).
#   WHISPER_MODEL=large-v3-turbo   model on the GPU host
#   WHISPER_LOCAL_MODEL=large-v3-turbo   model on the CPU (same as the GPU host by default)
#   WHISPER_PROMPT             initial prompt (prepare.sh sets it)
#   WHISPER_TIMEOUT=10800      seconds the GPU host may take before it is abandoned (then CPU)
#   WHISPER_CPU_PYTHON=~/.venvs/faster-whisper/bin/python   python with faster-whisper for the CPU run
#                              (setup: python3 -m venv ~/.venvs/faster-whisper && ~/.venvs/faster-whisper/bin/pip
#                              install faster-whisper). Without it the CPU run uses openai-whisper, ~8x slower.
#
# Falls back to the CPU when: ssh does not answer in 5 s, the temp dir/upload fails, Whisper fails or the
# connection drops there (keepalive 30 s), or an output file is missing. Every fallback is logged as
# "FALLBACK" on stderr (prepare.sh's stderr is the job's run.log). The remote temp dir is always removed.
set -uo pipefail

AUDIO=$1; PREFIX=$2; LOG=${3:-/dev/null}
HOST=${WHISPER_HOST:-spark}
MODEL=${WHISPER_MODEL:-large-v3-turbo}
LOCAL_MODEL=${WHISPER_LOCAL_MODEL:-$MODEL}
PROMPT=${WHISPER_PROMPT:-}
TIMEOUT=${WHISPER_TIMEOUT:-10800}
CPU_PY=${WHISPER_CPU_PYTHON:-$HOME/.venvs/faster-whisper/bin/python}
HERE=$(cd "$(dirname "$0")" && pwd)
EXTS=(json srt txt vtt tsv)
SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=3)
rsh() {  # rsh <seconds, 0 = no limit> <remote command>; -n: never eat the caller's stdin
  local t=$1; shift
  timeout "$t" ssh -n "${SSH_OPTS[@]}" "$HOST" "$@"
}
note() { echo "[whisper $(date +%H:%M:%S)] $*" >&2; }
stem=$(basename "${AUDIO%.*}")

collect() {  # dir -> prefix.*; fails if any output is missing or empty
  local dir=$1 ext
  for ext in "${EXTS[@]}"; do [[ -s "$dir/$stem.$ext" ]] || return 1; done
  for ext in "${EXTS[@]}"; do cp -f "$dir/$stem.$ext" "$PREFIX.$ext"; done
}

whisper_args() {  # model device
  printf '%s\0' --device "$2" --model "$1" --language Japanese --word_timestamps True \
    --initial_prompt "$PROMPT" --output_format all
}

run_local() {
  local t0=$SECONDS tmp rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/whisper-local.XXXXXX")
  if [[ -x "$CPU_PY" ]]; then
    # faster-whisper int8: about real time on this machine (120 s of speech in 105 s, 16 cores, light load),
    # so a 47-min recording takes ~45 min, more when the machine is busy.
    note "CPU whisper: faster-whisper $LOCAL_MODEL int8 ($(nproc) cores), roughly real time"
    "$CPU_PY" "$HERE/whisper_cpu.py" "$AUDIO" "$tmp" "$LOCAL_MODEL" "$PROMPT" >> "$LOG" 2>&1
  else
    # openai-whisper on the CPU works too but is ~8x slower (a 47-min recording: several hours).
    note "CPU whisper: $CPU_PY missing, using openai-whisper on the CPU (very slow)"
    mapfile -d '' args < <(whisper_args "$LOCAL_MODEL" cpu)
    whisper "$AUDIO" "${args[@]}" --fp16 False --output_dir "$tmp" >> "$LOG" 2>&1
  fi
  rc=$?
  if [[ $rc -eq 0 ]] && collect "$tmp"; then
    note "CPU whisper done in $((SECONDS - t0))s"; rm -rf "$tmp"; return 0
  fi
  note "CPU whisper failed (exit $rc) - see $LOG"; rm -rf "$tmp"; return 1
}

if [[ "$HOST" == local ]]; then run_local; exit $?; fi

remote=
cleanup() {
  [[ -n "$remote" ]] && rsh 20 "rm -rf $(printf %q "$remote"); pkill -f -- $(printf %q "^[^ ]*python[^ ]* .*whisper $remote/") || true" \
    >/dev/null 2>&1
  [[ -n "${ltmp:-}" ]] && rm -rf "$ltmp"
  return 0
}
trap cleanup EXIT
trap 'exit 143' TERM INT HUP

try_remote() {
  local t0=$SECONDS cmd a
  remote=$(rsh 20 'mktemp -d /tmp/whisper-job.XXXXXX') && [[ -n "$remote" ]] \
    || { FAIL="$HOST unreachable"; remote=; return 1; }
  scp -q "${SSH_OPTS[@]}" "$AUDIO" "$HOST:$remote/$stem.wav" || { FAIL="upload failed"; return 1; }
  mapfile -d '' args < <(whisper_args "$MODEL" cuda)
  cmd="timeout $TIMEOUT ~/whisper-env/bin/whisper $(printf %q "$remote/$stem.wav")"
  for a in "${args[@]}" --output_dir "$remote"; do cmd+=" $(printf %q "$a")"; done
  rsh 0 "$cmd" >> "$LOG" 2>&1 || { FAIL="whisper on $HOST failed or the connection dropped (see $LOG)"; return 1; }
  ltmp=$(mktemp -d "${TMPDIR:-/tmp}/whisper-fetch.XXXXXX")
  for a in "${EXTS[@]}"; do
    scp -q "${SSH_OPTS[@]}" "$HOST:$remote/$stem.$a" "$ltmp/" || { FAIL="download of .$a failed"; return 1; }
  done
  collect "$ltmp" || { FAIL="an output file from $HOST is missing or empty"; return 1; }
  note "$HOST whisper ($MODEL) done in $((SECONDS - t0))s"
}

FAIL=
if try_remote; then exit 0; fi
note "FALLBACK to local CPU: $FAIL"
cleanup; remote=
run_local
