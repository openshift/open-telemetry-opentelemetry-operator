#!/bin/bash
# This script checks the pipeline of the gateway that sets a fixed tenant header and forwards
# the token of the sender to a backend that checks the token itself. It sends two requests
# straight to the gateway, each with the token of a service account that the gateway accepts:
#   1. The backend allows the first sender. The backend must have received the fixed tenant
#      header, not the one that the sender set, and the token of the sender unchanged.
#   2. The backend denies the second sender. The pipeline is synchronous, so the sender must get
#      the denial of the backend as the answer, and its data must not be in the backend.
# It searches every answer and the logs of the gateway and the backend for the two tokens, before
# it prints anything from them: no line may have one of them, or 30 characters in a row of one.
# A token never appears in the output of the test and never on a command line: it goes to the
# client pod on standard input, where curl reads the request header from it. The backend shows
# a SHA-256 digest of the Authorization header that it received, never the header itself.

GATEWAY_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-gw"
BACKEND_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-backend"
GATEWAY_URL="https://chainsaw-k8sauth-gw-collector:4318/v1/traces"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

ALLOWED_SERVICE_ACCOUNT="chainsaw-k8sauth-backend-allowed"
DENIED_SERVICE_ACCOUNT="chainsaw-k8sauth-backend-denied"
ALLOWED_USER="system:serviceaccount:${NAMESPACE}:${ALLOWED_SERVICE_ACCOUNT}"
DENIED_USER="system:serviceaccount:${NAMESPACE}:${DENIED_SERVICE_ACCOUNT}"
FIXED_TENANT="chainsaw-k8sauth-fixed-tenant"

# The service names are new for every run of this script, so that the numbers below are exact
# also when the script runs again on the same collectors.
RUN="$(date +%s)-$$"
ACCEPTED_SERVICE="k8sauth-fwd-accepted-$RUN"
DENIED_SERVICE="k8sauth-fwd-denied-$RUN"

# The line that the extension of the backend writes when it denies a sender, and the line that
# the exporter of the gateway writes when the backend rejects its request.
BACKEND_DENIED="Request rejected: denied"
GATEWAY_REJECTED="Exporting failed. Rejecting data."

# Prints an OTLP/HTTP trace request in JSON with the service name $1.
payload() {
  echo '{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"'"$1"'"}}]},"scopeSpans":[{"spans":[{"traceId":"5b8efff798038103d269b633813fc60c","spanId":"eee19b7ec3c1b174","name":"sent by the check script","kind":1,"startTimeUnixNano":"1764662400000000000","endTimeUnixNano":"1764662401000000000"}]}]}]}'
}

# Sends a trace with the service name $2 and the bearer token $1 to the gateway. The request
# also sets the tenant header of the backend itself, which the gateway must replace. curl reads
# the Authorization header from standard input. Sets STATUS to the HTTP status and BODY to the
# body of the answer of the gateway.
request() {
  local data response
  data=$(payload "$2")
  response=$(printf 'Authorization: Bearer %s' "$1" | kubectl -n "$NAMESPACE" exec --request-timeout=60s -i curl-client -- \
    curl -sS -w '\n%{http_code}' --max-time 20 --cacert /certs/ca.crt \
    -H @- -H "Content-Type: application/json" -H "X-Scope-OrgID: spoofed" -d "$data" "$GATEWAY_URL")
  STATUS=${response##*$'\n'}
  BODY=${response%$'\n'*}
  # An answer that was cut off has no status at its end. All of it is then kept as the body, so
  # that it is searched for a token and never printed as the status.
  case "$STATUS" in
    [0-9][0-9][0-9]) ;;
    *)
      STATUS=incomplete
      BODY=$response
      ;;
  esac
}

# Prints how many lines of the text $1 contain one of the other arguments. The arguments reach
# grep through a pipe, not on its command line.
lines_with_any() {
  local text=$1
  shift
  printf '%s\n' "$text" | grep -c -F -f <(printf '%s\n' "$@")
}

# Prints how many lines of the text $1 contain every one of the other arguments.
lines_with_all() {
  local text=$1 pattern
  shift
  for pattern in "$@"; do
    text=$(printf '%s\n' "$text" | grep -F -- "$pattern")
  done
  printf '%s\n' "$text" | grep -c .
}

