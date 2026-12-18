#!/bin/bash
# This script checks that the gateway collector rejected every exporter that is not allowed to
# write to its destination, and that the sender sees why:
# - over gRPC the code is PermissionDenied for a denied access check and InvalidArgument for a
#   destination header that is missing or holds two values
# - over HTTP the status is 403 or 400 on a collector with the fix that lets an authenticator
#   set the HTTP status, and 401 on a collector without it; both are accepted here
# - over both, the text of the extension says which rejection it was, on every collector version

SENDER_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/managed-by=opentelemetry-operator"
TEAM_A="chainsaw-k8sauth-team-a"
TEAM_B="chainsaw-k8sauth-team-b"
TEAM_C="chainsaw-k8sauth-team-c"

DROPPED="Exporting failed. Dropping data."
DENIED_GRPC="code = PermissionDenied desc = access denied"
DENIED_HTTP="HTTP Status Code (403|401), Message=access denied"
MISSING_GRPC="code = InvalidArgument desc = destination header is missing"
MISSING_HTTP="HTTP Status Code (400|401), Message=destination header is missing"
REPEATED_GRPC="code = InvalidArgument desc = destination header is repeated"
REPEATED_HTTP="HTTP Status Code (400|401), Message=destination header is repeated"

# Prints the log of the sender collector in the namespace $1.
sender_logs() {
  local pod
  pod=$(kubectl -n "$1" get pods -l "$SENDER_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  [ -n "$pod" ] && kubectl -n "$1" logs "$pod" --tail=-1
}

# Succeeds when the exporter $2 dropped its data with an error that matches the pattern $3 in the log $1.
exporter_dropped_with() {
  echo "$1" | grep -F -- "$DROPPED" | grep -F -- "\"otelcol.component.id\": \"$2\"" | grep -q -E -- "$3"
}

# Fails the test when the exporter $3 of the tenant $1 dropped data in the log $2.
must_not_have_dropped() {
  if echo "$2" | grep -F -- "$DROPPED" | grep -q -F -- "\"otelcol.component.id\": \"$3\""; then
    echo "The exporter $3 of $1 dropped data although $1 is allowed to write to its destination."
    exit 1
  fi
}

for attempt in $(seq 1 24); do
  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if ! LOGS_A=$(sender_logs "$TEAM_A") || ! LOGS_B=$(sender_logs "$TEAM_B") || ! LOGS_C=$(sender_logs "$TEAM_C"); then
    echo "Attempt $attempt: could not read the logs of the sender collectors, retrying in 5s..."
    sleep 5
    continue
  fi

  all_found=true
  expect() { # tenant, log, exporter, pattern
    if ! exporter_dropped_with "$2" "$3" "$4"; then
      echo "Attempt $attempt: $1: the exporter $3 has not logged \"$4\" yet."
      all_found=false
    fi
  }
  # team-a asks for the namespace of team-b.
  expect "team-a" "$LOGS_A" otlp/other-tenant "$DENIED_GRPC"
  expect "team-a" "$LOGS_A" otlphttp/other-tenant "$DENIED_HTTP"
  # team-a names no destination.
  expect "team-a" "$LOGS_A" otlp/no-header "$MISSING_GRPC"
  expect "team-a" "$LOGS_A" otlphttp/no-header "$MISSING_HTTP"
  # team-a names two destinations in one header value.
  expect "team-a" "$LOGS_A" otlp/joined-header "$REPEATED_GRPC"
  expect "team-a" "$LOGS_A" otlphttp/joined-header "$REPEATED_HTTP"
  # team-b has no RoleBinding for the fixed access check.
  expect "team-b" "$LOGS_B" otlp/fixed "$DENIED_GRPC"
  expect "team-b" "$LOGS_B" otlphttp/fixed "$DENIED_HTTP"

  if $all_found; then
    # A sender that is allowed must not have lost data. A retry that succeeded is fine, so only
    # the line of dropped data counts.
    for exporter in otlp/own otlphttp/own otlp/fixed otlphttp/fixed; do
      must_not_have_dropped "team-a" "$LOGS_A" "$exporter"
    done
    must_not_have_dropped "team-b" "$LOGS_B" otlp/own
    must_not_have_dropped "team-c" "$LOGS_C" otlp/own
    echo "The gateway collector rejected the senders that are not allowed to write to the destination, over gRPC and HTTP."
    exit 0
  fi
  sleep 5
done

echo "Not every exporter without access to its destination was rejected by the gateway collector."
exit 1
