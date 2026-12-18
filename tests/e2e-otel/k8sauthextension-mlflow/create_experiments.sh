#!/bin/bash
# This script creates one experiment in each MLflow workspace, as the editor of team-a and the
# admin of team-b, and puts their IDs into the ConfigMap chainsaw-k8sauth-mlflow-experiments. The
# gateway and the gRPC sender collector take the IDs from there: MLflow numbers its experiments
# itself.
# A request also tells whether MLflow works as the test needs: it takes the bearer token and
# serves every namespace as a workspace.

source ./lib.sh

EDITOR_A_TOKEN=$(new_token chainsaw-k8sauth-mlflow-editor-a)
ADMIN_B_TOKEN=$(new_token chainsaw-k8sauth-mlflow-admin-b)
if [ -z "$EDITOR_A_TOKEN" ] || [ -z "$ADMIN_B_TOKEN" ]; then
  echo "Could not create the tokens of the editor of team-a and the admin of team-b."
  exit 1
fi
add_token_pieces "$EDITOR_A_TOKEN"
add_token_pieces "$ADMIN_B_TOKEN"

# Creates the experiment $3 in the workspace $2 with the token $1, or finds it when an earlier run
# of this script on the same MLflow created it. Sets EXPERIMENT_ID.
# MLflow can take a moment to see the workspaces after it started, so the function retries for
# 120 seconds. One try makes at most two calls. In each call, curl stops after 20 seconds, and
# kubectl has a request timeout of 60 seconds (client_curl in lib.sh). So the script normally ends
# well before the 10-minute timeout of its step, and its own message is printed.
EXPERIMENT_RETRY_SECONDS=120
create_experiment() {
  local token=$1 workspace=$2 name=$3 attempt=0 start=$SECONDS
  EXPERIMENT_ID=""
  while true; do
    attempt=$((attempt + 1))
    mlflow_api "$token" "$workspace" POST /mlflow/api/2.0/mlflow/experiments/create "{\"name\":\"$name\"}"
    if [ "$STATUS" != 200 ] && printf '%s' "$BODY" | grep -q -F RESOURCE_ALREADY_EXISTS; then
      mlflow_api "$token" "$workspace" GET "/mlflow/api/2.0/mlflow/experiments/get-by-name?experiment_name=$name"
    fi
    if [ "$STATUS" = 200 ]; then
      EXPERIMENT_ID=$(printf '%s' "$BODY" | grep -o '"experiment_id": *"[0-9]*"' | head -1 | grep -o '[0-9][0-9]*')
      if [ -n "$EXPERIMENT_ID" ]; then
        echo "The experiment $name in the workspace $workspace has the ID $EXPERIMENT_ID."
        return 0
      fi
    fi
    if [ $((SECONDS - start)) -ge "$EXPERIMENT_RETRY_SECONDS" ]; then
      echo "Could not create the experiment $name in the workspace $workspace within ${EXPERIMENT_RETRY_SECONDS}s. The last answer of MLflow was \"$STATUS ${BODY:0:300}\"."
      exit 1
    fi
    echo "Attempt $attempt: MLflow answered \"$STATUS ${BODY:0:300}\" to creating the experiment $name in $workspace, retrying in 5s..."
    sleep 5
  done
}

create_experiment "$EDITOR_A_TOKEN" "$TEAM_A" chainsaw-team-a-traces
TEAM_A_ID=$EXPERIMENT_ID
create_experiment "$ADMIN_B_TOKEN" "$TEAM_B" chainsaw-team-b-traces
TEAM_B_ID=$EXPERIMENT_ID
if [ "$TEAM_A_ID" = "$TEAM_B_ID" ]; then
  echo "The two experiments have the same ID $TEAM_A_ID."
  exit 1
fi

# The gRPC sender collectors put run-id into the tag test.case, so that traces of an earlier run
# of this test on the same MLflow cannot match the search of this run. Every run of this script
# generates a new ID, also when a ConfigMap of an interrupted run is left over.
if ! RUN_ID=$(openssl rand -hex 4) || [ -z "$RUN_ID" ]; then
  echo "Could not generate a run ID with openssl."
  exit 1
fi
case "$RUN_ID" in
  [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  *)
    echo "The run ID \"$RUN_ID\" from openssl is not exactly 8 lowercase hex characters."
    exit 1
    ;;
esac
echo "Generated the run ID $RUN_ID."

kubectl -n "$NAMESPACE" create configmap chainsaw-k8sauth-mlflow-experiments \
  --from-literal=team-a="$TEAM_A_ID" --from-literal=team-b="$TEAM_B_ID" --from-literal=run-id="$RUN_ID" \
  --dry-run=client -o yaml | kubectl apply -f -
