#!/usr/bin/env bash
# One agentic edit: prepare -> claude -p (Opus decides everything) -> private upload -> usage report.
# Usage: run.sh <source video | latest> <job dir> [--no-upload]
#   latest   = the newest .mp4/.mkv/.mov in $INBOX (default ~/tmp/movies, any letter case, e.g. C2078.MP4);
#              waits until the upload has finished (no partial files, size stable 2 min, ffprobe reads it).
# Env: DECK_SLUG (deck he talked through; captured from a clean origin/main worktree unless
#      PRESENTATIONS_REPO is set), EDIT_MODEL, WINNING_PATTERN, INBOX,
#      ENCODE_HOST (GPU host for ffmpeg encodes, default spark; ENCODE_HOST=local = CPU only),
#      NOTIFY_THREAD / DISCORD_THREAD_ID (Discord thread for voice warnings; else the EbiBot channel).
# Before upload, mvp_logo.py refuses a thumbnail that lost the MVP logo the recording shows.
# After editing, tts_guard.py flags any えびフライ clip made with a fallback voice loudly.
# A per-recording addendum in <job dir>/appendix.md is appended to the brief. <job dir>/STATUS ends as
# done or failed, so a waiter can poll it. Start it with start.sh so that a restart of the calling service
# does not kill the job.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
JOB=$(realpath -m "$2"); UPLOAD=${3:-}
INBOX=${INBOX:-$HOME/tmp/movies}
MODEL=${EDIT_MODEL:-claude-opus-5-5}
WINNING_PATTERN=${WINNING_PATTERN:-$HOME/obsidian/02_Contexts/Youtuber活動/メインチャンネル/YouTube勝ちパターン（正本）.md}
log() { printf '[run %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
mkdir -p "$JOB"
trap 'rc=$?; [[ $rc -eq 0 ]] && echo done > "$JOB/STATUS" || echo failed > "$JOB/STATUS"' EXIT
# Without this, bash runs the EXIT trap with $?=0 when a signal kills the script and reports done.
trap 'exit 143' TERM INT HUP

latest_in_inbox() {
  find "$INBOX" -maxdepth 1 -type f -iregex '.*\.\(mp4\|mkv\|mov\)' -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | head -1 | cut -d' ' -f2-
}

if [[ "$1" == latest ]]; then
  echo waiting > "$JOB/STATUS"
  log "wait for the newest recording in $INBOX to finish uploading"
  prev=-1; stable=0
  while :; do
    SOURCE=$(latest_in_inbox)
    if [[ -n "$SOURCE" ]] && ! compgen -G "$INBOX/*.partial" >/dev/null && ! compgen -G "$INBOX/*.part" >/dev/null; then
      size=$(stat -c %s "$SOURCE")
      if [[ "$size" == "$prev" ]]; then stable=$((stable + 20)); else stable=0; prev=$size; fi
      if (( stable >= 120 )) && ffprobe -v error -show_entries format=duration -of csv=p=0 "$SOURCE" >/dev/null 2>&1; then
        break
      fi
    fi
    sleep 20
  done
else
  SOURCE=$1
fi
SOURCE=$(realpath "$SOURCE")
log "source: $SOURCE"
echo running > "$JOB/STATUS"

if [[ -n "${DECK_SLUG:-}" && -z "${PRESENTATIONS_REPO:-}" ]]; then
  # The shared checkout may sit on someone's branch; capture the deck from a clean origin/main.
  PRESENTATIONS_REPO="$JOB/work/presentations-web"
  if [[ ! -d "$PRESENTATIONS_REPO" ]]; then
    (cd "$HOME/presentations-web" && git fetch -q origin && git worktree add -q --detach "$PRESENTATIONS_REPO" origin/main)
    (cd "$PRESENTATIONS_REPO" && npm ci --silent)
  fi
  export PRESENTATIONS_REPO
fi

t0=$(date +%s)
log "check that Gemini TTS (えびフライ's voice) works"
"$HERE/prepare.sh" "$SOURCE" "$JOB"
t1=$(date +%s)

mkdir -p "$JOB/context" "$JOB/tools"
ln -sfn "$REPO/assets" "$JOB/assets"
ln -sfn "$HERE/reference" "$JOB/reference"
[[ -f "$WINNING_PATTERN" ]] && cp "$WINNING_PATTERN" "$JOB/context/youtube-winning-pattern.md"
cp "$HERE/brief.md" "$JOB/BRIEF.md"
if [[ -s "$JOB/appendix.md" ]]; then cat "$JOB/appendix.md" >> "$JOB/BRIEF.md"; fi
cp "$HERE/check_thumbnail.py" "$HERE/ai_thumbnail.py" "$HERE/mvp_logo.py" "$HERE/check_silence.py" "$HERE/check_caption_gaps.py" "$HERE/check_stereo.py" "$HERE/check_ebifry.py" "$HERE/skin_tone.py" \
  "$HERE/editing-techniques.md" "$JOB/"
cp "$HERE/tools/ebifry_clip.py" "$HERE/tools/encode.sh" "$JOB/tools/"

# Colour before editing: exit 1 = yellow cast, 2 = no face or unreadable. Never stops the job; the agent reads the result.
log "skin tone of the recording"
python3 "$HERE/skin_tone.py" "$JOB/input/proxy.mp4" --sheet "$JOB/work/skin_tone.jpg" 2>"$JOB/work/skin_tone.err" \
  | tee "$JOB/work/skin_tone.txt" || true

log "agent edit with $MODEL"
cd "$JOB"
# tools/encode.sh (NVENC on ENCODE_HOST with CPU fallback) writes each host decision and every FALLBACK here.
export ENCODE_LOG="$JOB/run.log"
claude -p "Read BRIEF.md in the current directory and carry it out completely." \
  --model "$MODEL" --output-format stream-json --verbose \
  --permission-mode bypassPermissions > work/agent.jsonl 2> work/agent.stderr || log "agent exited non-zero"
t2=$(date +%s)

python3 "$HERE/usage_report.py" work/agent.jsonl > out/USAGE.md
python3 "$HERE/tts_guard.py" report "$JOB" || log "voice report could not run"
n_fallback=$(grep -c 'FALLBACK to local CPU' run.log 2>/dev/null || true)
[[ "${n_fallback:-0}" -gt 0 ]] && log "encode: $n_fallback encode(s) fell back to the local CPU (see FALLBACK lines above)"
[[ -s out/final.mp4 ]] || { log "no out/final.mp4 – stopping before upload"; exit 1; }
python3 "$HERE/check_stereo.py" out/final.mp4 || { log "audio is on one channel only – stopping before upload"; exit 1; }
python3 "$HERE/check_ebifry.py" "$JOB" || { log "too few えびフライ cameos – stopping before upload (add cameos and rerun the upload)"; exit 1; }
THUMB_SOURCE=()
[[ -s work/thumbnail_source.png ]] && THUMB_SOURCE=(--source work/thumbnail_source.png)
if [[ -s out/thumbnail.png ]] && ! python3 "$HERE/check_thumbnail.py" out/thumbnail.png "${THUMB_SOURCE[@]}"; then
  log "thumbnail hides the presenter's face – stopping before upload (fix out/thumbnail.png and rerun the upload)"
  exit 1
fi
# The frames and the recording show the embroidered MVP logo -> the thumbnail must show the real one too.
if [[ -s out/thumbnail.png ]] && ! python3 "$HERE/mvp_logo.py" check out/thumbnail.png; then
  log "thumbnail lost the real MVP logo – stopping before upload (python3 mvp_logo.py paste ..., then rerun the upload)"
  exit 1
fi

if [[ "$UPLOAD" != "--no-upload" ]]; then
  log "private upload"
  python3 "$HERE/upload_private.py" "$JOB"
fi
python3 "$HERE/tts_guard.py" announce "$JOB" || log "voice announcement could not run"
t3=$(date +%s)
printf '\n## Wall time\n\n| stage | seconds |\n|---|---|\n| prepare | %d |\n| agent | %d |\n| upload | %d |\n| total | %d |\n' \
  $((t1-t0)) $((t2-t1)) $((t3-t2)) $((t3-t0)) >> out/USAGE.md
log "done"; cat out/USAGE.md
