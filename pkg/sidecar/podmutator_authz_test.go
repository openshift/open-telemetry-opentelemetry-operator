// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package sidecar

import (
	"context"
	"testing"

	"github.com/go-logr/logr"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	authorizationv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	kubeTesting "k8s.io/client-go/testing"
	k8sClientFake "sigs.k8s.io/controller-runtime/pkg/client/fake"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1beta1"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

// sarReviewer returns an rbac.Reviewer backed by a fake clientset whose SubjectAccessReview
// response is decided by allow, after recording the full request spec the operator made so the test
// can assert both the resource scope and the subject (ServiceAccount user and its groups). A denied
// response uses the realistic shape a real authorizer returns for "no matching rule": Allowed and
// Denied both false.
func sarReviewer(t *testing.T, allow bool, seen *[]authorizationv1.SubjectAccessReviewSpec) rbac.SAReviewer {
	t.Helper()
	c := fake.NewClientset()
	c.PrependReactor("create", "subjectaccessreviews", func(action kubeTesting.Action) (bool, runtime.Object, error) {
		sar, ok := action.(kubeTesting.CreateAction).GetObject().DeepCopyObject().(*authorizationv1.SubjectAccessReview)
		require.True(t, ok)
		if seen != nil {
			*seen = append(*seen, sar.Spec)
		}
		sar.Status = authorizationv1.SubjectAccessReviewStatus{Allowed: allow}
		return true, sar, nil
	})
	return rbac.NewReviewer(c)
}

func sidecarCollector(namespace, name string) *v1beta1.OpenTelemetryCollector {
	return &v1beta1.OpenTelemetryCollector{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: namespace},
		Spec: v1beta1.OpenTelemetryCollectorSpec{
			Mode: v1beta1.ModeSidecar,
		},
	}
}

func podAskingFor(workloadNS, sa, annotationValue string) (corev1.Namespace, corev1.Pod) {
	ns := corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: workloadNS}}
	pod := corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Namespace:   workloadNS,
			Annotations: map[string]string{"sidecar.opentelemetry.io/inject": annotationValue},
		},
		Spec: corev1.PodSpec{
			ServiceAccountName: sa,
			Containers:         []corev1.Container{{Name: "app", Image: "app:latest"}},
		},
	}
	return ns, pod
}

func wasInjected(pod corev1.Pod) bool {
	_, ok := pod.Labels[injectedLabel]
	return ok
}

func TestMutateCrossNamespaceInjectionRequiresAuthorization(t *testing.T) {
	scheme := runtime.NewScheme()
	require.NoError(t, v1beta1.AddToScheme(scheme))
	victim := sidecarCollector("victim", "shared-agent")

	t.Run("denied: pod SA cannot get the collector in the other namespace, so nothing is injected", func(t *testing.T) {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(victim).Build()
		var seen []authorizationv1.SubjectAccessReviewSpec
		mut := NewMutator(logr.Discard(), config.New(), cl, sarReviewer(t, false, &seen))

		ns, pod := podAskingFor("attacker", "attacker-sa", "victim/shared-agent")
		out, err := mut.Mutate(context.Background(), ns, pod)

		require.NoError(t, err)
		assert.False(t, wasInjected(out), "a cross-namespace collector must not be injected when the pod SA is not authorized")
		// the authorization was scoped to the referenced collector in its namespace
		require.NotEmpty(t, seen)
		require.NotNil(t, seen[0].ResourceAttributes)
		assert.Equal(t, "victim", seen[0].ResourceAttributes.Namespace)
		assert.Equal(t, "opentelemetry.io", seen[0].ResourceAttributes.Group)
		assert.Equal(t, "opentelemetrycollectors", seen[0].ResourceAttributes.Resource)
		assert.Equal(t, "shared-agent", seen[0].ResourceAttributes.Name)
		assert.Equal(t, "get", seen[0].ResourceAttributes.Verb)
		// the subject is the pod's ServiceAccount, carrying its well-known groups so group-granted
		// RBAC is honored (a User-only review would miss a RoleBinding made to the SA groups).
		assert.Equal(t, "system:serviceaccount:attacker:attacker-sa", seen[0].User)
		assert.Contains(t, seen[0].Groups, "system:serviceaccounts")
		assert.Contains(t, seen[0].Groups, "system:serviceaccounts:attacker")
	})

	t.Run("allowed: pod SA may get the collector in the other namespace, so it is injected", func(t *testing.T) {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(victim).Build()
		mut := NewMutator(logr.Discard(), config.New(), cl, sarReviewer(t, true, nil))

		ns, pod := podAskingFor("attacker", "attacker-sa", "victim/shared-agent")
		out, err := mut.Mutate(context.Background(), ns, pod)

		require.NoError(t, err)
		assert.True(t, wasInjected(out), "a cross-namespace collector must be injected once the pod SA is authorized")
	})

	t.Run("same namespace is not gated: injected even with a deny-all reviewer", func(t *testing.T) {
		local := sidecarCollector("attacker", "shared-agent")
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(local).Build()
		var seen []authorizationv1.SubjectAccessReviewSpec
		mut := NewMutator(logr.Discard(), config.New(), cl, sarReviewer(t, false, &seen))

		ns, pod := podAskingFor("attacker", "attacker-sa", "attacker/shared-agent")
		out, err := mut.Mutate(context.Background(), ns, pod)

		require.NoError(t, err)
		assert.True(t, wasInjected(out), "same-namespace injection must keep working without an authorization check")
		assert.Empty(t, seen, "no SubjectAccessReview should be issued for a same-namespace reference")
	})

	t.Run("nil reviewer fails closed: cross-namespace reference is not injected", func(t *testing.T) {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(victim).Build()
		mut := NewMutator(logr.Discard(), config.New(), cl, nil)

		ns, pod := podAskingFor("attacker", "attacker-sa", "victim/shared-agent")
		out, err := mut.Mutate(context.Background(), ns, pod)

		require.NoError(t, err)
		assert.False(t, wasInjected(out), "a cross-namespace reference must not be injected when no reviewer is configured")
	})

	t.Run("empty pod ServiceAccount is authorized as default", func(t *testing.T) {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(victim).Build()
		var seen []authorizationv1.SubjectAccessReviewSpec
		mut := NewMutator(logr.Discard(), config.New(), cl, sarReviewer(t, true, &seen))

		ns, pod := podAskingFor("attacker", "", "victim/shared-agent")
		_, err := mut.Mutate(context.Background(), ns, pod)

		require.NoError(t, err)
		require.NotEmpty(t, seen)
		assert.Equal(t, "system:serviceaccount:attacker:default", seen[0].User)
	})
}
