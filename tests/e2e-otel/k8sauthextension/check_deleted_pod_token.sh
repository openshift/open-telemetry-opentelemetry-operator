#!/bin/bash
# This script checks that the gateway collector stops accepting the service account token of a
# pod once the pod is deleted and the cache time of the k8s_auth extension (ttl: 10s) is over.
# The token never appears in the output of the test: it goes to the client pod on standard
# input, where curl reads it from a file that only the pod can read and that is removed again.

GATEWAY_URL="https://chainsaw-k8sauth-gw-collector:4318/v1/traces"
TOKEN_PATH="/var/run/secrets/kubernetes.io/serviceaccount/token"

# Sends an empty OTLP/HTTP request with the token read from standard input. Prints the HTTP
# status of the gateway and, after a space, the body of its answer on one line.
send_with_token() {
  kubectl -n "$NAMESPACE" exec --request-timeout=60s -i curl-client -- sh -c '
    umask 077
    rm -f /tmp/response-body
    printf "Authorization: Bearer %s" "$(cat)" > /tmp/auth-header
    status=$(curl -s -o /tmp/response-body -w "%{http_code}" --max-time 20 --cacert /certs/ca.crt \
      -H @/tmp/auth-header -H "Content-Type: application/json" \
      -d "{\"resourceSpans\":[]}" "$0")
    rm -f /tmp/auth-header
    printf "%s %s" "$status" "$(cat /tmp/response-body 2>/dev/null | tr -d "\n")"' "$GATEWAY_URL"
}

TOKEN=$(kubectl -n "$NAMESPACE" exec --request-timeout=60s token-holder -- cat "$TOKEN_PATH")
if [ -z "$TOKEN" ]; then
  echo "Could not read the service account token of the pod token-holder."
  exit 1
fi

RESPONSE=$(printf '%s' "$TOKEN" | send_with_token)
if [ "${RESPONSE%% *}" != "200" ]; then
  echo "The token of the running pod was not accepted: the gateway answered \"$RESPONSE\", expected status 200."
  exit 1
fi
echo "The token of the running pod is accepted (HTTP status 200)."

if ! kubectl -n "$NAMESPACE" delete pod token-holder --wait=true --timeout=90s; then
  echo "The pod token-holder was not deleted in time."
  exit 1
fi

# The accepted result is cached for 10 seconds; after that the API server is asked again and
# no longer knows the pod. The answer must be the authentication failure of the extension.
for attempt in $(seq 1 12); do
  sleep 5
  RESPONSE=$(printf '%s' "$TOKEN" | send_with_token)
  if [ "${RESPONSE%% *}" = "401" ] && echo "$RESPONSE" | grep -q -F -- "authentication failed"; then
    echo "The token of the deleted pod is rejected after the cache time (HTTP status 401, authentication failed)."
    exit 0
  fi
  echo "Attempt $attempt: the gateway answered \"$RESPONSE\" to the token of the deleted pod."
done

echo "The token of the deleted pod was not rejected after the cache time."
exit 1
