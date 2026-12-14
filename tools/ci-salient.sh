#!/usr/bin/env bash
# Whether a CI job has anything to test: prints run=true or run=false for $GITHUB_OUTPUT.
# Usage: tools/ci-salient.sh <node-test|pester> <base sha> <head sha>
# Any comparison it cannot make for certain (a sha that is not 40 hex, a commit not in the clone, a failed diff)
# prints run=true: the required check then tests rather than passing untested. An unknown job name exits 2.
# Each job's salient paths are listed in AGENTS.md, "CI salient paths"; keep that table in step with the lists below.
set -euo pipefail

job="${1:-}"
base="${2:-}"
head="${3:-}"

salient() {
  case "$job" in
    node-test)
      case "$1" in
        index.html|week.html|vendor/*|tests/*|tools/*|docs/ports/*|collector/timeline-weights.json|collector/AiUsage.psm1|collector/Timeline.psm1|.github/workflows/ci.yml|.github/workflows/actions.lock) return 0 ;;
      esac ;;
    pester)
      case "$1" in
        collector/AiUsage.psm1|collector/Timeline.psm1|collector/timeline-weights.json|collector/tests/*|tests/fixtures/*|docs/ports/*|tools/fill-sealed-evals.ps1|tools/ci-salient.sh|.github/workflows/*|.github/actions/*) return 0 ;;
      esac ;;
  esac
  return 1
}

case "$job" in
  node-test|pester) ;;
  *) echo "ci-salient: unknown job '$job'" >&2; exit 2 ;;
esac

run=true
if [[ "$base" =~ ^[0-9a-f]{40}$ && "$head" =~ ^[0-9a-f]{40}$ ]] &&
   git cat-file -e "$base^{commit}" 2>/dev/null &&
   git cat-file -e "$head^{commit}" 2>/dev/null; then
  changed="$(mktemp)"
  trap 'rm -f "$changed"' EXIT
  if git diff --no-renames --name-only -z "$base" "$head" > "$changed"; then
    run=false
    while IFS= read -r -d '' path; do
      if salient "$path"; then run=true; break; fi
    done < "$changed"
  fi
fi
printf 'run=%s\n' "$run"
