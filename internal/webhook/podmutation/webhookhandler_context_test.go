// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package podmutation

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/go-logr/logr"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	admissionv1 "k8s.io/api/admission/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/scheme"
	k8sClientFake "sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	"github.com/open-telemetry/opentelemetry-operator/internal/config"
)

// requestRecorder is a PodMutator that records the admission request it finds in its context.
type requestRecorder struct {
	req *admission.Request
}

func (r *requestRecorder) Mutate(ctx context.Context, _ corev1.Namespace, pod corev1.Pod) (corev1.Pod, error) {
	if req, err := admission.RequestFromContext(ctx); err == nil {
		r.req = &req
	}
	return pod, nil
}

// Mutators read the request from their context, e.g. to record no events for a dry run.
func TestHandlePassesTheRequestToMutators(t *testing.T) {
	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "tenant"}}
	cl := k8sClientFake.NewClientBuilder().WithObjects(ns).Build()
	mutator := &requestRecorder{}
	handler := NewWebhookHandler(config.New(), logr.Discard(), admission.NewDecoder(scheme.Scheme), cl, []PodMutator{mutator})

	raw, err := json.Marshal(corev1.Pod{ObjectMeta: metav1.ObjectMeta{Namespace: "tenant"}})
	require.NoError(t, err)
	dryRun := true
	resp := handler.Handle(context.Background(), admission.Request{AdmissionRequest: admissionv1.AdmissionRequest{
		Namespace: "tenant",
		DryRun:    &dryRun,
		Object:    runtime.RawExtension{Raw: raw},
	}})

	require.True(t, resp.Allowed)
	require.NotNil(t, mutator.req, "the mutator found no admission request in its context")
	assert.True(t, *mutator.req.DryRun)
}
