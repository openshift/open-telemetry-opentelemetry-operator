// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package controllers_test

import (
	"slices"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	authzv1 "k8s.io/api/authorization/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
	"sigs.k8s.io/controller-runtime/pkg/client"
	k8sreconcile "sigs.k8s.io/controller-runtime/pkg/reconcile"
	"sigs.k8s.io/yaml"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1beta1"
	autoRBAC "github.com/open-telemetry/opentelemetry-operator/internal/autodetect/rbac"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
	"github.com/open-telemetry/opentelemetry-operator/internal/controllers"
	"github.com/open-telemetry/opentelemetry-operator/internal/naming"
	"github.com/open-telemetry/opentelemetry-operator/internal/otelconfig"
	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
	"github.com/open-telemetry/opentelemetry-operator/internal/version"
)

// TestAutomaticRBACWithoutAuthorization reconciles collectors that have no authorization
// annotation, as collectors created before an upgrade, against the API server's authorizer.
func TestAutomaticRBACWithoutAuthorization(t *testing.T) {
	configYaml := `
processors:
  k8sattributes:
receivers:
  otlp:
    protocols:
      grpc:
exporters:
  debug:
service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [k8sattributes]
      exporters: [debug]
`
	var otelConfig v1beta1.Config
	require.NoError(t, yaml.Unmarshal([]byte(configYaml), &otelConfig))
	rules, err := otelconfig.GetAllRbacRules(&otelConfig, logger)
	require.NoError(t, err)
	require.NotEmpty(t, rules)

	ns, err := createRandomNamespace(t.Context(), k8sClient)
	require.NoError(t, err)
	clientset, err := kubernetes.NewForConfig(restCfg)
	require.NoError(t, err)

	cfg := config.Config{
		CollectorImage:                    "default-collector",
		TargetAllocatorImage:              "default-ta-allocator",
		CollectorConfigMapEntry:           "collector.yaml",
		OperatorOpAMPBridgeConfigMapEntry: "remoteconfiguration.yaml",
		Internal: config.Internal{
			CreateClusterRBACPermissions: autoRBAC.Available,
		},
	}
	reviewer := rbac.NewReviewer(clientset)
	reconciler := createTestReconcilerWithReviewer(t, t.Context(), cfg, version.Get(), reviewer)

	createCollector := func(t *testing.T, name string) *v1beta1.OpenTelemetryCollector {
		otelcol := &v1beta1.OpenTelemetryCollector{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns.Name},
			Spec: v1beta1.OpenTelemetryCollectorSpec{
				Mode:   v1beta1.ModeDeployment,
				Config: *otelConfig.DeepCopy(),
			},
		}
		require.NoError(t, k8sClient.Create(t.Context(), otelcol))
		t.Cleanup(func() {
			_ = k8sClient.Delete(t.Context(), otelcol)
		})
		return otelcol
	}
	reconcileCollector := func(t *testing.T, otelcol *v1beta1.OpenTelemetryCollector) {
		reconcileCachedCollector(t, reconciler, otelcol)
	}
	serviceAccountCanListPods := func(t *testing.T, saName string) bool {
		review, reviewErr := reviewer.CanAccess(t.Context(), saName, ns.Name, &authzv1.ResourceAttributes{Verb: "list", Resource: "pods"}, nil)
		require.NoError(t, reviewErr)
		return review.Status.Allowed
	}
	clusterRoleExists := func(t *testing.T, name string) bool {
		getErr := k8sClient.Get(t.Context(), client.ObjectKey{Name: name}, &rbacv1.ClusterRole{})
		if apierrors.IsNotFound(getErr) {
			return false
		}
		require.NoError(t, getErr)
		return true
	}

	t.Run("a collector whose ServiceAccount holds nothing gets no ClusterRole", func(t *testing.T) {
		otelcol := createCollector(t, "no-grant")

		reconcileCollector(t, otelcol)

		assert.False(t, clusterRoleExists(t, naming.ClusterRole(otelcol.Name, otelcol.Namespace)))
	})

	t.Run("a grant made before the upgrade is kept until its ClusterRole is deleted", func(t *testing.T) {
		otelcol := createCollector(t, "existing-grant")
		saName := naming.ServiceAccount(otelcol.Name)
		role := &rbacv1.ClusterRole{
			ObjectMeta: metav1.ObjectMeta{Name: naming.ClusterRole(otelcol.Name, otelcol.Namespace)},
			Rules:      rules,
		}
		binding := &rbacv1.ClusterRoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: naming.ClusterRoleBinding(otelcol.Name, otelcol.Namespace)},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: role.Name},
			Subjects:   []rbacv1.Subject{{Kind: rbacv1.ServiceAccountKind, Name: saName, Namespace: otelcol.Namespace}},
		}
		require.NoError(t, k8sClient.Create(t.Context(), role))
		require.NoError(t, k8sClient.Create(t.Context(), binding))
		t.Cleanup(func() {
			_ = k8sClient.Delete(t.Context(), binding)
			_ = k8sClient.Delete(t.Context(), role)
		})
		require.Eventually(t, func() bool { return serviceAccountCanListPods(t, saName) }, 10*time.Second, 100*time.Millisecond)

		reconcileCollector(t, otelcol)

		got := &rbacv1.ClusterRole{}
		require.NoError(t, k8sClient.Get(t.Context(), client.ObjectKeyFromObject(role), got))
		assert.ElementsMatch(t, rules, got.Rules)
		require.NoError(t, k8sClient.Get(t.Context(), client.ObjectKeyFromObject(binding), &rbacv1.ClusterRoleBinding{}))

		require.NoError(t, k8sClient.Delete(t.Context(), got))
		require.Eventually(t, func() bool { return !serviceAccountCanListPods(t, saName) }, 10*time.Second, 100*time.Millisecond)

		reconcileCollector(t, otelcol)

		assert.False(t, clusterRoleExists(t, role.Name))
	})
}

