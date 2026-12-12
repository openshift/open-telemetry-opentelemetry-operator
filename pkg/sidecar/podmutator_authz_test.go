// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package sidecar

import (
	"context"
	"testing"

	"github.com/go-logr/logr"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	authenticationv1 "k8s.io/api/authentication/v1"
	authorizationv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/tools/events"
	k8sClientFake "sigs.k8s.io/controller-runtime/pkg/client/fake"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1beta1"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

// stubReviewer answers every SubjectAccessReview with allowed. The review itself is tested in
// internal/webhook/podmutation.
type stubReviewer struct {
	rbac.SAReviewer
	allowed bool
}

func (r stubReviewer) CanAccessAsUser(context.Context, authenticationv1.UserInfo, *authorizationv1.ResourceAttributes, *authorizationv1.NonResourceAttributes) (*authorizationv1.SubjectAccessReview, error) {
	return &authorizationv1.SubjectAccessReview{Status: authorizationv1.SubjectAccessReviewStatus{Allowed: r.allowed}}, nil
}

func TestMutateCrossNamespaceInjectionRequiresAuthorization(t *testing.T) {
	scheme := runtime.NewScheme()
	require.NoError(t, v1beta1.AddToScheme(scheme))
	collector := &v1beta1.OpenTelemetryCollector{
		ObjectMeta: metav1.ObjectMeta{Name: "shared", Namespace: "victim"},
		Spec:       v1beta1.OpenTelemetryCollectorSpec{Mode: v1beta1.ModeSidecar},
	}
	ns := corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "tenant"}}
	pod := corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Namespace: "tenant", Annotations: map[string]string{Annotation: "victim/shared"}},
		Spec:       corev1.PodSpec{ServiceAccountName: "app", Containers: []corev1.Container{{Name: "app"}}},
	}
	mutate := func(t *testing.T, allowed bool) (corev1.Pod, *events.FakeRecorder) {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(collector).Build()
		recorder := events.NewFakeRecorder(1)
		out, err := NewMutator(logr.Discard(), config.New(), cl, stubReviewer{allowed: allowed}, recorder).Mutate(context.Background(), ns, pod)
		require.NoError(t, err)
		return out, recorder
	}

	t.Run("an allowed service account gets the sidecar", func(t *testing.T) {
		out, recorder := mutate(t, true)
		assert.True(t, existsIn(true, out))
		assert.Empty(t, recorder.Events)
	})

	t.Run("any other service account gets no sidecar and a Warning event", func(t *testing.T) {
		out, recorder := mutate(t, false)
		assert.False(t, existsIn(true, out))
		require.Len(t, recorder.Events, 1)
		assert.Equal(t, `Warning SidecarInjectionRejected sidecar.opentelemetry.io/inject references OpenTelemetryCollector victim/shared in another namespace, but the pod's service account "app" is not allowed to get it`, <-recorder.Events)
	})
}
