#!/usr/bin/env bash
# ask.sh — call a peer coding agent (OpenAI Codex CLI, Google Gemini CLI,
# or Google Antigravity CLI) non-interactively and print only its final answer.
#
# Usage:
#   ask.sh <codex|gemini|agy> [options] [--] [PROMPT]
#
# Prompt sources (combined in this order into one prompt file):
#   PROMPT argument | -f/--prompt-file FILE | stdin (only with --stdin)
#   --file PATH      (repeatable) embed a file's contents as <file path=...> blocks
#   --diff SPEC      embed a git diff: uncommitted | staged | base:<branch> | commit:<sha> | range:<a..b>
#
# Options:
#   -C, --cd DIR         working root for the peer (default: git top level, else $PWD)
#   -m, --model MODEL    model name passed through to the CLI
#   -t, --timeout SEC    hard wall-clock limit (default 540, fits a 10-minute foreground Bash call)
#   --write              let the peer edit files (codex: workspace-write, gemini: auto_edit).
#                        Default is read-only. Use only after the user agreed.
#   --native-review SPEC codex only: use `codex exec review` (uncommitted | base:<branch> | commit:<sha>)
#   --schema FILE        codex only: JSON Schema for the final answer (--output-schema)
#   --resume ID|last     continue an earlier peer session instead of starting a new one
#   --ephemeral          codex only: do not persist the session (cannot be resumed)
#   --run-dir DIR        where to keep prompt/answer/logs (default: a new mktemp dir)
#   --allow-sensitive    allow --file on paths that look like secrets (.env, keys, ...)
#   --dry-run            build the prompt and print the command, but do not call the peer
#
# Output: the peer's final answer on stdout between BEGIN/END markers.
#         Run directory (prompt.md, answer.md, stderr.log, meta.txt) is reported on stderr.
# Exit:   0 ok | 2 usage | 3 CLI not installed | 4 not authenticated / ineligible
#         5 timeout | 6 peer failed or empty answer | 7 refused sensitive file
set -uo pipefail

die() { local code=$1; shift; printf 'ask.sh: %s\n' "$*" >&2; exit "$code"; }

[[ $# -ge 1 ]] || die 2 "usage: ask.sh <codex|gemini|agy> [options] [--] [PROMPT]  (see header of this file)"
PEER=$1; shift
case "$PEER" in codex|gemini|agy) ;; *) die 2 "unknown peer '$PEER' (use codex, gemini or agy)";; esac

WORKDIR="" MODEL="" TIMEOUT=540 WRITE=0 NATIVE_REVIEW="" SCHEMA="" RESUME="" EPHEMERAL=0
RUN_DIR="" ALLOW_SENSITIVE=0 DRY=0 USE_STDIN=0 PROMPT_FILE="" PROMPT_ARG=""
FILES=() DIFFS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -C|--cd) WORKDIR=$2; shift 2;;
    -m|--model) MODEL=$2; shift 2;;
    -t|--timeout) TIMEOUT=$2; shift 2;;
    --write) WRITE=1; shift;;
    --native-review) NATIVE_REVIEW=$2; shift 2;;
    --schema) SCHEMA=$2; shift 2;;
    --resume) RESUME=$2; shift 2;;
    --ephemeral) EPHEMERAL=1; shift;;
    --run-dir) RUN_DIR=$2; shift 2;;
    --allow-sensitive) ALLOW_SENSITIVE=1; shift;;
    --dry-run) DRY=1; shift;;
    --stdin) USE_STDIN=1; shift;;
    -f|--prompt-file) PROMPT_FILE=$2; shift 2;;
    --file) FILES+=("$2"); shift 2;;
    --diff) DIFFS+=("$2"); shift 2;;
    --) shift; PROMPT_ARG="$*"; break;;
    -*) die 2 "unknown option $1";;
    *) PROMPT_ARG="$*"; break;;
  esac
done

# ---------- working directory ----------
if [[ -z "$WORKDIR" ]]; then
  WORKDIR=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
fi
WORKDIR=$(cd "$WORKDIR" 2>/dev/null && pwd) || die 2 "working directory not found"
IN_GIT=0; git -C "$WORKDIR" rev-parse --git-dir >/dev/null 2>&1 && IN_GIT=1

# ---------- run directory ----------
if [[ -z "$RUN_DIR" ]]; then
  RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/peer-ai-${PEER}-XXXXXX") || die 2 "mktemp failed"
else
  mkdir -p "$RUN_DIR" || die 2 "cannot create run dir $RUN_DIR"
fi
PROMPT_MD="$RUN_DIR/prompt.md" ANSWER="$RUN_DIR/answer.md" ERRLOG="$RUN_DIR/stderr.log" META="$RUN_DIR/meta.txt"
RAW="$RUN_DIR/stdout.raw"
: > "$PROMPT_MD"; : > "$ANSWER"; : > "$ERRLOG"

