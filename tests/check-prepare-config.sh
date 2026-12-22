#!/usr/bin/env bash
# Checks how scripts/prepare-chainsaw-config.sh builds the chainsaw configuration,
# without a cluster: the caller's catch is kept and runs first, the action's catch
# goes where each apiVersion reads it, .chainsaw.yaml is the base when no config is
# given, and an unknown apiVersion is refused.
#
#   tests/check-prepare-config.sh
#
# Runs from any directory. Needs bash (3.2 or later) and mikefarah/yq v4.
set -euo pipefail

fail() {
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::error::$*"; else echo "FAIL: $*" >&2; fi
  exit 1
}

# Check the tools first, so a missing one is named here rather than surfacing as a
# failed check. The Python yq shares the name but not the syntax, so ask for v4.
missing=()
if ! grep -q 'mikefarah' <<< "$(yq --version 2>/dev/null)"; then
  missing+=("mikefarah/yq v4 (https://github.com/mikefarah/yq)")
fi
if (( ${#missing[@]} )); then
  for tool in "${missing[@]}"; do echo "Missing tool: $tool" >&2; done
  fail "$0 needs the tools above on PATH."
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
prepare="$root/scripts/prepare-chainsaw-config.sh"
configs="$root/tests/configs"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
out="$work/config.yaml"

check() { yq -e "$1" "$out" > /dev/null || { cat "$out"; fail "$2"; }; }

CHAINSAW_CONFIG="$configs/v1alpha1-caller-catch.yaml" bash "$prepare" "$out"
check '.spec.catch | length == 2' "v1alpha1: expected the caller's catch and the action's under spec.catch."
check '.spec.catch[0].script.content | test("caller-catch-ran")' "v1alpha1: the caller's catch is not first."
check '.spec.catch[1].script.content | test("collect-diagnostics[.]sh catch$")' "v1alpha1: the action's catch is not last."

CHAINSAW_CONFIG="$configs/v1alpha2-caller-catch.yaml" bash "$prepare" "$out"
check '.spec.error.catch | length == 2' "v1alpha2: expected the caller's catch and the action's under spec.error.catch."
check '.spec.error.catch[0].script.content | test("caller-catch-ran")' "v1alpha2: the caller's catch is not first."
check 'has("spec") and (.spec | has("catch") | not)' "v1alpha2: spec.catch was set, which v1alpha2 ignores."

# An empty working directory, so a .chainsaw.yaml where this is run from is not picked up.
mkdir "$work/empty"
(cd "$work/empty" && CHAINSAW_CONFIG='' bash "$prepare" "$out")
check '.apiVersion == "chainsaw.kyverno.io/v1alpha1" and (.spec.catch | length == 1)' \
  "No config: expected an empty v1alpha1 Configuration plus the action's catch."

# chainsaw loads .chainsaw.yaml from the working directory when given no --config.
mkdir "$work/default-file"
cp "$configs/v1alpha2-caller-catch.yaml" "$work/default-file/.chainsaw.yaml"
(cd "$work/default-file" && CHAINSAW_CONFIG='' bash "$prepare" "$out")
check '.spec.error.catch | length == 2' "No config with .chainsaw.yaml present: expected .chainsaw.yaml as the base."

# The refusal prints its own ::error::, rewritten here so a passing run shows no error.
if CHAINSAW_CONFIG="$configs/unknown-version.yaml" bash "$prepare" "$work/unknown.yaml" > "$work/unknown.log" 2>&1; then
  cat "$work/unknown.log"
  fail "An unknown apiVersion was accepted."
fi
sed 's/^::error::/expected error: /' "$work/unknown.log"
grep -q "has apiVersion 'chainsaw.kyverno.io/v1beta1'" "$work/unknown.log" \
  || fail "An unknown apiVersion failed, but not at the apiVersion check."

echo "The chainsaw configuration is built as expected."
