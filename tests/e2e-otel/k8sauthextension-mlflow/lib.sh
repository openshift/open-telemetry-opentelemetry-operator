#!/bin/bash
# Functions for the scripts of this test. A script sources this file.
#
# A token never appears in the output of the test and never on a command line: it goes to the
# client pod on standard input, where curl reads the Authorization header from it. Every answer is
# searched for the tokens of the script before anything from it is printed.

# RHOAI's MLflow: a Service in the namespace redhat-ods-applications, with a certificate from the
# OpenShift service CA (see mlflow-ca.yaml), and two containers in its pod.
MLFLOW_URL="https://mlflow.redhat-ods-applications.svc:8443"
MLFLOW_NAMESPACE="redhat-ods-applications"
MLFLOW_SELECTOR="app=mlflow"
GATEWAY_HOST="chainsaw-k8sauth-gw-collector"
TEAM_A="chainsaw-k8sauth-mlflow-team-a"
TEAM_B="chainsaw-k8sauth-mlflow-team-b"
GATEWAY_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-gw"

TOKEN_PATTERNS=()

# Prints a new token of the service account $1 and adds pieces of it to TOKEN_PATTERNS: every 20
# characters that start at a multiple of 10. Any 30 characters in a row of the token have such a
# piece, so the search also finds a token that was cut short. Fails when the API server did not
# give something that looks like a service account token. Call it as NAME=$(new_token SA) and
# then add_token_pieces "$NAME", because the command substitution cannot change TOKEN_PATTERNS.
new_token() {
  local token
  token=$(kubectl -n "$NAMESPACE" create token "$1" --duration=10m) || return 1
  case "$token" in
    *[[:space:]]*|*.*.*.*) return 1 ;;
    *.*.*) ;;
    *) return 1 ;;
  esac
  if [ "${#token}" -lt 100 ]; then
    return 1
  fi
  printf '%s' "$token"
}

add_token_pieces() {
  local token=$1 start
  for ((start = 0; start + 20 <= ${#token}; start += 10)); do
    TOKEN_PATTERNS+=("${token:start:20}")
  done
}

# Prints how many lines of the text $1 contain one of the other arguments. The arguments reach
# grep through a pipe, not on its command line. Returns 2 when grep fails.
lines_with_any() {
  local text=$1
  shift
  printf '%s\n' "$text" | grep -c -F -f <(printf '%s\n' "$@")
  [ "${PIPESTATUS[1]}" -le 1 ] || return 2
}

# The shape of a JSON Web Token, as every service account token has it. It finds the tokens that
# a script did not create, such as those of the sender collectors.
JWT_PATTERN='eyJ[A-Za-z0-9_-]{10,}\.eyJ'

# Prints how many lines of the text $1 match the extended regular expression $2. Returns 2 when
# grep fails.
lines_matching() {
  printf '%s\n' "$1" | grep -c -E -- "$2"
  [ "${PIPESTATUS[1]}" -le 1 ] || return 2
}

# Fails the script when the text $1 has a token, or could not be searched for one. $2 says what
# the text is. It prints nothing of the text.
no_token_in() {
  local found
  found=$(lines_with_any "$1" "${TOKEN_PATTERNS[@]}")
  if [ $? -gt 1 ] || [ "$found" != 0 ]; then
    echo "$2 contains a token, or could not be searched for one."
    exit 1
  fi
  found=$(lines_matching "$1" "$JWT_PATTERN")
  if [ $? -gt 1 ] || [ "$found" != 0 ]; then
    echo "$2 contains a token, or could not be searched for one."
    exit 1
  fi
}

# Sends a request with curl from the client pod. $1 is the bearer token, $2 the CA file to verify
# the server with (the gateway's own CA at /certs/ca.crt, or the service CA of MLflow at
# /mlflow-ca/service-ca.crt); the other arguments go to curl. Sets STATUS to the HTTP status and
# BODY to the body of the answer, on one line. Fails the script when the answer has a token,
# before anything of it can be printed.
client_curl() {
  local token=$1 cafile=$2 response
  shift 2
  response=$(printf 'Authorization: Bearer %s' "$token" | kubectl -n "$NAMESPACE" exec --request-timeout=60s -i curl-client -- \
    curl -sS -w '\n%{http_code}' --max-time 20 --cacert "$cafile" -H @- "$@" 2>&1)
  STATUS=${response##*$'\n'}
  BODY=${response%$'\n'*}
  # An answer that was cut off, or an error of curl, has no status at its end. All of it is then
  # kept as the body, so that it is searched for a token and never printed as the status.
  case "$STATUS" in
    [0-9][0-9][0-9]) ;;
    *)
      STATUS=incomplete
      BODY=$response
      ;;
  esac
  BODY=$(printf '%s' "$BODY" | tr -d '\n')
  no_token_in "$BODY" "An answer to the client pod"
}

# Calls the REST API of MLflow in the workspace $2 with the token $1: method $3, path $4 and, for
# a POST, the JSON body $5. Sets STATUS and BODY.
mlflow_api() {
  local token=$1 workspace=$2 method=$3 path=$4 data=${5:-}
  local args=(-X "$method" -H "X-MLFLOW-WORKSPACE: $workspace")
  if [ -n "$data" ]; then
    args+=(-H "Content-Type: application/json" -d "$data")
  fi
  client_curl "$token" /mlflow-ca/service-ca.crt "${args[@]}" "$MLFLOW_URL$path"
}

# Prints an OTLP/HTTP trace request in JSON with one span: service name $1 and trace ID $2.
payload() {
  local now span_id
  now=$(date +%s)
  span_id=$(openssl rand -hex 8)
  echo '{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"'"$1"'"}}]},"scopeSpans":[{"spans":[{"traceId":"'"$2"'","spanId":"'"$span_id"'","name":"sent by the check script","kind":1,"startTimeUnixNano":"'"$now"'000000000","endTimeUnixNano":"'"$now"'500000000"}]}]}]}'
}

# Sends a trace with the token $1 to the port $2 of the gateway over OTLP/HTTP, with the service
# name $3 and the trace ID $4. The other arguments go to curl, for example the MLflow headers.
# Sets STATUS and BODY.
send_trace() {
  local token=$1 port=$2 service=$3 trace_id=$4
  shift 4
  client_curl "$token" /certs/ca.crt -H "Content-Type: application/json" -d "$(payload "$service" "$trace_id")" "$@" \
    "https://$GATEWAY_HOST:$port/v1/traces"
}

# Looks up the trace with the ID $3 in the workspace $2 of MLflow, with the token $1 of the
# reader. Sets TRACE_EXPERIMENT to the ID of the experiment that holds it, or to "none" when
# MLflow does not have it. Returns 1 for any other answer.
find_trace() {
  TRACE_EXPERIMENT=""
  mlflow_api "$1" "$2" GET "/mlflow/api/3.0/mlflow/traces/get?trace_id=tr-$3"
  case "$STATUS" in
    200)
      TRACE_EXPERIMENT=$(printf '%s' "$BODY" | grep -o '"experiment_id": *"[0-9]*"' | head -1 | grep -o '[0-9][0-9]*')
      [ -n "$TRACE_EXPERIMENT" ]
      ;;
    404)
      if printf '%s' "$BODY" | grep -q -F "Trace with ID tr-$3"; then
        TRACE_EXPERIMENT=none
      else
        return 1
      fi
      ;;
    *)
      return 1
      ;;
  esac
}

