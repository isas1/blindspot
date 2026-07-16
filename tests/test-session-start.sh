#!/usr/bin/env bash
set -uo pipefail
#
# Behavioral tests for hooks/session-start.sh.
#
# The hook's contract (see its header): reminder-only, gated, and above all
# NEVER noisy — anything that goes wrong degrades to "no nudge this session"
# with a silent exit 0. Every test below runs the hook against a throwaway
# HOME so your real ~/.claude/blindspot is never touched.
#
# Exit 0 = all tests pass, 1 = one or more failures.

REPO="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="${REPO}/hooks/session-start.sh"
BASH_BIN="$(command -v bash)"
JQ_BIN="$(command -v jq || true)"

TMPROOT="$(mktemp -d)"
trap 'rm -rf "${TMPROOT}"' EXIT

pass=0
fail=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass + 1)); }
err() { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=$((fail + 1)); }
skip() { printf '  \033[33m-\033[0m %s (skipped: %s)\n' "$1" "$2"; }

# Run the hook with a clean environment (so ambient BLINDSPOT_* vars can't
# leak in), a given HOME, and optional extra KEY=VAL pairs. Captures stdout,
# stderr, and the exit code into OUT / ERR / RC.
RUN_PATH="${PATH}"
run_hook() {
  home="$1"; shift
  errf="${TMPROOT}/stderr"
  RC=0
  OUT="$(env -i HOME="${home}" PATH="${RUN_PATH}" "$@" "${BASH_BIN}" "${HOOK}" 2>"${errf}")" || RC=$?
  ERR="$(cat "${errf}")"
}

assert_exit0()     { if [ "${RC}" -eq 0 ]; then ok "$1: exit 0"; else err "$1: exit ${RC} (want 0)"; fi; }
assert_no_stdout() { if [ -z "${OUT}" ]; then ok "$1: no stdout"; else err "$1: unexpected stdout: ${OUT}"; fi; }
assert_no_stderr() { if [ -z "${ERR}" ]; then ok "$1: no stderr"; else err "$1: unexpected stderr: ${ERR}"; fi; }

assert_silent() { # label
  assert_exit0 "$1"
  assert_no_stdout "$1"
  assert_no_stderr "$1"
}

assert_nudge() { # label
  assert_exit0 "$1"
  case "${OUT}" in
    *additionalContext*/blindspot*) ok "$1: nudge emitted (mentions /blindspot)" ;;
    *) err "$1: expected a nudge, got: '${OUT}'" ;;
  esac
  assert_no_stderr "$1"
  if [ -n "${JQ_BIN}" ]; then
    if printf '%s' "${OUT}" | "${JQ_BIN}" -e \
        '.hookSpecificOutput | .hookEventName == "SessionStart" and (.additionalContext | length > 0)' \
        >/dev/null 2>&1; then
      ok "$1: output is valid SessionStart JSON"
    else
      err "$1: output is not valid SessionStart JSON: ${OUT}"
    fi
  fi
}

stamp_of() { cat "$1/.claude/blindspot/.last-nudge" 2>/dev/null || true; }

echo "Testing ${HOOK}"
echo

# --- 1. Fresh HOME: nudge fires, stamp is written ------------------------------
echo "fresh HOME:"
h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
run_hook "${h}"
assert_nudge "first run"
s="$(stamp_of "${h}")"
case "${s}" in
  ''|*[!0-9]*) err "first run: stamp missing or non-numeric ('${s}')" ;;
  *) ok "first run: numeric stamp written" ;;
esac
echo

# --- 2. Gate: an immediate second run is silent --------------------------------
echo "gate:"
run_hook "${h}"
assert_silent "second run within interval"
echo

# --- 3. Opt-out: BLINDSPOT_NUDGE=off is silent and touches nothing -------------
echo "opt-out:"
h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
run_hook "${h}" BLINDSPOT_NUDGE=off
assert_silent "BLINDSPOT_NUDGE=off"
if [ ! -e "${h}/.claude" ]; then
  ok "BLINDSPOT_NUDGE=off: no state created"
else
  err "BLINDSPOT_NUDGE=off: created ${h}/.claude"
fi
echo

