// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package instrumentation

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

	"github.com/open-telemetry/opentelemetry-operator/apis/v1alpha1"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

// authzReviewer returns an rbac.Reviewer backed by a fake clientset whose SubjectAccessReview
// response is decided by allow, after recording the full request spec so the test can assert the
// resource scope and the subject (ServiceAccount user and groups). A denied response uses the
// realistic shape a real authorizer returns for "no matching rule": Allowed and Denied both false.
func authzReviewer(t *testing.T, allow bool, seen *[]authorizationv1.SubjectAccessReviewSpec) rbac.SAReviewer {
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

func TestGetInstrumentationInstanceCrossNamespaceRequiresAuthorization(t *testing.T) {
	scheme := runtime.NewScheme()
	require.NoError(t, v1alpha1.AddToScheme(scheme))
	victim := &v1alpha1.Instrumentation{
		ObjectMeta: metav1.ObjectMeta{Name: "inst", Namespace: "victim"},
		Spec:       v1alpha1.InstrumentationSpec{Exporter: v1alpha1.Exporter{Endpoint: "http://collector.victim:4318"}},
	}

	newPM := func(reviewer rbac.SAReviewer) *instPodMutator {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(victim).Build()
		return &instPodMutator{Client: cl, Logger: logr.Discard(), config: config.New(), reviewer: reviewer}
	}
	podFor := func(saName, annotationValue string) (corev1.Namespace, corev1.Pod) {
		ns := corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "attacker"}}
		pod := corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{
				Namespace:   "attacker",
				Annotations: map[string]string{annotationInjectJava: annotationValue},
			},
			Spec: corev1.PodSpec{ServiceAccountName: saName, Containers: []corev1.Container{{Name: "app"}}},
		}
		return ns, pod
	}

	t.Run("denied: pod SA cannot get the Instrumentation in the other namespace, so it is not resolved", func(t *testing.T) {
		var seen []authorizationv1.SubjectAccessReviewSpec
		pm := newPM(authzReviewer(t, false, &seen))
		ns, pod := podFor("attacker-sa", "victim/inst")

		inst, err := pm.getInstrumentationInstance(context.Background(), ns, pod, annotationInjectJava)

		require.NoError(t, err)
		assert.Nil(t, inst, "a cross-namespace Instrumentation must not be resolved when the pod SA is not authorized")
		require.NotEmpty(t, seen)
		require.NotNil(t, seen[0].ResourceAttributes)
		assert.Equal(t, "victim", seen[0].ResourceAttributes.Namespace)
		assert.Equal(t, "opentelemetry.io", seen[0].ResourceAttributes.Group)
		assert.Equal(t, "instrumentations", seen[0].ResourceAttributes.Resource)
		assert.Equal(t, "inst", seen[0].ResourceAttributes.Name)
		assert.Equal(t, "get", seen[0].ResourceAttributes.Verb)
		// the subject is the pod's ServiceAccount, carrying its well-known groups so group-granted
		// RBAC is honored (a User-only review would miss a RoleBinding made to the SA groups).
		assert.Equal(t, "system:serviceaccount:attacker:attacker-sa", seen[0].User)
		assert.Contains(t, seen[0].Groups, "system:serviceaccounts")
		assert.Contains(t, seen[0].Groups, "system:serviceaccounts:attacker")
	})

	t.Run("allowed: pod SA may get the Instrumentation in the other namespace, so it is resolved", func(t *testing.T) {
		pm := newPM(authzReviewer(t, true, nil))
		ns, pod := podFor("attacker-sa", "victim/inst")

		inst, err := pm.getInstrumentationInstance(context.Background(), ns, pod, annotationInjectJava)

		require.NoError(t, err)
		require.NotNil(t, inst)
		assert.Equal(t, "inst", inst.Name)
	})

	t.Run("same namespace is not gated: resolved even with a deny-all reviewer", func(t *testing.T) {
		local := &v1alpha1.Instrumentation{
			ObjectMeta: metav1.ObjectMeta{Name: "inst", Namespace: "attacker"},
			Spec:       v1alpha1.InstrumentationSpec{Exporter: v1alpha1.Exporter{Endpoint: "http://collector:4318"}},
		}
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(local).Build()
		var seen []authorizationv1.SubjectAccessReviewSpec
		pm := &instPodMutator{Client: cl, Logger: logr.Discard(), config: config.New(), reviewer: authzReviewer(t, false, &seen)}
		ns, pod := podFor("attacker-sa", "attacker/inst")

		inst, err := pm.getInstrumentationInstance(context.Background(), ns, pod, annotationInjectJava)

		require.NoError(t, err)
		require.NotNil(t, inst)
		assert.Empty(t, seen, "no SubjectAccessReview should be issued for a same-namespace reference")
	})

	t.Run("nil reviewer fails closed: cross-namespace Instrumentation is not resolved", func(t *testing.T) {
		pm := newPM(nil)
		ns, pod := podFor("attacker-sa", "victim/inst")

		inst, err := pm.getInstrumentationInstance(context.Background(), ns, pod, annotationInjectJava)

		require.NoError(t, err)
		assert.Nil(t, inst, "a cross-namespace Instrumentation must not be resolved when no reviewer is configured")
	})

	t.Run("empty pod ServiceAccount is authorized as default", func(t *testing.T) {
		var seen []authorizationv1.SubjectAccessReviewSpec
		pm := newPM(authzReviewer(t, true, &seen))
		ns, pod := podFor("", "victim/inst")

		inst, err := pm.getInstrumentationInstance(context.Background(), ns, pod, annotationInjectJava)

		require.NoError(t, err)
		require.NotNil(t, inst)
		require.NotEmpty(t, seen)
		assert.Equal(t, "system:serviceaccount:attacker:default", seen[0].User)
	})
}
