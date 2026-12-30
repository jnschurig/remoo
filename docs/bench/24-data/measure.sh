#!/bin/sh
name=$1 cw=$2 ch=$3 secs=$4 out=$5
shift 5
cd "$(dirname "$0")/../../.." || exit 1
mkdir -p "$out"
rm -f "$out/$name.done"
tries=0
while :; do
  stty size > "$out/$name.size"
  read -r rows cols < "$out/$name.size"
  [ "$((cols * cw))" -ge 2900 ] && [ "$((rows * ch))" -ge 1900 ] && break
  tries=$((tries + 1))
  if [ "$tries" -ge 20 ]; then
    echo "window too small: ${cols}x$rows cells" | tee "$out/$name.done"
    exit 1
  fi
  sleep 0.5
done
sleep 2
run() {
  route=$1 filter=$2 box=$3
  shift 3
  zig-out/bin/temui-bench live --aspect 1.306 --duration "$secs" --transport "$route" --filter "$filter" \
    --log-file "$out/$name.log" --out "$out/$name-$route-$filter-$box.jsonl" "$@"
}
for route in "$@"; do
  for filter in smooth sharp; do
    run "$route" "$filter" 1080p --cells "$((1920 / cw))x$((1080 / ch))"
    run "$route" "$filter" 1440p --cells "$((2560 / cw))x$((1440 / ch))"
    run "$route" "$filter" full
  done
done
touch "$out/$name.done"
