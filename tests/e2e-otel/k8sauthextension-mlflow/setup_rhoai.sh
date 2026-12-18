#!/bin/bash
# Creates the DataScienceCluster component and the MLflow resource that Red Hat OpenShift AI
# (RHOAI) needs to run MLflow for this test, reusing whatever already exists on the cluster. The
# RHOAI operator itself is installed by CI, not by this script. All resources this script creates
# are cluster scoped and carry the label chainsaw-k8sauth-mlflow/created=true, which
# cleanup_rhoai.sh uses to delete only them.
set -euo pipefail

DSCI_CRD="dscinitializations.dscinitialization.opendatahub.io"
DSC_CRD="datascienceclusters.datasciencecluster.opendatahub.io"
MLFLOW_CRD="mlflows.mlflow.opendatahub.io"
MLFLOWOPERATOR_CRD="mlflowoperators.components.platform.opendatahub.io"
# RHOAI runs MLflow in this namespace. The MLflow URL of the test (lib.sh, otel-gateway.yaml) and
# rhoai-dsci.yaml name it.
APPLICATIONS_NAMESPACE="redhat-ods-applications"

KUBECTL_ERR_FILE=$(mktemp)
trap 'rm -f -- "$KUBECTL_ERR_FILE"' EXIT

# Runs kubectl with the arguments. Sets KUBECTL_OUT to its standard output and KUBECTL_ERR to its
# standard error, and returns the exit code of kubectl. The two are kept apart, so a warning that
# kubectl prints on a call that works never becomes part of the output.
run_kubectl() {
  local rc=0
  KUBECTL_OUT=$(kubectl "$@" 2>"$KUBECTL_ERR_FILE") || rc=$?
  KUBECTL_ERR=$(cat "$KUBECTL_ERR_FILE")
  if [ "$rc" -ne 0 ] && [ -z "$KUBECTL_ERR" ]; then
    KUBECTL_ERR="kubectl failed with the exit code $rc and no error message"
  fi
  return "$rc"
}

# Returns 0 when the error of the last failed run_kubectl says that the resource type is not
# registered on the cluster.
type_is_missing() {
  printf '%s' "$KUBECTL_ERR" | grep -qi "doesn't have a resource type\|could not find the requested resource"
}

# Looks up the MLflowOperator CR whose ownerReferences include uid $1. Has three outcomes, told
# apart by the return code, so a failed lookup is never mistaken for "no such CR":
#   0: found. Echoes "<name>|<deletionTimestamp>|<phase>" (deletionTimestamp is empty when the CR
#      is not being deleted).
#   1: there is none, also when the mlflowoperators CRD is not registered yet. Echoes nothing.
#   2: the lookup itself failed. Echoes the kubectl error text instead of a CR.
# The CR is cluster scoped and singleton in practice, but this never assumes a fixed name: it
# always matches by owner uid, so it never mistakes a CR owned by a different DataScienceCluster
# for this one's.
# Fields are "|" separated, not tab: tab is IFS whitespace, so a tab-delimited empty
# deletionTimestamp field (the common, healthy case) collapses into the next field instead of
# staying empty when read with IFS=$'\t'.
find_mlflowoperator_for_uid() {
  local uid=$1
  local name ts phase owners
  if ! run_kubectl get "$MLFLOWOPERATOR_CRD" -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"|"}{.status.phase}{"|"}{range .metadata.ownerReferences[*]}{.uid}{","}{end}{"\n"}{end}'; then
    if type_is_missing; then
      return 1
    fi
    printf '%s\n' "$KUBECTL_ERR"
    return 2
  fi
  while IFS='|' read -r name ts phase owners; do
    [ -z "$name" ] && continue
    case ",$owners" in
      *",$uid,"*)
        printf '%s|%s|%s\n' "$name" "$ts" "$phase"
        return 0
        ;;
    esac
  done <<<"$KUBECTL_OUT"
  return 1
}

# 1. The RHOAI operator must already be installed: it owns the DataScienceCluster CRD.
if ! run_kubectl get crd "$DSC_CRD" --ignore-not-found -o name; then
  echo "Could not check whether the RHOAI operator is installed: $KUBECTL_ERR"
  exit 1
fi
if [ -z "$KUBECTL_OUT" ]; then
  echo "The RHOAI operator is not installed."
  exit 1
fi

