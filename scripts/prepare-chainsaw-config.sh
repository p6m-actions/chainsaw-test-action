#!/usr/bin/env bash
# Writes the chainsaw configuration the action runs with: a copy of the caller's,
# with a catch appended that runs scripts/collect-diagnostics.sh in catch mode.
#
#   prepare-chainsaw-config.sh <output path>
#
# A Configuration-level catch is added to every step of every test and runs at the
# end of a failed step, before the test's cleanup deletes what it applied. That is
# the last moment the test's namespace, its resources and its pods' logs exist.
#
# The base configuration is CHAINSAW_CONFIG when set. Otherwise it is .chainsaw.yaml
# in the working directory if one exists, because chainsaw itself loads that file
# when no --config is given and the action always passes --config now. Otherwise it
# is an empty v1alpha1 Configuration, which chainsaw fills with its defaults.
#
# Catches the caller already set are kept and run first. An apiVersion this script
# does not know fails the run rather than adding a field chainsaw would ignore.
# Needs mikefarah/yq v4, which GitHub-hosted runners have.
set -euo pipefail

out="${1:?usage: $0 <output path>}"
collect="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/collect-diagnostics.sh"

if ! grep -q 'mikefarah' <<< "$(yq --version 2>/dev/null)"; then
  echo "::error::The action needs mikefarah/yq v4 on PATH to add its diagnostics catch to the chainsaw configuration."
  exit 1
fi

base="${CHAINSAW_CONFIG:-}"
if [[ -z "$base" && -f .chainsaw.yaml ]]; then
  base=.chainsaw.yaml
  echo "No chainsaw-config given; using .chainsaw.yaml, as chainsaw would."
fi

if [[ -z "$base" ]]; then
  cat > "$out" <<'EOF'
apiVersion: chainsaw.kyverno.io/v1alpha1
kind: Configuration
metadata:
  name: chainsaw-test-action
spec: {}
EOF
else
  if [[ ! -f "$base" ]]; then
    echo "::error::chainsaw-config '$base' does not exist."
    exit 1
  fi
  # chainsaw refuses a file with more or fewer than one configuration.
  docs=$(yq ea '[select(. != null)] | length' "$base")
  if [[ "$docs" != 1 ]]; then
    echo "::error::chainsaw-config '$base' must hold exactly one YAML document; it holds $docs."
    exit 1
  fi
  cp "$base" "$out"
fi

api_version=$(yq '.apiVersion // ""' "$out")
kind=$(yq '.kind // ""' "$out")
if [[ "$kind" != Configuration ]]; then
  echo "::error::chainsaw-config '$base' has kind '$kind'; expected Configuration."
  exit 1
fi
case "$api_version" in
  chainsaw.kyverno.io/v1alpha1) catch_path='.spec.catch' ;;
  chainsaw.kyverno.io/v1alpha2) catch_path='.spec.error.catch' ;;
  *)
    echo "::error::chainsaw-config '${base:-<generated>}' has apiVersion '$api_version'. The action knows where a catch goes only in chainsaw.kyverno.io/v1alpha1 (spec.catch) and v1alpha2 (spec.error.catch)."
    exit 1
    ;;
esac

# compiler: jp on every binding, because a test or step may set CEL as its default
# compiler and these expressions are JMESPath. The timeout replaces chainsaw's exec
# default of 5s, which is too short to dump a namespace and its pods' logs.
COLLECT_CONTENT=$(printf 'bash %q catch' "$collect") yq -i "
  $catch_path = ($catch_path // []) + [{
    \"script\": {
      \"timeout\": \"3m\",
      \"env\": [
        {\"name\": \"CHAINSAW_TEST\", \"compiler\": \"jp\", \"value\": \"(\$test.metadata.name)\"},
        {\"name\": \"CHAINSAW_STEP\", \"compiler\": \"jp\", \"value\": \"(to_string(\$step.id))\"},
        {\"name\": \"CHAINSAW_SCENARIO\", \"compiler\": \"jp\", \"value\": \"(to_string(\$test.scenarioId))\"}
      ],
      \"content\": strenv(COLLECT_CONTENT)
    }
  }]
" "$out"

echo "chainsaw configuration with the diagnostics catch: $out"