# Prints the logs of the pod with the label selector $1, in the namespace $2 (default
# $NAMESPACE, the namespace of the test) and the container $3 (default: the pod's only
# container; required when the pod has more than one, such as MLflow's). $3 = ALL prints the logs
# of every container of the pod, for the search for tokens. Fails when there is no such pod, more
# than one of them, or its log cannot be read: a log that was not read proves nothing, and a count
# of log lines from more than one pod (such as a reused MLflow with several replicas) would not be
# the count of one pod's access log. The MLflow that this test creates has one replica.
pod_logs() {
  local selector=$1 ns=${2:-$NAMESPACE} container=${3:-} names count
  local -a pods
  names=$(kubectl -n "$ns" get pods -l "$selector" -o jsonpath='{.items[*].metadata.name}') || return 1
  read -r -a pods <<< "$names"
  count=${#pods[@]}
  if [ "$count" -eq 0 ]; then
    return 1
  fi
  if [ "$count" -gt 1 ]; then
    echo "The selector $selector in the namespace $ns matches $count pods, expected 1." >&2
    return 1
  fi
  if [ "$container" = ALL ]; then
    kubectl -n "$ns" logs "${pods[0]}" --all-containers=true --tail=-1
  elif [ -n "$container" ]; then
    kubectl -n "$ns" logs "${pods[0]}" -c "$container" --tail=-1
  else
    kubectl -n "$ns" logs "${pods[0]}" --tail=-1
  fi
}

# Prints how many OTLP requests MLflow has answered, from its access log in the container mlflow.
# Fails when the log cannot be read.
mlflow_otlp_requests() {
  local logs
  logs=$(pod_logs "$MLFLOW_SELECTOR" "$MLFLOW_NAMESPACE" mlflow) || return 1
  printf '%s\n' "$logs" | grep -c -F '"POST /v1/traces HTTP/1.1"'
  return 0
}

# Prints the number of OTLP requests in the access log of MLflow once two reads 5 seconds apart
# agree, so that no line of a request that MLflow already answered is still on its way to the log.
# Returns 1 when the log could not be read, or the number did not settle within a minute.
stable_otlp_requests() {
  local previous="" current
  for _ in $(seq 1 12); do
    if current=$(mlflow_otlp_requests); then
      if [ "$current" = "$previous" ]; then
        printf '%s\n' "$current"
        return 0
      fi
      previous=$current
    fi
    sleep 5
  done
  return 1
}

# Sets TRACE_COUNT to how many traces of the experiment $3 in the workspace $2 have the tag
# test.case with the value $4, searched with the token $1 of the reader. Returns 1 when the search
# fails. MLflow turns the resource attributes of a span into tags of its trace.
count_traces() {
  local filter body
  TRACE_COUNT=""
  filter='tag.`test.case` = '"'$4'"
  body='{"locations":[{"type":"MLFLOW_EXPERIMENT","mlflow_experiment":{"experiment_id":"'"$3"'"}}],"filter":"'"$filter"'","max_results":100}'
  mlflow_api "$1" "$2" POST /mlflow/api/3.0/mlflow/traces/search "$body"
  [ "$STATUS" = 200 ] || return 1
  TRACE_COUNT=$(printf '%s' "$BODY" | grep -o '"trace_id": *"tr-' | grep -c .)
  return 0
}
