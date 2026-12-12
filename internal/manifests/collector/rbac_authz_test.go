// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package collector

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/go-logr/logr"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	authzv1 "k8s.io/api/authorization/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	k8sfake "k8s.io/client-go/kubernetes/fake"
	kubeTesting "k8s.io/client-go/testing"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/yaml"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1beta1"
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
// deemed to already hold a given rule in a target namespace ("" for cluster-wide), err forces a
// failure, and noSARs returns no reviews, as the Reviewer does for a rule without resources or
// nonResourceURLs. The gate calls only CheckPolicyRulesInNamespace; the other methods are left to
// the embedded nil interface.
type fakeAuthzReviewer struct {
	irbac.SAReviewer
	allow  func(targetNamespace string, rule *rbacv1.PolicyRule) bool
	err    error
	noSARs bool
}

func (f *fakeAuthzReviewer) CheckPolicyRulesInNamespace(_ context.Context, _, _, targetNamespace string, rules ...*rbacv1.PolicyRule) ([]*authzv1.SubjectAccessReview, error) {
	if f.err != nil {
		return nil, f.err
	}
	if f.noSARs {
		return nil, nil
	}
	out := make([]*authzv1.SubjectAccessReview, 0, len(rules))
	for _, r := range rules {
		allowed := f.allow == nil || f.allow(targetNamespace, r)
		out = append(out, &authzv1.SubjectAccessReview{Status: authzv1.SubjectAccessReviewStatus{Allowed: allowed}})
	}
	return out, nil
}

func allowAll(string, *rbacv1.PolicyRule) bool { return true }
func denyAll(string, *rbacv1.PolicyRule) bool  { return false }
func allowPods(_ string, r *rbacv1.PolicyRule) bool {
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
	base.Config.Internal.CreateClusterRBACPermissions = autoRbac.Available
	keys := staticAuthzKeySource{key: authzTestKey}

	clusterRules, err := otelconfig.GetAllRbacRules(&base.OtelCol.Spec.Config, base.Log)
	require.NoError(t, err)
	require.NotEmpty(t, clusterRules, "test config must require cluster RBAC")
	nsRules, err := otelconfig.GetAllNamespacedRbacRules(&base.OtelCol.Spec.Config, base.Log)
	require.NoError(t, err)
	validStamp := irbac.AuthorizedRulesHash(authzTestKey, base.OtelCol.Namespace, ServiceAccountName(base.OtelCol), clusterRules, nsRules)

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

	t.Run("a stamp over the namespaced rules as cluster rules grants the Role", func(t *testing.T) {
		p, err := newParams("", "testdata/rbac_k8sattributes_filter_namespace.yaml", nil)
		require.NoError(t, err)
		p.Config.Internal.CreateClusterRBACPermissions = autoRbac.Available
		p.Config.Internal.CreateNamespacedRBACPermissions = autoRbac.Available
		namespaced, err := otelconfig.GetAllNamespacedRbacRules(&p.OtelCol.Spec.Config, p.Log)
		require.NoError(t, err)
		var allRules []rbacv1.PolicyRule
		for _, rules := range namespaced {
			allRules = append(allRules, rules...)
		}
		require.NotEmpty(t, allRules, "test config must require namespaced RBAC")
		stamp := irbac.AuthorizedRulesHash(authzTestKey, p.OtelCol.Namespace, ServiceAccountName(p.OtelCol), allRules, nil)
		p.OtelCol.Annotations = map[string]string{irbac.AuthorizedRulesAnnotation: stamp}
		p.Reviewer = &fakeAuthzReviewer{allow: denyAll} // must not be consulted
		roles, err := Roles(p)
		require.NoError(t, err)
		bindings, err := RoleBindings(p)
		require.NoError(t, err)
		require.Len(t, roles, 1)
		require.Len(t, bindings, 1)

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, []client.Object{roles[0], bindings[0]})
		require.NoError(t, err)
		require.Len(t, out, 2)
		assert.ElementsMatch(t, allRules, out[0].(*rbacv1.Role).Rules)
	})

	t.Run("a stamp made with another key is not valid", func(t *testing.T) {
		wrongKey := bytes.Repeat([]byte{0x11}, irbac.MinAuthorizationKeyLen)
		forged := irbac.AuthorizedRulesHash(wrongKey, base.OtelCol.Namespace, ServiceAccountName(base.OtelCol), clusterRules, nsRules)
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

	t.Run("a role left without rules is dropped with its binding only", func(t *testing.T) {
		p := base
		p.OtelCol.Annotations = nil
		// The ServiceAccount holds the rules in namespace a only.
		p.Reviewer = &fakeAuthzReviewer{allow: func(targetNamespace string, _ *rbacv1.PolicyRule) bool { return targetNamespace == "a" }}
		rule := rbacv1.PolicyRule{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"list"}}
		role := func(ns string) *rbacv1.Role {
			return &rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Name: "r", Namespace: ns}, Rules: []rbacv1.PolicyRule{rule}}
		}
		binding := func(ns string) *rbacv1.RoleBinding {
			return &rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Name: "r", Namespace: ns}}
		}
		objs := append(buildObjs(), role("a"), binding("a"), role("b"), binding("b"))

		out, err := AuthorizeRBACManifests(t.Context(), p, keys, objs)
		require.NoError(t, err)
		var kept []string
		for _, o := range out {
			kept = append(kept, fmt.Sprintf("%T/%s", o, o.GetNamespace()))
		}
		assert.ElementsMatch(t, []string{"*v1.Role/a", "*v1.RoleBinding/a"}, kept)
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
		multi.Config.Internal.CreateClusterRBACPermissions = autoRbac.Available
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