# Fails the test unless the last answer of the gateway has the HTTP status $2 and no token, and
# the text $3 when one is given. $1 names the request in the output.
expect_answer() {
  local leaked
  leaked=$(lines_with_any "$BODY" "${TOKEN_PATTERNS[@]}")
  if [ $? -gt 1 ] || [ "$leaked" != 0 ]; then
    # The answer is not printed: it has a token, or it could not be searched for one.
    echo "The answer of the gateway to $1 (HTTP status $STATUS) contains a token."
    exit 1
  fi
  if [ "$STATUS" != "$2" ]; then
    echo "The gateway answered \"$STATUS $BODY\" to $1, expected the status $2."
    exit 1
  fi
  if [ -n "$3" ] && ! printf '%s\n' "$BODY" | grep -q -F -- "$3"; then
    echo "The gateway answered \"$STATUS $BODY\" to $1, expected the text \"$3\"."
    exit 1
  fi
}

# Adds pieces of the service account token $1 to TOKEN_PATTERNS: every 20 characters of it that
# start at a multiple of 10. Any 30 characters in a row of the token have such a piece, so the
# search also finds a token that was cut short. Fails when $1 does not look like a service
# account token.
add_token_pieces() {
  local token=$1 start
  case "$token" in
    *[[:space:]]*|*.*.*.*) return 1 ;;
    *.*.*) ;;
    *) return 1 ;;
  esac
  if [ "${#token}" -lt 100 ]; then
    return 1
  fi
  for ((start = 0; start + 20 <= ${#token}; start += 10)); do
    TOKEN_PATTERNS+=("${token:start:20}")
  done
}

# Reads the logs of the gateway and the backend collector into GATEWAY_LOGS and BACKEND_LOGS.
# Fails when one of them cannot be read: a log that was not read proves nothing.
read_logs() {
  local gateway backend
  gateway=$(kubectl -n "$NAMESPACE" get pods -l "$GATEWAY_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  backend=$(kubectl -n "$NAMESPACE" get pods -l "$BACKEND_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  if [ -z "$gateway" ] || [ -z "$backend" ]; then
    return 1
  fi
  GATEWAY_LOGS=$(kubectl -n "$NAMESPACE" logs "$gateway" --tail=-1) || return 1
  BACKEND_LOGS=$(kubectl -n "$NAMESPACE" logs "$backend" --tail=-1) || return 1
}

# The tokens of the two senders. Both are valid, so the gateway accepts both.
ALLOWED_TOKEN=$(kubectl -n "$NAMESPACE" create token "$ALLOWED_SERVICE_ACCOUNT" --duration=10m)
DENIED_TOKEN=$(kubectl -n "$NAMESPACE" create token "$DENIED_SERVICE_ACCOUNT" --duration=10m)
TOKEN_PATTERNS=()
if ! add_token_pieces "$ALLOWED_TOKEN" || ! add_token_pieces "$DENIED_TOKEN"; then
  echo "Could not create the tokens of the service accounts $ALLOWED_SERVICE_ACCOUNT and $DENIED_SERVICE_ACCOUNT."
  exit 1
fi

# The digest that the backend must show for the first sender: of the header value as curl
# sends it. openssl reads it from standard input.
EXPECTED_DIGEST=$(printf 'Bearer %s' "$ALLOWED_TOKEN" | openssl dgst -sha256 -r | cut -d' ' -f1)
case "$EXPECTED_DIGEST" in
  *[!0-9a-f]*|'')
    echo "Could not make the SHA-256 digest of the Authorization header with openssl."
    exit 1
    ;;
esac

# How often the backend has denied the second sender, and how often the exporter of the gateway
# has had a request rejected, before this run.
logs_read=false
for attempt in $(seq 1 12); do
  if read_logs; then
    logs_read=true
    break
  fi
  echo "Attempt $attempt: could not read the logs of the collectors yet, retrying in 5s..."
  sleep 5
done
if ! $logs_read; then
  echo "Could not read the logs of the gateway and the backend collector."
  exit 1
fi
DENIALS_BEFORE=$(lines_with_all "$BACKEND_LOGS" "$BACKEND_DENIED" "\"user\": \"$DENIED_USER\"")
REJECTIONS_BEFORE=$(lines_with_all "$GATEWAY_LOGS" "$GATEWAY_REJECTED" "PermissionDenied")

request "$ALLOWED_TOKEN" "$ACCEPTED_SERVICE"
expect_answer "the request of $ALLOWED_SERVICE_ACCOUNT" "200" ""
echo "The request of the sender that the backend allows is accepted (HTTP status 200)."

# The gateway accepts the token and the backend denies it. The sender gets the answer of the
# backend: 403 for PermissionDenied, with the text of the extension of the backend.
request "$DENIED_TOKEN" "$DENIED_SERVICE"
expect_answer "the request of $DENIED_SERVICE_ACCOUNT" "403" "access denied"
echo "The sender that the backend denies gets the denial as the answer of the gateway (HTTP status 403, access denied)."

for attempt in $(seq 1 12); do
  if ! read_logs; then
    echo "Attempt $attempt: could not read the logs of the collectors, retrying in 5s..."
    sleep 5
    continue
  fi

  # No line of the two logs may have a token. This comes first, before anything from a log is
  # printed below: a line with a token is never shown.
  TOKEN_LINES=$(lines_with_any "$GATEWAY_LOGS"$'\n'"$BACKEND_LOGS" "${TOKEN_PATTERNS[@]}")
  if [ $? -gt 1 ] || [ "$TOKEN_LINES" != 0 ]; then
    echo "${TOKEN_LINES:-Some} lines of the logs of the gateway and the backend collector contain a token or a piece of one."
    exit 1
  fi

  # The data of the denied sender must not be in the backend, and the tenant header that a
  # sender set must not be either.
  if printf '%s\n' "$BACKEND_LOGS" | grep -q -F -e "service.name: Str($DENIED_SERVICE)" -e "Str(spoofed)"; then
    echo "The data of the denied sender, or a value that a sender set (spoofed), reached the backend collector."
    exit 1
  fi

  # The block of the accepted request, as the backend received it.
  BLOCK=$(printf '%s\n' "$BACKEND_LOGS" | awk -f "$SCRIPT_DIR/resource_blocks.awk" | awk -F'\t' -v service="$ACCEPTED_SERVICE" '$2 == service')
  FOUND=$(printf '%s\n' "$BLOCK" | grep -c .)
  DENIALS=$(lines_with_all "$BACKEND_LOGS" "$BACKEND_DENIED" "\"user\": \"$DENIED_USER\"")
  REJECTIONS=$(lines_with_all "$GATEWAY_LOGS" "$GATEWAY_REJECTED" "PermissionDenied")
  if [ "$FOUND" != 1 ] || [ "$DENIALS" != $((DENIALS_BEFORE + 1)) ] || [ "$REJECTIONS" != $((REJECTIONS_BEFORE + 1)) ]; then
    echo "Attempt $attempt: the backend has $FOUND blocks of the accepted request (expected 1) and $DENIALS lines for the denied sender (expected $((DENIALS_BEFORE + 1))); the gateway has $REJECTIONS lines for a rejected request to the backend (expected $((REJECTIONS_BEFORE + 1)))."
    sleep 5
    continue
  fi

  IFS=$'\t' read -r _ _ RECEIVER TENANT SUBJECT DIGEST SENDER _ <<< "$BLOCK"
  if [ "$RECEIVER" != checked ]; then
    echo "The accepted request arrived at the receiver \"$RECEIVER\" of the backend, expected \"checked\"."
    exit 1
  fi
  if [ "$TENANT" != "$FIXED_TENANT" ]; then
    echo "The backend received the tenant header \"$TENANT\", expected the fixed value \"$FIXED_TENANT\"."
    exit 1
  fi
  # The gateway and the backend both found the sender in the token.
  if [ "$SENDER" != "$ALLOWED_USER" ] || [ "$SUBJECT" != "$ALLOWED_USER" ]; then
    echo "The gateway found the sender \"$SENDER\" and the backend \"$SUBJECT\" in the token, expected \"$ALLOWED_USER\" for both."
    exit 1
  fi
  if [ "$DIGEST" != "$EXPECTED_DIGEST" ]; then
    echo "The backend received another Authorization header than the sender sent: the SHA-256 digests differ."
    exit 1
  fi

  # The gateway accepted the token of the denied sender: the request passed the receiver and
  # the exporter sent it on. So the gateway has no rejection line of its own for that sender.
  if [ "$(lines_with_all "$GATEWAY_LOGS" "Request rejected" "$DENIED_USER")" != 0 ]; then
    echo "The gateway rejected the sender $DENIED_USER itself, so the denial did not come from the backend."
    exit 1
  fi

  # The search for the tokens at the start of this round found nothing. It must be able to find
  # something in these logs: the same search must find the name of the denied sender in the log
  # of the backend.
  if [ "$(lines_with_any "$BACKEND_LOGS" "$DENIED_USER")" = 0 ]; then
    echo "The search of the backend log did not find the user $DENIED_USER: the search for the tokens cannot be trusted."
    exit 1
  fi

  echo "The backend received the fixed tenant header and the token of the sender unchanged, the denied sender got the denial of the backend, and no line of the two logs has a token."
  exit 0
done

echo "The backend collector and the gateway collector do not show the two requests as expected."
exit 1
