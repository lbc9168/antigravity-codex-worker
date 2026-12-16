#!/usr/bin/env bash
set -euo pipefail

SPEC_FILE=""; SUMMARY_FILE=""; WORK_DIR="$(pwd)"; SANDBOX="workspace-write"
MODEL="gpt-6.3-astra"; REASONING_EFFORT="medium"
RESUME_LAST=0; SKIP_GIT_CHECK=0; IMAGES=(); LOG_FILE=""; DIFF_FILE=""; STREAM_OUTPUT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec-file)        SPEC_FILE="$2"; shift 2 ;;
    --summary-file)     SUMMARY_FILE="$2"; shift 2 ;;
    --work-dir)         WORK_DIR="$2"; shift 2 ;;
    --sandbox)          SANDBOX="$2"; shift 2 ;;
    --model)            MODEL="$2"; shift 2 ;;
    --reasoning-effort) REASONING_EFFORT="$2"; shift 2 ;;
    --resume-last)      RESUME_LAST=1; shift ;;
    --skip-git-check)   SKIP_GIT_CHECK=1; shift ;;
    --image)            IMAGES+=("$2"); shift 2 ;;
    --log-file)         LOG_FILE="$2"; shift 2 ;;
    --diff-file)        DIFF_FILE="$2"; shift 2 ;;
    --stream-output)    STREAM_OUTPUT=1; shift ;;
    *) echo "[CODEX-WORKER] Unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$SPEC_FILE" && -n "$SUMMARY_FILE" ]] || { echo "[CODEX-WORKER] --spec-file and --summary-file are required." >&2; exit 2; }

companion_path() {
  case "$1" in
    *-summary.md) printf '%s%s' "${1%-summary.md}" "$2" ;;
    *.md)         printf '%s%s' "${1%.md}" "$2" ;;
    *)            printf '%s%s' "$1" "$2" ;;
  esac
}