# --- 4. Bad interval value: falls back to default instead of crashing ----------
echo "bad interval:"
h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
run_hook "${h}" BLINDSPOT_INTERVAL_HOURS=potato
assert_nudge "non-numeric interval, fresh HOME"
run_hook "${h}" BLINDSPOT_INTERVAL_HOURS=potato
assert_silent "non-numeric interval, within default interval"
echo

# --- 5. Corrupt stamp: treated as never-nudged, then repaired ------------------
echo "corrupt stamp:"
h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
mkdir -p "${h}/.claude/blindspot"
printf 'not-a-timestamp' > "${h}/.claude/blindspot/.last-nudge"
run_hook "${h}"
assert_nudge "corrupt stamp"
s="$(stamp_of "${h}")"
case "${s}" in
  ''|*[!0-9]*) err "corrupt stamp: not repaired ('${s}')" ;;
  *) ok "corrupt stamp: repaired to numeric" ;;
esac
echo

# --- 6. Future stamp (clock skew): silent, self-heals --------------------------
echo "future stamp:"
h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
mkdir -p "${h}/.claude/blindspot"
now="$(date +%s)"
printf '%s' "$((now + 864000))" > "${h}/.claude/blindspot/.last-nudge"
run_hook "${h}"
assert_silent "stamp 10 days in the future"
s="$(stamp_of "${h}")"
if [ -n "${s}" ] && [ "${s}" -le "$(date +%s)" ] 2>/dev/null; then
  ok "future stamp: reset to now"
else
  err "future stamp: not reset ('${s}')"
fi
echo

# --- 7. Interval math: old stamp nudges, recent stamp stays silent -------------
echo "interval math:"
h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
mkdir -p "${h}/.claude/blindspot"
now="$(date +%s)"
printf '%s' "$((now - 7200))" > "${h}/.claude/blindspot/.last-nudge"   # 2h ago
run_hook "${h}" BLINDSPOT_INTERVAL_HOURS=1
assert_nudge "stamp older than interval"
printf '%s' "$((now - 1800))" > "${h}/.claude/blindspot/.last-nudge"   # 30m ago
run_hook "${h}" BLINDSPOT_INTERVAL_HOURS=1
assert_silent "stamp newer than interval"
echo

# --- 8. Unwritable HOME: silent exit 0, never an error -------------------------
echo "unwritable HOME:"
if [ "$(id -u)" -eq 0 ]; then
  skip "unwritable HOME" "running as root, mode bits don't apply"
else
  h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
  chmod 555 "${h}"
  run_hook "${h}"
  assert_silent "read-only HOME"
  chmod 755 "${h}"
fi
echo

# --- 9. No jq on PATH: fallback still emits valid JSON -------------------------
echo "jq-less fallback:"
shim="$(mktemp -d "${TMPROOT}/shim.XXXXXX")"
shim_ok=1
for tool in date mkdir cat; do
  src="$(command -v "${tool}" || true)"
  if [ -n "${src}" ]; then ln -s "${src}" "${shim}/${tool}"; else shim_ok=0; fi
done
if [ "${shim_ok}" -eq 1 ]; then
  h="$(mktemp -d "${TMPROOT}/home.XXXXXX")"
  saved_path="${RUN_PATH}"
  RUN_PATH="${shim}"
  run_hook "${h}"
  RUN_PATH="${saved_path}"
  assert_exit0 "no jq"
  assert_no_stderr "no jq"
  if [ -n "${JQ_BIN}" ]; then
    if printf '%s' "${OUT}" | "${JQ_BIN}" -e \
        '.hookSpecificOutput | .hookEventName == "SessionStart" and (.additionalContext | length > 0)' \
        >/dev/null 2>&1; then
      ok "no jq: fallback output is valid SessionStart JSON"
    else
      err "no jq: fallback output is not valid JSON: ${OUT}"
    fi
  else
    case "${OUT}" in
      *additionalContext*) ok "no jq: fallback nudge emitted" ;;
      *) err "no jq: expected fallback nudge, got: '${OUT}'" ;;
    esac
  fi
else
  skip "jq-less fallback" "could not build tool shim"
fi
echo

# --- Summary -------------------------------------------------------------------
echo "----------------------------------------"
if [ "${fail}" -eq 0 ]; then
  printf '\033[32mPASS\033[0m — %d assertion(s)\n' "${pass}"
  exit 0
else
  printf '\033[31mFAIL\033[0m — %d failed, %d passed\n' "${fail}" "${pass}"
  exit 1
fi
