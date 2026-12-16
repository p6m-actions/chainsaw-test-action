#!/usr/bin/env bash
# Installs the chainsaw release named in chainsaw/Dockerfile and adds it to PATH
# for the rest of the job.
#
# The tarball is checked against chainsaw/sha256sums in this repo, not against the
# release's own checksums.txt: a hash fetched from the same place as the tarball
# catches a truncated download but not a replaced one.
#
# Reads RUNNER_OS, RUNNER_ARCH, RUNNER_TEMP and GITHUB_PATH, which the Actions
# runner sets. Locates chainsaw/ relative to this script, so a copy of the scripts/
# and chainsaw/ folders installs from its own copy of the pins.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

versions=$(sed -nE 's|^FROM ghcr\.io/kyverno/chainsaw:(v[0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$|\1|p' "$root/chainsaw/Dockerfile")
if [[ -z "$versions" || "$versions" == *$'\n'* ]]; then
  echo "::error::chainsaw/Dockerfile must have exactly one line 'FROM ghcr.io/kyverno/chainsaw:vX.Y.Z'."
  exit 1
fi
version="$versions"

case "${RUNNER_OS:-}/${RUNNER_ARCH:-}" in
  Linux/X64) platform=linux_amd64 ;;
  Linux/ARM64) platform=linux_arm64 ;;
  *)
    echo "::error::The chainsaw install supports Linux X64 and ARM64 runners, not ${RUNNER_OS:-unknown}/${RUNNER_ARCH:-unknown}."
    exit 1
    ;;
esac

asset="chainsaw_${platform}.tar.gz"
release_url="https://github.com/kyverno/chainsaw/releases/download/${version}"

expected=$(awk -v v="$version" -v p="$platform" '$1 == v && $2 == p { print $3 }' "$root/chainsaw/sha256sums")
if [[ -z "$expected" ]]; then
  # Usually a Dependabot bump of chainsaw/Dockerfile. The published hash is printed
  # as a pointer only: whoever adds the pin checks it against the release page.
  published=$(curl -fsSL --retry 3 --connect-timeout 20 --max-time 30 "$release_url/checksums.txt" | awk -v a="$asset" '$2 == a { print $1 }') || true
  echo "::error::chainsaw/sha256sums has no pinned hash for $version $platform. The release's checksums.txt lists ${published:-no hash} for $asset. Add the line: $version $platform <sha256>"
  exit 1
fi
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
  echo "::error::The pinned hash for $version $platform in chainsaw/sha256sums is not 64 lowercase hex characters."
  exit 1
fi

install_dir="${RUNNER_TEMP:?}/chainsaw-$version"
mkdir -p "$install_dir"
tarball="$install_dir/$asset"

# -f makes an HTTP error a curl failure, rather than saving the error page as the
# tarball. --retry-all-errors retries every failure, including HTTP errors curl
# would otherwise treat as final, and --max-time ends a stalled attempt so the
# retry can run. A download normally takes seconds; the tarball is about 36 MB.
echo "Downloading $release_url/$asset"
curl -fsSL \
  --retry 5 --retry-all-errors \
  --connect-timeout 20 --max-time 120 \
  -o "$tarball" "$release_url/$asset"

if ! echo "$expected  $tarball" | sha256sum --check --quiet --strict -; then
  echo "::error::$asset does not match the sha256 pinned for $version in chainsaw/sha256sums."
  exit 1
fi

tar -xzf "$tarball" -C "$install_dir" chainsaw
rm -f "$tarball"
chmod +x "$install_dir/chainsaw"

echo "$install_dir" >> "${GITHUB_PATH:?}"
"$install_dir/chainsaw" version
