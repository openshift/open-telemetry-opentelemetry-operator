#!/bin/bash
# This script checks the debug exporter output of the gateway collector for the metrics and the
# logs of the sender with a valid service account token. Every batch of both signals must carry
# the identity attributes that the gateway stamps from the k8s_auth extension.

GATEWAY_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-gw"

SENDER_SERVICE_ACCOUNT="chainsaw-k8sauth-sender-collector"

# For each signal: the service of the generator job, and the text that starts a batch of that
# signal in the output of the debug exporter.
SIGNALS=(metrics logs)
SERVICES=(k8sauth-metrics k8sauth-logs)
BLOCK_STARTS=("ResourceMetrics #" "ResourceLog #")

# The resource attributes that every accepted batch must carry.
EXPECTED=(
  "sender.subject: Str(system:serviceaccount:${NAMESPACE}:${SENDER_SERVICE_ACCOUNT})"
  "sender.namespace: Str(${NAMESPACE})"
  "sender.service_account: Str(${SENDER_SERVICE_ACCOUNT})"
  # Set by the sender and not an identity attribute, so it must still be there.
  "test.sender_set: Str(kept)"
)

# Prints the resource attribute lines of every resource block of the service $1 that starts with
# the text $2, with the line "Resource block" in front of each block.
resource_attributes() {
  awk -v service="service.name: Str($1)" -v start="$2" '
    function emit()                      { if (hit && wanted) printf "Resource block\n%s", block }
    /Resource(Spans|Metrics|Log) #/      { emit(); block = ""; hit = 0; in_resource = 0; wanted = index($0, start) }
    /^Resource attributes:/              { in_resource = 1; next }
    /^Scope(Spans|Metrics|Logs) #/       { in_resource = 0 }
    in_resource && /->/                  { block = block $0 "\n"; if (index($0, service)) hit = 1 }
    END                                  { emit() }'
}

for attempt in $(seq 1 24); do
  POD=$(kubectl -n "$NAMESPACE" get pods -l "$GATEWAY_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  if [ -z "$POD" ]; then
    echo "Attempt $attempt: no gateway collector pod found yet, retrying in 5s..."
    sleep 5
    continue
  fi

  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if ! LOGS=$(kubectl -n "$NAMESPACE" logs "$POD" --tail=-1); then
    echo "Attempt $attempt: could not read the log of the gateway collector, retrying in 5s..."
    sleep 5
    continue
  fi

  # A value that the sender set for an identity attribute must never pass the gateway.
  if echo "$LOGS" | grep -q -F -- "Str(spoofed)"; then
    echo "A sender-set identity attribute (spoofed) passed the gateway collector."
    exit 1
  fi

  all_found=true
  for i in "${!SIGNALS[@]}"; do
    signal="${SIGNALS[$i]}"
    service="${SERVICES[$i]}"
    ATTRIBUTES=$(echo "$LOGS" | resource_attributes "$service" "${BLOCK_STARTS[$i]}")
    BLOCKS=$(echo "$ATTRIBUTES" | grep -c -x -F -- "Resource block")
    # The counts are compared as text, so that a count that is no number cannot pass.
    if [ "${BLOCKS:-0}" = 0 ]; then
      echo "Attempt $attempt: no $signal of the service $service in the gateway collector yet."
      all_found=false
      continue
    fi
    # Every block is one batch of the sender, and every batch must carry every attribute. A
    # block has each attribute at most once, so the number of lines is the number of blocks.
    for expected in "${EXPECTED[@]}"; do
      FOUND=$(echo "$ATTRIBUTES" | grep -c -F -- "-> $expected")
      if [ "$FOUND" != "$BLOCKS" ]; then
        echo "Attempt $attempt: $FOUND of the $BLOCKS resource blocks of the service $service have the attribute $expected"
        all_found=false
      fi
    done
  done

  if $all_found; then
    echo "The gateway collector accepted the metrics and the logs and stamped the identity attributes."
    exit 0
  fi
  sleep 5
done

echo "The accepted metrics and logs or their identity attributes were not found in the gateway collector."
exit 1
