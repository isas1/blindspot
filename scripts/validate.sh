#!/usr/bin/env bash
set -uo pipefail
#
# Lightweight, dependency-free validator for the blindspot plugin.
# Checks the things that silently break a plugin: skill frontmatter, name/dir
# match, description length, JSON validity, manifest consistency, hook wiring,
# script health, and the behavioral invariants shared by the three mirrors
# (SKILL.md + the two portable prompts).
# Exit 0 = all clear, 1 = one or more errors.
#
# jq and git are optional: checks that need them degrade to warnings.
# CI (.github/workflows/ci.yml) runs this on every push and pull request.

REPO="$(cd "$(dirname "$0")/.." && pwd)"
errors=0
warns=0

err()  { printf '  \033[31m✗\033[0m %s\n' "$1"; errors=$((errors + 1)); }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; warns=$((warns + 1)); }

have_jq=0
command -v jq >/dev/null 2>&1 && have_jq=1

echo "Validating blindspot plugin at ${REPO}"
echo

# --- Skills ------------------------------------------------------------------
echo "Skills:"
found_skill=0
while IFS= read -r -d '' skill_md; do
  found_skill=1
  dir="$(dirname "${skill_md}")"
  dirname_base="$(basename "${dir}")"

  # Extract YAML frontmatter (between the first two '---' lines).
  fm="$(awk 'NR==1 && $0=="---"{f=1; next} f && $0=="---"{exit} f{print}' "${skill_md}")"

  name="$(printf '%s\n' "${fm}" | sed -n 's/^name:[[:space:]]*//p' | head -1)"
  desc="$(printf '%s\n' "${fm}" | sed -n 's/^description:[[:space:]]*//p' | head -1)"

  if [ -z "${name}" ]; then
    err "${dirname_base}: missing 'name' in frontmatter"
  elif [ "${name}" != "${dirname_base}" ]; then
    err "${dirname_base}: frontmatter name '${name}' != directory name"
  else
    ok "${dirname_base}: name matches directory"
  fi

  if [ -z "${desc}" ]; then
    err "${dirname_base}: missing 'description' in frontmatter"
  else
    len="${#desc}"
    if [ "${len}" -gt 1024 ]; then
      err "${dirname_base}: description is ${len} chars (max 1024)"
    else
      ok "${dirname_base}: description ok (${len} chars)"
    fi
  fi

  # The blindspot skill is manual-only by design (see CLAUDE.md). Losing this
  # flag would let the mirror fire autonomously — never silently allow that.
  if [ "${dirname_base}" = "blindspot" ]; then
    dmi="$(printf '%s\n' "${fm}" | sed -n 's/^disable-model-invocation:[[:space:]]*//p' | head -1)"
    if [ "${dmi}" = "true" ]; then
      ok "${dirname_base}: disable-model-invocation: true (manual-only)"
    else
      err "${dirname_base}: frontmatter must keep 'disable-model-invocation: true' (manual-only by design; see CLAUDE.md)"
    fi
  fi
done < <(find "${REPO}/skills" -name SKILL.md -print0 2>/dev/null)
[ "${found_skill}" -eq 0 ] && err "no SKILL.md found under skills/"
echo

# --- JSON --------------------------------------------------------------------
echo "JSON:"
for j in ".claude-plugin/plugin.json" ".claude-plugin/marketplace.json" "hooks/hooks.json"; do
  path="${REPO}/${j}"
  if [ ! -f "${path}" ]; then
    err "${j}: missing"
  elif [ "${have_jq}" -eq 1 ]; then
    if jq empty "${path}" >/dev/null 2>&1; then
      ok "${j}: valid JSON"
    else
      err "${j}: invalid JSON"
    fi
  else
    warn "${j}: present (install jq to validate syntax)"
  fi
done
echo

# --- Manifest consistency ------------------------------------------------------
# The three JSON files and the changelog have to agree with each other; drift
# here breaks installs quietly (wrong name, dangling skills path, unwired hook).
echo "Manifests:"
plugin_json="${REPO}/.claude-plugin/plugin.json"
market_json="${REPO}/.claude-plugin/marketplace.json"
hooks_json="${REPO}/hooks/hooks.json"
if [ "${have_jq}" -eq 0 ]; then
  warn "manifest cross-checks skipped (install jq)"
