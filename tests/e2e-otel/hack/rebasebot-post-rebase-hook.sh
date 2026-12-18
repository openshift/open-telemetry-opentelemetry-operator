#!/usr/bin/env bash
# rebasebot post-rebase hook (openshift/release, operator main__periodics rebasebot job):
# sets the contrib collector image in tests/e2e-otel to the collector version in versions.txt
# and commits the change, if any, on the rebase branch.
set -euo pipefail

cd "${REBASEBOT_WORKING_DIR:-$(git rev-parse --show-toplevel)}"
bash tests/e2e-otel/hack/sync-collector-version.sh

[[ -z $(git status --porcelain -- tests/e2e-otel) ]] && exit 0
author=()
if [[ -n ${REBASEBOT_GIT_USERNAME:-} && -n ${REBASEBOT_GIT_EMAIL:-} ]]; then
  author=(--author="$REBASEBOT_GIT_USERNAME <$REBASEBOT_GIT_EMAIL>")
fi
git add -- tests/e2e-otel
git commit -q "${author[@]}" -m "UPSTREAM: <drop>: sync the e2e-otel contrib collector image with versions.txt"