// TestAutomaticRBACUpgradeWithoutAuthorization reconciles collectors without an authorization
// annotation whose ServiceAccounts hold what the rhosdt-0.158 operator granted: every rule in one
// ClusterRole.
func TestAutomaticRBACUpgradeWithoutAuthorization(t *testing.T) {
	clientset, err := kubernetes.NewForConfig(restCfg)
	require.NoError(t, err)
	reviewer := rbac.NewReviewer(clientset)

	ns, err := createRandomNamespace(t.Context(), k8sClient)
	require.NoError(t, err)
	appsNs, err := createRandomNamespace(t.Context(), k8sClient)
	require.NoError(t, err)

	cfg := config.Config{
		CollectorImage:                    "default-collector",
		TargetAllocatorImage:              "default-ta-allocator",
		CollectorConfigMapEntry:           "collector.yaml",
		OperatorOpAMPBridgeConfigMapEntry: "remoteconfiguration.yaml",
		Internal: config.Internal{
			CreateClusterRBACPermissions:    autoRBAC.Available,
			CreateNamespacedRBACPermissions: autoRBAC.Available,
		},
	}
	reconciler := createTestReconcilerWithReviewer(t, t.Context(), cfg, version.Get(), reviewer)

	parseConfig := func(t *testing.T, cfgYaml string) v1beta1.Config {
		var otelConfig v1beta1.Config
		require.NoError(t, yaml.Unmarshal([]byte(cfgYaml), &otelConfig))
		return otelConfig
	}
	// previousReleaseRules returns the rules the previous release granted: every rule as a cluster rule.
	previousReleaseRules := func(t *testing.T, otelConfig v1beta1.Config) []rbacv1.PolicyRule {
		clusterRules, rulesErr := otelconfig.GetAllRbacRules(&otelConfig, logger)
		require.NoError(t, rulesErr)
		namespacedRules, rulesErr := otelconfig.GetAllNamespacedRbacRules(&otelConfig, logger)
		require.NoError(t, rulesErr)
		for _, rules := range namespacedRules {
			clusterRules = append(clusterRules, rules...)
		}
		return clusterRules
	}
	createCollector := func(t *testing.T, name string, otelConfig v1beta1.Config) *v1beta1.OpenTelemetryCollector {
		otelcol := &v1beta1.OpenTelemetryCollector{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns.Name},
			Spec: v1beta1.OpenTelemetryCollectorSpec{
				Mode:   v1beta1.ModeDeployment,
				Config: otelConfig,
			},
		}
		require.NoError(t, k8sClient.Create(t.Context(), otelcol))
		t.Cleanup(func() {
			_ = k8sClient.Delete(t.Context(), otelcol)
		})
		return otelcol
	}
	grantPreviousRelease := func(t *testing.T, otelcol *v1beta1.OpenTelemetryCollector, rules []rbacv1.PolicyRule) {
		role := &rbacv1.ClusterRole{
			ObjectMeta: metav1.ObjectMeta{Name: naming.ClusterRole(otelcol.Name, otelcol.Namespace)},
			Rules:      rules,
		}
		binding := &rbacv1.ClusterRoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: naming.ClusterRoleBinding(otelcol.Name, otelcol.Namespace)},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: role.Name},
			Subjects:   []rbacv1.Subject{{Kind: rbacv1.ServiceAccountKind, Name: naming.ServiceAccount(otelcol.Name), Namespace: otelcol.Namespace}},
		}
		require.NoError(t, k8sClient.Create(t.Context(), role))
		require.NoError(t, k8sClient.Create(t.Context(), binding))
		t.Cleanup(func() {
			_ = k8sClient.Delete(t.Context(), binding)
			_ = k8sClient.Delete(t.Context(), role)
		})
	}
	reconcileCollector := func(t *testing.T, otelcol *v1beta1.OpenTelemetryCollector) {
		reconcileCachedCollector(t, reconciler, otelcol)
	}
	canAccess := func(t *testing.T, otelcol *v1beta1.OpenTelemetryCollector, targetNamespace, group, resource string) bool {
		review, reviewErr := reviewer.CanAccess(t.Context(), naming.ServiceAccount(otelcol.Name), otelcol.Namespace,
			&authzv1.ResourceAttributes{Namespace: targetNamespace, Verb: "list", Group: group, Resource: resource}, nil)
		require.NoError(t, reviewErr)
		return review.Status.Allowed
	}
	getRole := func(t *testing.T, otelcol *v1beta1.OpenTelemetryCollector, namespace string) *rbacv1.Role {
		role := &rbacv1.Role{}
		getErr := k8sClient.Get(t.Context(), client.ObjectKey{Namespace: namespace, Name: naming.Role(otelcol.Name, namespace)}, role)
		if apierrors.IsNotFound(getErr) {
			return nil
		}
		require.NoError(t, getErr)
		return role
	}
	getClusterRole := func(t *testing.T, otelcol *v1beta1.OpenTelemetryCollector) *rbacv1.ClusterRole {
		role := &rbacv1.ClusterRole{}
		getErr := k8sClient.Get(t.Context(), client.ObjectKey{Name: naming.ClusterRole(otelcol.Name, otelcol.Namespace)}, role)
		if apierrors.IsNotFound(getErr) {
			return nil
		}
		require.NoError(t, getErr)
		return role
	}

	k8sattributesConfig := func(t *testing.T, processor, receivers string) v1beta1.Config {
		return parseConfig(t, `
processors:
  k8sattributes:
`+processor+`
receivers:
  otlp:
    protocols:
      grpc:
  k8s_cluster:
exporters:
  debug:
service:
  pipelines:
    metrics:
      receivers: [`+receivers+`]
      processors: [k8sattributes]
      exporters: [debug]
`)
	}
	namespacedRulesIn := func(t *testing.T, otelConfig v1beta1.Config, namespace string) []rbacv1.PolicyRule {
		namespacedRules, rulesErr := otelconfig.GetAllNamespacedRbacRules(&otelConfig, logger)
		require.NoError(t, rulesErr)
		require.NotEmpty(t, namespacedRules[namespace])
		return namespacedRules[namespace]
	}

	t.Run("permissions that move from the ClusterRole to a Role are kept", func(t *testing.T) {
		otelConfig := k8sattributesConfig(t, "    filter:\n      namespace: "+appsNs.Name, "k8s_cluster")
		clusterRules, rulesErr := otelconfig.GetAllRbacRules(&otelConfig, logger)
		require.NoError(t, rulesErr)
		previous := previousReleaseRules(t, otelConfig)
		otelcol := createCollector(t, "moved-rules", otelConfig)
		grantPreviousRelease(t, otelcol, previous)
		require.Eventually(t, func() bool { return canAccess(t, otelcol, "", "apps", "replicasets") }, 10*time.Second, 100*time.Millisecond)

		for range 2 {
			reconcileCollector(t, otelcol)

			clusterRole := getClusterRole(t, otelcol)
			require.NotNil(t, clusterRole)
			assert.ElementsMatch(t, clusterRules, clusterRole.Rules)
			role := getRole(t, otelcol, appsNs.Name)
			require.NotNil(t, role)
			assert.ElementsMatch(t, namespacedRulesIn(t, otelConfig, appsNs.Name), role.Rules)
		}
		require.Eventually(t, func() bool { return canAccess(t, otelcol, appsNs.Name, "apps", "replicasets") }, 10*time.Second, 100*time.Millisecond)
	})

	t.Run("rules the previous release did not grant are withheld", func(t *testing.T) {
		otelConfig := k8sattributesConfig(t, "    extract:\n      metadata: [k8s.cronjob.uid, k8s.pod.name]", "otlp")
		previous := []rbacv1.PolicyRule{{APIGroups: []string{""}, Resources: []string{"pods", "namespaces"}, Verbs: []string{"get", "watch", "list"}}}
		otelcol := createCollector(t, "new-rules", otelConfig)
		grantPreviousRelease(t, otelcol, previous)
		require.Eventually(t, func() bool { return canAccess(t, otelcol, "", "", "pods") }, 10*time.Second, 100*time.Millisecond)

		reconcileCollector(t, otelcol)

		clusterRole := getClusterRole(t, otelcol)
		require.NotNil(t, clusterRole)
		assert.ElementsMatch(t, previous, clusterRole.Rules)
		assert.False(t, canAccess(t, otelcol, "", "batch", "jobs"))
	})
}

// reconcileCachedCollector reconciles the collector, retrying until the reconciler's cache has it,
// which the reconcile shows by adding the operator's finalizer. Before that, a reconcile finds no
// collector and does nothing.
func reconcileCachedCollector(t *testing.T, reconciler *controllers.OpenTelemetryCollectorReconciler, otelcol *v1beta1.OpenTelemetryCollector) {
	t.Helper()
	require.Eventually(t, func() bool {
		_, reconcileErr := reconciler.Reconcile(t.Context(), k8sreconcile.Request{
			NamespacedName: types.NamespacedName{Name: otelcol.Name, Namespace: otelcol.Namespace},
		})
		require.NoError(t, reconcileErr)
		got := &v1beta1.OpenTelemetryCollector{}
		require.NoError(t, k8sClient.Get(t.Context(), client.ObjectKeyFromObject(otelcol), got))
		return slices.Contains(got.Finalizers, "opentelemetrycollector.opentelemetry.io/finalizer")
	}, 10*time.Second, 100*time.Millisecond)
}