# 2. DSCInitialization: there is at most one meaningful instance on the cluster, whatever its
# name. Use it as it is when it exists, create ours otherwise. An existing one that is being
# deleted, or that puts the RHOAI applications into another namespace than the one of the MLflow
# URL of this test, fails the test; this script never changes it.
if ! run_kubectl get "$DSCI_CRD" -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"|"}{.spec.applicationsNamespace}{"\n"}{end}'; then
  echo "Could not list the DSCInitializations: $KUBECTL_ERR"
  exit 1
fi
IFS='|' read -r dsci_name dsci_ts dsci_namespace <<<"${KUBECTL_OUT%%$'\n'*}"
if [ -z "$dsci_name" ]; then
  if ! run_kubectl create -f rhoai-dsci.yaml -o jsonpath='{.metadata.name}'; then
    echo "Could not create the DSCInitialization: $KUBECTL_ERR"
    exit 1
  fi
  echo "Created the DSCInitialization $KUBECTL_OUT."
else
  if [ -n "$dsci_ts" ]; then
    echo "The existing DSCInitialization $dsci_name is being deleted (deletionTimestamp $dsci_ts). Run the test again when it is gone."
    exit 1
  fi
  if [ "$dsci_namespace" != "$APPLICATIONS_NAMESPACE" ]; then
    echo "The existing DSCInitialization $dsci_name has applicationsNamespace '$dsci_namespace', but this test reaches MLflow in $APPLICATIONS_NAMESPACE. Refusing to use or change it."
    exit 1
  fi
  echo "Using the existing DSCInitialization $dsci_name."
fi

# 3. DataScienceCluster: use an existing one only when its mlflowoperator component is already
# Managed and it is not being deleted. An existing one that is not must not be touched: something
# else owns it.
if ! run_kubectl get "$DSC_CRD" -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.uid}{"|"}{.metadata.deletionTimestamp}{"|"}{.spec.components.mlflowoperator.managementState}{"\n"}{end}'; then
  echo "Could not list the DataScienceClusters: $KUBECTL_ERR"
  exit 1
fi
IFS='|' read -r dsc_name dsc_uid dsc_ts state <<<"${KUBECTL_OUT%%$'\n'*}"
if [ -z "$dsc_name" ]; then
  if ! run_kubectl create -f rhoai-dsc.yaml -o jsonpath='{.metadata.name}{"|"}{.metadata.uid}'; then
    echo "Could not create the DataScienceCluster: $KUBECTL_ERR"
    exit 1
  fi
  IFS='|' read -r dsc_name dsc_uid <<<"$KUBECTL_OUT"
  echo "Created the DataScienceCluster $dsc_name."
else
  if [ -n "$dsc_ts" ]; then
    echo "The existing DataScienceCluster $dsc_name is being deleted (deletionTimestamp $dsc_ts). Run the test again when it is gone."
    exit 1
  fi
  if [ "$state" != "Managed" ]; then
    echo "The existing DataScienceCluster $dsc_name has mlflowoperator managementState '$state', not Managed. Refusing to change it."
    exit 1
  fi
  echo "Using the existing DataScienceCluster $dsc_name (mlflowoperator is Managed)."
fi
if [ -z "$dsc_uid" ]; then
  echo "Could not read the uid of the DataScienceCluster $dsc_name."
  exit 1
fi

