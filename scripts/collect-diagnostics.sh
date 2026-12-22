#!/usr/bin/env bash
# Functions are called indirectly, as "collect_$mode" at the end.
# shellcheck disable=SC2329
# Collects cluster diagnostics into OUTPUT_DIR. Two modes:
#
#   catch  Run by chainsaw, from the catch that scripts/prepare-chainsaw-config.sh
#          adds to the configuration, at the end of a failed step and before the
#          test's cleanup deletes what it applied. Writes to its own directory per
#          failure, failures/<test>/step-<n>, holding the test namespace's
#          resources and every pod's logs, plus the log-workloads logs and the
#          diagnostic-resources dumps as they were at that moment.
#   after  Run by the action once chainsaw has exited, whatever the outcome.
#          Writes cluster/: nodes, pods and events cluster-wide, plus the
#          log-workloads logs and diagnostic-resources dumps. By then chainsaw has
#          deleted every test's resources and namespace, so this mode can only see
#          what outlives the tests, and failures outside any step.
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

# Every container of every pod in one namespace, init containers included. Previous
# logs only for containers that have restarted, since kubectl errors for the rest.
namespace_pod_logs() {
  local ns="$1" dir="$2" pods pod container restarts out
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
    echo "collected: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$dir/info.txt"

  if [[ -n "${NAMESPACE:-}" ]]; then
    kubectl get all,events -n "$NAMESPACE" -o yaml > "$dir/namespace.yaml" 2>&1
    kubectl describe pods -n "$NAMESPACE" > "$dir/pods.describe.txt" 2>&1
    namespace_pod_logs "$NAMESPACE" "$dir/pod-logs"
  fi
  dump_resources "$dir/resources"
  workload_logs "$dir/logs"

  echo "Diagnostics for this failure written to ${dir#"$OUTPUT_DIR"/}"
}

collect_after() {
  local dir="$OUTPUT_DIR/cluster"
  if [[ ! -f "${KUBECONFIG:-}" ]]; then
    echo "No kubeconfig at ${KUBECONFIG:-<unset>}; cluster was not created. Skipping diagnostics."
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
