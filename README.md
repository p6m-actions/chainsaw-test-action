# Chainsaw Test Action

![Latest Release](https://img.shields.io/github/v/release/p6m-actions/chainsaw-test-action?style=flat-square&label=Latest%20Release&color=blue)

## Description

Runs [Chainsaw](https://kyverno.github.io/chainsaw/) tests against a kind cluster. The action:

1. Installs chainsaw (see [Installing chainsaw](#installing-chainsaw)).
2. Creates a kind cluster named `chainsaw-<suite-name>-<run id>-<run attempt>`, with its kubeconfig kept outside the uploaded artifact.
3. Runs every chainsaw test under `test-dir` and writes a JSON report. When a test step fails, it collects that test's diagnostics before chainsaw's cleanup deletes them (see [Diagnostics](#diagnostics)).
4. Adds a per-test summary to the job summary.
5. Collects cluster-wide diagnostics, uploads them with the report as `chainsaw-<suite-name>-<attempt>`, and deletes the cluster.

The action starts chainsaw as soon as the cluster is ready, with no step in between. A test that needs an operator installed does that in its own first step, for example a `script` step that loads the image with `kind load` and runs `helm upgrade --install`.

It needs Linux X64 or ARM64 runners with `kind`, `kubectl`, `jq` and [mikefarah/yq](https://github.com/mikefarah/yq) v4 on PATH. GitHub-hosted Ubuntu runners have all four.

## Usage

```yaml
- uses: p6m-actions/chainsaw-test-action@<commit sha>
  with:
    test-dir: tests/kind
    chainsaw-config: tests/kind/.chainsaw.yaml
    suite-name: my-operator
    log-workloads: |
      my-operator/deployment/my-operator
```

## Inputs

| Input | Default | Description |
|-------|---------|-------------|
| `node-image` | kind's built-in image | kind node image, e.g. `kindest/node:v1.33.1`. |
| `kind-config` | single-node cluster | Path to a kind cluster config file. |
| `wait` | `120s` | How long kind waits for the control plane. `0s` or empty skips the wait. |
| `test-dir` | `.` | Directory chainsaw discovers tests under. |
| `chainsaw-config` | `.chainsaw.yaml` if present, else chainsaw's defaults | Path to a chainsaw configuration file, `v1alpha1` or `v1alpha2`. The action runs chainsaw with a copy that adds its diagnostics catch; see [Diagnostics](#diagnostics). |
| `suite-name` | the job id | Names this test suite. Used in the diagnostics artifact name (chainsaw-<suite-name>-<attempt>) and the kind cluster name (chainsaw-<suite-name>-<run_id>-<attempt>, lowercased, with characters outside a-z 0-9 . - replaced by -). Set it uniquely per matrix leg or per call within a job. |
| `diagnostic-resources` | none | Extra resource types to dump as YAML, one per line, for each failed step and after the run. Uploaded as-is, Secrets included if listed. |
| `log-workloads` | none | Workloads to collect logs from, one per line as `<namespace>/<kind>/<name>`, for each failed step and after the run. Pods in a failed test's own namespace need no entry. |
| `log-tail` | `1000` | Max log lines per container. Empty or `-1` collects everything. |

## Outputs

| Output | Description |
|--------|-------------|
| `output-dir` | Directory holding the chainsaw JSON report (`chainsaw-report.json`) and the cluster diagnostics. |

## Diagnostics

chainsaw's cleanup deletes everything a test applied, its namespace included, as soon as the test ends, failed or not. Anything collected after chainsaw exits can no longer see the failed test's resources or the logs of pods that ran in its namespace. So the action collects in two places.

**For each failed step, before cleanup.** The action runs chainsaw with a copy of `chainsaw-config` that has one more Configuration-level `catch`: `spec.catch` in `v1alpha1`, `spec.error.catch` in `v1alpha2`. chainsaw runs it at the end of the failed step, while the test's resources still exist. A catch already in your configuration is kept and runs first. Any other `apiVersion` fails the run, so the catch is never silently ignored. With no `chainsaw-config`, the copy is made from `.chainsaw.yaml` in the working directory if there is one, as chainsaw would load it, or from an empty configuration.

**After chainsaw exits.** Nodes, pods and events cluster-wide, the `log-workloads` logs and the `diagnostic-resources` dumps. This covers what outlives the tests, such as an operator installed in a namespace of its own, and failures outside any step. This step also writes each failure's `failure.txt` from `chainsaw-report.json`, which chainsaw writes only once every test has finished, so the reason for a failure sits next to its evidence. For a failed `script` or `command`, the report keeps only `exit status N`; `failure.txt` then points to `chainsaw-output.log`, which holds the script's output.

The artifact is laid out like this:

```text
chainsaw-report.json
chainsaw-output.log               chainsaw's console output, without colour codes
failures/<test>/step-<n>/         one directory per failed step; -2, -3 … if a name repeats
  failure.txt                     the step's name, and each failed operation's type and error
  info.txt                        test, step, namespace, test directory, time of collection
  namespace.yaml                  every listable namespaced type in the test namespace except Secrets
  pods.describe.txt               kubectl describe pods -n <test namespace>
  pod-logs/<pod>_<container>.log  every container in the namespace, init containers included
  pod-logs/<pod>_<container>.previous.log   for containers that restarted
  resources/<type>.yaml           diagnostic-resources, as they were at the failure
  logs/<workload>.log             log-workloads, as they were at the failure
cluster/                          after chainsaw exits
  nodes.txt  pods.txt  events.txt
  resources/<type>.yaml
  logs/<workload>.log
```

An operator a test installs into its own namespace needs no `log-workloads` entry: its logs are in `failures/` whenever a step of that test fails. Steps are numbered from 1; chainsaw does not pass step names to a catch. The kubeconfig never enters the artifact, and `namespace.yaml` leaves out Secrets; list `secrets` in `diagnostic-resources` if you need them. Everything else is uploaded as it is: a token a test puts in a pod's env as a literal, or that a pod or a test script prints, ends up in the artifact, readable by anyone who can read the repository's Actions runs.

## Installing chainsaw

`scripts/install-chainsaw.sh` downloads the release tarball from GitHub with retries, checks it against a sha256 pinned in this repository, and adds chainsaw to PATH. Two files control it:

- `chainsaw/Dockerfile` names the version. It is never built; it exists so Dependabot proposes new chainsaw releases.
- `chainsaw/sha256sums` holds the tarball's sha256 for each version and platform.

### Updating chainsaw

When Dependabot opens a PR that bumps `chainsaw/Dockerfile`, the Test workflow fails. Its error names the missing hash and prints the one the release publishes. To finish the PR:

1. Open the release's `checksums.txt` on [github.com/kyverno/chainsaw/releases](https://github.com/kyverno/chainsaw/releases).
2. Add one line per platform to `chainsaw/sha256sums`: `<version> linux_amd64 <sha256>` and `<version> linux_arm64 <sha256>`. Copy the hashes from the release, not from the CI log.
3. Push to the PR, and confirm the Test workflow passes.

## Testing

The Test workflow runs on every pull request and on pushes to `main`. It:

- runs the whole action against `tests/smoke`, which passes and must leave no `failures/` directory;
- runs it against `tests/catch`, three tests that fail on purpose (one of them in a script), with a `v1alpha2` configuration that has a catch of its own, and checks that each failure kept its namespace's resources (Secrets left out), its pods' logs (previous logs too), the `diagnostic-resources` dump from before cleanup, and a `failure.txt` naming the failed step and its error, and that the failing script's stderr is in `chainsaw-output.log`;
- checks how the configuration copy is built for `v1alpha1`, `v1alpha2`, no configuration and `.chainsaw.yaml`, and that an unknown `apiVersion` is refused;
- installs chainsaw alone on X64 and ARM64, and checks that the install refuses a wrong hash and a version with no pinned hash.

The checks are scripts under `tests/`, so you can run them yourself. Each says which tool is missing if one is, and runs on macOS's bash 3.2. The install and configuration checks need no cluster; the install check downloads the chainsaw release tarball:

```bash
tests/check-install-refuses.sh
```

```bash
tests/check-prepare-config.sh
```

```bash
gh run download <run id> -R p6m-actions/chainsaw-test-action -n chainsaw-catch-self-test-1 -D /tmp/catch-artifact
```

```bash
tests/check-catch-artifact.sh /tmp/catch-artifact
```
