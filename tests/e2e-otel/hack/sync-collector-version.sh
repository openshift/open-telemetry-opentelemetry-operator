#!/usr/bin/env bash
# Sets the contrib collector image tag in tests/e2e-otel to the collector version in versions.txt.
# Usage: tests/e2e-otel/hack/sync-collector-version.sh [--check]
# With --check it changes nothing and fails if a tag differs.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
version=$(sed -n 's/^opentelemetry-collector=//p' "$root/versions.txt")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "no collector version in versions.txt" >&2; exit 1; }

image='opentelemetry-collector-contrib:'
stale=$(git -C "$root" grep -lE "${image}[0-9]" -- tests/e2e-otel | while read -r f; do
  grep -oE "${image}[0-9]+\.[0-9]+\.[0-9]+" "$root/$f" | grep -qvx "${image}${version}" && echo "$f"; done || true)

if [[ ${1:-} == --check ]]; then
  [[ -z $stale ]] && exit 0
  echo "contrib image tags differ from opentelemetry-collector=$version in versions.txt:" >&2
  echo "$stale" >&2
  exit 1
fi

for f in $stale; do
  perl -pi -e "s/\Q${image}\E\d+\.\d+\.\d+/${image}${version}/g" "$root/$f"
done
echo "contrib image in tests/e2e-otel: ${version} ($(echo -n "$stale" | grep -c . || true) files changed)"
