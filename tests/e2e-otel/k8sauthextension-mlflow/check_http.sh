#!/bin/bash
# This script sends OTLP/HTTP traces with curl to the two pipelines of the gateway, each with the
# token of a service account, and checks the answer of the gateway and where MLflow stored the
# trace. Each trace has a new random trace ID, so the script finds it in MLflow by that ID.
#
# The fixed pipeline (port 4318) only authenticates; it sets the workspace and the experiment of
# team-a and forwards the token, so MLflow makes the access check:
#   - the editor of team-a: stored in the experiment of team-a
#   - a viewer of team-a, and a sender without a RoleBinding: MLflow denies them (403), the
#     sender gets the denial
#   - a sender whose Role names the experiment of team-a: stored there
# The forwarding pipeline (port 4328) checks the workspace that the sender names in the
# X-MLFLOW-WORKSPACE header, and forwards both MLflow headers and the token:
#   - the editor of team-a, the admin of team-b and the MLflow integration of team-a, each to its
#     own workspace: stored in its experiment
#   - the editor of team-a with the experiment of team-b in the workspace of team-a: the gateway
#     lets it pass, MLflow does not find the experiment in that workspace (404)
#   - the editor of team-a to the workspace of team-b; a viewer of team-a, whose role lacks the
#     "update" verb that the access check needs; a sender without a RoleBinding; the sender whose
#     Role names one experiment; and a workspace header that names a namespace that does not
#     exist: the gateway denies them all ("access denied")
#   - no workspace header, or the header twice: the gateway rejects them
# The requests that the gateway rejects must never reach MLflow: its access log must count only
# the one request that the script sends after them.
# Last, no line of the logs of the gateway and of every container of the MLflow pod may have one
# of the tokens.

source ./lib.sh

GATEWAY_FIXED=4318
GATEWAY_FORWARD=4328
EDITOR_A="chainsaw-k8sauth-mlflow-editor-a"
ADMIN_B="chainsaw-k8sauth-mlflow-admin-b"
INTEGRATION_A="chainsaw-k8sauth-mlflow-integration-a"
VIEWER_A="chainsaw-k8sauth-mlflow-viewer-a"
NOBIND="chainsaw-k8sauth-mlflow-nobind"
NAMED="chainsaw-k8sauth-mlflow-named"
READER="chainsaw-k8sauth-mlflow-reader"
NOBIND_USER="system:serviceaccount:${NAMESPACE}:${NOBIND}"
# A namespace that does not exist, so the gateway's access check for it can never find a
# RoleBinding.
UNKNOWN_WORKSPACE="chainsaw-k8sauth-mlflow-no-such-ns"

TEAM_A_ID=$(kubectl -n "$NAMESPACE" get configmap chainsaw-k8sauth-mlflow-experiments -o jsonpath='{.data.team-a}')
TEAM_B_ID=$(kubectl -n "$NAMESPACE" get configmap chainsaw-k8sauth-mlflow-experiments -o jsonpath='{.data.team-b}')
if [ -z "$TEAM_A_ID" ] || [ -z "$TEAM_B_ID" ]; then
  echo "Could not read the IDs of the experiments from the ConfigMap chainsaw-k8sauth-mlflow-experiments."
  exit 1
fi

EDITOR_A_TOKEN=$(new_token "$EDITOR_A")
ADMIN_B_TOKEN=$(new_token "$ADMIN_B")
INTEGRATION_A_TOKEN=$(new_token "$INTEGRATION_A")
VIEWER_A_TOKEN=$(new_token "$VIEWER_A")
NOBIND_TOKEN=$(new_token "$NOBIND")
NAMED_TOKEN=$(new_token "$NAMED")
READER_TOKEN=$(new_token "$READER")
for token in "$EDITOR_A_TOKEN" "$ADMIN_B_TOKEN" "$INTEGRATION_A_TOKEN" "$VIEWER_A_TOKEN" "$NOBIND_TOKEN" "$NAMED_TOKEN" "$READER_TOKEN"; do
  if [ -z "$token" ]; then
    echo "Could not create the tokens of the service accounts."
    exit 1
  fi
  add_token_pieces "$token"
done

# Every trace that the script sends, and where it must be: "<workspace> <experiment ID>", or
# "none" when MLflow must not have it.
TRACES=()
EXPECTED=()
CASES=()

