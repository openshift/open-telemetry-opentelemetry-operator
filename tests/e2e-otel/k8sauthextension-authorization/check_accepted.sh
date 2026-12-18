#!/bin/bash
# This script checks that the traces of each tenant reach only the pipeline of that tenant:
# - team-a and team-b each have a backend collector, which must hold only their own traces
# - team-c is allowed by RBAC but has no pipeline, so its traces land in the unmatched pipeline
# - the traces that team-a sends to the receivers with the fixed access check are accepted
# The identity attributes of the sender must be stamped on the traces in the backends.

TEAM_A="chainsaw-k8sauth-team-a"
TEAM_B="chainsaw-k8sauth-team-b"
SENDER_SERVICE_ACCOUNT="chainsaw-k8sauth-sender-collector"

# Prints the debug exporter output of the collector $1 in the namespace of the test.
collector_logs() {
  local selector="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.$1"
  local pod
  pod=$(kubectl -n "$NAMESPACE" get pods -l "$selector" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  [ -n "$pod" ] && kubectl -n "$NAMESPACE" logs "$pod" --tail=-1
}

# Prints the resource attribute lines of every ResourceSpans block of the service $1, with the
# line "ResourceSpans block" in front of each block.
resource_attributes() {
  awk -v service="service.name: Str($1)" '
    function emit()          { if (hit) printf "ResourceSpans block\n%s", block }
    /ResourceSpans #/        { emit(); block = ""; hit = 0; in_resource = 0 }
    /^Resource attributes:/  { in_resource = 1; next }
    /^ScopeSpans #/          { in_resource = 0 }
    in_resource && /->/      { block = block $0 "\n"; if (index($0, service)) hit = 1 }
    END                      { emit() }'
}

# Checks that the output $1 has the traces of the service $2, and that every one of its
# ResourceSpans blocks has the identity of the sender in the namespace $3. Prints what is
# missing and returns 1 if something is.
has_service_of() {
  local attributes blocks found expected
  attributes=$(echo "$1" | resource_attributes "$2")
  blocks=$(echo "$attributes" | grep -c -x -F -- "ResourceSpans block")
  # The counts are compared as text, so that a count that is no number cannot pass.
  if [ "${blocks:-0}" = 0 ]; then
    echo "no traces of the service $2 yet"
    return 1
  fi
  # A block has each attribute at most once, so the number of lines is the number of blocks.
  for expected in \
    "sender.subject: Str(system:serviceaccount:$3:${SENDER_SERVICE_ACCOUNT})" \
    "sender.namespace: Str($3)" \
    "sender.service_account: Str(${SENDER_SERVICE_ACCOUNT})"; do
    found=$(echo "$attributes" | grep -c -F -- "-> $expected")
    if [ "$found" != "$blocks" ]; then
      echo "$found of the $blocks resource blocks of the service $2 have the attribute $expected"
      return 1
    fi
  done
}

# Fails the test when the output $2 (named $1) has traces of one of the other services.
must_not_have() {
  local name="$1" logs="$2" service
  shift 2
  for service in "$@"; do
    if echo "$logs" | grep -q -F -- "service.name: Str($service)"; then
      echo "Traces of the service $service reached $name, where they do not belong."
      exit 1
    fi
  done
}

for attempt in $(seq 1 24); do
  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if ! BACKEND_A=$(collector_logs chainsaw-k8sauth-backend-team-a) ||
     ! BACKEND_B=$(collector_logs chainsaw-k8sauth-backend-team-b) ||
     ! GATEWAY=$(collector_logs chainsaw-k8sauth-gw); then
    echo "Attempt $attempt: could not read the logs of the collectors, retrying in 5s..."
    sleep 5
    continue
  fi

  # Isolation: nothing of another tenant, and nothing that was rejected, in a backend. The
  # gateway prints only the unmatched pipeline and the pipeline of the fixed access check.
  must_not_have "the backend of team-a" "$BACKEND_A" authz-team-b authz-team-c authz-team-a-denied authz-team-a-fixed authz-team-b-fixed
  must_not_have "the backend of team-b" "$BACKEND_B" authz-team-a-grpc authz-team-a-http authz-team-c authz-team-a-denied authz-team-a-fixed authz-team-b-fixed
  must_not_have "the unmatched pipeline of the gateway" "$GATEWAY" authz-team-a-grpc authz-team-a-http authz-team-b authz-team-a-denied authz-team-b-fixed

  all_found=true
  check() { # description, then the has_service_of arguments
    local description="$1" problem
    shift
    if ! problem=$(has_service_of "$@"); then
      echo "Attempt $attempt: $description: $problem"
      all_found=false
    fi
  }
  check "backend of team-a" "$BACKEND_A" authz-team-a-grpc "$TEAM_A"
  check "backend of team-a" "$BACKEND_A" authz-team-a-http "$TEAM_A"
  check "backend of team-b" "$BACKEND_B" authz-team-b "$TEAM_B"
  check "unmatched pipeline of the gateway" "$GATEWAY" authz-team-c chainsaw-k8sauth-team-c
  check "fixed access check of the gateway" "$GATEWAY" authz-team-a-fixed "$TEAM_A"

  if $all_found; then
    echo "Each tenant's traces reached only its own pipeline, and the traces without a route are in the unmatched pipeline."
    exit 0
  fi
  sleep 5
done

echo "Not all accepted traces were found in the pipeline where they belong."
exit 1
