#!/bin/sh
set -eu
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
OUT=${1:?usage: [BUFFERS=..] [PERIODS=..] [PRESSES=..] [JOBS=..] [BUSY=processes] sweep.sh out.jsonl}
TMP=$(mktemp -d)
HOGS=
cleanup() {
  for pid in $HOGS; do kill "$pid" 2>/dev/null || true; done
  rm -r "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

i=0
while [ "$i" -lt "${BUSY:-0}" ]; do
  yes >/dev/null &
  HOGS="$HOGS $!"
  i=$((i + 1))
done

for period in ${PERIODS:-3 5 10}; do
  for buffer in ${BUFFERS:-2 4 6 8 12 16}; do echo "$buffer $period"; done
done | xargs -P "${JOBS:-6}" -L 1 sh -c '
  zig-out/bin/temui-bench delay --audio on --buffer-ms "$3" --period-ms "$4" --rounds 1 --presses "$1" \
    --log-file "$2/$3-$4.log" --out "$2/$3-$4.jsonl" >/dev/null
' sh "${PRESSES:-300}" "$TMP"

cat "$TMP"/*.jsonl | jq -s -c --argjson busy "${BUSY:-0}" --argjson jobs "${JOBS:-6}" \
  'sort_by(.period_ms, .buffer_ms)[] | . + {busy: $busy, jobs: $jobs}' >"$OUT"
printf '%6s %6s | %7s %9s %8s | %8s %6s | %8s %8s\n' buffer period seconds underruns restarts sound_ms max key_med key_p95
jq -r '[.buffer_ms, .sound.device_period_ms, .sound.settled.seconds, .sound.settled.underruns, .sound.settled.restarts,
  .sound.delay_mean_ms, .sound.delay_max_ms, .median_ms, .p95_ms] | @tsv' "$OUT" |
  awk '{ printf "%6d %6.1f | %7d %9d %8d | %8.1f %6d | %8.2f %8.2f\n", $1, $2, $3, $4, $5, $6, $7, $8, $9 }'
