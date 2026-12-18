#!/bin/bash
# This script checks that the gateway collector rejected every exporter of the sender collector
# that has no valid token: the sender logs the rejection of each exporter, with the reason that
# the gateway gave, and none of its traces reaches the pipeline of the gateway.

GATEWAY_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-gw"
SENDER_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-sender-rejected"

GRPC_EXPORTERS=(otlp/no-token otlp/malformed-token otlp/default-token-on-audience otlp/audience-token-on-default)
HTTP_EXPORTERS=(otlphttp/no-token otlphttp/malformed-token otlphttp/default-token-on-audience otlphttp/audience-token-on-default)

# The gRPC exporters must see the gRPC code, the HTTP exporters the HTTP status. Both must see
# the text of the extension, which tells an authentication failure apart from the other
# rejections on every collector version.
DROPPED="Exporting failed. Dropping data."
GRPC_ERROR="code = Unauthenticated desc = authentication failed"
HTTP_ERROR="HTTP Status Code 401, Message=authentication failed"

# Succeeds when the exporter $2 dropped its data with the error $3 in the log $1.
exporter_dropped_with() {
  echo "$1" | grep -F -- "$DROPPED" | grep -F -- "\"otelcol.component.id\": \"$2\"" | grep -q -F -- "$3"
}

for attempt in $(seq 1 24); do
  SENDER_POD=$(kubectl -n "$NAMESPACE" get pods -l "$SENDER_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  GATEWAY_POD=$(kubectl -n "$NAMESPACE" get pods -l "$GATEWAY_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  if [ -z "$SENDER_POD" ] || [ -z "$GATEWAY_POD" ]; then
    echo "Attempt $attempt: the collector pods are not found yet, retrying in 5s..."
    sleep 5
    continue
  fi

  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if ! GATEWAY_LOGS=$(kubectl -n "$NAMESPACE" logs "$GATEWAY_POD" --tail=-1) ||
     ! SENDER_LOGS=$(kubectl -n "$NAMESPACE" logs "$SENDER_POD" --tail=-1); then
    echo "Attempt $attempt: could not read the logs of the collectors, retrying in 5s..."
    sleep 5
    continue
  fi

  # Nothing of the rejected sender may reach the pipeline of the gateway.
  if echo "$GATEWAY_LOGS" | grep -q -F -- "service.name: Str(k8sauth-rejected)"; then
    echo "Traces of a sender without a valid token reached the pipeline of the gateway collector."
    exit 1
  fi

  all_found=true
  for exporter in "${GRPC_EXPORTERS[@]}"; do
    if ! exporter_dropped_with "$SENDER_LOGS" "$exporter" "$GRPC_ERROR"; then
      echo "Attempt $attempt: the exporter $exporter has not logged \"$GRPC_ERROR\" yet."
      all_found=false
    fi
  done
  for exporter in "${HTTP_EXPORTERS[@]}"; do
    if ! exporter_dropped_with "$SENDER_LOGS" "$exporter" "$HTTP_ERROR"; then
      echo "Attempt $attempt: the exporter $exporter has not logged \"$HTTP_ERROR\" yet."
      all_found=false
    fi
  done

  if $all_found; then
    echo "The gateway collector rejected the senders without a valid token over gRPC and HTTP."
    exit 0
  fi
  sleep 5
done

echo "Not every exporter without a valid token was rejected by the gateway collector."
exit 1