# Sends one trace and checks the answer. $1 names the case, $2 is the token, $3 the port of the
# gateway, $4 the expected HTTP status (several allowed as "401|403"), $5 a text that the answer
# must contain ("" for none), $6 where the trace must end up. The other arguments go to curl.
check_case() {
  local name=$1 token=$2 port=$3 status=$4 text=$5 where=$6 trace_id
  shift 6
  trace_id=$(openssl rand -hex 16)
  send_trace "$token" "$port" "k8sauth-mlflow-$name" "$trace_id" "$@"
  if ! [[ "|$status|" == *"|$STATUS|"* ]]; then
    echo "Case $name: the gateway answered \"$STATUS $BODY\", expected the status $status."
    exit 1
  fi
  if [ -n "$text" ] && ! printf '%s' "$BODY" | grep -q -F -- "$text"; then
    echo "Case $name: the gateway answered \"$STATUS $BODY\", expected the text \"$text\"."
    exit 1
  fi
  # The exporter of the gateway adds "HTTP Status Code" to an error that MLflow answered. An
  # answer with a text of the extension must not have it: the gateway itself must have rejected
  # the request.
  if [ -n "$text" ] && [[ "$text" != *"HTTP Status Code"* ]] && printf '%s' "$BODY" | grep -q -F -- "HTTP Status Code"; then
    echo "Case $name: the gateway answered \"$STATUS $BODY\", which is the answer of MLflow, expected a rejection of the gateway."
    exit 1
  fi
  echo "Case $name: the gateway answered with the status $STATUS${text:+ ($text)}."
  TRACES+=("$trace_id")
  EXPECTED+=("$where")
  CASES+=("$name")
}

# The fixed pipeline. The sender sets no MLflow header.
check_case fixed-editor "$EDITOR_A_TOKEN" "$GATEWAY_FIXED" 200 "" "$TEAM_A $TEAM_A_ID"
check_case fixed-viewer "$VIEWER_A_TOKEN" "$GATEWAY_FIXED" 403 "responded with HTTP Status Code 403" none
check_case fixed-nobind "$NOBIND_TOKEN" "$GATEWAY_FIXED" 403 "responded with HTTP Status Code 403" none
check_case fixed-named "$NAMED_TOKEN" "$GATEWAY_FIXED" 200 "" "$TEAM_A $TEAM_A_ID"

# The forwarding pipeline.
check_case forward-editor "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" 200 "" "$TEAM_A $TEAM_A_ID" \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"
check_case forward-admin "$ADMIN_B_TOKEN" "$GATEWAY_FORWARD" 200 "" "$TEAM_B $TEAM_B_ID" \
  -H "X-MLFLOW-WORKSPACE: $TEAM_B" -H "x-mlflow-experiment-id: $TEAM_B_ID"
check_case forward-integration "$INTEGRATION_A_TOKEN" "$GATEWAY_FORWARD" 200 "" "$TEAM_A $TEAM_A_ID" \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"
# MLflow checks the forwarded experiment header: the experiment of team-b is not in the
# workspace of team-a.
check_case forward-experiment-of-other-workspace "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" 404 "responded with HTTP Status Code 404" none \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_B_ID"

# The requests that the gateway rejects. MLflow must not get any of them.
REQUESTS_BEFORE=$(stable_otlp_requests) || { echo "Could not read the access log of MLflow, or its number of requests did not settle."; exit 1; }

# 401 on this collector; 403 or 400 on a collector with the change that lets an authenticator set
# the HTTP status. The text of the extension is the same on both.
check_case forward-editor-to-team-b "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" "401|403" "access denied" none \
  -H "X-MLFLOW-WORKSPACE: $TEAM_B" -H "x-mlflow-experiment-id: $TEAM_B_ID"
# The Role of the viewer lacks the "update" verb that the access check needs, so the gateway
# denies a sender that only reads.
check_case forward-viewer "$VIEWER_A_TOKEN" "$GATEWAY_FORWARD" "401|403" "access denied" none \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"
check_case forward-nobind "$NOBIND_TOKEN" "$GATEWAY_FORWARD" "401|403" "access denied" none \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"
# The Role of this sender names the experiment, which the access check of the gateway cannot do,
# so the gateway denies a sender that MLflow would accept (case fixed-named).
check_case forward-named "$NAMED_TOKEN" "$GATEWAY_FORWARD" "401|403" "access denied" none \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"
# A workspace header that names a namespace that does not exist: the gateway finds no
# RoleBinding there either.
check_case forward-unknown-workspace "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" "401|403" "access denied" none \
  -H "X-MLFLOW-WORKSPACE: $UNKNOWN_WORKSPACE" -H "x-mlflow-experiment-id: $TEAM_A_ID"
check_case forward-no-workspace-header "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" "401|400" "destination header is missing" none \
  -H "x-mlflow-experiment-id: $TEAM_A_ID"
check_case forward-workspace-header-twice "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" "401|400" "destination header is repeated" none \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"

# One request that MLflow gets. The script waits for a new line in the access log, and then until
# the number of requests settles, so that the log is complete up to here.
check_case forward-editor-after-rejections "$EDITOR_A_TOKEN" "$GATEWAY_FORWARD" 200 "" "$TEAM_A $TEAM_A_ID" \
  -H "X-MLFLOW-WORKSPACE: $TEAM_A" -H "x-mlflow-experiment-id: $TEAM_A_ID"
