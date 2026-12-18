#!/bin/bash
# This script checks that the gateway collector rejects the service account tokens that a pod gets
# for cloud credentials: a token for AWS STS (audience sts.amazonaws.com), which a pod exchanges for
# AWS credentials, and a token for OpenShift's own STS credentials (audience openshift). Both the
# HTTP receiver without `audiences` (4318) and the one that asks for chainsaw-k8sauth-gateway (4328)
# must reject them, so such a token cannot be replayed to the gateway. The default token and the token for
# chainsaw-k8sauth-gateway of the same pod must be accepted, so a rejection can only come from the
# audience. The script shows only the iss and aud claims; a token goes to the client pod on standard
# input, where curl reads it from a file that only the pod can read and that is removed again.

DEFAULT_URL="https://chainsaw-k8sauth-gw-collector:4318/v1/traces"
AUDIENCE_URL="https://chainsaw-k8sauth-gw-collector:4328/v1/traces"
# The step has 5 minutes. Requests are repeated only until this deadline, so that the script ends
# with its own message before the step is stopped.
DEADLINE=$((SECONDS + 240))

# Sends an empty OTLP/HTTP request to the URL in $1 with the token read from standard input. Prints
# the HTTP status of the gateway and, after a space, the body of its answer on one line.
send_with_token() {
  kubectl -n "$NAMESPACE" exec --request-timeout=25s -i curl-client -- sh -c '
    umask 077
    rm -f /tmp/response-body
    printf "Authorization: Bearer %s" "$(cat)" > /tmp/auth-header
    status=$(curl -s -o /tmp/response-body -w "%{http_code}" --max-time 20 --cacert /certs/ca.crt \
      -H @/tmp/auth-header -H "Content-Type: application/json" \
      -d "{\"resourceSpans\":[]}" "$0")
    rm -f /tmp/auth-header
    printf "%s %s" "$status" "$(cat /tmp/response-body 2>/dev/null | tr -d "\n")"' "$1"
}

# Prints the iss and aud claims of the token read from standard input.
show_claims() {
  kubectl -n "$NAMESPACE" exec --request-timeout=25s -i curl-client -- python3 -I -c '
import base64, json, sys
token = sys.stdin.read().strip()
payload = token.split(".")[1]
payload += "=" * (-len(payload) % 4)
claims = json.loads(base64.urlsafe_b64decode(payload))
aud = claims.get("aud", [])
if isinstance(aud, str):
    aud = [aud]
print("iss=%s aud=%s" % (claims.get("iss"), ",".join(aud)))'
}

read_token() {
  kubectl -n "$NAMESPACE" exec --request-timeout=25s cloud-token-holder -- cat "$1"
}

# Shows the claims of the token in $2 (named $1) and ends the script unless its only audience is $3,
# so that a rejection below is the rejection of a token for that audience.
expect_audience() {
  local claims
  claims=$(printf '%s' "$2" | show_claims)
  if [ -z "$claims" ]; then
    echo "Could not read the claims of the $1 token in the pod curl-client."
    exit 1
  fi
  echo "The $1 token has $claims"
  case "$claims" in
    *" aud=$3") ;;
    *) echo "The $1 token does not have the single audience $3."; exit 1 ;;
  esac
}

failed=false

# Sends the token in $2 (named $1) to the receiver $3 at the URL $4 and compares the answer with
# $5: "accepted" is HTTP status 200, "rejected" is status 401 with the text of the extension.
# Status 000 means that the gateway did not answer, so the request is repeated until the deadline.
check() {
  local name=$1 token=$2 receiver=$3 url=$4 want=$5 response status attempt=0
  while true; do
    attempt=$((attempt + 1))
    response=$(printf '%s' "$token" | send_with_token "$url")
    status=${response%% *}
    [ -n "$status" ] && [ "$status" != "000" ] && break
    echo "Attempt $attempt: no answer from the gateway at $url."
    [ "$SECONDS" -lt "$DEADLINE" ] || break
    sleep 5
  done
  if [ -z "$status" ] || [ "$status" = "000" ]; then
    echo "The gateway at $url did not answer the request with the $name token."
    exit 1
  fi
  if [ "$want" = "accepted" ] && [ "$status" = "200" ]; then
    echo "The $name token is accepted by the receiver $receiver (HTTP status 200)."
  elif [ "$want" = "rejected" ] && [ "$status" = "401" ] && echo "$response" | grep -q -F -- "authentication failed"; then
    echo "The $name token is rejected by the receiver $receiver (HTTP status 401, authentication failed)."
  else
    echo "The $name token on the receiver $receiver: the gateway answered \"$response\", expected $want."
    failed=true
  fi
}

DEFAULT_TOKEN=$(read_token /var/run/secrets/kubernetes.io/serviceaccount/token)
GATEWAY_TOKEN=$(read_token /var/run/secrets/gateway/token)
AWS_TOKEN=$(read_token /var/run/secrets/aws/token)
OPENSHIFT_TOKEN=$(read_token /var/run/secrets/openshift/serviceaccount/token)
for name in DEFAULT_TOKEN GATEWAY_TOKEN AWS_TOKEN OPENSHIFT_TOKEN; do
  if [ -z "${!name}" ]; then
    echo "Could not read $name from the pod cloud-token-holder."
    exit 1
  fi
done

# The audience of the default token is the API server's own, which differs between clusters
# (https://kubernetes.default.svc, or the issuer URL on a cluster with an external issuer such as AWS
# STS), so it is only shown.
echo "The default token has $(printf '%s' "$DEFAULT_TOKEN" | show_claims)"
expect_audience "gateway" "$GATEWAY_TOKEN" chainsaw-k8sauth-gateway
expect_audience "AWS STS" "$AWS_TOKEN" sts.amazonaws.com
expect_audience "OpenShift" "$OPENSHIFT_TOKEN" openshift

check "default" "$DEFAULT_TOKEN" 4318 "$DEFAULT_URL" accepted
check "gateway" "$GATEWAY_TOKEN" 4328 "$AUDIENCE_URL" accepted
check "AWS STS" "$AWS_TOKEN" 4318 "$DEFAULT_URL" rejected
check "AWS STS" "$AWS_TOKEN" 4328 "$AUDIENCE_URL" rejected
check "OpenShift" "$OPENSHIFT_TOKEN" 4318 "$DEFAULT_URL" rejected
check "OpenShift" "$OPENSHIFT_TOKEN" 4328 "$AUDIENCE_URL" rejected

if $failed; then
  exit 1
fi
echo "The tokens for AWS STS and OpenShift are rejected by the HTTP receivers 4318 and 4328."