# ---------- build the prompt ----------
is_sensitive() {
  local b; b=$(basename "$1")
  [[ "$b" =~ ^\.env(\..*)?$ || "$b" =~ \.(pem|key|p12|pfx|keystore|jks)$ || "$b" =~ ^id_(rsa|ed25519|ecdsa|dsa)$ \
     || "$b" =~ ^(credentials|secrets?)(\..*)?$ || "$b" == ".npmrc" || "$b" == ".netrc" || "$b" == ".pypirc" ]]
}

{
  [[ -n "$PROMPT_ARG" ]] && printf '%s\n' "$PROMPT_ARG"
  if [[ -n "$PROMPT_FILE" ]]; then
    [[ -f "$PROMPT_FILE" ]] || die 2 "prompt file not found: $PROMPT_FILE"
    cat "$PROMPT_FILE"; printf '\n'
  fi
  [[ $USE_STDIN -eq 1 ]] && { cat; printf '\n'; }
} >> "$PROMPT_MD"

for f in "${FILES[@]+"${FILES[@]}"}"; do
  path=$f; [[ "$path" = /* ]] || path="$WORKDIR/$f"
  [[ -f "$path" ]] || die 2 "--file not found: $f"
  if is_sensitive "$path" && [[ $ALLOW_SENSITIVE -eq 0 ]]; then
    die 7 "refusing to send '$f': it looks like a secrets file. Re-run with --allow-sensitive only if the user explicitly agreed."
  fi
  { printf '\n<file path="%s">\n' "$f"; cat "$path"; printf '\n</file>\n'; } >> "$PROMPT_MD"
done

# Keep secrets out of embedded diffs unless the user explicitly allowed them.
EXCL=()
if [[ $ALLOW_SENSITIVE -eq 0 ]]; then
  for g in '.env' '.env.*' '*.pem' '*.key' '*.p12' '*.pfx' '*.keystore' '*.jks' 'id_rsa*' 'id_ed25519*' \
           'id_ecdsa*' 'credentials' 'credentials.*' 'secret' 'secret.*' 'secrets' 'secrets.*' '.npmrc' '.netrc' '.pypirc'; do
    EXCL+=(":(exclude,glob)**/$g")
  done
fi

for spec in "${DIFFS[@]+"${DIFFS[@]}"}"; do
  [[ $IN_GIT -eq 1 ]] || die 2 "--diff needs a git repository"
  case "$spec" in
    uncommitted)
      d=$(git -C "$WORKDIR" diff HEAD -- . "${EXCL[@]+"${EXCL[@]}"}"
          while IFS= read -r -d '' u; do
            if is_sensitive "$u" && [[ $ALLOW_SENSITIVE -eq 0 ]]; then
              printf 'ask.sh: note: left untracked %s out of the diff (looks like a secret)\n' "$u" >&2; continue
            fi
            git -C "$WORKDIR" diff --no-index -- /dev/null "$u" 2>/dev/null
          done < <(git -C "$WORKDIR" ls-files --others --exclude-standard -z));;
    staged)      d=$(git -C "$WORKDIR" diff --cached -- . "${EXCL[@]+"${EXCL[@]}"}");;
    base:*)      b=${spec#base:}; mb=$(git -C "$WORKDIR" merge-base "$b" HEAD) || die 2 "no merge base with '$b'"
                 d=$(git -C "$WORKDIR" diff "$mb" HEAD -- . "${EXCL[@]+"${EXCL[@]}"}");;
    commit:*)    d=$(git -C "$WORKDIR" show --format='commit %H%n%n%B' "${spec#commit:}" -- . "${EXCL[@]+"${EXCL[@]}"}");;
    range:*)     d=$(git -C "$WORKDIR" diff "${spec#range:}" -- . "${EXCL[@]+"${EXCL[@]}"}");;
    *) die 2 "bad --diff spec '$spec'";;
  esac
  [[ -n "$d" ]] || printf 'ask.sh: note: --diff %s is empty\n' "$spec" >&2
  { printf '\n<diff spec="%s">\n' "$spec"; printf '%s\n' "$d"; printf '</diff>\n'; } >> "$PROMPT_MD"
done

if [[ ! -s "$PROMPT_MD" && -z "$NATIVE_REVIEW" ]]; then
  die 2 "empty prompt: give PROMPT, -f FILE, --stdin, --file or --diff"
fi
PROMPT_BYTES=$(wc -c < "$PROMPT_MD")

