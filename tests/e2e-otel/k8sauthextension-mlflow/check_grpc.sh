#!/bin/bash
# This script checks the gRPC senders, after each of them sent 3 traces:
#   - the editor of team-a, with the workspace and the experiment of team-a, through the
#     forwarding pipeline: MLflow has the 3 traces in the experiment of team-a
#   - the editor of team-a, without MLflow headers, through the fixed pipeline: MLflow has the 3
#     traces in the experiment of team-a and none in the experiment of team-b
#   - the editor of team-a, with the workspace and the experiment of team-b, through the
#     forwarding pipeline: the gateway denies it, the sender logs PermissionDenied with the text of
#     the extension, and MLflow has none of its traces in the experiments of team-a and team-b
#   - a sender without a RoleBinding, through the fixed pipeline: MLflow denies it, the sender
#     logs PermissionDenied with the status 403 of MLflow, and MLflow has none of its traces in
#     the experiments of team-a and team-b
# Last, no line of the logs of the gateway, of every container of the MLflow pod and of the sender
# collectors may have a token. The tokens of the sender collectors are in their pods, so the
# search looks for the shape of a token.

source ./lib.sh

SENDER_A_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-mlflow-sender-a"
SENDER_NOBIND_SELECTOR="app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/instance=${NAMESPACE}.chainsaw-k8sauth-mlflow-sender-nobind"

TEAM_A_ID=$(kubectl -n "$NAMESPACE" get configmap chainsaw-k8sauth-mlflow-experiments -o jsonpath='{.data.team-a}')
TEAM_B_ID=$(kubectl -n "$NAMESPACE" get configmap chainsaw-k8sauth-mlflow-experiments -o jsonpath='{.data.team-b}')
RUN_ID=$(kubectl -n "$NAMESPACE" get configmap chainsaw-k8sauth-mlflow-experiments -o jsonpath='{.data.run-id}')
if [ -z "$TEAM_A_ID" ] || [ -z "$TEAM_B_ID" ] || [ -z "$RUN_ID" ]; then
  echo "Could not read the IDs of the experiments or the run ID from the ConfigMap chainsaw-k8sauth-mlflow-experiments."
  exit 1
fi
# The tags that the gRPC sender collectors stamped, with this run's ID: a trace of an earlier run
# of this test on the same MLflow cannot match them.
TAG_ALLOWED="grpc-allowed-$RUN_ID"
TAG_FIXED="grpc-fixed-$RUN_ID"
TAG_OTHER_WORKSPACE="grpc-other-workspace-$RUN_ID"
TAG_NOBIND="grpc-nobind-$RUN_ID"

READER_TOKEN=$(new_token chainsaw-k8sauth-mlflow-reader)
if [ -z "$READER_TOKEN" ]; then
  echo "Could not create the token of the reader."
  exit 1
fi
add_token_pieces "$READER_TOKEN"

# Prints how many lines of the text $1 contain every one of the other arguments.
lines_with_all() {
  local text=$1 pattern
  shift
  for pattern in "$@"; do
    text=$(printf '%s\n' "$text" | grep -F -- "$pattern")
  done
  printf '%s\n' "$text" | grep -c .
}