// TestPreviousReleaseAuthorizationStamps checks stamps that the rhosdt-0.158 operator computed for
// collector "col" in namespace "otel" under the key below. They stay valid while the collector
// requires the same rules, also where this release grants some of them per namespace, and are not
// valid for rules the previous release did not grant.
func TestPreviousReleaseAuthorizationStamps(t *testing.T) {
	key := []byte("0123456789abcdef0123456789abcdef")
	pipeline := func(receivers, processors string) string {
		s := "exporters:\n  debug: {}\nservice:\n  pipelines:\n    traces:\n      receivers: [" + receivers + "]\n"
		if processors != "" {
			s += "      processors: [" + processors + "]\n"
		}
		return s + "      exporters: [debug]\n"
	}
	otlp := "receivers:\n  otlp:\n    protocols:\n      grpc: {}\n"
	tests := []struct {
		name           string
		serviceAccount string
		config         string
		stamp          string
		valid          bool
	}{
		{
			name:   "k8sattributes",
			config: otlp + "processors:\n  k8sattributes: {}\n" + pipeline("otlp", "k8sattributes"),
			stamp:  "380b847a7173aebabe8e4c0ccc4da22deea513a635b946deb64cd5ad2620406d",
			valid:  true,
		},
		{
			name:   "k8sattributes with filter.namespace, now granted by a Role",
			config: otlp + "processors:\n  k8sattributes:\n    filter:\n      namespace: apps\n" + pipeline("otlp", "k8sattributes"),
			stamp:  "380b847a7173aebabe8e4c0ccc4da22deea513a635b946deb64cd5ad2620406d",
			valid:  true,
		},
		{
			name:   "k8s_cluster and k8sattributes with filter.namespace",
			config: "receivers:\n  k8s_cluster: {}\nprocessors:\n  k8sattributes:\n    filter:\n      namespace: apps\n" + pipeline("k8s_cluster", "k8sattributes"),
			stamp:  "6f7661c610807426ac017b3d2f52e8128160bba69dd7ee121fb449dab9895cee",
			valid:  true,
		},
		{
			name:   "kubeletstats",
			config: "receivers:\n  kubeletstats:\n    auth_type: serviceAccount\n    extra_metadata_labels: [container.id]\n" + pipeline("kubeletstats", ""),
			stamp:  "b2eb6652103b9c68d7531ce9396877713001d05641b9bb0265e400cd942e78ac",
			valid:  true,
		},
		{
			name:           "k8s_cluster with a named ServiceAccount",
			serviceAccount: "custom",
			config:         "receivers:\n  k8s_cluster: {}\n" + pipeline("k8s_cluster", ""),
			stamp:          "071b4e39117a895bf7272eab0204d51b8eeada02424ca6deb8da9a48b265e57d",
			valid:          true,
		},
		{
			name:   "k8sattributes with k8s.cronjob.uid, which now also requires jobs",
			config: otlp + "processors:\n  k8sattributes:\n    extract:\n      metadata: [k8s.cronjob.uid, k8s.pod.name]\n" + pipeline("otlp", "k8sattributes"),
			stamp:  "ada0f750ce17244920c3c3a1a7c0ecabd4b07e9484778a4e54d81708d2e2da68",
			valid:  false,
		},
		{
			name:   "k8sattributes with job labels, which now also requires jobs",
			config: otlp + "processors:\n  k8sattributes:\n    extract:\n      labels:\n      - from: job\n        key: app\n" + pipeline("otlp", "k8sattributes"),
			stamp:  "380b847a7173aebabe8e4c0ccc4da22deea513a635b946deb64cd5ad2620406d",
			valid:  false,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			otelcol := v1beta1.OpenTelemetryCollector{ObjectMeta: metav1.ObjectMeta{Name: "col", Namespace: "otel"}}
			otelcol.Spec.ServiceAccount = tt.serviceAccount
			require.NoError(t, yaml.Unmarshal([]byte(tt.config), &otelcol.Spec.Config))
			clusterRules, err := otelconfig.GetAllRbacRules(&otelcol.Spec.Config, logr.Discard())
			require.NoError(t, err)
			namespacedRules, err := otelconfig.GetAllNamespacedRbacRules(&otelcol.Spec.Config, logr.Discard())
			require.NoError(t, err)

			assert.Equal(t, tt.valid, irbac.AuthorizedRulesStampValid(key, tt.stamp, otelcol.Namespace, ServiceAccountName(otelcol), clusterRules, namespacedRules))
		})
	}
}