elif [ ! -f "${plugin_json}" ]; then
  err "plugin.json: missing, cannot cross-check manifests"
else
  pname="$(jq -r '.name // empty' "${plugin_json}" 2>/dev/null)"
  pver="$(jq -r '.version // empty' "${plugin_json}" 2>/dev/null)"

  if [ -n "${pname}" ]; then
    ok "plugin.json: name '${pname}'"
  else
    err "plugin.json: missing 'name'"
  fi

  if printf '%s' "${pver}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    ok "plugin.json: version ${pver} (semver)"
  else
    err "plugin.json: version '${pver}' is not plain X.Y.Z"
  fi

  # 'skills' may point at a directory; if it does, that directory must exist.
  spath="$(jq -r 'if (.skills|type) == "string" then .skills else empty end' "${plugin_json}" 2>/dev/null)"
  if [ -n "${spath}" ]; then
    if [ -d "${REPO}/${spath#./}" ]; then
      ok "plugin.json: skills path '${spath}' exists"
    else
      err "plugin.json: skills path '${spath}' does not exist"
    fi
  fi

  if [ -f "${market_json}" ] && [ -n "${pname}" ]; then
    if jq -r '.plugins[]?.name // empty' "${market_json}" 2>/dev/null | grep -qx "${pname}"; then
      ok "marketplace.json: lists plugin '${pname}'"
    else
      err "marketplace.json: no plugin entry named '${pname}' (must match plugin.json)"
    fi
  fi

  # Version discipline: every released version needs a changelog entry.
  if [ -n "${pver}" ] && [ -f "${REPO}/CHANGELOG.md" ]; then
    if grep -qF "[${pver}]" "${REPO}/CHANGELOG.md"; then
      ok "CHANGELOG.md: has an entry for ${pver}"
    else
      err "CHANGELOG.md: no entry for version ${pver} (add one or fix plugin.json)"
    fi
  fi
fi
echo

# --- Portable prompts ----------------------------------------------------------
# The portable versions must exist, fit their platform budgets, and stay
# behaviorally in sync with the skill (CLAUDE.md: same evidence rules, same
# strain tier, same hard stop). The greps below are tripwires, not guarantees —
# re-read the sections by hand after any edit.
# The budgets: full prompt <= 8000 chars (Custom GPT instructions field),
# compact card <= 1600 chars (small custom-instruction fields).
# Budgets are measured in BYTES (wc -c) on purpose: bytes are a strict upper
# bound on characters, so the check can fail early but never pass a file that
# is too big — and unlike `wc -m`, the result doesn't change with locale
# (under LC_ALL=C, wc -m silently counts bytes anyway).
echo "Portable:"
check_invariants() {
  f="$1"; label="$2"
  if grep -qi 'overrides everything' "${f}" && grep -qi 'crisis line' "${f}"; then
    ok "${label}: self-harm hard-stop invariant present"
  else
    err "${label}: missing self-harm hard-stop invariant ('overrides everything' + 'crisis line')"
  fi
  if grep -qi 'strain' "${f}"; then
    ok "${label}: strain tier present"
  else
    err "${label}: strain tier missing ('strain' not found)"
  fi
  if grep -q 'EVIDENCE' "${f}" && grep -q 'READ' "${f}"; then
    ok "${label}: EVIDENCE/READ discipline present"
  else
    err "${label}: EVIDENCE/READ discipline missing"
  fi
  if grep -q 'REJECTED' "${f}"; then
    ok "${label}: REJECTED calibration field present"
  else
    err "${label}: REJECTED calibration field missing"
  fi
}

full="${REPO}/portable/blindspot-prompt.md"
compact="${REPO}/portable/blindspot-compact.md"

if [ ! -f "${full}" ]; then
  err "portable/blindspot-prompt.md: missing"
else
  size=$(wc -c < "${full}" | tr -d ' ')
  if [ "${size}" -gt 8000 ]; then
    err "portable/blindspot-prompt.md: ${size} chars (budget 8000 — Custom GPT limit)"
  else
    ok "portable/blindspot-prompt.md: ${size} chars (budget 8000)"
  fi
  check_invariants "${full}" "portable/blindspot-prompt.md"
