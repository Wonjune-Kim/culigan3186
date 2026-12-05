#!/usr/bin/env bash
# council.sh — send the SAME prompt to several peers in parallel and print each answer.
#
# Usage:
#   council.sh [--peers codex,gemini] [ask.sh options...] [--] [PROMPT]
#
# Every option other than --peers is passed unchanged to ask.sh for each peer
# (so --diff, --file, -f, -t, -m ... all work; -m only makes sense with one peer).
# Peers that fail are reported and skipped; the exit code is 0 if at least one answered.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PEERS="codex,gemini"
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --peers) PEERS=$2; shift 2;;
    --stdin) echo "council.sh: --stdin is not supported (stdin cannot be shared); write the prompt to a file and use -f" >&2; exit 2;;
    *) ARGS+=("$1"); shift;;
  esac
done

BASE=$(mktemp -d "${TMPDIR:-/tmp}/peer-ai-council-XXXXXX") || exit 2
IFS=, read -r -a LIST <<< "$PEERS"
declare -A PID
for p in "${LIST[@]}"; do
  "$HERE/ask.sh" "$p" --run-dir "$BASE/$p" "${ARGS[@]+"${ARGS[@]}"}" > "$BASE/$p.out" 2> "$BASE/$p.err" < /dev/null &
  PID[$p]=$!
done

ok=0
for p in "${LIST[@]}"; do
  wait "${PID[$p]}"; rc=$?
  echo
  echo "############ $p (exit $rc) ############"
  if [[ $rc -eq 0 ]]; then
    cat "$BASE/$p.out"; ok=$((ok+1))
  else
    echo "[$p did not answer]"; tail -n 8 "$BASE/$p.err"
  fi
done
echo
echo "council.sh: $ok/${#LIST[@]} peers answered. Logs: $BASE" >&2
[[ $ok -gt 0 ]]