for attempt in $(seq 1 12); do
  if ! count_traces "$READER_TOKEN" "$TEAM_A" "$TEAM_A_ID" "$TAG_ALLOWED"; then
    echo "Attempt $attempt: the search in MLflow failed: \"$STATUS ${BODY:0:200}\", retrying in 5s..."
    sleep 5
    continue
  fi
  ALLOWED=$TRACE_COUNT
  count_traces "$READER_TOKEN" "$TEAM_A" "$TEAM_A_ID" "$TAG_FIXED" && FIXED_A=$TRACE_COUNT || FIXED_A=failed
  count_traces "$READER_TOKEN" "$TEAM_B" "$TEAM_B_ID" "$TAG_FIXED" && FIXED_B=$TRACE_COUNT || FIXED_B=failed
  count_traces "$READER_TOKEN" "$TEAM_A" "$TEAM_A_ID" "$TAG_OTHER_WORKSPACE" && OTHER_A=$TRACE_COUNT || OTHER_A=failed
  count_traces "$READER_TOKEN" "$TEAM_B" "$TEAM_B_ID" "$TAG_OTHER_WORKSPACE" && OTHER_B=$TRACE_COUNT || OTHER_B=failed
  count_traces "$READER_TOKEN" "$TEAM_A" "$TEAM_A_ID" "$TAG_NOBIND" && NOBIND_A=$TRACE_COUNT || NOBIND_A=failed
  count_traces "$READER_TOKEN" "$TEAM_B" "$TEAM_B_ID" "$TAG_NOBIND" && NOBIND_B=$TRACE_COUNT || NOBIND_B=failed
  if [ "$FIXED_A" = failed ] || [ "$FIXED_B" = failed ] || [ "$OTHER_A" = failed ] || [ "$OTHER_B" = failed ] ||
     [ "$NOBIND_A" = failed ] || [ "$NOBIND_B" = failed ]; then
    echo "Attempt $attempt: a search in MLflow failed: \"$STATUS ${BODY:0:200}\", retrying in 5s..."
    sleep 5
    continue
  fi
  if [ "$FIXED_B" != 0 ] || [ "$OTHER_A" != 0 ] || [ "$OTHER_B" != 0 ] || [ "$NOBIND_A" != 0 ] || [ "$NOBIND_B" != 0 ]; then
    echo "MLflow has traces that it must not have: the tag $TAG_FIXED in team-b: $FIXED_B; the tag $TAG_OTHER_WORKSPACE in team-a: $OTHER_A, in team-b: $OTHER_B; the tag $TAG_NOBIND in team-a: $NOBIND_A, in team-b: $NOBIND_B. Expected 0 each."
    exit 1
  fi
  if [ "$ALLOWED" != 3 ] || [ "$FIXED_A" != 3 ]; then
    echo "Attempt $attempt: MLflow has $ALLOWED traces of the tag $TAG_ALLOWED and $FIXED_A of the tag $TAG_FIXED in the experiment of team-a, expected 3 each, retrying in 5s..."
    sleep 5
    continue
  fi

  SENDER_A_LOGS=$(pod_logs "$SENDER_A_SELECTOR") || { echo "Attempt $attempt: could not read the log of the sender collector of team-a, retrying in 5s..."; sleep 5; continue; }
  SENDER_NOBIND_LOGS=$(pod_logs "$SENDER_NOBIND_SELECTOR") || { echo "Attempt $attempt: could not read the log of the sender collector without a RoleBinding, retrying in 5s..."; sleep 5; continue; }
  FAILED_ALLOWED=$(lines_with_all "$SENDER_A_LOGS" "Exporting failed" "otlp/allowed")
  FAILED_FIXED=$(lines_with_all "$SENDER_A_LOGS" "Exporting failed" "otlp/fixed")
  DENIED_BY_GATEWAY=$(lines_with_all "$SENDER_A_LOGS" "Exporting failed" "otlp/other-workspace" "PermissionDenied" "access denied")
  DENIED_BY_MLFLOW=$(lines_with_all "$SENDER_NOBIND_LOGS" "Exporting failed" "PermissionDenied" "HTTP Status Code 403")
  # The exporter of the gateway adds "HTTP Status Code" to an error that MLflow answered. The
  # gateway itself must deny the sender to the workspace of team-b.
  REACHED_MLFLOW=$(lines_with_all "$SENDER_A_LOGS" "otlp/other-workspace" "HTTP Status Code")
  if [ "$REACHED_MLFLOW" != 0 ]; then
    echo "The sender collector of team-a logged $REACHED_MLFLOW answers of MLflow for the workspace of team-b: the gateway let the requests pass."
    exit 1
  fi
  if [ "$FAILED_ALLOWED" != 0 ] || [ "$FAILED_FIXED" != 0 ]; then
    echo "The sender collector of team-a logged $FAILED_ALLOWED failed exports to the forwarding pipeline and $FAILED_FIXED to the fixed pipeline, for the cases that MLflow accepts. Expected 0 each."
    exit 1
  fi
  if [ "$DENIED_BY_GATEWAY" = 0 ] || [ "$DENIED_BY_MLFLOW" = 0 ]; then
    echo "Attempt $attempt: the sender of team-a logged $DENIED_BY_GATEWAY denials of the gateway for the workspace of team-b, and the sender without a RoleBinding $DENIED_BY_MLFLOW denials of MLflow; expected at least 1 each, retrying in 5s..."
    sleep 5
    continue
  fi

  echo "MLflow has the 3 traces tagged $TAG_ALLOWED of the allowed gRPC sender to the forwarding pipeline in the experiment of team-a."
  echo "MLflow has the 3 traces tagged $TAG_FIXED of the gRPC sender to the fixed pipeline in the experiment of team-a, and none in the experiment of team-b."
  echo "MLflow has no trace tagged $TAG_OTHER_WORKSPACE or $TAG_NOBIND in the experiments of team-a and team-b."
  echo "The sender to the workspace of team-b got the denial of the gateway ($DENIED_BY_GATEWAY log lines), the sender without a RoleBinding the denial of MLflow ($DENIED_BY_MLFLOW log lines)."

  # No line of the logs may have a token. The same search must find the editor of team-a in the
  # log of the gateway, which logged that user when it denied a request of it. This shows that the
  # log was read and searched, so a search that finds nothing at all cannot pass the test. It does
  # not show that the gateway denied the gRPC sender: the case forward-editor-to-team-b of
  # check_http.sh logged that user before. The log line of the sender above shows the gRPC denial.
  GATEWAY_LOGS=$(pod_logs "$GATEWAY_SELECTOR") || { echo "Attempt $attempt: could not read the log of the gateway, retrying in 5s..."; sleep 5; continue; }
  MLFLOW_LOGS=$(pod_logs "$MLFLOW_SELECTOR" "$MLFLOW_NAMESPACE" ALL) || { echo "Attempt $attempt: could not read the logs of MLflow, retrying in 5s..."; sleep 5; continue; }
  no_token_in "$GATEWAY_LOGS" "The log of the gateway"
  no_token_in "$MLFLOW_LOGS" "The logs of MLflow"
  no_token_in "$SENDER_A_LOGS" "The log of the sender collector of team-a"
  no_token_in "$SENDER_NOBIND_LOGS" "The log of the sender collector without a RoleBinding"
  FOUND=$(lines_with_any "$GATEWAY_LOGS" "system:serviceaccount:${NAMESPACE}:chainsaw-k8sauth-mlflow-editor-a")
  if [ $? -gt 1 ] || [ "$FOUND" = 0 ]; then
    echo "The search of the gateway log did not find the editor of team-a, whom the gateway denied: the search for the tokens cannot be trusted."
    exit 1
  fi
  echo "No line of the logs of the gateway, of the MLflow pod and of the sender collectors has a token."
  exit 0
done

echo "MLflow and the sender collectors do not show the gRPC cases as expected."
exit 1
