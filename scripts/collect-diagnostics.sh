#!/usr/bin/env bash
# Functions are called indirectly, as "collect_$mode" at the end.
# shellcheck disable=SC2329
# Collects cluster diagnostics into OUTPUT_DIR. Two modes:
#
#   catch  Run by chainsaw, from the catch that scripts/prepare-chainsaw-config.sh
#          adds to the configuration, at the end of a failed step and before the
#          test's cleanup deletes what it applied. Writes to its own directory per
#          failure, failures/<test>/step-<n>, holding the test namespace's
#          resources (every listable namespaced type except Secrets) and every
#          pod's logs, plus the log-workloads logs and the diagnostic-resources
#          dumps as they were at that moment.
#   after  Run by the action once chainsaw has exited, whatever the outcome.
#          Writes cluster/: nodes, pods and events cluster-wide, plus the
#          log-workloads logs and diagnostic-resources dumps. By then chainsaw has
#          deleted every test's resources and namespace, so this mode can only see
#          what outlives the tests, and failures outside any step. It also writes
#          failures/<test>/step-<n>/failure.txt from chainsaw's JSON report, which
#          chainsaw only writes once every test has finished: the step's name and
#          each failed operation's type and error, next to the evidence. Where the
#          error is only a script's exit status, it points to chainsaw-output.log,
#          which the action writes from chainsaw's own output.
#
# Environment:
#   OUTPUT_DIR            Required. The directory the action uploads.
#   KUBECONFIG            The cluster. In catch mode chainsaw sets its own.
#   DIAGNOSTIC_RESOURCES  The diagnostic-resources input.
#   LOG_WORKLOADS         The log-workloads input.
#   LOG_TAIL              The log-tail input.
#   NAMESPACE             Catch mode: the test's namespace, set by chainsaw.
#   CHAINSAW_TEST, CHAINSAW_STEP, CHAINSAW_SCENARIO
#                         Catch mode: test name, step number and scenario number,
#                         from the catch's env bindings.
#
# Diagnostics are best effort: a command that fails writes its error into the file
# it was meant to fill, and the script always exits 0. A failing catch would add a
# second error to a test that has already failed and hide nothing new.
set -uo pipefail

mode="${1:-}"
if [[ "$mode" != catch && "$mode" != after ]]; then
  echo "usage: $0 catch|after" >&2
  exit 0
fi
if [[ -z "${OUTPUT_DIR:-}" ]]; then
  echo "::warning::OUTPUT_DIR is not set; skipping diagnostics."
  exit 0
fi

# Check the tools up front. Diagnostics stay best effort: a missing tool is named
# once, as a warning, and in a skipped.txt where its output would have gone, so an
# empty spot in the artifact is not read as "nothing there". Only the parts that
# need the tool are skipped.
have() { command -v "$1" > /dev/null 2>&1; }
for tool in kubectl jq; do
  have "$tool" || echo "::warning::collect-diagnostics.sh: $tool is not on PATH; diagnostics that need it are skipped."
done
# Writes $2/skipped.txt saying $1 was missing and what that left out.
skipped() { mkdir -p "$2" && echo "Skipped: $1 is not on PATH, so $3" > "$2/skipped.txt"; }

# Always pass --tail so log-tail applies; kubectl's default varies by mode (10 lines with -l).
tail="${LOG_TAIL:--1}"
[[ -n "$tail" ]] || tail=-1