fi

if [ ! -f "${compact}" ]; then
  err "portable/blindspot-compact.md: missing"
else
  size=$(wc -c < "${compact}" | tr -d ' ')
  if [ "${size}" -gt 1600 ]; then
    err "portable/blindspot-compact.md: ${size} chars (budget 1600)"
  else
    ok "portable/blindspot-compact.md: ${size} chars (budget 1600)"
  fi
  check_invariants "${compact}" "portable/blindspot-compact.md"
fi

skill_md="${REPO}/skills/blindspot/SKILL.md"
[ -f "${skill_md}" ] && check_invariants "${skill_md}" "skills/blindspot/SKILL.md"
echo

# --- Hook --------------------------------------------------------------------
echo "Hook:"
hook="${REPO}/hooks/session-start.sh"
if [ ! -f "${hook}" ]; then
  err "hooks/session-start.sh: missing"
else
  ok "hooks/session-start.sh: present"
fi

# hooks.json must actually wire the script, and via ${CLAUDE_PLUGIN_ROOT} —
# the install dir is replaced on every update, so a hardcoded path breaks.
if [ "${have_jq}" -eq 1 ] && [ -f "${hooks_json}" ]; then
  cmds="$(jq -r '.hooks.SessionStart[]?.hooks[]?.command // empty' "${hooks_json}" 2>/dev/null)"
  if printf '%s' "${cmds}" | grep -q 'session-start\.sh'; then
    ok "hooks.json: SessionStart wires session-start.sh"
  else
    err "hooks.json: SessionStart does not reference session-start.sh"
  fi
  if printf '%s' "${cmds}" | grep -q 'CLAUDE_PLUGIN_ROOT'; then
    ok "hooks.json: command resolves via \${CLAUDE_PLUGIN_ROOT}"
  else
    err "hooks.json: command must use \${CLAUDE_PLUGIN_ROOT} (install dir moves on update)"
  fi
elif [ -f "${hooks_json}" ]; then
  warn "hooks.json: wiring not checked (install jq)"
fi
echo

# --- Scripts -----------------------------------------------------------------
# Every shell script must parse, and must be executable both on disk and in
# the git index — a 100644 index mode ships a broken plugin even when the
# local file happens to be +x.
echo "Scripts:"
have_git=0
if command -v git >/dev/null 2>&1 && git -C "${REPO}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  have_git=1
fi

# No sort in this pipeline on purpose: a flag BSD/GNU disagree on (e.g.
# `sort -z`) would fail inside the process substitution, which pipefail can't
# see — the loop would silently run zero times and this section would "pass"
# having checked nothing. found_script guards the same failure from find.
found_script=0
while IFS= read -r -d '' sh; do
  found_script=1
  rel="${sh#"${REPO}"/}"

  if bash -n "${sh}" 2>/dev/null; then
    ok "${rel}: syntax ok (bash -n)"
  else
    err "${rel}: syntax error (bash -n)"
  fi

  if [ -x "${sh}" ]; then
    ok "${rel}: executable"
  else
    warn "${rel}: not executable (run: chmod +x ${rel})"
  fi

  if [ "${have_git}" -eq 1 ]; then
    mode="$(git -C "${REPO}" ls-files -s -- "${rel}" 2>/dev/null | awk '{print $1; exit}')"
    if [ -z "${mode}" ]; then
      warn "${rel}: not tracked by git yet (index mode unchecked)"
    elif [ "${mode}" = "100755" ]; then
      ok "${rel}: git index mode 100755"
    else
      err "${rel}: git index mode ${mode} (run: git update-index --chmod=+x ${rel})"
    fi
  fi
done < <(find "${REPO}" -name '*.sh' -not -path '*/.git/*' -print0 2>/dev/null)
[ "${found_script}" -eq 0 ] && err "no shell scripts found — the section above checked nothing (find failed?)"
echo

# --- Summary -----------------------------------------------------------------
echo "----------------------------------------"
if [ "${errors}" -eq 0 ]; then
  printf '\033[32mPASS\033[0m — %d warning(s)\n' "${warns}"
  exit 0
else
  printf '\033[31mFAIL\033[0m — %d error(s), %d warning(s)\n' "${errors}" "${warns}"
  exit 1
fi
