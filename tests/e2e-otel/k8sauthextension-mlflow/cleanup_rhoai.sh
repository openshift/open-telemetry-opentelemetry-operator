#!/bin/bash
# Deletes only the RHOAI resources that carry the label chainsaw-k8sauth-mlflow/created=true,
# which setup_rhoai.sh puts on everything it creates. It never touches a DataScienceCluster,
# DSCInitialization or MLflow resource without that label. A labeled one that an earlier run left
# over, and that setup_rhoai.sh reused, is deleted like one that this run created. Deletes mlflows
# first, then the DataScienceCluster, then the DSCInitialization: the reverse of the order
# setup_rhoai.sh creates them in. When it cannot ask the mlflowoperator component of the labeled
# DataScienceClusters to be Removed first, because their listing or that patch fails, it deletes
# no DataScienceCluster and no DSCInitialization and fails. Run this script again, until it
# succeeds, before the next run of the test: setup refuses a labeled DataScienceCluster whose
# mlflowoperator is no longer Managed.
set -euo pipefail

LABEL="chainsaw-k8sauth-mlflow/created=true"
DSC_CRD="datascienceclusters.datasciencecluster.opendatahub.io"
MLFLOWOPERATOR_CRD="mlflowoperators.components.platform.opendatahub.io"
MLFLOWOPERATOR_FINALIZER="mlflow.opendatahub.io/mlflow-operator-protection"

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

# Looks up the MLflowOperator CR whose ownerReferences include uid $1. Has three outcomes, told
# apart by the return code, so a failed lookup is never mistaken for "no such CR":
#   0: found. Echoes "<name>|<deletionTimestamp>" (deletionTimestamp is empty when the CR is not
#      being deleted).
#   1: there is none, including when the mlflowoperators CRD is not registered at all. Echoes
#      nothing.
#   2: the lookup itself failed (API server unreachable, RBAC denial, a transient error). Echoes
#      the kubectl error text instead of a CR.
# Callers must check the return code before using what this echoes.
# Never assumes a fixed name: it always matches by owner uid, so it never mistakes a CR owned by
# a different DataScienceCluster for this test's own.
# Fields are "|" separated, not tab: tab is IFS whitespace, so a tab-delimited empty
# deletionTimestamp field (the common, healthy case) collapses into the next field instead of
# staying empty when read with IFS=$'\t'.
find_mlflowoperator_for_uid() {
  local uid=$1
  local name ts owners

  if ! run_kubectl get "$MLFLOWOPERATOR_CRD" -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"|"}{range .metadata.ownerReferences[*]}{.uid}{","}{end}{"\n"}{end}'; then
    if printf '%s' "$KUBECTL_ERR" | grep -qi "doesn't have a resource type\|could not find the requested resource"; then
      return 1
    fi
    printf '%s\n' "$KUBECTL_ERR"
    return 2
  fi

  while IFS='|' read -r name ts owners; do
    [ -z "$name" ] && continue
    case ",$owners" in
      *",$uid,"*)
        printf '%s|%s\n' "$name" "$ts"
        return 0
        ;;
    esac
  done <<<"$KUBECTL_OUT"
  return 1
}

# Waits up to $2 seconds for the MLflowOperator CR owned by uid $1 to disappear. Returns 0 as
# soon as it is gone (including when there never was one), 1 if it is still there once the
# budget runs out. A failed lookup never counts as gone: it is retried like a CR that is still
# there, and when the budget runs out while lookups are still failing, the last kubectl error is
# printed before returning 1. Never patches or deletes anything itself.
wait_for_mlflowoperator_gone() {
  local uid=$1 timeout=$2
  local wait_start=$SECONDS output rc
  while true; do
    rc=0
    output=$(find_mlflowoperator_for_uid "$uid") || rc=$?
    if [ "$rc" -eq 1 ]; then
      return 0
    fi
    if [ $((SECONDS - wait_start)) -ge "$timeout" ]; then
      if [ "$rc" -eq 2 ]; then
        echo "Could not check the MLflowOperator owned by uid $uid for ${timeout}s, the last lookup failed: $output"
      fi
      return 1
    fi
    sleep 5
  done
}

