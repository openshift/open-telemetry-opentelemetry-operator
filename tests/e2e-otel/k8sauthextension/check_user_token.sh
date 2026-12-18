#!/bin/bash
# This script checks that the gateway collector accepts the token of an OpenShift user, which is
# not a service account token: its traces get the sender.subject attribute and neither
# sender.namespace nor sender.service_account. It needs the OpenShift OAuth API and is skipped
# on clusters without it. The token never appears in the output of the test: it goes to the
# client pod on standard input.

# Succeeds on a cluster with the OpenShift OAuth API and returns 1 on a cluster without it. Ends
# the script with an error when the API server does not say which of the two it is, so that an
# API that is only unavailable for a moment does not skip the test.
has_oauth_api() {
  local out
  if out=$(kubectl get --raw /apis/oauth.openshift.io/v1 2>&1); then
    return 0
  fi
  if echo "$out" | grep -q -i -e "NotFound" -e "could not find the requested resource"; then
    return 1
  fi
  echo "Could not find out whether this cluster has the OpenShift OAuth API: $out"
  exit 1
}

if ! has_oauth_api; then
  echo "Skipped: this cluster has no OpenShift OAuth API, so there are no user tokens to test."
  exit 0
fi

GATEWAY_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-gw"
GATEWAY_URL="https://chainsaw-k8sauth-gw-collector:4318/v1/traces"
USER_NAME="chainsaw-k8sauth-user"
SERVICE="k8sauth-user-token"

# An OpenShift token is "sha256~<secret>"; its OAuthAccessToken object is named after the
# SHA-256 hash of the secret, so the secret itself is never stored.
SECRET=$(openssl rand -hex 32)
HASH=$(printf '%s' "$SECRET" | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '=')
if [ -z "$SECRET" ] || [ -z "$HASH" ]; then
  echo "Could not create the secret of the user token with openssl."
  exit 1
fi

kubectl apply -f - <<USER || exit 1
apiVersion: user.openshift.io/v1
kind: User
metadata:
  name: ${USER_NAME}
  labels:
    chainsaw-test: k8sauthextension
USER
USER_UID=$(kubectl get user "$USER_NAME" -o jsonpath='{.metadata.uid}')
if [ -z "$USER_UID" ]; then
  echo "Could not read the UID of the user $USER_NAME."
  exit 1
fi

kubectl apply -f - <<TOKEN || exit 1
apiVersion: oauth.openshift.io/v1
kind: OAuthAccessToken
metadata:
  name: sha256~${HASH}
  labels:
    chainsaw-test: k8sauthextension
clientName: openshift-challenging-client
userName: ${USER_NAME}
userUID: ${USER_UID}
scopes:
- user:full
redirectURI: https://localhost/oauth/token/implicit
expiresIn: 600
TOKEN

BODY='{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"'"$SERVICE"'"}},{"key":"sender.namespace","value":{"stringValue":"spoofed"}}]},"scopeSpans":[{"spans":[{"traceId":"5b8efff798038103d269b633813fc60c","spanId":"eee19b7ec3c1b174","name":"user-token-span","kind":1,"startTimeUnixNano":"1700000000000000000","endTimeUnixNano":"1700000001000000000"}]}]}]}'

# Sends one trace with the token read from standard input and prints the HTTP status.
send_with_token() {
  kubectl -n "$NAMESPACE" exec --request-timeout=60s -i curl-client -- sh -c '
    umask 077
    printf "Authorization: Bearer %s" "$(cat)" > /tmp/auth-header
    curl -s -o /dev/null -w "%{http_code}" --max-time 20 --cacert /certs/ca.crt \
      -H @/tmp/auth-header -H "Content-Type: application/json" -d "$1" "$0"
    rm -f /tmp/auth-header' "$GATEWAY_URL" "$BODY"
}

# The API server may need a moment to know a token that was just created, and the gateway
# caches a rejection for 2 seconds (failure_ttl).
STATUS=""
for attempt in $(seq 1 6); do
  STATUS=$(printf '%s' "sha256~${SECRET}" | send_with_token)
  [ "$STATUS" = "200" ] && break
  echo "Attempt $attempt: the token of the OpenShift user got HTTP status $STATUS, retrying in 5s..."
  sleep 5
done
if [ "$STATUS" != "200" ]; then
  echo "The token of the OpenShift user was not accepted: HTTP status $STATUS, expected 200."
  exit 1
fi
echo "The token of the OpenShift user is accepted (HTTP status 200)."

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

for attempt in $(seq 1 12); do
  POD=$(kubectl -n "$NAMESPACE" get pods -l "$GATEWAY_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if [ -z "$POD" ] || ! LOGS=$(kubectl -n "$NAMESPACE" logs "$POD" --tail=-1); then
    echo "Attempt $attempt: could not read the log of the gateway collector, retrying in 5s..."
    sleep 5
    continue
  fi
  ATTRIBUTES=$(echo "$LOGS" | resource_attributes "$SERVICE")

  # The value that the request set for a service account attribute must be removed, and a
  # user is no service account, so these attributes must never be there.
  if echo "$ATTRIBUTES" | grep -q -E -- "-> sender\.(namespace|service_account):"; then
    echo "The traces of the OpenShift user have a service account attribute:"
    echo "$ATTRIBUTES" | grep -E -- "-> sender\.(namespace|service_account):"
    exit 1
  fi

  # Every block must have the stamped attribute. It is the last line of the block, so a block
  # without it may only not be written completely yet, and the check is repeated.
  BLOCKS=$(echo "$ATTRIBUTES" | grep -c -x -F -- "ResourceSpans block")
  FOUND=$(echo "$ATTRIBUTES" | grep -c -F -- "-> sender.subject: Str(${USER_NAME})")
  if [ "${BLOCKS:-0}" != 0 ] && [ "$FOUND" = "$BLOCKS" ]; then
    echo "The traces of the OpenShift user have sender.subject and no service account attributes."
    exit 0
  fi
  echo "Attempt $attempt: ${FOUND:-0} of the ${BLOCKS:-0} resource blocks of the service $SERVICE in the gateway collector have sender.subject: Str(${USER_NAME})."
  sleep 5
done

echo "The traces of the OpenShift user with the attribute sender.subject: Str(${USER_NAME}) were not found in the gateway collector."
exit 1
