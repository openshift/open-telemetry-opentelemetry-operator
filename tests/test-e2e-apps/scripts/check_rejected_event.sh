#!/bin/bash
# Usage: check_rejected_event.sh <event reason>
# Checks that the operator recorded a Warning event about a refused cross-namespace reference.
set -euo pipefail
reason=$1
for _ in $(seq 1 30); do
  messages=$(kubectl get events -n "$NAMESPACE" --field-selector "reason=$reason" -o jsonpath='{range .items[*]}{.message}{"\n"}{end}')
  if grep -q "in another namespace" <<<"$messages"; then
    echo "$messages"
    exit 0
  fi
  sleep 2
done
echo "no $reason event in $NAMESPACE"
kubectl get events -n "$NAMESPACE"
exit 1
