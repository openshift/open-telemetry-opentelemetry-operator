#!/bin/bash
# This script sends requests straight to the gateway collector that the gateway must reject:
# without a token, with a value that is no Kubernetes token, and with the token of a service
# account that Kubernetes RBAC does not allow to use the gateway. Each case goes to the metrics
# path and to the logs path. The script then checks that:
#   1. every answer of the gateway has the expected HTTP status and text, and no token,
#   2. the requests counter of the k8s_auth extension counted every rejected request, under the
#      outcome "unauthenticated" or "denied",
#   3. nothing of the rejected requests reached the pipelines of the gateway, and no value that
#      a sender set for an identity attribute did either,
#   4. the gateway wrote one log line for every rejected request, and no line of its log has a
#      token that was sent.
# A token never appears in the output of the test and never on a command line: it goes to the
# client pod on standard input, where curl reads the request header from it.

GATEWAY_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-gw"
GATEWAY_URL="https://chainsaw-k8sauth-gw-collector:4318"
METRICS_URL="http://chainsaw-k8sauth-gw-collector-monitoring:8888/metrics"

ALLOWED_SERVICE_ACCOUNT="chainsaw-k8sauth-sender-collector"
DENIED_SERVICE_ACCOUNT="chainsaw-k8sauth-no-access"
DENIED_USER="system:serviceaccount:${NAMESPACE}:${DENIED_SERVICE_ACCOUNT}"
# No Kubernetes token. The value is fixed, so that the script can search the log for it.
FAKE_TOKEN="chainsaw-k8sauth-fake-bearer-value"

# The service name of the accepted requests is new for every run of this script, so that their
# number in the output of the gateway is exact also when the script runs again on the same gateway.
ACCEPTED_SERVICE="k8sauth-direct-accepted-$(date +%s)-$$"
REJECTED_SERVICE="k8sauth-direct-rejected"

SIGNALS=(metrics logs)
# Every rejected case is sent this many times for each signal. The extension can answer a
# repeated request from its cache, and must count and log it like the first one.
REPEAT=2

# Prints an OTLP/HTTP request in JSON for the signal $1 with the service name $2.
payload() {
  local resource='"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"'"$2"'"}}]}'
  case "$1" in
    metrics) echo '{"resourceMetrics":[{'"$resource"',"scopeMetrics":[{"metrics":[{"name":"k8sauth.direct","gauge":{"dataPoints":[{"asInt":"1"}]}}]}]}]}' ;;
    logs)    echo '{"resourceLogs":[{'"$resource"',"scopeLogs":[{"logRecords":[{"body":{"stringValue":"sent by the check script"}}]}]}]}' ;;
  esac
}

# Sends a request for the signal $2 with the service name $3 and the bearer token $1, or with no
# token when $1 is empty. curl reads the request header from standard input. Sets STATUS to the
# HTTP status and BODY to the body of the answer of the gateway.
request() {
  local header="" data url="$GATEWAY_URL/v1/$2" response
  if [ -n "$1" ]; then
    header="Authorization: Bearer $1"
  fi
  data=$(payload "$2" "$3")
  response=$(printf '%s' "$header" | kubectl -n "$NAMESPACE" exec --request-timeout=60s -i curl-client -- \
    curl -sS -w '\n%{http_code}' --max-time 20 --cacert /certs/ca.crt \
    -H @- -H "Content-Type: application/json" -d "$data" "$url")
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

# Fails the test unless the last answer of the gateway has one of the HTTP statuses $2 (a list
# with spaces) and no token, and the text $3 when one is given. $1 names the request in the
# output.
expect_answer() {
  local leaked
  leaked=$(lines_with_any "$BODY" "${TOKEN_PATTERNS[@]}")
  if [ $? -gt 1 ] || [ "$leaked" != 0 ]; then
    # The answer is not printed: it has a token, or it could not be searched for one.
    echo "The answer of the gateway to $1 (HTTP status $STATUS) contains a token."
    exit 1
  fi
  case " $2 " in
    *" $STATUS "*) ;;
    *)
      echo "The gateway answered \"$STATUS $BODY\" to $1, expected the status $2."
      exit 1
      ;;
  esac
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

# Prints the value of the requests counter for the outcome $2 in the metrics $1, or "none" when
# the metrics have no such series. A series exists only after the first request with its outcome.
counter() {
  printf '%s\n' "$1" | awk -v outcome="outcome=\"$2\"" '
    (index($0, "otelcol_extension_k8s_auth_requests{") == 1 || index($0, "otelcol_extension_k8s_auth_requests_total{") == 1) &&
      index($0, "otelcol_component_id=\"k8s_auth\"") && index($0, outcome) {
        count = split($0, parts, "[}] "); split(parts[count], fields, " "); value = fields[1]; found = 1
      }
    END { print found ? value : "none" }'
}

