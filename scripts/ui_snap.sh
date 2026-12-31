#!/bin/bash
# Launches build/MacTree.app on a folder, drives it through debug actions and captures screenshots.
#   scripts/ui_snap.sh <outdir> <scan-path> "<name>|<actions;separated>" ...
# actions are the debug actions understood by main.swift (theme:dark, tab:1, filterbar:1, filter:*.dylib, key:cmd+1, menu:Expand All …)
set -u
OUT="$1"; SCAN="$2"; shift 2
mkdir -p "$OUT"
export MACTREE_HEADLESS=1 MACTREE_SHOT_PATH="$OUT/_shot.png" MACTREE_DEBUG_ACTION_FILE="$OUT/_actions.txt"
"$(dirname "$0")/../build/MacTree.app/Contents/MacOS/MacTree" "$SCAN" > "$OUT/run.log" 2>&1 &
PID=$!
sleep 7
for spec in "$@"; do
  IFS='|' read -r name actions wait <<< "$spec"
  if [ -n "${actions:-}" ]; then
    echo "$actions" | tr ';' '\n' > "$MACTREE_DEBUG_ACTION_FILE"
    kill -USR2 $PID; sleep "${wait:-1.5}"
  fi
  rm -f "$MACTREE_SHOT_PATH"; kill -USR1 $PID
  for i in $(seq 1 50); do [ -s "$MACTREE_SHOT_PATH" ] && break; sleep 0.1; done
  sleep 0.2; cp "$MACTREE_SHOT_PATH" "$OUT/$name.png" 2>/dev/null && echo "captured $name" || echo "FAILED $name"
done
kill $PID 2>/dev/null; sleep 0.5
echo "alive-after-kill: $(ps -p $PID >/dev/null && echo yes || echo no)"
