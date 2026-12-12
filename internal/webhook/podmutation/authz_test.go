// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package podmutation

import (
	"context"
	"errors"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	admissionv1 "k8s.io/api/admission/v1"
	authorizationv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	kubeTesting "k8s.io/client-go/testing"
	"k8s.io/client-go/tools/events"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

var collectors = schema.GroupResource{Group: "opentelemetry.io", Resource: "opentelemetrycollectors"}

// fakeReviewer answers every SubjectAccessReview with status, or fails it with reviewErr, and
// records each review's spec in seen.
func fakeReviewer(t *testing.T, status authorizationv1.SubjectAccessReviewStatus, reviewErr error, seen *[]authorizationv1.SubjectAccessReviewSpec) rbac.SAReviewer {
	c := fake.NewClientset()
	c.PrependReactor("create", "subjectaccessreviews", func(action kubeTesting.Action) (bool, runtime.Object, error) {
		sar, ok := action.(kubeTesting.CreateAction).GetObject().DeepCopyObject().(*authorizationv1.SubjectAccessReview)
		require.True(t, ok)
		*seen = append(*seen, sar.Spec)
		if reviewErr != nil {
			return true, nil, reviewErr
		}
		sar.Status = status
		return true, sar, nil
	})
	return rbac.NewReviewer(c)
}

func TestPodCanGet(t *testing.T) {
	victimCollector := types.NamespacedName{Namespace: "victim", Name: "shared"}
	for _, tt := range []struct {
		name           string
		status         authorizationv1.SubjectAccessReviewStatus
		reviewErr      error
		nilReviewer    bool
		ref            types.NamespacedName
		serviceAccount string
		wantAllowed    bool
		wantErr        bool
		wantUser       string
	}{
		{name: "allowed", status: authorizationv1.SubjectAccessReviewStatus{Allowed: true}, ref: victimCollector, serviceAccount: "app", wantAllowed: true, wantUser: "system:serviceaccount:tenant:app"},
		{name: "no rule allows it", ref: victimCollector, serviceAccount: "app", wantUser: "system:serviceaccount:tenant:app"},
		{name: "an explicit deny wins", status: authorizationv1.SubjectAccessReviewStatus{Allowed: true, Denied: true}, ref: victimCollector, serviceAccount: "app", wantUser: "system:serviceaccount:tenant:app"},
		{name: "a failed review refuses", reviewErr: errors.New("apiserver unavailable"), ref: victimCollector, serviceAccount: "app", wantErr: true, wantUser: "system:serviceaccount:tenant:app"},
		{name: "no reviewer refuses", nilReviewer: true, ref: victimCollector, serviceAccount: "app", wantErr: true},
		{name: "an empty service account is the default one", status: authorizationv1.SubjectAccessReviewStatus{Allowed: true}, ref: victimCollector, wantAllowed: true, wantUser: "system:serviceaccount:tenant:default"},
		{name: "the pod's own namespace needs no review", nilReviewer: true, ref: types.NamespacedName{Namespace: "tenant", Name: "shared"}, serviceAccount: "app", wantAllowed: true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			var seen []authorizationv1.SubjectAccessReviewSpec
			var reviewer rbac.SAReviewer
			if !tt.nilReviewer {
				reviewer = fakeReviewer(t, tt.status, tt.reviewErr, &seen)
			}
			pod := corev1.Pod{Spec: corev1.PodSpec{ServiceAccountName: tt.serviceAccount}}

			allowed, err := PodCanGet(context.Background(), reviewer, "tenant", pod, collectors, tt.ref)

			assert.Equal(t, tt.wantAllowed, allowed)
			assert.Equal(t, tt.wantErr, err != nil, "error: %v", err)
			if tt.wantUser == "" {
				assert.Empty(t, seen)
				return
			}
			// The review asks whether the pod's ServiceAccount, with the groups its token carries,
			// may get the referenced resource in its namespace.
			assert.Equal(t, []authorizationv1.SubjectAccessReviewSpec{{
				ResourceAttributes: &authorizationv1.ResourceAttributes{
					Namespace: "victim", Verb: "get", Group: "opentelemetry.io", Resource: "opentelemetrycollectors", Name: "shared",
				},
				User:   tt.wantUser,
				Groups: []string{"system:serviceaccounts", "system:serviceaccounts:tenant", "system:authenticated"},
			}}, seen)
		})
	}
}

func TestRecordWarning(t *testing.T) {
	pod := corev1.Pod{}

	t.Run("records a Warning event", func(t *testing.T) {
		recorder := events.NewFakeRecorder(1)
		RecordWarning(context.Background(), recorder, pod, "SomethingRejected", "%s was rejected", "it")
		require.Len(t, recorder.Events, 1)
		assert.Equal(t, "Warning SomethingRejected it was rejected", <-recorder.Events)
	})

	t.Run("records nothing for a dry-run request", func(t *testing.T) {
		recorder := events.NewFakeRecorder(1)
		dryRun := true
		ctx := admission.NewContextWithRequest(context.Background(), admission.Request{AdmissionRequest: admissionv1.AdmissionRequest{DryRun: &dryRun}})
		RecordWarning(ctx, recorder, pod, "SomethingRejected", "rejected")
		assert.Empty(t, recorder.Events)
	})

	t.Run("a nil recorder is a no-op", func(t *testing.T) {
		assert.NotPanics(t, func() { RecordWarning(context.Background(), nil, pod, "SomethingRejected", "rejected") })
	})
}