# Trim whitespace; return 1 for blank and comment lines.
clean_line() {
  [[ $1 =~ ^[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] || return 1
  [[ ${BASH_REMATCH[1]} == \#* ]] && return 1
  printf '%s' "${BASH_REMATCH[1]}"
}
safe_name() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }

# diagnostic-resources: each line goes to `kubectl get <line> -A -o yaml`, one file per line.
dump_resources() {
  local dir="$1" raw types
  mkdir -p "$dir"
  while IFS= read -r raw; do
    types=$(clean_line "$raw") || continue
    kubectl get "$types" -A -o yaml > "$dir/$(safe_name "$types").yaml" 2>&1
  done <<< "${DIAGNOSTIC_RESOURCES:-}"
}

# log-workloads: <namespace>/<kind>/<name>, logs from every pod of the workload.
workload_logs() {
  local dir="$1" raw target ns kind name extra out
  mkdir -p "$dir"
  while IFS= read -r raw; do
    target=$(clean_line "$raw") || continue
    IFS=/ read -r ns kind name extra <<< "$target"
    if [[ -z "$ns" || -z "$kind" || -z "$name" || -n "$extra" ]]; then
      echo "::warning::Skipping log target '$target': expected <namespace>/<kind>/<name>."
      continue
    fi
    case "${kind,,}" in
      deployment|deployments|deploy|statefulset|statefulsets|sts|daemonset|daemonsets|ds) ;;
      *)
        echo "::warning::Skipping log target '$target': kind must be deployment, statefulset or daemonset."
        continue
        ;;
    esac

    out="$dir/$(safe_name "$target")"
    kubectl logs -n "$ns" "$kind/$name" --all-pods --tail "$tail" > "$out.log" 2>&1
    kubectl logs -n "$ns" "$kind/$name" --all-pods --previous --tail "$tail" > "$out.previous.log" 2>&1
  done <<< "${LOG_WORKLOADS:-}"
}

# Every namespaced type the API server can list, except Secrets, in one call so it
# stays fast. Secrets are left out because the artifact is readable by anyone who
# can read the repository's Actions runs; a caller who needs one can still list it
# in diagnostic-resources. events.k8s.io events duplicate core events. kubectl's
# errors go to their own file so the YAML stays parseable.
dump_namespace() {
  local ns="$1" out="$2" types
  types=$(kubectl api-resources --namespaced=true --verbs=list -o name 2> "$out.api-resources.errors.txt" \
    | grep -v -x -e secrets -e events.events.k8s.io | paste -sd, -)
  [[ -s "$out.api-resources.errors.txt" ]] || rm -f "$out.api-resources.errors.txt"
  # Discovery can fail outright; the workload types are still worth having.
  [[ -n "$types" ]] || types=all,events
  kubectl get "$types" -n "$ns" -o yaml > "$out" 2> "$out.errors.txt"
  [[ -s "$out.errors.txt" ]] || rm -f "$out.errors.txt"
}

# Every container of every pod in one namespace, init containers included. Previous
# logs only for containers that have restarted, since kubectl errors for the rest.
namespace_pod_logs() {
  local ns="$1" dir="$2" pods pod container restarts out
  if ! have jq; then
    skipped jq "$dir" "the pods' logs were not collected. pods.describe.txt and namespace.yaml list the pods."
    return
  fi
  mkdir -p "$dir"
  if ! pods=$(kubectl get pods -n "$ns" -o json 2> "$dir/error.txt"); then
    return
  fi
  rm -f "$dir/error.txt"
  while IFS=$'\t' read -r pod container restarts; do
    [[ -n "$pod" ]] || continue
    out="$dir/$(safe_name "$pod")_$(safe_name "$container")"
    kubectl logs -n "$ns" "$pod" -c "$container" --tail "$tail" > "$out.log" 2>&1
    if (( restarts > 0 )); then
      kubectl logs -n "$ns" "$pod" -c "$container" --previous --tail "$tail" > "$out.previous.log" 2>&1
    fi
  done < <(jq -r '
    .items[] | .metadata.name as $pod
    | ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
    | [$pod, .name, (.restartCount // 0)] | @tsv
  ' <<< "$pods")
}

collect_catch() {
  local test step scenario base dir n
  test=$(safe_name "${CHAINSAW_TEST:-unknown-test}")
  step=$(safe_name "${CHAINSAW_STEP:-unknown}")
  scenario="${CHAINSAW_SCENARIO:-0}"
  base="$OUTPUT_DIR/failures/$test"
  if [[ -n "$scenario" && "$scenario" != 0 ]]; then
    base="$base-scenario-$(safe_name "$scenario")"
  fi
  if ! mkdir -p "$base"; then
    echo "::warning::Cannot create $base; skipping diagnostics for this failure."
    return
  fi

  # Tests run in parallel and two directories may hold tests of the same name, so
  # claim the directory with mkdir, which fails if another catch already has it.
  dir="$base/step-$step"
  n=2
  until mkdir "$dir" 2>/dev/null; do
    if (( n > 100 )); then
      echo "::warning::No free directory under $base; skipping diagnostics for this failure."
      return
    fi
    dir="$base/step-$step-$n"
    n=$((n + 1))
  done

  {
    echo "test: ${CHAINSAW_TEST:-}"
    echo "step: ${CHAINSAW_STEP:-}"
    echo "scenario: $scenario"
    echo "namespace: ${NAMESPACE:-}"
    # chainsaw runs the catch in the test's directory. The after mode matches this
    # path against the report's basePath, so tests that share a name stay apart.
    echo "path: $(pwd -P)"
    echo "collected: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$dir/info.txt"

  if ! have kubectl; then
    skipped kubectl "$dir" "nothing was collected from the cluster for this failure."
    echo "Diagnostics for this failure skipped: kubectl is not on PATH."
    return
  fi
  if [[ -n "${NAMESPACE:-}" ]]; then
    dump_namespace "$NAMESPACE" "$dir/namespace.yaml"
    kubectl describe pods -n "$NAMESPACE" > "$dir/pods.describe.txt" 2>&1
    namespace_pod_logs "$NAMESPACE" "$dir/pod-logs"
  fi
  dump_resources "$dir/resources"
  workload_logs "$dir/logs"

  echo "Diagnostics for this failure written to ${dir#"$OUTPUT_DIR"/}"
}

# Writes failure.txt into each failures/<test>/step-<n>/ from chainsaw-report.json.
# The report lists a test's steps in run order, 0-based, followed by its cleanup
# entries, so step n of the catch is steps[n-1]. A test name can repeat across
# directories, and a test with scenarios appears once per scenario, so every report
# entry with that name and path is written out.
annotate_failures() {
  local report="$OUTPUT_DIR/chainsaw-report.json" info dir test step path idx base matched
  [[ -f "$report" && -d "$OUTPUT_DIR/failures" ]] || return
  while IFS= read -r -d '' info; do
    dir=$(dirname "$info")
    if ! have jq; then
      echo "jq is not on PATH, so this failure was not matched to chainsaw-report.json. Look it up there by the test and step in info.txt." > "$dir/failure.txt"
      continue
    fi
    test=$(sed -n 's/^test: //p' "$info")
    step=$(sed -n 's/^step: //p' "$info")
    path=$(sed -n 's/^path: //p' "$info")
    if [[ ! "$step" =~ ^[0-9]+$ ]]; then
      echo "The catch did not record a step number, so this failure cannot be matched to chainsaw-report.json." > "$dir/failure.txt"
      continue
    fi
    : > "$dir/failure.txt"
    matched=0
    while IFS=$'\t' read -r idx base; do
      if [[ -n "$path" && "$(cd "$base" 2>/dev/null && pwd -P)" != "$path" ]]; then
        continue
      fi
      (( matched == 0 )) || printf '\n----\n\n' >> "$dir/failure.txt"
      jq -r --argjson t "$idx" --argjson s "$((step - 1))" '
        .tests[$t] as $test
        | ([$test.steps // [] | to_entries[] | select(.value.status == "failed")] | first) as $first
        | ($test.steps[$s] // null) as $step
        | "test: \($test.name)",
          "path: \($test.basePath)",
          if $step == null then "step \($s + 1): not in the report"
          else "step \($s + 1): \($step.name) (\($step.status))" end,
          if $first != null and $first.key != $s
          then "first failed step of this test: \($first.key + 1): \($first.value.name)" else empty end,
          ($step.operations // [] | .[] | select(.status == "failed" or .failure != null)
            | "", "\(.name) (\(.type)) failed:", (.failure.error // "the report gives no error"),
              # The report keeps only the exit status of a failed script or command.
              if ((.failure.error // "") | test("^exit status [0-9]+$"))
              then "its output: see chainsaw-output.log, searching for \"\($test.name)\"" else empty end)
      ' "$report" >> "$dir/failure.txt"
      matched=$((matched + 1))
    done < <(jq -r --arg name "$test" '
      (.tests // []) | to_entries[] | select(.value.name == $name) | [.key, .value.basePath] | @tsv
    ' "$report")
    if (( matched == 0 )); then
      echo "chainsaw-report.json has no test named '$test' at '$path'." > "$dir/failure.txt"
    fi
  done < <(find "$OUTPUT_DIR/failures" -name info.txt -print0)
}

collect_after() {
  local dir="$OUTPUT_DIR/cluster"
  # Needs only the report, so it runs even when there is no cluster to query.
  annotate_failures
  if [[ ! -f "${KUBECONFIG:-}" ]]; then
    echo "No kubeconfig at ${KUBECONFIG:-<unset>}; cluster was not created. Skipping diagnostics."
    return
  fi
  if ! have kubectl; then
    skipped kubectl "$dir" "nodes, pods, events, diagnostic-resources and log-workloads were not collected after the run."
    return
  fi
  mkdir -p "$dir"
  kubectl get nodes -o wide > "$dir/nodes.txt" 2>&1
  kubectl get pods -A -o wide > "$dir/pods.txt" 2>&1
  kubectl get events -A --sort-by=.lastTimestamp > "$dir/events.txt" 2>&1
  dump_resources "$dir/resources"
  workload_logs "$dir/logs"
}

"collect_$mode"
exit 0