REQUESTS_AFTER=""
for attempt in $(seq 1 12); do
  REQUESTS_AFTER=$(mlflow_otlp_requests) && [ "$REQUESTS_AFTER" -gt "$REQUESTS_BEFORE" ] && break
  echo "Attempt $attempt: the access log of MLflow does not show the last request yet, retrying in 5s..."
  sleep 5
done
if ! [ "$REQUESTS_AFTER" -gt "$REQUESTS_BEFORE" ] 2>/dev/null; then
  echo "The access log of MLflow does not show the request of the case forward-editor-after-rejections, or could not be read."
  exit 1
fi
REQUESTS_AFTER=$(stable_otlp_requests) || { echo "Could not read the access log of MLflow after the requests that the gateway rejected, or its number of requests did not settle."; exit 1; }
if [ "$REQUESTS_AFTER" != $((REQUESTS_BEFORE + 1)) ]; then
  echo "MLflow answered $((REQUESTS_AFTER - REQUESTS_BEFORE)) OTLP requests since the requests that the gateway rejected, expected 1: a rejected request reached MLflow."
  exit 1
fi
echo "No request that the gateway rejected reached MLflow."

# Where MLflow stored the traces. A trace that must be stored is looked up in its workspace and
# must be in the expected experiment; a trace that must not be stored must be in neither
# workspace.
for i in "${!TRACES[@]}"; do
  read -r workspace experiment <<< "${EXPECTED[$i]}"
  for attempt in $(seq 1 12); do
    if [ "$workspace" = none ]; then
      if find_trace "$READER_TOKEN" "$TEAM_A" "${TRACES[$i]}" && [ "$TRACE_EXPERIMENT" = none ] &&
         find_trace "$READER_TOKEN" "$TEAM_B" "${TRACES[$i]}" && [ "$TRACE_EXPERIMENT" = none ]; then
        echo "Case ${CASES[$i]}: MLflow does not have the trace."
        break
      fi
      if [ -n "$TRACE_EXPERIMENT" ] && [ "$TRACE_EXPERIMENT" != none ]; then
        echo "Case ${CASES[$i]}: MLflow stored the trace in the experiment $TRACE_EXPERIMENT, expected no trace."
        exit 1
      fi
    else
      if find_trace "$READER_TOKEN" "$workspace" "${TRACES[$i]}" && [ "$TRACE_EXPERIMENT" != none ]; then
        if [ "$TRACE_EXPERIMENT" != "$experiment" ]; then
          echo "Case ${CASES[$i]}: MLflow stored the trace in the experiment $TRACE_EXPERIMENT, expected $experiment."
          exit 1
        fi
        echo "Case ${CASES[$i]}: MLflow stored the trace in the experiment $experiment of the workspace $workspace."
        break
      fi
    fi
    if [ "$attempt" = 12 ]; then
      echo "Case ${CASES[$i]}: could not find out where MLflow has the trace. The last answer of MLflow was \"$STATUS ${BODY:0:300}\"."
      exit 1
    fi
    echo "Attempt $attempt: case ${CASES[$i]}: MLflow answered \"$STATUS ${BODY:0:200}\", retrying in 5s..."
    sleep 5
  done
done

# No line of the logs of the gateway and of every container of the MLflow pod may have a token.
# The same search must find the sender that the gateway denied in the log of the gateway, and the
# OTLP requests in the logs of MLflow: a search that finds nothing at all cannot pass the test.
GATEWAY_LOGS=$(pod_logs "$GATEWAY_SELECTOR") || { echo "Could not read the log of the gateway."; exit 1; }
MLFLOW_LOGS=$(pod_logs "$MLFLOW_SELECTOR" "$MLFLOW_NAMESPACE" ALL) || { echo "Could not read the logs of MLflow."; exit 1; }
no_token_in "$GATEWAY_LOGS" "The log of the gateway"
no_token_in "$MLFLOW_LOGS" "The logs of MLflow"
FOUND=$(lines_with_any "$GATEWAY_LOGS" "$NOBIND_USER")
if [ $? -gt 1 ] || [ "$FOUND" = 0 ]; then
  echo "The search of the gateway log did not find the user $NOBIND_USER that the gateway denied: the search for the tokens cannot be trusted."
  exit 1
fi
FOUND=$(lines_with_any "$MLFLOW_LOGS" '"POST /v1/traces HTTP/1.1"')
if [ $? -gt 1 ] || [ "$FOUND" = 0 ]; then
  echo "The search of the MLflow logs did not find the OTLP requests: the search for the tokens cannot be trusted."
  exit 1
fi
echo "No line of the logs of the gateway and of the MLflow pod has a token."
