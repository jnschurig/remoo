#!/bin/sh
set -eu
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
NAME=${1:?usage: [SECS=600] [RENDERER=halfblock] long.sh name rom core [play options]}
ROM=${2:?rom}
CORE=${3:?core}
shift 3
mkdir -p .local/play-logs/13
OUT=$PWD/.local/play-logs/13/$NAME.log
TMP=$(mktemp -d)
trap 'rm -r "$TMP"' EXIT
rm -f "$OUT" "$OUT.session"
HOME=$TMP TEMUI_RUNTIME_DIR=$TMP/r zig-out/bin/temui play "$ROM" --core "$CORE" --no-config --saves.dir "$TMP/saves" \
  --renderer "${RENDERER:-halfblock}" --duration "${SECS:-600}" --log-file "$OUT" "$@"
rm -f "$OUT.session"
{
  echo "== $NAME"
  grep -oE '(opened|summary:) .*' "$OUT"
  grep 'info(play): stats:' "$OUT" | sed '1,10d;$d' | sed -E 's/.*audio ([0-9]+) ms.*/\1/' |
    awk '{ n++; s += $1; if (n == 1 || $1 < lo) lo = $1; if ($1 > hi) hi = $1; if (n <= 60) a += $1; if (n > 60) { b[n % 60] = $1 } }
    END { for (i in b) { t += b[i]; m++ } printf "delay after 10 s: %d to %d ms, mean %.1f; first minute %.1f, last minute %.1f\n", lo, hi, s / n, a / (n < 60 ? n : 60), m ? t / m : 0 }'
} | tee -a docs/bench/13-data/long.txt
