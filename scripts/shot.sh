#!/bin/bash
# Screenshot a running MacTree window via the in-app SIGUSR1 hook.
#   scripts/shot.sh [output.png] [pid]
# The app writes to $MACTREE_SHOT_PATH (set when launching) or /tmp/mactree-shot.png.
OUT="${1:-/tmp/mactree-shot.png}"
PID="${2:-$(pgrep -x MacTree | head -1)}"
SRC="${MACTREE_SHOT_PATH:-/tmp/mactree-shot.png}"
if [ -z "$PID" ]; then echo "MacTree not running"; exit 1; fi
rm -f "$SRC"
kill -USR1 "$PID"
for _ in $(seq 1 50); do [ -s "$SRC" ] && break; sleep 0.1; done
[ -s "$SRC" ] || { echo "no screenshot written to $SRC"; exit 1; }
if [ "$SRC" != "$OUT" ]; then cp "$SRC" "$OUT"; fi
echo "saved $OUT"
