// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package sidecar

import (
	"context"
	"testing"

	"github.com/go-logr/logr"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1beta1"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
)

func TestCrossNamespaceSidecar(t *testing.T) {
	scheme := runtime.NewScheme()
	require.NoError(t, clientgoscheme.AddToScheme(scheme))
	require.NoError(t, v1beta1.AddToScheme(scheme))

	podNs := "app-ns"
	otherNs := "other-ns"
	collectors := []v1beta1.OpenTelemetryCollector{
		{ObjectMeta: metav1.ObjectMeta{Name: "otelcol", Namespace: otherNs}, Spec: v1beta1.OpenTelemetryCollectorSpec{Mode: v1beta1.ModeSidecar}},
		{ObjectMeta: metav1.ObjectMeta{Name: "otelcol", Namespace: podNs}, Spec: v1beta1.OpenTelemetryCollectorSpec{Mode: v1beta1.ModeSidecar}},
	}

	for _, tt := range []struct {
		name          string
		access        string
		nsAnnotation  string
		podAnnotation string
		injectedFrom  string // namespace of the injected collector, empty if none
	}{
		{
			name:          "disabled skips a pod annotation that references another namespace",
			access:        config.CrossNamespaceAccessDisabled,
			podAnnotation: otherNs + "/otelcol",
		},
		{
			name:          "disabled skips a reference with an empty namespace part",
			access:        config.CrossNamespaceAccessDisabled,
			podAnnotation: "/" + otherNs + "/otelcol",
		},
		{
			name:         "disabled skips a namespace annotation that references another namespace",
			access:       config.CrossNamespaceAccessDisabled,
			nsAnnotation: otherNs + "/otelcol",
		},
		{
			name:          "disabled injects a reference that names the pod's own namespace",
			access:        config.CrossNamespaceAccessDisabled,
			podAnnotation: podNs + "/otelcol",
			injectedFrom:  podNs,
		},
		{
			name:          "disabled injects a reference without a namespace",
			access:        config.CrossNamespaceAccessDisabled,
			podAnnotation: "otelcol",
			injectedFrom:  podNs,
		},
		{
			name:          "disabled injects the only sidecar collector of the namespace",
			access:        config.CrossNamespaceAccessDisabled,
			podAnnotation: "true",
			injectedFrom:  podNs,
		},
		{
			name:          "a value other than Open or Disabled skips a reference to another namespace",
			access:        "Authorized",
			podAnnotation: otherNs + "/otelcol",
		},
		{
			name:          "open injects a reference to another namespace",
			access:        config.CrossNamespaceAccessOpen,
			podAnnotation: otherNs + "/otelcol",
			injectedFrom:  otherNs,
		},
		{
			name:          "unset injects a reference to another namespace",
			podAnnotation: otherNs + "/otelcol",
			injectedFrom:  otherNs,
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			var otherNsReads int
			k8sClient := fake.NewClientBuilder().WithScheme(scheme).WithInterceptorFuncs(interceptor.Funcs{
				Get: func(ctx context.Context, c client.WithWatch, key client.ObjectKey, obj client.Object, opts ...client.GetOption) error {
					if key.Namespace != podNs {
						otherNsReads++
					}
					return c.Get(ctx, key, obj, opts...)
				},
			}).Build()
			for i := range collectors {
				require.NoError(t, k8sClient.Create(t.Context(), collectors[i].DeepCopy()))
			}
			cfg := config.New()
			cfg.CrossNamespaceAccess = tt.access
			ns := corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: podNs}}
			if tt.nsAnnotation != "" {
				ns.Annotations = map[string]string{Annotation: tt.nsAnnotation}
			}
			// pod.Namespace is left empty: the check must use the request's namespace (ns.Name).
			pod := corev1.Pod{
				ObjectMeta: metav1.ObjectMeta{Name: "app"},
				Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: "app"}}},
			}
			if tt.podAnnotation != "" {
				pod.Annotations = map[string]string{Annotation: tt.podAnnotation}
			}

			mutated, err := NewMutator(logr.Discard(), cfg, k8sClient).Mutate(t.Context(), ns, pod)
			require.NoError(t, err)

			if tt.injectedFrom != "" {
				assert.True(t, existsIn(false, mutated))
				assert.Equal(t, tt.injectedFrom+".otelcol", mutated.Labels[injectedLabel])
			} else {
				assert.Equal(t, pod, mutated)
			}
			if tt.access != "" && tt.access != config.CrossNamespaceAccessOpen {
				assert.Zero(t, otherNsReads, "the operator must not read a collector in another namespace")
			}
		})
	}
}
