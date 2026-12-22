#!/usr/bin/env bash
# Checks that scripts/install-chainsaw.sh refuses bad pins. Each case runs a copy of
# scripts/ and chainsaw/ with one pin broken, and requires the install to fail at
# the check meant to catch it, not somewhere else:
#
#   - a wrong hash in chainsaw/sha256sums fails the checksum check;
#   - a version in chainsaw/Dockerfile with no pinned hash is refused, which is what
#     a Dependabot bump looks like before someone adds the new hashes.
#
#   tests/check-install-refuses.sh
#
# Runs from any directory. The wrong-hash case downloads the real linux_amd64
# release tarball (about 36 MB) from GitHub. The install runs with its own
# RUNNER_TEMP and GITHUB_PATH, so a case that wrongly succeeds cannot add chainsaw to
# the caller's PATH. RUNNER_OS and RUNNER_ARCH default to Linux and X64, so the
# install gets past its platform check off a runner too; nothing it downloads is run
# unless a check under test has already failed to stop it.
#
# The install's ::error:: lines are rewritten before printing, so a passing run
# shows no error annotations. Needs bash (3.2 or later), curl, awk and sha256sum.
set -euo pipefail

fail() {
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::error::$*"; else echo "FAIL: $*" >&2; fi
  exit 1
}

# Check the tools first: a missing one would make the install fail for the wrong
# reason, which reads as a failed check instead of a missing tool.
missing=()
for tool in curl awk sha256sum; do
  command -v "$tool" > /dev/null 2>&1 || missing+=("$tool")
done
if (( ${#missing[@]} )); then
  for tool in "${missing[@]}"; do echo "Missing tool: $tool" >&2; done
  fail "$0 needs the tools above on PATH."
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export RUNNER_OS="${RUNNER_OS:-Linux}" RUNNER_ARCH="${RUNNER_ARCH:-X64}"

# Copies scripts/ and chainsaw/ into $work/<name>, for the caller to break one pin.
copy_repo() {
  local copy="$work/$1"
  mkdir -p "$copy"
  cp -R "$root/scripts" "$root/chainsaw" "$copy/"
}

# Runs the copy's install and requires it to fail with a message containing $2.
expect_refusal() {
  local copy="$work/$1" want="$2" what="$3"
  mkdir -p "$copy/runner-temp"
  if RUNNER_TEMP="$copy/runner-temp" GITHUB_PATH="$copy/github-path" \
    bash "$copy/scripts/install-chainsaw.sh" > "$copy/out.log" 2>&1; then
    cat "$copy/out.log"
    fail "The install succeeded $what."
  fi
  sed 's/^::error::/expected error: /' "$copy/out.log"
  grep -qF "$want" "$copy/out.log" || fail "The install failed $what, but not with '$want'."
}

copy_repo wrong-hash
awk '/^#/ || NF == 0 { print; next } { $3 = "0000000000000000000000000000000000000000000000000000000000000000"; print }' \
  "$root/chainsaw/sha256sums" > "$work/wrong-hash/chainsaw/sha256sums"
expect_refusal wrong-hash 'does not match the sha256 pinned' "against a wrong hash"

copy_repo unpinned
# Not sed -i: GNU and BSD sed disagree on its argument.
sed -E 's|^(FROM ghcr\.io/kyverno/chainsaw:).*|\1v0.2.14|' "$root/chainsaw/Dockerfile" \
  > "$work/unpinned/chainsaw/Dockerfile"
expect_refusal unpinned 'has no pinned hash for v0.2.14' "for a version with no pinned hash"

echo "The install refuses a wrong hash and a version with no pinned hash."
