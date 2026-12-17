// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package podmutation_test

import (
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	admv1 "k8s.io/api/admission/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/tools/events"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1alpha1"
	"github.com/open-telemetry/opentelemetry-operator/apis/v1beta1"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
	"github.com/open-telemetry/opentelemetry-operator/internal/instrumentation"
	. "github.com/open-telemetry/opentelemetry-operator/internal/webhook/podmutation"
	"github.com/open-telemetry/opentelemetry-operator/pkg/sidecar"
)

// A skipped cross-namespace Instrumentation must not drop the sidecar of the same pod.
func TestCrossNamespaceInstrumentationKeepsSidecar(t *testing.T) {
	podNs := "app-ns"
	k8sClient := fake.NewClientBuilder().WithScheme(testScheme).WithObjects(
		&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: podNs}},
		&v1beta1.OpenTelemetryCollector{
			ObjectMeta: metav1.ObjectMeta{Name: "otelcol", Namespace: podNs},
			Spec:       v1beta1.OpenTelemetryCollectorSpec{Mode: v1beta1.ModeSidecar},
		},
		&v1alpha1.Instrumentation{ObjectMeta: metav1.ObjectMeta{Name: "java", Namespace: "other-ns"}},
	).Build()

	pod := corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "app",
			Namespace: podNs,
			Annotations: map[string]string{
				sidecar.Annotation: "otelcol",
				"instrumentation.opentelemetry.io/inject-java": "other-ns/java",
			},
		},
		Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app"}}},
	}
	encoded, err := json.Marshal(pod)
	require.NoError(t, err)
	req := admission.Request{AdmissionRequest: admv1.AdmissionRequest{
		Namespace: podNs,
		Object:    runtime.RawExtension{Raw: encoded},
	}}

	for _, tt := range []struct {
		access       string
		javaInjected bool
	}{
		{access: config.CrossNamespaceAccessDisabled},
		{access: config.CrossNamespaceAccessOpen, javaInjected: true},
	} {
		t.Run(tt.access, func(t *testing.T) {
			cfg := config.New()
			cfg.CrossNamespaceAccess = tt.access
			handler := NewWebhookHandler(cfg, logger, admission.NewDecoder(testScheme), k8sClient, []PodMutator{
				sidecar.NewMutator(logger, cfg, k8sClient),
				instrumentation.NewMutator(logger, k8sClient, events.NewFakeRecorder(10), cfg),
			})

			res := handler.Handle(t.Context(), req)
			require.True(t, res.Allowed)
			require.Nil(t, res.Result, "the webhook must not fall back to admitting the pod without mutations")

			patches, err := json.Marshal(res.Patches)
			require.NoError(t, err)
			assert.Contains(t, string(patches), `"otc-container"`)
			if tt.javaInjected {
				assert.Contains(t, string(patches), "opentelemetry-auto-instrumentation-java")
			} else {
				assert.NotContains(t, string(patches), "opentelemetry-auto-instrumentation-java")
			}
		})
	}
}
