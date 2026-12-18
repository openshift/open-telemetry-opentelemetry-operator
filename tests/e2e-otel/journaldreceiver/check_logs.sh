#!/bin/bash
# This script checks the OpenTelemetry collector pod for the presence of Logs.
# It retries until every search string is found or the time limit is reached.

# Define the label selector
LABEL_SELECTOR="app.kubernetes.io/component=opentelemetry-collector"
NAMESPACE="chainsaw-journald"
TIMEOUT=240
INTERVAL=10

# Define the search strings
SEARCH_STRINGS=(
  "_SYSTEMD_UNIT"
  "_UID"
  "_HOSTNAME"
  "_SYSTEMD_INVOCATION_ID"
  "_SELINUX_CONTEXT"
)

START=$SECONDS
while true; do
    # List the pods again on each attempt, preferring a Ready one
    POD=$(kubectl --request-timeout=10s -n "$NAMESPACE" get pods -l "$LABEL_SELECTOR" \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
        | awk '{print ($2 == "True" ? 0 : 1), $1}' | sort -k1,1n -k2,2 | head -n 1 | cut -d' ' -f2)

    MISSING=()
    if [ -z "$POD" ]; then
        echo "No pods found with label $LABEL_SELECTOR in namespace $NAMESPACE"
        MISSING=("${SEARCH_STRINGS[@]}")
    else
        # Get all logs from the pod
        LOGS=$(kubectl --request-timeout=20s -n "$NAMESPACE" logs "$POD" --tail=-1)
        for STRING in "${SEARCH_STRINGS[@]}"; do
            if echo "$LOGS" | grep -q -- "$STRING"; then
                echo "\"$STRING\" found in $POD"
            else
                echo "\"$STRING\" not found in $POD"
                MISSING+=("$STRING")
            fi
        done
    fi

    if [ ${#MISSING[@]} -eq 0 ]; then
        echo "Log search completed for all defined strings in pod $POD."
        exit 0
    fi

    if [ $((SECONDS - START)) -ge $TIMEOUT ]; then
        echo "Timed out after ${TIMEOUT}s. Still missing in ${POD:-<no pod>}: ${MISSING[*]}"
        exit 1
    fi

    echo "Retrying in ${INTERVAL}s..."
    sleep $INTERVAL
done