# 3b. Before creating the MLflow resource, wait for the MLflowOperator CR owned by this
# DataScienceCluster to be Ready with no deletionTimestamp. A component left Terminating by an
# earlier run (its own mlflow-operator gone, no MLflow instances of its own left to wait for) is
# cleared by the mlflow-operator this DataScienceCluster now owns, not by this script: this only
# waits and never touches that object. Doing this before any MLflow resource exists is what
# breaks the deadlock where a freshly created MLflow keeps a stale MLflowOperator blocked.
echo "Waiting for the MLflowOperator owned by DataScienceCluster $dsc_name to be Ready..."
mlflowoperator_timeout=240
wait_start=$SECONDS
while true; do
  lookup_rc=0
  lookup=$(find_mlflowoperator_for_uid "$dsc_uid") || lookup_rc=$?
  mlflowoperator_name=""
  mlflowoperator_ts=""
  mlflowoperator_phase=""
  if [ "$lookup_rc" -eq 0 ]; then
    IFS='|' read -r mlflowoperator_name mlflowoperator_ts mlflowoperator_phase <<<"$lookup"
    if [ -z "$mlflowoperator_ts" ] && [ "$mlflowoperator_phase" = "Ready" ]; then
      break
    fi
  fi
  if [ $((SECONDS - wait_start)) -ge "$mlflowoperator_timeout" ]; then
    case "$lookup_rc" in
      0)
        echo "Timed out after ${mlflowoperator_timeout}s waiting for the MLflowOperator $mlflowoperator_name owned by DataScienceCluster $dsc_name to be Ready and not being deleted: its phase is '$mlflowoperator_phase', its deletionTimestamp '$mlflowoperator_ts'. A component left over from an earlier run may still be stuck; this script will not touch it by hand."
        ;;
      1)
        echo "Timed out after ${mlflowoperator_timeout}s waiting for the MLflowOperator owned by DataScienceCluster $dsc_name: there is none."
        ;;
      *)
        echo "Timed out after ${mlflowoperator_timeout}s waiting for the MLflowOperator owned by DataScienceCluster $dsc_name: the last lookup failed: $lookup"
        ;;
    esac
    exit 1
  fi
  sleep 5
done
echo "MLflowOperator $mlflowoperator_name (owned by $dsc_name) is Ready."

# 4. Wait for the mlflowoperator component to install the MLflow CRD, then for it to be
# Established. kubectl wait fails immediately when the CRD does not exist yet, so poll for its
# existence first. Budget: 5 minutes in total for both.
mlflow_crd_timeout=300
wait_start=$SECONDS
echo "Waiting for the MLflow CRD $MLFLOW_CRD to exist..."
while true; do
  crd_error=""
  if run_kubectl get crd "$MLFLOW_CRD" --ignore-not-found -o name; then
    if [ -n "$KUBECTL_OUT" ]; then
      break
    fi
  else
    crd_error=$KUBECTL_ERR
  fi
  if [ $((SECONDS - wait_start)) -ge "$mlflow_crd_timeout" ]; then
    if [ -n "$crd_error" ]; then
      echo "Timed out after ${mlflow_crd_timeout}s waiting for the MLflow CRD $MLFLOW_CRD: the last lookup failed: $crd_error"
    else
      echo "Timed out after ${mlflow_crd_timeout}s waiting for the MLflow CRD $MLFLOW_CRD to appear."
    fi
    exit 1
  fi
  sleep 5
done
remaining=$((mlflow_crd_timeout - (SECONDS - wait_start)))
if [ "$remaining" -lt 1 ]; then
  remaining=1
fi
if ! kubectl wait --for=condition=Established "crd/$MLFLOW_CRD" --timeout="${remaining}s"; then
  echo "The MLflow CRD $MLFLOW_CRD did not become Established within ${mlflow_crd_timeout}s."
  exit 1
fi

# 5. MLflow: the resource is cluster scoped and always named mlflow. Use it as it is when it
# exists, create ours otherwise. An existing one that is being deleted fails the test.
if ! run_kubectl get "$MLFLOW_CRD" mlflow --ignore-not-found -o jsonpath='{.metadata.name}{"|"}{.metadata.deletionTimestamp}'; then
  echo "Could not check whether the MLflow resource mlflow exists: $KUBECTL_ERR"
  exit 1
fi
IFS='|' read -r mlflow_name mlflow_ts <<<"$KUBECTL_OUT"
if [ -n "$mlflow_name" ]; then
  if [ -n "$mlflow_ts" ]; then
    echo "The existing MLflow resource mlflow is being deleted (deletionTimestamp $mlflow_ts). Run the test again when it is gone."
    exit 1
  fi
  echo "Reusing the existing MLflow resource mlflow."
else
  if ! run_kubectl create -f rhoai-mlflow.yaml; then
    echo "Could not create the MLflow resource mlflow: $KUBECTL_ERR"
    exit 1
  fi
  echo "Created the MLflow resource mlflow."
fi

# 6. Wait for MLflow to become Available.
echo "Waiting for the MLflow resource mlflow to become Available..."
if ! kubectl wait --for=condition=Available "$MLFLOW_CRD/mlflow" --timeout=600s; then
  echo "The MLflow resource mlflow did not become Available within 600s."
  exit 1
fi

echo "RHOAI MLflow setup is complete."
