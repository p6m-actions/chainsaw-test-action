# Never built. This line names the chainsaw release the action installs, and it is
# a Dockerfile only so that Dependabot's docker ecosystem proposes new chainsaw
# versions. scripts/install-chainsaw.sh reads the version from the tag below.
#
# Bumping the tag needs the new version's hashes in chainsaw/sha256sums; without
# them the install fails and prints the hash the release publishes.
FROM ghcr.io/kyverno/chainsaw:v0.2.15
