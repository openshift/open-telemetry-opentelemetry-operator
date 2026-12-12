// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package collector

import (
	"context"
	"fmt"
	"slices"

	authzv1 "k8s.io/api/authorization/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"

	autoRbac "github.com/open-telemetry/opentelemetry-operator/internal/autodetect/rbac"
	"github.com/open-telemetry/opentelemetry-operator/internal/manifests"
	"github.com/open-telemetry/opentelemetry-operator/internal/otelconfig"
	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

// AuthorizeRBACManifests limits the ClusterRole and Roles that automatic RBAC grants to the
// collector's ServiceAccount. Reconciliation has no requesting user, so all required rules are
// granted only when the collector carries a valid authorization stamp, which the webhook sets for a
// requester allowed to grant them. Otherwise only the permissions the ServiceAccount already holds
// are kept, so no new permission is added and no existing one is removed.
//
// A role left without rules is dropped together with its binding. A reviewer error aborts the
// reconcile, because reading it as "not held" would remove permissions from the live role.
func AuthorizeRBACManifests(ctx context.Context, params manifests.Params, keySource rbac.AuthorizationKeySource, objs []client.Object) ([]client.Object, error) {
	if params.Config.Internal.CreateClusterRBACPermissions != autoRbac.Available &&
		params.Config.Internal.CreateNamespacedRBACPermissions != autoRbac.Available {
		return objs, nil
	}

	clusterRules, err := otelconfig.GetAllRbacRules(&params.OtelCol.Spec.Config, params.Log)
	if err != nil {
		return nil, err
	}
	namespacedRules, err := otelconfig.GetAllNamespacedRbacRules(&params.OtelCol.Spec.Config, params.Log)
	if err != nil {
		return nil, err
	}
	if !rbac.HasRules(clusterRules, namespacedRules) {
		return objs, nil
	}

	saName := ServiceAccountName(params.OtelCol)
	colNamespace := params.OtelCol.Namespace
	colName := fmt.Sprintf("%s/%s", colNamespace, params.OtelCol.Name)

	if stamp := params.OtelCol.Annotations[rbac.AuthorizedRulesAnnotation]; stamp != "" && keySource != nil {
		key, keyErr := keySource.AuthorizationKey(ctx)
		if keyErr != nil {
			// Without the key the stamp cannot be verified; keep what the ServiceAccount holds.
			params.Log.Error(keyErr, "unable to resolve the RBAC authorization key, granting only RBAC the ServiceAccount already holds", "collector", colName)
		} else if rbac.AuthorizedRulesStampValid(key, stamp, colNamespace, saName, clusterRules, namespacedRules) {
			return objs, nil
		}
	}
	if params.Reviewer == nil {
		return nil, fmt.Errorf("cannot authorize RBAC for collector %s: no reviewer available", colName)
	}

	withheld := false
	// held returns the part of rules the ServiceAccount already holds in targetNamespace, or
	// cluster-wide when targetNamespace is empty.
	held := func(targetNamespace string, rules []rbacv1.PolicyRule) ([]rbacv1.PolicyRule, error) {
		var out []rbacv1.PolicyRule
		for i := range rules {
			sars, checkErr := params.Reviewer.CheckPolicyRulesInNamespace(ctx, saName, colNamespace, targetNamespace, &rules[i])
			if checkErr != nil {
				return nil, fmt.Errorf("failed to verify existing RBAC for collector %s: %w", colName, checkErr)
			}
			ruleHeld, complete := heldRules(rules[i], sars)
			withheld = withheld || !complete
			out = append(out, ruleHeld...)
		}
		return out, nil
	}

	// dropped records the namespaces of roles left without rules; "" stands for the ClusterRole.
	dropped := map[string]bool{}
	kept := make([]client.Object, 0, len(objs))
	for _, obj := range objs {
		switch o := obj.(type) {
		case *rbacv1.ClusterRole:
			if o.Rules, err = held("", o.Rules); err != nil {
				return nil, err
			}
			if len(o.Rules) == 0 {
				dropped[""] = true
				continue
			}
		case *rbacv1.Role:
			if o.Rules, err = held(o.Namespace, o.Rules); err != nil {
				return nil, err
			}
			if len(o.Rules) == 0 {
				dropped[o.Namespace] = true
				continue
			}
		}
		kept = append(kept, obj)
	}

	if withheld {
		params.Log.Info("the collector has no valid RBAC authorization annotation, so automatic RBAC grants only permissions its ServiceAccount already holds", "collector", colName, "annotation", rbac.AuthorizedRulesAnnotation)
	}
	if len(dropped) == 0 {
		return kept, nil
	}

	// The collector emits one ClusterRole and at most one Role per namespace, so a binding is
	// matched to its role by namespace.
	return slices.DeleteFunc(kept, func(obj client.Object) bool {
		switch o := obj.(type) {
		case *rbacv1.ClusterRoleBinding:
			return dropped[""]
		case *rbacv1.RoleBinding:
			return dropped[o.Namespace]
		}
		return false
	}), nil
}

// heldRules returns the part of rule that the ServiceAccount holds, given the reviews of its
// flattened permissions. A fully held rule is returned unchanged; otherwise each held permission
// becomes a rule of its own. A rule without reviews grants nothing and is dropped. complete reports
// whether nothing was withheld.
func heldRules(rule rbacv1.PolicyRule, sars []*authzv1.SubjectAccessReview) (held []rbacv1.PolicyRule, complete bool) {
	if len(sars) == 0 {
		return nil, true
	}
	if allowed, _ := rbac.AllSubjectAccessReviewsAllowed(sars); allowed {
		return []rbacv1.PolicyRule{rule}, true
	}
	for _, sar := range sars {
		if sar.Status.Denied || !sar.Status.Allowed {
			continue
		}
		switch {
		case sar.Spec.ResourceAttributes != nil:
			ra := sar.Spec.ResourceAttributes
			held = append(held, rbacv1.PolicyRule{
				APIGroups:     []string{ra.Group},
				Resources:     []string{ra.Resource},
				ResourceNames: rule.ResourceNames,
				Verbs:         []string{ra.Verb},
			})
		case sar.Spec.NonResourceAttributes != nil:
			nra := sar.Spec.NonResourceAttributes
			held = append(held, rbacv1.PolicyRule{
				NonResourceURLs: []string{nra.Path},
				Verbs:           []string{nra.Verb},
			})
		}
	}
	return held, false
}