# Succeeds when $1 is a whole number.
is_number() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
}

# Reads the requests counter of the extension from the metrics of the gateway and sets ACCEPTED,
# UNAUTHENTICATED and DENIED. Fails when the metrics cannot be read or are not those of the
# gateway: a read that failed must never count as "no request was counted".
read_counters() {
  local metrics
  metrics=$(kubectl -n "$NAMESPACE" exec --request-timeout=60s curl-client -- \
    curl -sS -f --max-time 10 "$METRICS_URL") || return 1
  ACCEPTED=$(counter "$metrics" accepted)
  UNAUTHENTICATED=$(counter "$metrics" unauthenticated)
  DENIED=$(counter "$metrics" denied)
  # The sender collector delivered metrics and logs before this script runs, so the gateway has
  # counted accepted requests. Metrics without that series are not the metrics of the gateway.
  if [ "$ACCEPTED" = none ]; then
    return 1
  fi
  if [ "$UNAUTHENTICATED" = none ]; then
    UNAUTHENTICATED=0
  fi
  if [ "$DENIED" = none ]; then
    DENIED=0
  fi
  is_number "$ACCEPTED" && is_number "$UNAUTHENTICATED" && is_number "$DENIED"
}

# The tokens of the two service accounts: one that may use the gateway and one that may not.
ALLOWED_TOKEN=$(kubectl -n "$NAMESPACE" create token "$ALLOWED_SERVICE_ACCOUNT" --duration=10m)
DENIED_TOKEN=$(kubectl -n "$NAMESPACE" create token "$DENIED_SERVICE_ACCOUNT" --duration=10m)
TOKEN_PATTERNS=("$FAKE_TOKEN")
if ! add_token_pieces "$ALLOWED_TOKEN" || ! add_token_pieces "$DENIED_TOKEN"; then
  echo "Could not create the tokens of the service accounts $ALLOWED_SERVICE_ACCOUNT and $DENIED_SERVICE_ACCOUNT."
  exit 1
fi

counters_read=false
for attempt in $(seq 1 12); do
  if read_counters; then
    counters_read=true
    break
  fi
  echo "Attempt $attempt: could not read the metrics of the gateway collector yet, retrying in 5s..."
  sleep 5
done
if ! $counters_read; then
  echo "Could not read the requests counter of the k8s_auth extension from the metrics of the gateway collector."
  exit 1
fi
ACCEPTED_BEFORE=$ACCEPTED
UNAUTHENTICATED_BEFORE=$UNAUTHENTICATED
DENIED_BEFORE=$DENIED
echo "The requests counter before the requests: accepted $ACCEPTED, unauthenticated $UNAUTHENTICATED, denied $DENIED."

SENT_ACCEPTED=0
SENT_UNAUTHENTICATED=0
SENT_DENIED=0

# The same request with a token that may use the gateway is accepted, so the rejections below
# are caused by the token and not by the request. Only the status is checked: the body of a
# successful answer is written by the collector and not by the extension.
for signal in "${SIGNALS[@]}"; do
  request "$ALLOWED_TOKEN" "$signal" "$ACCEPTED_SERVICE"
  expect_answer "a $signal request with the token of $ALLOWED_SERVICE_ACCOUNT" "200" ""
  SENT_ACCEPTED=$((SENT_ACCEPTED + 1))
done
echo "The requests with a token that may use the gateway are accepted (HTTP status 200)."

# 403 for a denied sender on a collector with the fix that lets an authenticator set the HTTP
# status, 401 without it. The text of the extension is the same on both.
for signal in "${SIGNALS[@]}"; do
  for _ in $(seq 1 "$REPEAT"); do
    request "" "$signal" "$REJECTED_SERVICE"
    expect_answer "a $signal request without a token" "401" "authentication failed"
    request "$FAKE_TOKEN" "$signal" "$REJECTED_SERVICE"
    expect_answer "a $signal request with a value that is no Kubernetes token" "401" "authentication failed"
    SENT_UNAUTHENTICATED=$((SENT_UNAUTHENTICATED + 2))
    request "$DENIED_TOKEN" "$signal" "$REJECTED_SERVICE"
    expect_answer "a $signal request with the token of $DENIED_SERVICE_ACCOUNT" "401 403" "access denied"
    SENT_DENIED=$((SENT_DENIED + 1))
  done
done
echo "The gateway rejected $SENT_UNAUTHENTICATED requests without a valid token (authentication failed) and $SENT_DENIED requests of a sender without access (access denied)."

