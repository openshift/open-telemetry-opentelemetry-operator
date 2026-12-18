#!/bin/bash
# This script sends OTLP/HTTP requests with the token of the team-a sender straight to the
# gateway collector. With the destination header once the request is accepted; with the header
# twice it is rejected, because the gateway cannot know which value was meant. A collector
# exporter cannot send a header twice, so this case uses curl. The token stays in the pod and
# never appears in the output of the test.

TEAM_A="chainsaw-k8sauth-team-a"
: "${NAMESPACE:?must be set to the namespace of the test, as Chainsaw does}"
GATEWAY_URL="https://chainsaw-k8sauth-gw-collector.${NAMESPACE}.svc:4318/v1/traces"
EXEC_FAILED="Could not run curl in the pod curl-client of the namespace ${TEAM_A}: kubectl exec failed, see its error above."

# Sends an empty OTLP/HTTP request with the curl options given as arguments. Prints the HTTP
# status of the gateway and, after a space, the body of its answer on one line.
send() {
  kubectl -n "$TEAM_A" exec --request-timeout=60s curl-client -- sh -c '
    umask 077
    rm -f /tmp/response-body
    url="$0"
    printf "Authorization: Bearer %s" "$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" > /tmp/auth-header
    status=$(curl -s -o /tmp/response-body -w "%{http_code}" --max-time 20 --cacert /certs/ca.crt \
      -H @/tmp/auth-header -H "Content-Type: application/json" -d "{\"resourceSpans\":[]}" "$@" "$url")
    rm -f /tmp/auth-header
    printf "%s %s" "$status" "$(cat /tmp/response-body 2>/dev/null | tr -d "\n")"' "$GATEWAY_URL" "$@"
}

# The control case. A 200 only shows that the gateway accepted the request; check_accepted.sh
# checks where accepted traces go and the identity on them.
if ! RESPONSE=$(send -H "x-tenant: ${TEAM_A}"); then
  echo "$EXEC_FAILED"
  exit 1
fi
if [ "${RESPONSE%% *}" != "200" ]; then
  echo "The request with one destination header was not accepted: the gateway answered \"$RESPONSE\", expected status 200."
  exit 1
fi
echo "The request with one destination header is accepted (HTTP status 200)."

# 400 on a collector with the fix that lets an authenticator set the HTTP status, 401 without
# it. The text of the extension is the same on both.
if ! RESPONSE=$(send -H "x-tenant: ${TEAM_A}" -H "x-tenant: ${TEAM_A}"); then
  echo "$EXEC_FAILED"
  exit 1
fi
STATUS="${RESPONSE%% *}"
if [ "$STATUS" != "400" ] && [ "$STATUS" != "401" ]; then
  echo "The request with a repeated destination header was not rejected: the gateway answered \"$RESPONSE\", expected status 400 or 401."
  exit 1
fi
if ! echo "$RESPONSE" | grep -q -F -- "destination header is repeated"; then
  echo "The request with a repeated destination header was rejected for another reason: the gateway answered \"$RESPONSE\"."
  exit 1
fi
echo "The request with a repeated destination header is rejected (HTTP status $STATUS, destination header is repeated)."
