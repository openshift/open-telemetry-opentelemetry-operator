#!/bin/bash
# Usage: check_pod_injection.sh <pod label selector> <container or environment variable name> present|absent
# Checks whether the pods that match the selector have the named container (also as a native
# sidecar) or environment variable, i.e. whether the operator injected it.
set -euo pipefail
selector=$1
name=$2
want=$3
pods=""
for _ in $(seq 1 60); do
  pods=$(kubectl get pods -n "$NAMESPACE" -l "$selector" -o jsonpath='{range .items[*]}{.metadata.name}: {.spec.initContainers[*].name} {.spec.containers[*].name} {.spec.containers[*].env[*].name}{"\n"}{end}')
  [ -n "$pods" ] && break
  sleep 2
done
echo "containers and environment variables of the pods matching $selector:"
echo "$pods"
if [ -z "$pods" ]; then
  echo "no pod matches $selector"
  exit 1
fi
got=absent
if grep -qw -- "$name" <<<"$pods"; then
  got=present
fi
if [ "$got" != "$want" ]; then
  echo "expected $name to be $want, but it is $got"
  exit 1
fi