# Only this script sends requests that the gateway rejects, so the two counters must have grown
# by exactly the number of requests. Accepted requests can also come from the sender collector.
WANT_ACCEPTED=$((ACCEPTED_BEFORE + SENT_ACCEPTED))
WANT_UNAUTHENTICATED=$((UNAUTHENTICATED_BEFORE + SENT_UNAUTHENTICATED))
WANT_DENIED=$((DENIED_BEFORE + SENT_DENIED))
counted=false
for attempt in $(seq 1 12); do
  if ! read_counters; then
    echo "Attempt $attempt: could not read the metrics of the gateway collector, retrying in 5s..."
    sleep 5
    continue
  fi
  if [ "$UNAUTHENTICATED" = "$WANT_UNAUTHENTICATED" ] && [ "$DENIED" = "$WANT_DENIED" ] && [ "$ACCEPTED" -ge "$WANT_ACCEPTED" ]; then
    counted=true
    break
  fi
  echo "Attempt $attempt: the requests counter is at accepted $ACCEPTED, unauthenticated $UNAUTHENTICATED, denied $DENIED; expected at least $WANT_ACCEPTED, exactly $WANT_UNAUTHENTICATED and exactly $WANT_DENIED."
  sleep 5
done
if ! $counted; then
  echo "The requests counter of the k8s_auth extension did not count the rejected requests."
  exit 1
fi
echo "The requests counter counted every rejected request: unauthenticated $UNAUTHENTICATED_BEFORE to $UNAUTHENTICATED, denied $DENIED_BEFORE to $DENIED."

for attempt in $(seq 1 12); do
  POD=$(kubectl -n "$NAMESPACE" get pods -l "$GATEWAY_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  # A log that cannot be read proves nothing, so the checks are repeated instead of passed.
  if [ -z "$POD" ] || ! LOGS=$(kubectl -n "$NAMESPACE" logs "$POD" --tail=-1); then
    echo "Attempt $attempt: could not read the log of the gateway collector, retrying in 5s..."
    sleep 5
    continue
  fi

  # Nothing of a rejected request may reach a pipeline of the gateway.
  if printf '%s\n' "$LOGS" | grep -q -F -- "service.name: Str($REJECTED_SERVICE)"; then
    echo "Data of a rejected request reached a pipeline of the gateway collector."
    exit 1
  fi

  # Also at the end of the test, no value that a sender set for an identity attribute may have
  # passed the gateway. The first check script looked only at what had arrived by then.
  if printf '%s\n' "$LOGS" | grep -q -F -- "Str(spoofed)"; then
    echo "A sender-set identity attribute (spoofed) passed the gateway collector."
    exit 1
  fi

  # The same data with a token that may use the gateway did arrive, once for each signal.
  ARRIVED=$(printf '%s\n' "$LOGS" | grep -c -F -- "service.name: Str($ACCEPTED_SERVICE)")
  # One log line for every rejected request since the gateway started, which is what the
  # counter counts. The gateway has log sampling turned off, so no line is left out.
  UNAUTHENTICATED_LINES=$(printf '%s\n' "$LOGS" | grep -c -F -- "Request rejected: unauthenticated")
  DENIED_LINES=$(printf '%s\n' "$LOGS" | grep -c -F -- "Request rejected: denied")
  if [ "$ARRIVED" != "$SENT_ACCEPTED" ] || [ "$UNAUTHENTICATED_LINES" != "$UNAUTHENTICATED" ] || [ "$DENIED_LINES" != "$DENIED" ]; then
    echo "Attempt $attempt: the log of the gateway has $ARRIVED of $SENT_ACCEPTED accepted requests, $UNAUTHENTICATED_LINES of $UNAUTHENTICATED lines for unauthenticated requests and $DENIED_LINES of $DENIED lines for denied requests."
    sleep 5
    continue
  fi

  # The search for the tokens must be able to find something in this log. Every line for a
  # denied request names the user, so the same search must find the user name.
  USER_LINES=$(lines_with_any "$LOGS" "$DENIED_USER")
  if [ "$USER_LINES" != "$DENIED_LINES" ]; then
    echo "The search of the gateway log found the user $DENIED_USER in $USER_LINES lines, expected $DENIED_LINES: the search for the tokens cannot be trusted."
    exit 1
  fi

  TOKEN_LINES=$(lines_with_any "$LOGS" "${TOKEN_PATTERNS[@]}")
  if [ $? -gt 1 ] || [ "$TOKEN_LINES" != 0 ]; then
    # The lines are not printed, because they have a token.
    echo "${TOKEN_LINES:-Some} lines of the log of the gateway collector contain a token or a piece of one."
    exit 1
  fi

  echo "The gateway collector logged one line for each of the $UNAUTHENTICATED_LINES unauthenticated and $DENIED_LINES denied requests, and no line of its log has a token."
  exit 0
done

echo "The log of the gateway collector does not have one line for every rejected request."
exit 1