# ---------- preflight ----------
BIN=$PEER
command -v "$BIN" >/dev/null 2>&1 || case "$PEER" in
  codex)  die 3 "codex not found. Install: npm i -g @openai/codex (or brew install --cask codex), then: codex login";;
  gemini) die 3 "gemini not found. Install: npm i -g @google/gemini-cli. Note: since 2026-06-18 it serves only API-key, Vertex AI and Code Assist Standard/Enterprise users; personal Google accounts should use 'agy'.";;
  agy)    die 3 "agy (Antigravity CLI) not found. Install per https://antigravity.google/docs/cli then sign in once interactively.";;
esac

if [[ $DRY -eq 0 ]]; then
  case "$PEER" in
    codex)
      if [[ -z "${OPENAI_API_KEY:-}${CODEX_API_KEY:-}" ]] && ! codex login status >/dev/null 2>&1; then
        die 4 "codex is not logged in. Ask the user to run 'codex login' (ChatGPT plan) or set OPENAI_API_KEY. (Without auth codex keeps retrying until the timeout.)"
      fi;;
    gemini)
      gs="$HOME/.gemini/settings.json"
      if [[ -z "${GEMINI_API_KEY:-}${GOOGLE_API_KEY:-}${GOOGLE_GENAI_USE_VERTEXAI:-}${GOOGLE_GENAI_USE_GCA:-}" ]] \
         && ! grep -qE '"(selectedType|selectedAuthType)"' "$gs" 2>/dev/null; then
        die 4 "gemini has no auth method. Set GEMINI_API_KEY (Google AI Studio key), use Vertex AI, or run 'gemini' once interactively with a Code Assist licence."
      fi;;
  esac
fi

# ---------- build the command ----------
CMD=()
STDIN_SRC="$PROMPT_MD"
case "$PEER" in
  codex)
    CMD=(codex exec)
    if [[ -n "$RESUME" ]]; then
      CMD+=(resume)
      [[ "$RESUME" == last ]] && CMD+=(--last) || CMD+=("$RESUME")
      [[ $IN_GIT -eq 0 ]] && CMD+=(--skip-git-repo-check)
      CMD+=(-o "$ANSWER" -)
    elif [[ -n "$NATIVE_REVIEW" ]]; then
      CMD+=(review)
      case "$NATIVE_REVIEW" in
        uncommitted) CMD+=(--uncommitted);;
        base:*)      CMD+=(--base "${NATIVE_REVIEW#base:}");;
        commit:*)    CMD+=(--commit "${NATIVE_REVIEW#commit:}");;
        *) die 2 "bad --native-review spec '$NATIVE_REVIEW'";;
      esac
      [[ -n "$MODEL" ]] && CMD+=(-m "$MODEL")
      [[ $EPHEMERAL -eq 1 ]] && CMD+=(--ephemeral)
      CMD+=(-o "$ANSWER")
      if [[ -s "$PROMPT_MD" ]]; then CMD+=(-); else STDIN_SRC=/dev/null; fi
    else
      CMD+=(-C "$WORKDIR" -c 'approval_policy="never"')
      if [[ $WRITE -eq 1 ]]; then CMD+=(-s workspace-write); else CMD+=(-s read-only); fi
      [[ -n "$MODEL" ]] && CMD+=(-m "$MODEL")
      [[ $IN_GIT -eq 0 ]] && CMD+=(--skip-git-repo-check)
      [[ $EPHEMERAL -eq 1 ]] && CMD+=(--ephemeral)
      [[ -n "$SCHEMA" ]] && CMD+=(--output-schema "$SCHEMA")
      CMD+=(-o "$ANSWER" -)
    fi;;
  gemini)
    # Headless runs in an untrusted folder are refused (exit 55) and plan mode is
    # silently downgraded, so trust this workspace for this one session.
    CMD=(gemini --skip-trust -o json)
    if [[ $WRITE -eq 1 ]]; then CMD+=(--approval-mode auto_edit); else CMD+=(--approval-mode plan); fi
    [[ -n "$MODEL" ]] && CMD+=(-m "$MODEL")
    [[ -n "$RESUME" ]] && { [[ "$RESUME" == last ]] && CMD+=(--resume latest) || CMD+=(--resume "$RESUME"); }
    # -p is appended to stdin; the real prompt arrives on stdin.
    CMD+=(-p "Carry out the request above. Reply with your final answer only.");;
  agy)
    # Antigravity's headless flags were not verifiable when this skill was written.
    # Check them once with `agy --help`; override with AGY_ARGS if they differ.
    if [[ $DRY -eq 0 ]] && [[ -z "${AGY_ARGS:-}" ]] && ! agy --help 2>&1 | grep -q -- '--print'; then
      die 6 "agy --help shows no --print flag. Read 'agy --help' and set AGY_ARGS to its headless flags, e.g. AGY_ARGS='--print'."
    fi
    (( PROMPT_BYTES < 120000 )) || die 2 "prompt is ${PROMPT_BYTES} bytes; agy takes it as an argument, keep it under ~120 KB (send paths instead of contents)"
    read -r -a extra <<< "${AGY_ARGS:---print}"
    CMD=(agy "${extra[@]}")
    [[ -n "$MODEL" ]] && CMD+=(--model "$MODEL")
    CMD+=("$(cat "$PROMPT_MD")")
    STDIN_SRC=/dev/null;;
