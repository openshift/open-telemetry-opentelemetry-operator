#!/bin/bash
# This script checks the dynamic topology: two tenants send at the same time through the one
# pipeline of the gateway that forwards the checked x-tenant header. In the output of the
# backend collector every request must hold the telemetry of one sender only, and every batch
# of a sender must have arrived with the header of its tenant. The senders do not run in the
# tenant namespaces, so the backend can only know the tenant from that header.

BACKEND_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-backend"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

# For each tenant: the tenant header that the backend must get, the service of the generator,
# and the service account of the sender collector.
TENANTS=(chainsaw-k8sauth-fwd-team-a chainsaw-k8sauth-fwd-team-b)
SERVICES=(k8sauth-fwd-team-a k8sauth-fwd-team-b)
SENDERS=(chainsaw-k8sauth-sender-a-collector chainsaw-k8sauth-sender-b-collector)

# The two generators must have sent at the same time: each one started before the other one
# finished. The times are those of the two containers of the pod that completed the job. They
# are UTC in one format, so they are compared as text.
TIMES=$(kubectl -n "$NAMESPACE" get pods -l job-name=generate-traces --field-selector=status.phase=Succeeded \
  -o jsonpath='{range .items[0].status.containerStatuses[*]}{.state.terminated.startedAt}{" "}{.state.terminated.finishedAt}{"\n"}{end}')
{ read -r FIRST_START FIRST_END; read -r SECOND_START SECOND_END; } <<< "$TIMES"
if [ -z "$FIRST_START" ] || [ -z "$FIRST_END" ] || [ -z "$SECOND_START" ] || [ -z "$SECOND_END" ]; then
  echo "Could not read when the two trace generators started and finished."
  exit 1
fi
if ! [[ "$FIRST_START" < "$SECOND_END" && "$SECOND_START" < "$FIRST_END" ]]; then
  echo "The two tenants did not send at the same time: one generator ran from $FIRST_START to $FIRST_END, the other from $SECOND_START to $SECOND_END."
  exit 1
fi
echo "The two tenants sent at the same time: from $FIRST_START to $FIRST_END and from $SECOND_START to $SECOND_END."

# Prints one line for every problem in the blocks of the service $1 on standard input, which
# the sender $3 sent for the tenant $2. Prints "ok", the number of requests and the number of
# blocks when there is none. A value from the output of the backend is printed only when it is
# short: a long one could be a token.
tenant_verdict() {
  awk -F'\t' -v service="$1" -v tenant="$2" -v sender="system:serviceaccount:${NAMESPACE}:$3" -v namespace="$NAMESPACE" '
    function shown(value) { return length(value) > 150 ? "(" length(value) " characters, not shown)" : "\"" value "\"" }
    $2 != service { next }
    { blocks++; if (!($1 in requests)) { requests[$1] = 1; count++ } }
    $3 != "open"    { problems["arrived at the receiver " shown($3) " of the backend, expected \"open\""] = 1 }
    $4 != tenant    { problems["have the tenant header " shown($4) ", expected \"" tenant "\""] = 1 }
    $6 != "-"       { problems["have a digest of a token, but this pipeline must not forward the token"] = 1 }
    $7 != sender    { problems["have the sender " shown($7) ", expected \"" sender "\""] = 1 }
    $8 != namespace { problems["have the sender namespace " shown($8) ", expected \"" namespace "\""] = 1 }
    END {
      for (problem in problems) { found = 1; print "Blocks of the service " service " " problem "." }
      if (!found) print "ok", count + 0, blocks + 0
    }'
}

# Prints how many requests to the backend on standard input hold blocks of more than one
# sender. The gateway stamps the sender on every block before it batches, so the blocks of two
# senders in one request mean that the gateway batched two tenants together.
mixed_requests() {
  awk -F'\t' '
    $3 != "open" { next }
    !($1 in sender) { sender[$1] = $7; next }
    sender[$1] != $7 && !($1 in mixed) { mixed[$1] = 1; count++ }
    END { print count + 0 }'
}

previous_total=-1
for attempt in $(seq 1 24); do
  POD=$(kubectl -n "$NAMESPACE" get pods -l "$BACKEND_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if [ -z "$POD" ] || ! LOGS=$(kubectl -n "$NAMESPACE" logs "$POD" --tail=-1); then
    echo "Attempt $attempt: could not read the log of the backend collector, retrying in 5s..."
    sleep 5
    continue
  fi

  # A header that the sender set for the backend, or an identity attribute that it set, must
  # never arrive at the backend.
  if printf '%s\n' "$LOGS" | grep -q -F -- "Str(spoofed)"; then
    echo "A value that the sender set (spoofed) passed the gateway collector."
    exit 1
  fi

  BLOCKS=$(printf '%s\n' "$LOGS" | awk -f "$SCRIPT_DIR/resource_blocks.awk")
  TOTAL=$(printf '%s\n' "$BLOCKS" | grep -c .)
  # The gateway may still be sending. The blocks are judged once two reads in a row, five
  # seconds apart, show the same number of them, so that the last batches are checked too.
  if [ "$TOTAL" = 0 ] || [ "$TOTAL" != "$previous_total" ]; then
    echo "Attempt $attempt: the backend collector has $TOTAL blocks, waiting until the number stays the same..."
    previous_total=$TOTAL
    sleep 5
    continue
  fi

  MIXED=$(printf '%s\n' "$BLOCKS" | mixed_requests)
  if [ "$MIXED" != 0 ]; then
    echo "$MIXED requests to the backend collector hold the telemetry of more than one sender."
    exit 1
  fi

  all_found=true
  for i in "${!TENANTS[@]}"; do
    VERDICT=$(printf '%s\n' "$BLOCKS" | tenant_verdict "${SERVICES[$i]}" "${TENANTS[$i]}" "${SENDERS[$i]}")
    read -r WORD REQUESTS TENANT_BLOCKS <<< "$VERDICT"
    if [ "$WORD" != ok ]; then
      # A wrong block stays wrong, so there is nothing to wait for.
      echo "$VERDICT"
      exit 1
    fi
    # More than one batch of the tenant must have arrived, and at least one batch must hold
    # more than one request of the sender: only then did the gateway really batch.
    if [ "$REQUESTS" -lt 2 ] || [ "$TENANT_BLOCKS" -le "$REQUESTS" ]; then
      echo "Attempt $attempt: the backend collector has $TENANT_BLOCKS blocks in $REQUESTS requests of the tenant ${TENANTS[$i]}, expected several requests with more than one block."
      all_found=false
      continue
    fi
    echo "The tenant ${TENANTS[$i]}: $TENANT_BLOCKS blocks in $REQUESTS requests, all with its own tenant header."
  done

  if $all_found; then
    echo "Each tenant reached the backend collector with its own tenant header, and no request held the telemetry of both."
    exit 0
  fi
  sleep 5
done

echo "The telemetry of the two tenants was not found in the backend collector as expected."
exit 1
