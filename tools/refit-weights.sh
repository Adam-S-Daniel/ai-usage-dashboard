#!/usr/bin/env bash
# The free re-fit of the tokens-to-meter weights, end to end: it reads the dashboard's own meter readings and logged
# calls, fits them with claude-plan-usage-estimator's kit/fit.py, and prints only numbers. It calls no model and spends
# no allowance. The Python it needs (numpy, scipy) is installed once into a .venv inside the estimator clone, pinned by
# that repo's requirements-dev.txt, and rebuilt only when that file changes.
#
#   AI_USAGE_KEY=<key part of the dashboard link> tools/refit-weights.sh --gist-id <id> [--estimator <clone>]
#   AI_USAGE_KEY=... tools/refit-weights.sh --gist <gist.json saved with gh api gists/<id>> [--estimator <clone>]
#   ... [--evals <skills-evals results folder>]   (default $EVALS_DIR; leaves eval runs' spans out of the fit)
#
# --estimator defaults to $ESTIMATOR_DIR, else ../claude-plan-usage-estimator beside this clone. The script never
# changes that clone's files or branch; only its .venv. Read the fitted ranges, not the point (see AGENTS.md,
# "Weights against the meter").
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
gist_id='' gist_file='' estimator="${ESTIMATOR_DIR:-$here/../claude-plan-usage-estimator}" evals="${EVALS_DIR:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --gist-id) gist_id=${2:?--gist-id needs a value}; shift 2 ;;
    --gist) gist_file=${2:?--gist needs a file}; shift 2 ;;
    --estimator) estimator=${2:?--estimator needs a path}; shift 2 ;;
    --evals) evals=${2:?--evals needs a folder}; shift 2 ;;
    *) echo "refit-weights: unknown argument $1" >&2; exit 2 ;;
  esac
done
if [ -z "$gist_id" ] && [ -z "$gist_file" ]; then echo 'refit-weights: give --gist-id <id> or --gist <file>' >&2; exit 2; fi
if [ -z "${AI_USAGE_KEY:-}" ]; then echo 'refit-weights: set AI_USAGE_KEY to the key part of the dashboard link' >&2; exit 2; fi
if [ ! -f "$estimator/kit/fit.py" ] || [ ! -f "$estimator/requirements-dev.txt" ]; then
  echo 'refit-weights: no claude-plan-usage-estimator clone found; pass --estimator <clone> or set ESTIMATOR_DIR' >&2; exit 2
fi
estimator=$(cd "$estimator" && pwd)

# The estimator's pinned Python, built once and again only when its requirements change.
venv="$estimator/.venv"
want=$(sha256sum "$estimator/requirements-dev.txt" | cut -d' ' -f1)
have=$(cat "$venv/.requirements.sha256" 2>/dev/null || true)
if [ ! -x "$venv/bin/python" ] || [ "$want" != "$have" ]; then
  echo 'refit-weights: building the estimator .venv from requirements-dev.txt' >&2
  python3 -m venv "$venv"
  "$venv/bin/python" -m pip install --quiet --disable-pip-version-check -r "$estimator/requirements-dev.txt"
  printf '%s\n' "$want" > "$venv/.requirements.sha256"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ -n "$gist_id" ]; then gh api "gists/$gist_id" > "$work/gist.json"; gist_file="$work/gist.json"; fi

echo '== export'
if [ -n "$evals" ] && [ ! -d "$evals" ]; then echo "refit-weights: no folder at --evals $evals" >&2; exit 2; fi
node "$here/tools/export-kit-run.mjs" --gist "$gist_file" --out "$work/run" ${evals:+--evals "$evals"}
echo '== fit'
"$venv/bin/python" "$estimator/kit/fit.py" "$work/run"
echo '== against the dashboard'
node "$here/tools/export-kit-run.mjs" --compare "$work/run/fit.json"
