// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package collector

import (
	"context"
	"fmt"

	authzv1 "k8s.io/api/authorization/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"

	autoRbac "github.com/open-telemetry/opentelemetry-operator/internal/autodetect/rbac"
	"github.com/open-telemetry/opentelemetry-operator/internal/manifests"
	"github.com/open-telemetry/opentelemetry-operator/internal/otelconfig"
	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

// AuthorizeRBACManifests limits the ClusterRole that automatic RBAC grants to the collector's
// ServiceAccount. Reconciliation has no requesting user, so all required rules are granted only
// when the collector carries a valid authorization stamp, which the webhook sets for a requester
// allowed to grant them. Otherwise only the permissions the ServiceAccount already holds are kept,
// so no new permission is added and no existing one is removed.
//
// A ClusterRole left without rules is dropped together with its binding. A reviewer error aborts
// the reconcile, because reading it as "not held" would remove permissions from the live role.
func AuthorizeRBACManifests(ctx context.Context, params manifests.Params, keySource rbac.AuthorizationKeySource, objs []client.Object) ([]client.Object, error) {
	if params.Config.CreateRBACPermissions != autoRbac.Available {
		return objs, nil
	}

	rules, err := otelconfig.GetAllRbacRules(&params.OtelCol.Spec.Config, params.Log)
	if err != nil {
		return nil, err
	}
	if len(rules) == 0 {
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
		} else if rbac.AuthorizedRulesStampValid(key, stamp, colNamespace, saName, rules, nil) {
			return objs, nil
		}
	}
	if params.Reviewer == nil {
		return nil, fmt.Errorf("cannot authorize RBAC for collector %s: no reviewer available", colName)
	}

	withheld := false
	dropBinding := false
	kept := make([]client.Object, 0, len(objs))
	for _, obj := range objs {
		if role, ok := obj.(*rbacv1.ClusterRole); ok {
			var held []rbacv1.PolicyRule
			for i := range role.Rules {
				sars, checkErr := params.Reviewer.CheckPolicyRules(ctx, saName, colNamespace, &role.Rules[i])
				if checkErr != nil {
					return nil, fmt.Errorf("failed to verify existing RBAC for collector %s: %w", colName, checkErr)
				}
				ruleHeld, complete := heldRules(role.Rules[i], sars)
				withheld = withheld || !complete
				held = append(held, ruleHeld...)
			}
			role.Rules = held
			if len(role.Rules) == 0 {
				dropBinding = true
				continue
			}
		}
		kept = append(kept, obj)
	}
	if withheld {
		params.Log.Info("the collector has no valid RBAC authorization annotation, so automatic RBAC grants only permissions its ServiceAccount already holds", "collector", colName, "annotation", rbac.AuthorizedRulesAnnotation)
	}
	if !dropBinding {
		return kept, nil
	}

	// The collector emits one ClusterRole, so its binding is the only ClusterRoleBinding.
	result := make([]client.Object, 0, len(kept))
	for _, obj := range kept {
		if _, ok := obj.(*rbacv1.ClusterRoleBinding); ok {
			continue
		}
		result = append(result, obj)
	}
	return result, nil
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