# Removes exactly the finalizer $MLFLOWOPERATOR_FINALIZER from MLflowOperator CR $1, by index, so
# a finalizer this script does not recognize is left untouched. Only acts when both hold: $2 (the
# CR's own deletionTimestamp, passed in by the caller) is non-empty, so this never strips a
# finalizer from a CR that is not even being deleted yet (the operator could simply re-add it, or
# never have needed to clear it in the first place); and no MLflow resource remains anywhere on
# the cluster, checked here, not assumed. That check passes only when listing MLflow resources
# succeeds and returns nothing, or when the mlflows type is not registered at all. Any other
# kubectl error leaves the finalizer alone and is printed; the CR then stays, so the end-state
# check fails the run. Does nothing when the named finalizer is not present, or the CR is gone
# (for example because it cleared on its own between the last check and here). When reading the
# finalizers fails for another reason, prints the kubectl error and returns 1.
strip_mlflowoperator_finalizer() {
  local name=$1 deletion_ts=$2
  local index=-1 i=0 f mlflows

  if [ -z "$deletion_ts" ]; then
    echo "MLflowOperator $name has no deletionTimestamp; leaving its finalizers alone."
    return 0
  fi
  if run_kubectl get mlflows.mlflow.opendatahub.io -o name; then
    mlflows=$KUBECTL_OUT
  elif printf '%s' "$KUBECTL_ERR" | grep -qi "doesn't have a resource type\|could not find the requested resource"; then
    mlflows=""
  else
    echo "Refusing to touch the finalizer of MLflowOperator $name: could not check whether an MLflow resource still exists on the cluster: $KUBECTL_ERR"
    return 1
  fi
  if [ -n "$mlflows" ]; then
    echo "Refusing to touch the finalizer of MLflowOperator $name: an MLflow resource still exists on the cluster."
    return 1
  fi

  if ! run_kubectl get "$MLFLOWOPERATOR_CRD" "$name" -o jsonpath='{range .metadata.finalizers[*]}{@}{"\n"}{end}'; then
    if printf '%s' "$KUBECTL_ERR" | grep -q '(NotFound)'; then
      echo "MLflowOperator $name is gone already."
      return 0
    fi
    echo "Could not read the finalizers of MLflowOperator $name: $KUBECTL_ERR"
    return 1
  fi
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    if [ "$f" = "$MLFLOWOPERATOR_FINALIZER" ]; then
      index=$i
      break
    fi
    i=$((i + 1))
  done <<<"$KUBECTL_OUT"

  if [ "$index" -lt 0 ]; then
    return 0
  fi
  echo "The MLflowOperator $name owned by this test's DataScienceCluster is stuck Terminating (deletionTimestamp $deletion_ts) with no MLflow resource left on the cluster; removing its $MLFLOWOPERATOR_FINALIZER finalizer so it does not block the next run."
  kubectl patch "$MLFLOWOPERATOR_CRD" "$name" --type=json -p "[{\"op\":\"test\",\"path\":\"/metadata/finalizers/$index\",\"value\":\"$MLFLOWOPERATOR_FINALIZER\"},{\"op\":\"remove\",\"path\":\"/metadata/finalizers/$index\"}]"
}

# Deletes every object of kind $1 that carries the label, waiting up to 5 minutes for them to be
# gone. Does nothing when no object of that kind has the label. A kind whose resource type is not
# even registered on the cluster (for example because an earlier setup_rhoai.sh run failed before
# the mlflowoperator component installed its CRD) also counts as nothing to delete, so cleanup
# still tries the other kinds. Any other kubectl failure (API server unreachable, etc.) is a real
# error: it is reported and makes the caller treat this kind as failed, without ever deleting
# anything without the label selector.
delete_labeled() {
  local kind=$1

  if ! run_kubectl get "$kind" -l "$LABEL" -o name; then
    if printf '%s' "$KUBECTL_ERR" | grep -qi "doesn't have a resource type\|could not find the requested resource"; then
      echo "The resource type $kind is not registered on the cluster, nothing to delete."
      return 0
    fi
    echo "Failed to list $kind: $KUBECTL_ERR"
    return 1
  fi

  if [ -z "$KUBECTL_OUT" ]; then
    echo "No $kind with the label $LABEL, skipping."
    return 0
  fi
  echo "Deleting $kind with the label $LABEL..."
  kubectl delete "$kind" -l "$LABEL" --timeout=5m --wait=true
}

# Try every kind even when one fails, so one missing or broken type never leaves the others
# undeleted. Exit non-zero at the end when any kind had a real failure.
failed=0
delete_labeled mlflows.mlflow.opendatahub.io || failed=1

# Before deleting the labeled DataScienceCluster(s), ask their mlflowoperator component to be
# Removed, and give the MLflowOperator CR each one owns a first chance to disappear on its own:
# the test's own MLflow is already gone at this point, so the still-running mlflow-operator can
# process the deletion and drop its own finalizer while its Deployment is still alive. Record
# each DataScienceCluster's uid now, before it is deleted, so its MLflowOperator CR can still be
# matched by owner uid afterwards. Only ever acts on a DataScienceCluster that itself carries the
# label, and never patches anything else about it.
#
# Listing errors are handled like the listing of delete_labeled: a resource type that is not
# registered means there is nothing to do here. Any other kubectl failure (API server unreachable,
# RBAC denial, a transient error) is reported and makes this script fail. Without the list, or
# when the patch to Removed fails, no DataScienceCluster was prepared: deleting it then could leave
# its MLflowOperator stuck, so the labeled DataScienceClusters and DSCInitializations are left for
# a later cleanup (dsc_prepared=0). Only the standard output of kubectl is read as the list, so a
# warning line never becomes the name of a DataScienceCluster.
dsc_list=""
dsc_prepared=1
if ! run_kubectl get "$DSC_CRD" -l "$LABEL" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.uid}{"\n"}{end}'; then
  if printf '%s' "$KUBECTL_ERR" | grep -qi "doesn't have a resource type\|could not find the requested resource"; then
    echo "The resource type $DSC_CRD is not registered on the cluster, nothing to ask to be Removed."
  else
    echo "Failed to list $DSC_CRD with the label $LABEL: $KUBECTL_ERR"
    dsc_prepared=0
    failed=1
  fi
