#!/usr/bin/env bash
# Checks the artifact of the action run against tests/catch, whose three tests fail
# on purpose: that each failure's diagnostics were collected before chainsaw's
# cleanup, kept apart from the others, and without Secrets or a kubeconfig.
#
#   tests/check-catch-artifact.sh <output dir or downloaded artifact>
#
# The Test workflow runs it on the action's output-dir. To check a CI run's artifact
# by hand:
#
#   gh run download <run id> -n chainsaw-catch-self-test-1 -D /tmp/catch-artifact
#   tests/check-catch-artifact.sh /tmp/catch-artifact
#
# Needs bash (3.2 or later), jq and mikefarah/yq v4. The names and markers it looks for are set in
# tests/catch/*/chainsaw-test.yaml and tests/configs/v1alpha2-caller-catch.yaml.
set -euo pipefail

fail() {
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::error::$*"; else echo "FAIL: $*" >&2; fi
  exit 1
}

# Check the tools first, so a missing one is named here rather than surfacing as a
# failed check. The Python yq shares the name but not the syntax, so ask for v4.
missing=()
command -v jq > /dev/null 2>&1 || missing+=("jq (https://jqlang.org)")
if ! grep -q 'mikefarah' <<< "$(yq --version 2>/dev/null)"; then
  missing+=("mikefarah/yq v4 (https://github.com/mikefarah/yq)")
fi
if (( ${#missing[@]} )); then
  for tool in "${missing[@]}"; do echo "Missing tool: $tool" >&2; done
  fail "$0 needs the tools above on PATH."
fi

OUT="${1:-}"
[[ -n "$OUT" && -d "$OUT" ]] || fail "usage: $0 <output dir>; '$OUT' is not a directory."
(cd "$OUT" && find . -type f | sort)

jq -e '[.tests[]? | select(.status == "failed") | .name] | sort == ["alpha", "beta", "gamma"]' \
  "$OUT/chainsaw-report.json" || fail "The report does not show alpha, beta and gamma failed."

for t in alpha beta; do
  # A read loop, not mapfile, so this also runs on macOS's bash 3.2.
  dirs=()
  while IFS= read -r dir; do dirs+=("$dir"); done < <(find "$OUT/failures/$t" -mindepth 1 -maxdepth 1 -type d)
  [[ ${#dirs[@]} == 1 && "${dirs[0]}" == */step-2 ]] \
    || fail "$t: expected one failure directory, failures/$t/step-2; found: ${dirs[*]:-none}."
  d="${dirs[0]}"
  ns=$(sed -n 's/^namespace: //p' "$d/info.txt")
  [[ "$ns" == chainsaw-* ]] || fail "$t: info.txt names namespace '$ns', not chainsaw's test namespace."

  yq -e '.items[] | select(.kind == "Deployment")' "$d/namespace.yaml" > /dev/null \
    || fail "$t: namespace.yaml holds no Deployment."
  # Beyond `kubectl get all`: the ConfigMap the test is about, and a ServiceAccount.
  yq -e '.items[] | select(.kind == "ConfigMap" and .metadata.name == "catch-proof")' "$d/namespace.yaml" > /dev/null \
    || fail "$t: namespace.yaml holds no catch-proof ConfigMap."
  yq -e '.items[] | select(.kind == "ServiceAccount")' "$d/namespace.yaml" > /dev/null \
    || fail "$t: namespace.yaml holds no ServiceAccount."
  if yq -e '.items[] | select(.kind == "Secret")' "$d/namespace.yaml" > /dev/null 2>&1; then
    fail "$t: namespace.yaml holds a Secret."
  fi

  # failure.txt is written after the run from chainsaw-report.json.
  grep -qxF 'step 2: fail-on-purpose (failed)' "$d/failure.txt" \
    || fail "$t: failure.txt does not name the failed step."
  grep -qxF 'operation 1 (assert) failed:' "$d/failure.txt" \
    || fail "$t: failure.txt does not name the failed operation."
  grep -qF "Invalid value: \"$t\": Expected value: \"never-true\"" "$d/failure.txt" \
    || fail "$t: failure.txt does not hold the assert's error."
  yq -e ".items[] | select(.metadata.name == \"catch-proof\" and .metadata.namespace == \"$ns\") | .data.test == \"$t\"" \
    "$d/resources/configmaps.yaml" > /dev/null \
    || fail "$t: the configmaps dump does not hold the test's ConfigMap."
  grep -q "^$ns\$" "$OUT/caller-catch-ran.txt" || fail "$t: the caller's own catch did not run."
done

# alpha's Secret existed for its whole failed step; namespace.yaml must still leave it out.
if grep -qF 'catch-proof-secret' "$OUT"/failures/alpha/step-2/namespace.yaml; then
  fail "alpha: the Secret's name is in namespace.yaml."
fi
# Plain and base64, as a Secret's data holds it.
if grep -rqF -e 'not-a-real-credential' -e 'bm90LWEtcmVhbC1jcmVkZW50aWFs' "$OUT"; then
  fail "alpha: the Secret's value is in the artifact."
fi

grep -qx 'catch-proof alpha' "$OUT"/failures/alpha/step-2/pod-logs/logger-*_logger.log \
  || fail "alpha: the pod log does not hold the marker."
grep -qx 'catch-proof beta' "$OUT"/failures/beta/step-2/pod-logs/crasher-*_crasher.previous.log \
  || fail "beta: the previous pod log does not hold the marker."
grep -qx 'restarted' "$OUT"/failures/beta/step-2/pod-logs/crasher-*_crasher.log \
  || fail "beta: the current pod log is not from the restarted container."

# gamma fails in a script; the report keeps only its exit status.
log="$OUT/chainsaw-output.log"
[[ -f "$log" ]] || fail "chainsaw-output.log is missing."
grep -qE '^[[:space:]]*gamma-stderr-42$' "$log" || fail "gamma: the script's stderr is not in chainsaw-output.log."
if grep -q $'\x1b' "$log"; then fail "chainsaw-output.log holds colour codes."; fi
[[ -d "$OUT/failures/gamma/step-1" ]] || fail "gamma: no failures/gamma/step-1."
grep -qxF 'its output: see chainsaw-output.log, searching for "gamma"' "$OUT/failures/gamma/step-1/failure.txt" \
  || fail "gamma: failure.txt does not point to chainsaw-output.log."

# After chainsaw exits its cleanup has run, so the ConfigMaps are gone: only the
# catch could have kept them.
[[ -f "$OUT/cluster/resources/configmaps.yaml" ]] || fail "The after-run configmaps dump is missing."
if yq -e '.items[] | select(.metadata.name == "catch-proof")' "$OUT/cluster/resources/configmaps.yaml" > /dev/null 2>&1; then
  fail "The after-run dump still holds catch-proof, so this run does not show cleanup happened."
fi

# Not `find | grep -q`: under pipefail, find can die of SIGPIPE when grep exits on
# its first match, and the pipeline then reports no match.
if [[ -n "$(find "$OUT" -iname '*kubeconfig*')" ]] || grep -rlq 'client-key-data' "$OUT"; then
  fail "A kubeconfig is in the output dir."
fi
echo "Each failure's namespace resources, pod logs and resource dumps were collected before cleanup."