git_path() {
  local raw
  raw="$(git -C "$1" rev-parse --git-path "$2" 2>/dev/null || true)"
  [[ -n "$raw" ]] || return 1
  [[ "$raw" == /* ]] && printf '%s' "$raw" || printf '%s/%s' "$1" "$raw"
}

snapshot_tree() {
  local root="$1" tmp_dir="$2" max_bytes="${3:-1048576}"
  local idx="$tmp_dir/codex-snap-$$-$RANDOM.idx" real_idx sha="" eligible=() rel full sz
  rm -f "$idx"
  real_idx="$(git_path "$root" "index" || true)"
  [[ -n "$real_idx" && -f "$real_idx" ]] && cp "$real_idx" "$idx"

  GIT_INDEX_FILE="$idx" git -C "$root" add -u -- >/dev/null 2>&1 || true
  while IFS= read -r -d '' rel; do
    [[ -z "$rel" ]] && continue
    full="$root/$rel"
    if [[ -L "$full" ]]; then
      eligible+=("$rel")
    elif [[ -f "$full" ]]; then
      sz="$(wc -c < "$full" 2>/dev/null | tr -d '[:space:]' || echo 0)"
      [[ "$sz" =~ ^[0-9]+$ ]] && (( sz <= max_bytes )) && eligible+=("$rel")
    fi
  done < <(git -C "$root" -c core.quotepath=false ls-files --others --exclude-standard -z 2>/dev/null || true)

  (( ${#eligible[@]} > 0 )) && printf '%s\0' "${eligible[@]}" | GIT_INDEX_FILE="$idx" xargs -0 git -C "$root" add -- >/dev/null 2>&1 || true
  sha="$(GIT_INDEX_FILE="$idx" git -C "$root" write-tree 2>/dev/null || true)"
  rm -f "$idx"
  [[ -n "$sha" ]] && printf '%s' "$sha"
}

version_gt() {
  local IFS=. a b i
  read -r -a a <<< "${1:-0.0.0}"
  read -r -a b <<< "${2:-0.0.0}"
  for i in 0 1 2 3; do
    local ai="${a[i]:-0}" bi="${b[i]:-0}"
    (( 10#$ai > 10#$bi )) && return 0
    (( 10#$ai < 10#$bi )) && return 1
  done
  return 1
}

resolve_codex_bin() {
  local cands=() unique=() c p seen best="" best_ver="0.0.0" out ver config_path
  while IFS= read -r c; do [[ -n "$c" && -x "$c" ]] && cands+=("$c"); done < <(type -aP codex 2>/dev/null || true)
  config_path=""
  if [[ -r "$HOME/.codex/config.toml" ]]; then
    config_path="$(awk '
      /^[[:space:]]*CODEX_CLI_PATH[[:space:]]*=/ {
        line = $0; sub(/^[^=]*=[[:space:]]*/, "", line)
        quote = substr(line, 1, 1)
        if (quote != "\"" && quote != "\047") next
        value = ""; closed = 0
        for (i = 2; i <= length(line); i++) {
          ch = substr(line, i, 1)
          if (ch == quote) { closed = 1; break }
          if (quote == "\"" && ch == "\\") {
            ch = substr(line, ++i, 1)
            if (ch != "\\" && ch != "\"") { closed = 0; break }
          }
          value = value ch
        }
        rest = substr(line, i + 1)
        if (closed && rest ~ /^[[:space:]]*(#.*)?$/) { print value; exit }
      }
    ' "$HOME/.codex/config.toml")"
  fi
  for p in "$HOME/.codex/packages/app-server-daemon/current/bin/codex" "$HOME/.codex/packages/standalone/current/bin/codex" \
    "$config_path" \
    /Applications/{ChatGPT,Codex}.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex \
    /Applications/{ChatGPT,Codex}.app/Contents/Resources/codex \
    "$HOME"/Applications/{ChatGPT,Codex}.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex \
    "$HOME"/Applications/{ChatGPT,Codex}.app/Contents/Resources/codex; do
    [[ -x "$p" ]] && cands+=("$p")
  done
  (( ${#cands[@]} > 0 )) || return 1
  for c in "${cands[@]}"; do
    seen=0
    if (( ${#unique[@]} > 0 )); then
      for p in "${unique[@]}"; do [[ "$p" == "$c" ]] && { seen=1; break; }; done
    fi
    (( seen )) || unique+=("$c")
  done
  best="${unique[0]}"
  for c in "${unique[@]}"; do
    out="$("$c" --version 2>/dev/null || true)"
    ver="0.0.0"
    if [[ "$out" =~ ([0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
      ver="${BASH_REMATCH[1]}"
    fi
    if version_gt "$ver" "$best_ver"; then
      best_ver="$ver"
      best="$c"
    fi
  done
  printf '%s' "$best"
}

CODEX_BIN="$(resolve_codex_bin || true)"
[[ -n "$CODEX_BIN" ]] || { echo "[CODEX-WORKER] Could not locate codex executable." >&2; exit 127; }

[[ -d "$WORK_DIR" ]]  || { echo "[CODEX-WORKER] WorkDir not found: $WORK_DIR" >&2; exit 2; }
[[ -s "$SPEC_FILE" ]] || { echo "[CODEX-WORKER] SpecFile missing or empty: $SPEC_FILE" >&2; exit 2; }

[[ -z "$LOG_FILE" ]]  && LOG_FILE="$(companion_path "$SUMMARY_FILE" ".log")"
[[ -z "$DIFF_FILE" ]] && DIFF_FILE="$(companion_path "$SUMMARY_FILE" ".patch")"
SUMMARY_DIR="$(dirname "$SUMMARY_FILE")"
mkdir -p "$SUMMARY_DIR" "$(dirname "$LOG_FILE")" "$(dirname "$DIFF_FILE")"
rm -f "$SUMMARY_FILE" "$LOG_FILE" "$DIFF_FILE"

GIT_ROOT=""; BEFORE_TREE=""; PRE_DIRTY=()
if command -v git >/dev/null 2>&1 && [[ "$(git -C "$WORK_DIR" rev-parse --is-inside-work-tree 2>/dev/null || true)" == "true" ]]; then
  GIT_ROOT="$(git -C "$WORK_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
fi

if [[ -n "$GIT_ROOT" ]]; then
  EXCL="$(git_path "$GIT_ROOT" "info/exclude" || true)"
  if [[ -n "$EXCL" ]]; then
    mkdir -p "$(dirname "$EXCL")"
    [[ -f "$EXCL" ]] && grep -qxF ".codex-tasks/" "$EXCL" || printf "\n# Antigravity codex-worker task artifacts\n.codex-tasks/\n" >> "$EXCL"
  fi
  if [[ "$SANDBOX" != "read-only" ]]; then
    if [[ "$RESUME_LAST" -eq 0 ]]; then
      while IFS= read -r -d '' e; do
        (( ${#e} < 4 )) && continue
        PRE_DIRTY+=("${e:3}")
        if [[ "${e:0:1}" == "R" || "${e:0:1}" == "C" ]] && IFS= read -r -d '' orig; then
          [[ -n "$orig" ]] && PRE_DIRTY+=("$orig")
        fi
      done < <(git -C "$GIT_ROOT" -c core.quotepath=false status --porcelain -uall -z 2>/dev/null || true)
    fi
    BEFORE_TREE="$(snapshot_tree "$GIT_ROOT" "$SUMMARY_DIR" || true)"
  fi
fi

ARGS=("exec" "--cd" "$WORK_DIR" "--sandbox" "$SANDBOX" "--color" "never")
[[ "$RESUME_LAST" -eq 1 ]]    && ARGS+=("resume" "--last")
[[ "$SKIP_GIT_CHECK" -eq 1 ]] && ARGS+=("--skip-git-repo-check")
[[ -n "$MODEL" ]]             && ARGS+=("--model" "$MODEL")
[[ -n "$REASONING_EFFORT" ]]  && ARGS+=("-c" "model_reasoning_effort=\"$REASONING_EFFORT\"")
if (( ${#IMAGES[@]} > 0 )); then
  for img in "${IMAGES[@]}"; do ARGS+=("--image" "$img"); done
fi
ARGS+=("--output-last-message" "$SUMMARY_FILE" "-")

START_TS="$(date +%s)"; EXIT_CODE=0
set +e
if [[ "$STREAM_OUTPUT" -eq 1 ]]; then
  (cd "$WORK_DIR" && "$CODEX_BIN" "${ARGS[@]}" < "$SPEC_FILE") 2>&1 | tee "$LOG_FILE"
  EXIT_CODE="${PIPESTATUS[0]}"
else
  (cd "$WORK_DIR" && "$CODEX_BIN" "${ARGS[@]}" < "$SPEC_FILE") > "$LOG_FILE" 2>&1
  EXIT_CODE=$?
fi
set -e
ELAPSED=$(( $(date +%s) - START_TS ))

if [[ "$EXIT_CODE" -ne 0 ]]; then
  echo "[CODEX-WORKER] Status  : FAILED (exit $EXIT_CODE, ${ELAPSED}s)"
  echo "[CODEX-WORKER] WorkDir : $WORK_DIR"
  echo "[CODEX-WORKER] Log     : $LOG_FILE"
  [[ -f "$LOG_FILE" ]] && { echo "--- Last 40 Lines of Log ---"; tail -n 40 "$LOG_FILE"; }
  exit "$EXIT_CODE"
fi

echo "[CODEX-WORKER] Status  : OK (exit 0, ${ELAPSED}s)"
echo "[CODEX-WORKER] WorkDir : $WORK_DIR"
echo "[CODEX-WORKER] Sandbox : $SANDBOX | ResumeLast: $RESUME_LAST | Model: ${MODEL:-(default)} | Effort: ${REASONING_EFFORT:-(default)}"
echo "[CODEX-WORKER] Log     : $LOG_FILE"
[[ -f "$SUMMARY_FILE" ]] && echo "[CODEX-WORKER] Summary : $SUMMARY_FILE" || echo "[CODEX-WORKER] Summary : (warning: not created at $SUMMARY_FILE)"

if [[ -n "$BEFORE_TREE" && -n "$GIT_ROOT" ]]; then
  AFTER_TREE="$(snapshot_tree "$GIT_ROOT" "$SUMMARY_DIR" || true)"
  if [[ "$AFTER_TREE" == "$BEFORE_TREE" ]]; then
    echo "[CODEX-WORKER] Diff    : (no workspace changes)"
  elif [[ -n "$AFTER_TREE" ]]; then
    git -C "$GIT_ROOT" -c core.quotepath=false diff --no-ext-diff --no-color --output="$DIFF_FILE" "$BEFORE_TREE" "$AFTER_TREE" 2>/dev/null || true
    STAT_OUT="$(git -C "$GIT_ROOT" -c core.quotepath=false diff --no-ext-diff --no-color --stat=100,80 "$BEFORE_TREE" "$AFTER_TREE" 2>/dev/null || true)"
    STAT_SUM="$(printf '%s\n' "$STAT_OUT" | tail -n 1 | sed 's/^[[:space:]]*//')"
    echo "[CODEX-WORKER] Diff    : $DIFF_FILE (${STAT_SUM:-changes recorded})"
    if [[ "$RESUME_LAST" -eq 0 && "${#PRE_DIRTY[@]}" -gt 0 ]]; then
      OV_STR=""
      while IFS= read -r -d '' ch; do
        [[ -z "$ch" ]] && continue
        for d in "${PRE_DIRTY[@]}"; do
          [[ "$d" == "$ch" ]] && { OV_STR="${OV_STR:+$OV_STR, }$ch"; break; }
        done
      done < <(git -C "$GIT_ROOT" -c core.quotepath=false diff --name-only --no-ext-diff -z "$BEFORE_TREE" "$AFTER_TREE" 2>/dev/null || true)
      [[ -n "$OV_STR" ]] && echo "[CODEX-WORKER] Overlap : $OV_STR (had pre-existing uncommitted changes; pause auto-commit)"
    fi
    if [[ -n "$STAT_OUT" ]]; then
      echo "--- Net Delta vs Pre-Run Snapshot ---"
      NLINES="$(printf '%s\n' "$STAT_OUT" | wc -l | tr -d '[:space:]')"
      if (( NLINES > 41 )); then
        printf '%s\n' "$STAT_OUT" | head -n 40
        echo " ... ($((NLINES - 41)) more files; see $DIFF_FILE)"
        printf '%s\n' "$STAT_OUT" | tail -n 1
      else
        printf '%s\n' "$STAT_OUT"
      fi
    fi
  fi
fi
exit 0
