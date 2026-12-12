// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package instrumentation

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

	"github.com/open-telemetry/opentelemetry-operator/apis/v1alpha1"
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

func TestGetInstrumentationInstanceCrossNamespaceRequiresAuthorization(t *testing.T) {
	scheme := runtime.NewScheme()
	require.NoError(t, v1alpha1.AddToScheme(scheme))
	inst := &v1alpha1.Instrumentation{ObjectMeta: metav1.ObjectMeta{Name: "shared", Namespace: "victim"}}
	ns := corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "tenant"}}
	pod := corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Namespace: "tenant", Annotations: map[string]string{annotationInjectJava: "victim/shared"}},
		Spec:       corev1.PodSpec{ServiceAccountName: "app"},
	}
	resolve := func(t *testing.T, allowed bool) (*v1alpha1.Instrumentation, *events.FakeRecorder) {
		cl := k8sClientFake.NewClientBuilder().WithScheme(scheme).WithObjects(inst).Build()
		recorder := events.NewFakeRecorder(1)
		pm := &instPodMutator{Client: cl, Logger: logr.Discard(), Recorder: recorder, config: config.New(), reviewer: stubReviewer{allowed: allowed}}
		got, err := pm.getInstrumentationInstance(context.Background(), ns, pod, annotationInjectJava)
		require.NoError(t, err)
		return got, recorder
	}

	t.Run("an allowed service account gets the Instrumentation", func(t *testing.T) {
		got, recorder := resolve(t, true)
		require.NotNil(t, got)
		assert.Equal(t, "shared", got.Name)
		assert.Empty(t, recorder.Events)
	})

	t.Run("any other service account gets no instrumentation and a Warning event", func(t *testing.T) {
		got, recorder := resolve(t, false)
		assert.Nil(t, got)
		require.Len(t, recorder.Events, 1)
		assert.Equal(t, `Warning InstrumentationRequestRejected instrumentation.opentelemetry.io/inject-java references Instrumentation victim/shared in another namespace, but the pod's service account "app" is not allowed to get it`, <-recorder.Events)
	})
}
