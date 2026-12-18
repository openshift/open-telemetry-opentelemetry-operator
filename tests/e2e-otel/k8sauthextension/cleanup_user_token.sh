#!/bin/bash
# This script deletes the OpenShift user and its token that check_user_token.sh created. They are
# cluster-scoped, so they are not removed with the namespace of the test. It always tries to
# delete them; only a cluster that does not have these resource types at all is no error.

failed=false
for resource in oauthaccesstokens.oauth.openshift.io users.user.openshift.io; do
  if out=$(kubectl delete "$resource" -l chainsaw-test=k8sauthextension --ignore-not-found 2>&1); then
    [ -n "$out" ] && echo "$out"
  elif echo "$out" | grep -q -F -- "doesn't have a resource type"; then
    echo "This cluster has no $resource, nothing to delete."
  else
    echo "Could not delete the $resource of the test: $out"
    failed=true
  fi
done

if $failed; then
  exit 1
fi