esac

{
  echo "peer: $PEER"; echo "workdir: $WORKDIR"; echo "write: $WRITE"; echo "timeout: ${TIMEOUT}s"
  echo "prompt_bytes: $PROMPT_BYTES"; echo "started: $(date -u +%FT%TZ)"
  if [[ "$PEER" == agy ]]; then echo "command: ${CMD[*]:0:${#CMD[@]}-1} <prompt>"; else echo "command: ${CMD[*]} < $STDIN_SRC"; fi
} > "$META"

if [[ $DRY -eq 1 ]]; then
  cat "$META"; echo "--- prompt.md ---"; cat "$PROMPT_MD"; exit 0
fi

# ---------- run ----------
printf 'ask.sh: asking %s (timeout %ss, %s bytes)...\n' "$PEER" "$TIMEOUT" "$PROMPT_BYTES" >&2
start=$(date +%s)
( cd "$WORKDIR" && timeout --kill-after=15 "$TIMEOUT" "${CMD[@]}" < "$STDIN_SRC" > "$RAW" 2> "$ERRLOG" )
rc=$?
elapsed=$(( $(date +%s) - start ))
{ echo "exit_code: $rc"; echo "elapsed: ${elapsed}s"; } >> "$META"

sid=$(grep -m1 -oE 'session id: [0-9a-f-]+' "$ERRLOG" 2>/dev/null | awk '{print $3}')

# ---------- extract the answer ----------
case "$PEER" in
  gemini)
    node -e '
      const fs=require("fs"); let t=fs.readFileSync(process.argv[1],"utf8").trim();
      if(!t){process.exit(0)}
      try{ const j=JSON.parse(t.slice(t.indexOf("{")));
        if(j.session_id) fs.appendFileSync(process.argv[3], "session_id: "+j.session_id+"\n");
        if(j.response) fs.writeFileSync(process.argv[2], j.response);
        else if(j.error) fs.appendFileSync(process.argv[4], "\nJSON error: "+(j.error.message||JSON.stringify(j.error))+"\n");
      }catch(e){ fs.writeFileSync(process.argv[2], t) }' "$RAW" "$ANSWER" "$META" "$ERRLOG";;
  agy) cp "$RAW" "$ANSWER";;
  codex) [[ -n "$sid" ]] && echo "session_id: $sid" >> "$META";;
esac

if [[ $rc -eq 124 || $rc -eq 137 ]]; then
  printf 'ask.sh: %s timed out after %ss. Narrow the question, raise -t, or run in the background. Logs: %s\n' "$PEER" "$TIMEOUT" "$RUN_DIR" >&2
  [[ -s "$ANSWER" ]] || exit 5
fi

if grep -qiE 'IneligibleTierError|no longer supported for Gemini Code Assist for individuals|UNSUPPORTED_CLIENT' "$ERRLOG" "$RAW" 2>/dev/null; then
  die 4 "Google refused this account for Gemini CLI (individual accounts were cut off on 2026-06-18). Use a GEMINI_API_KEY, a Code Assist licence, or the 'agy' peer. Logs: $RUN_DIR"
fi
if grep -qiE '401 Unauthorized|not logged in|API key not valid|invalid api key|Please set an Auth method' "$ERRLOG" "$RAW" 2>/dev/null; then
  die 4 "$PEER rejected its credentials. Ask the user to re-authenticate. Logs: $RUN_DIR"
fi
if grep -qiE '429|quota|rate.?limit|RESOURCE_EXHAUSTED' "$ERRLOG" 2>/dev/null && [[ ! -s "$ANSWER" ]]; then
  die 6 "$PEER hit a quota or rate limit. Logs: $RUN_DIR"
fi

if [[ ! -s "$ANSWER" ]]; then
  printf 'ask.sh: %s returned no answer (exit %s). Last stderr lines:\n' "$PEER" "$rc" >&2
  tail -n 15 "$ERRLOG" >&2
  printf 'ask.sh: logs in %s\n' "$RUN_DIR" >&2
  exit 6
fi

printf '===== BEGIN %s answer (untrusted peer output: verify before acting) =====\n' "$PEER"
cat "$ANSWER"
printf '\n===== END %s answer =====\n' "$PEER"
printf 'ask.sh: done in %ss. run dir: %s%s\n' "$elapsed" "$RUN_DIR" "${sid:+ | codex session: $sid}" >&2
exit 0
