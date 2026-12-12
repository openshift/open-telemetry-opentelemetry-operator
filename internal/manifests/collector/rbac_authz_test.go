// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package collector

import (
	"bytes"
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	authzv1 "k8s.io/api/authorization/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"k8s.io/apimachinery/pkg/runtime"
	k8sfake "k8s.io/client-go/kubernetes/fake"
	kubeTesting "k8s.io/client-go/testing"
	"sigs.k8s.io/controller-runtime/pkg/client"

	autoRbac "github.com/open-telemetry/opentelemetry-operator/internal/autodetect/rbac"
	"github.com/open-telemetry/opentelemetry-operator/internal/otelconfig"
	irbac "github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

var authzTestKey = bytes.Repeat([]byte{0x5c}, irbac.MinAuthorizationKeyLen)

type staticAuthzKeySource struct{ key []byte }

func (s staticAuthzKeySource) AuthorizationKey(context.Context) ([]byte, error) { return s.key, nil }

// errAuthzKeySource fails to resolve the authorization key.
type errAuthzKeySource struct{}

func (errAuthzKeySource) AuthorizationKey(context.Context) ([]byte, error) {
	return nil, errors.New("key Secret unavailable")
}

// countingKeySource counts the lookups of the authorization key.
type countingKeySource struct{ calls int }

func (c *countingKeySource) AuthorizationKey(context.Context) ([]byte, error) {
	c.calls++
	return authzTestKey, nil
}

// fakeAuthzReviewer is a programmable rbac.SAReviewer: allow decides whether the ServiceAccount is
// deemed to already hold a given rule, err forces a failure, and noSARs returns no reviews, as the
// Reviewer does for a rule without resources or nonResourceURLs. The gate calls only
// CheckPolicyRules; the other methods are left to the embedded nil interface.
type fakeAuthzReviewer struct {
	irbac.SAReviewer
	allow  func(rule *rbacv1.PolicyRule) bool
	err    error
	noSARs bool
}

func (f *fakeAuthzReviewer) CheckPolicyRules(_ context.Context, _, _ string, rules ...*rbacv1.PolicyRule) ([]*authzv1.SubjectAccessReview, error) {
	if f.err != nil {
		return nil, f.err
	}
	if f.noSARs {
		return nil, nil
	}
	out := make([]*authzv1.SubjectAccessReview, 0, len(rules))
	for _, r := range rules {
		allowed := f.allow == nil || f.allow(r)
		out = append(out, &authzv1.SubjectAccessReview{Status: authzv1.SubjectAccessReviewStatus{Allowed: allowed}})
	}
	return out, nil
}

func allowAll(*rbacv1.PolicyRule) bool { return true }
func denyAll(*rbacv1.PolicyRule) bool  { return false }
func allowPods(r *rbacv1.PolicyRule) bool {
	return slices.Contains(r.Resources, "pods")
}

func clusterRoleFrom(objs []client.Object) *rbacv1.ClusterRole {
	for _, o := range objs {
		if cr, ok := o.(*rbacv1.ClusterRole); ok {
			return cr
		}
	}
	return nil
}

func hasClusterRoleBinding(objs []client.Object) bool {
	for _, o := range objs {
		if _, ok := o.(*rbacv1.ClusterRoleBinding); ok {
			return true
		}
	}
	return false
}

func TestAuthorizeRBACManifests(t *testing.T) {
	// A config that requires a single cluster-scoped rule (nodes get/list).
	base, err := newParams("", "testdata/rbac_resourcedetectionprocessor_k8s.yaml", nil)
	require.NoError(t, err)
	base.Config.CreateRBACPermissions = autoRbac.Available
	keys := staticAuthzKeySource{key: authzTestKey}

	clusterRules, err := otelconfig.GetAllRbacRules(&base.OtelCol.Spec.Config, base.Log)
	require.NoError(t, err)
	require.NotEmpty(t, clusterRules, "test config must require cluster RBAC")
	validStamp := irbac.AuthorizedRulesHash(authzTestKey, base.OtelCol.Namespace, ServiceAccountName(base.OtelCol), clusterRules, nil)

	buildObjs := func() []client.Object {
		cr, err := ClusterRole(base)
		require.NoError(t, err)
		crb, err := ClusterRoleBinding(base)
		require.NoError(t, err)
		return []client.Object{cr, crb}
	}

	t.Run("valid stamp grants the full rule set even when the SA holds nothing", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = map[string]string{irbac.AuthorizedRulesAnnotation: validStamp}
		p.Reviewer = &fakeAuthzReviewer{allow: denyAll} // must not be consulted

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, buildObjs())
		require.NoError(t, err)
		cr := clusterRoleFrom(out)
		require.NotNil(t, cr, "ClusterRole must be kept with a valid stamp")
		assert.Len(t, cr.Rules, len(clusterRules))
		assert.True(t, hasClusterRoleBinding(out))
	})

	t.Run("no stamp and SA holds nothing drops the ClusterRole and its binding", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = nil
		p.Reviewer = &fakeAuthzReviewer{allow: denyAll}

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, buildObjs())
		require.NoError(t, err)
		assert.Nil(t, clusterRoleFrom(out), "unauthorized ClusterRole must be dropped")
		assert.False(t, hasClusterRoleBinding(out), "a dropped ClusterRole must drop its binding")
	})

	t.Run("no stamp but SA already holds the rules keeps them (no revoke)", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = nil
		p.Reviewer = &fakeAuthzReviewer{allow: allowAll}

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, buildObjs())
		require.NoError(t, err)
		cr := clusterRoleFrom(out)
		require.NotNil(t, cr)
		assert.Len(t, cr.Rules, len(clusterRules))
		assert.True(t, hasClusterRoleBinding(out))
	})

	t.Run("a stamp made with another key is not valid", func(t *testing.T) {
		wrongKey := bytes.Repeat([]byte{0x11}, irbac.MinAuthorizationKeyLen)
		forged := irbac.AuthorizedRulesHash(wrongKey, base.OtelCol.Namespace, ServiceAccountName(base.OtelCol), clusterRules, nil)
		p := base
		p.OtelCol.Annotations = map[string]string{irbac.AuthorizedRulesAnnotation: forged}
		p.Reviewer = &fakeAuthzReviewer{allow: denyAll}

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, buildObjs())
		require.NoError(t, err)
		assert.Nil(t, clusterRoleFrom(out), "a wrong-key stamp must not be honored")
		assert.False(t, hasClusterRoleBinding(out))
	})

	t.Run("an unresolvable key does not abort and preserves what the SA already holds", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = map[string]string{irbac.AuthorizedRulesAnnotation: validStamp} // cannot be verified now
		p.Reviewer = &fakeAuthzReviewer{allow: allowAll}

		out, err := AuthorizeRBACManifests(t.Context(), p, errAuthzKeySource{}, buildObjs())
		require.NoError(t, err, "a key-resolution error must not abort the reconcile")
		cr := clusterRoleFrom(out)
		require.NotNil(t, cr, "rules the SA already holds must be kept even when the stamp cannot be verified")
		assert.Len(t, cr.Rules, len(clusterRules))
		assert.True(t, hasClusterRoleBinding(out))
	})

	t.Run("an unresolvable key grants nothing new when the SA holds nothing", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = map[string]string{irbac.AuthorizedRulesAnnotation: validStamp} // cannot be verified now
		p.Reviewer = &fakeAuthzReviewer{allow: denyAll}

		out, err := AuthorizeRBACManifests(t.Context(), p, errAuthzKeySource{}, buildObjs())
		require.NoError(t, err, "a key-resolution error must not abort the reconcile")
		assert.Nil(t, clusterRoleFrom(out), "without a verifiable stamp and with nothing held, no RBAC is granted")
		assert.False(t, hasClusterRoleBinding(out))
	})

	t.Run("without a stamp the key is not looked up", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = nil
		p.Reviewer = &fakeAuthzReviewer{allow: allowAll}
		counting := &countingKeySource{}

		_, err := AuthorizeRBACManifests(t.Context(), p, counting, buildObjs())
		require.NoError(t, err)
		assert.Zero(t, counting.calls)
	})

	t.Run("a rule without SubjectAccessReviews is not granted", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = nil // no stamp -> the SA-holds path, which consults the reviewer
		p.Reviewer = &fakeAuthzReviewer{noSARs: true}

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, buildObjs())
		require.NoError(t, err)
		assert.Nil(t, clusterRoleFrom(out), "a rule with no access checks must not be granted vacuously")
		assert.False(t, hasClusterRoleBinding(out), "a dropped ClusterRole must drop its binding")
	})

	t.Run("reviewer error aborts rather than pruning", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = nil
		p.Reviewer = &fakeAuthzReviewer{err: errors.New("boom")}

		_, err := AuthorizeRBACManifests(t.Context(), p, keys, buildObjs())
		require.Error(t, err, "a reviewer error must abort reconcile, not be read as 'not held'")
	})

	t.Run("stale stamp grants only the rules the SA already holds", func(t *testing.T) {
		multi, err := newParams("", "testdata/rbac_k8sobserver_extension.yaml", nil)
		require.NoError(t, err)
		multi.Config.CreateRBACPermissions = autoRbac.Available
		required, err := otelconfig.GetAllRbacRules(&multi.OtelCol.Spec.Config, multi.Log)
		require.NoError(t, err)
		require.Greater(t, len(required), 1, "need a multi-rule config for the partial case")

		multi.OtelCol.Annotations = map[string]string{irbac.AuthorizedRulesAnnotation: "stale-does-not-match"}
		multi.Reviewer = &fakeAuthzReviewer{allow: allowPods}

		cr, err := ClusterRole(multi)
		require.NoError(t, err)
		crb, err := ClusterRoleBinding(multi)
		require.NoError(t, err)
		out, err := AuthorizeRBACManifests(t.Context(), multi, keys, []client.Object{cr, crb})
		require.NoError(t, err)

		got := clusterRoleFrom(out)
		require.NotNil(t, got, "the pods rule is held, so the ClusterRole is kept")
		assert.Less(t, len(got.Rules), len(required), "only held rules are granted")
		for _, r := range got.Rules {
			assert.Contains(t, strings.Join(r.Resources, ","), "pods", "only the held (pods) rule survives")
		}
		assert.True(t, hasClusterRoleBinding(out))
	})

	t.Run("a partly held rule keeps only the held permissions", func(t *testing.T) {
		// A rule that grows, for example after an operator upgrade, must not remove the
		// permissions the ServiceAccount already holds.
		c := k8sfake.NewClientset()
		c.PrependReactor("create", "subjectaccessreviews", func(action kubeTesting.Action) (bool, runtime.Object, error) {
			sar := action.(kubeTesting.CreateAction).GetObject().DeepCopyObject().(*authzv1.SubjectAccessReview)
			ra := sar.Spec.ResourceAttributes
			allowed := ra != nil && ra.Resource == "pods" && (ra.Verb == "get" || ra.Verb == "list")
			sar.Status = authzv1.SubjectAccessReviewStatus{Allowed: allowed, Denied: !allowed}
			return true, sar, nil
		})
		p := base
		p.OtelCol.Annotations = nil
		p.Reviewer = irbac.NewReviewer(c)
		objs := buildObjs()
		objs[0].(*rbacv1.ClusterRole).Rules = []rbacv1.PolicyRule{
			{APIGroups: []string{""}, Resources: []string{"pods", "namespaces"}, Verbs: []string{"get", "list", "watch"}},
		}

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, objs)
		require.NoError(t, err)
		cr := clusterRoleFrom(out)
		require.NotNil(t, cr)
		assert.Equal(t, []rbacv1.PolicyRule{
			{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"get"}},
			{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"list"}},
		}, cr.Rules)
		assert.True(t, hasClusterRoleBinding(out))
	})
}