else
  dsc_list=$KUBECTL_OUT
fi

if [ -n "$dsc_list" ]; then
  while read -r dsc_name dsc_uid; do
    [ -z "$dsc_name" ] && continue
    echo "Asking the mlflowoperator component of DataScienceCluster $dsc_name to be Removed before deleting it..."
    if ! kubectl patch "$DSC_CRD" "$dsc_name" --type=merge -p '{"spec":{"components":{"mlflowoperator":{"managementState":"Removed"}}}}'; then
      echo "Failed to patch DataScienceCluster $dsc_name to mlflowoperator Removed."
      dsc_prepared=0
      failed=1
      break
    fi
    echo "Waiting for the MLflowOperator owned by DataScienceCluster $dsc_name to disappear before deleting that DataScienceCluster..."
    wait_for_mlflowoperator_gone "$dsc_uid" 180 || true
  done <<<"$dsc_list"
fi

if [ "$dsc_prepared" -eq 1 ]; then
  delete_labeled datascienceclusters.datasciencecluster.opendatahub.io || failed=1
  delete_labeled dscinitializations.dscinitialization.opendatahub.io || failed=1
else
  echo "Leaving the labeled DataScienceClusters and DSCInitializations for a later cleanup, because their mlflowoperator component could not be asked to be Removed first. Run ./cleanup_rhoai.sh again, until it succeeds, before the next run of the test."
fi

# A DataScienceCluster just deleted above owned its MLflowOperator CR with blockOwnerDeletion, so
# Kubernetes garbage collection marks that CR for deletion (sets its own deletionTimestamp) once
# the DataScienceCluster is gone, even when the wait before that deletion timed out because the
# mlflowoperator component had not fully disabled yet. Give it one more, shorter chance to clear
# by itself; only when it is still stuck in Terminating after that is its
# mlflow.opendatahub.io/mlflow-operator-protection finalizer removed, and only together with the
# other checks inside strip_mlflowoperator_finalizer (a real deletionTimestamp, no MLflow
# resource left anywhere). Skipped when the DataScienceClusters were left in place above.
if [ "$dsc_prepared" -eq 1 ] && [ -n "$dsc_list" ]; then
  while read -r dsc_name dsc_uid; do
    [ -z "$dsc_name" ] && continue
    if wait_for_mlflowoperator_gone "$dsc_uid" 120; then
      continue
    fi
    # Only a successful lookup (return code 0) gives a CR name and deletionTimestamp; on a failed
    # lookup the output is kubectl's error text, so it must never reach the finalizer strip.
    stuck_rc=0
    stuck=$(find_mlflowoperator_for_uid "$dsc_uid") || stuck_rc=$?
    if [ "$stuck_rc" -eq 0 ]; then
      stuck_name=${stuck%%|*}
      stuck_ts=${stuck#*|}
      strip_mlflowoperator_finalizer "$stuck_name" "$stuck_ts" \
        || echo "The finalizer of $stuck_name was not removed (see above). Continuing: the check below fails the cleanup if $stuck_name is still there."
    elif [ "$stuck_rc" -eq 2 ]; then
      echo "Could not look up the MLflowOperator owned by DataScienceCluster $dsc_name, so its finalizers are left alone: $stuck"
    fi
  done <<<"$dsc_list"
fi

# Judge the mlflowoperator-component part of this cleanup by its end state, not by which of the
# steps above happened to run: whether the pre-delete wait cleared it, the post-delete wait
# cleared it, or the finalizer strip cleared it, the only thing that matters here is whether an
# MLflowOperator CR owned by a DataScienceCluster uid this run recorded is still around. If one
# is, this cleanup did not do its job — report it and fail, so the next run's setup is not left
# to silently rediscover a leftover with nothing in this run's own log or exit code to explain it.
# A lookup that fails here also fails the cleanup: it cannot show that the CR is gone. Skipped
# when the DataScienceClusters were left in place above; the script fails then anyway.
if [ "$dsc_prepared" -eq 1 ] && [ -n "$dsc_list" ]; then
  while read -r dsc_name dsc_uid; do
    [ -z "$dsc_name" ] && continue
    leftover_rc=0
    leftover=$(find_mlflowoperator_for_uid "$dsc_uid") || leftover_rc=$?
    case "$leftover_rc" in
      0)
        echo "MLflowOperator ${leftover%%|*} owned by DataScienceCluster $dsc_name is still present after cleanup; this run did not clear it."
        failed=1
        ;;
      1)
        ;;
      *)
        echo "Could not check whether an MLflowOperator owned by DataScienceCluster $dsc_name is still present after cleanup: $leftover"
        failed=1
        ;;
    esac
  done <<<"$dsc_list"
fi

if [ "$failed" -ne 0 ]; then
  echo "RHOAI cleanup failed for at least one resource kind."
  exit 1
fi

echo "RHOAI cleanup is complete."
