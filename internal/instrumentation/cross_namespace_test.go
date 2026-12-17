// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package instrumentation

import (
	"context"
	"testing"

	"github.com/go-logr/logr"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/tools/events"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	"github.com/open-telemetry/opentelemetry-operator/apis/v1alpha1"
	"github.com/open-telemetry/opentelemetry-operator/internal/config"
)

func TestCrossNamespaceInstrumentation(t *testing.T) {
	podNs := "app-ns"
	otherNs := "other-ns"
	instruments := []v1alpha1.Instrumentation{
		{ObjectMeta: metav1.ObjectMeta{Name: "java", Namespace: otherNs}},
		{ObjectMeta: metav1.ObjectMeta{Name: "java", Namespace: podNs}},
		{ObjectMeta: metav1.ObjectMeta{Name: "python", Namespace: podNs}},
	}

	for _, tt := range []struct {
		name           string
		access         string
		nsAnnotations  map[string]string
		podAnnotations map[string]string
		expected       []string
	}{
		{
			name:           "disabled skips a pod annotation that references another namespace",
			access:         config.CrossNamespaceAccessDisabled,
			podAnnotations: map[string]string{annotationInjectJava: otherNs + "/java"},
		},
		{
			name:           "disabled skips a reference with an empty namespace part",
			access:         config.CrossNamespaceAccessDisabled,
			podAnnotations: map[string]string{annotationInjectJava: "/" + otherNs + "/java"},
		},
		{
			name:          "disabled skips a namespace annotation that references another namespace",
			access:        config.CrossNamespaceAccessDisabled,
			nsAnnotations: map[string]string{annotationInjectJava: otherNs + "/java"},
		},
		{
			name:           "disabled keeps the other languages of the pod",
			access:         config.CrossNamespaceAccessDisabled,
			podAnnotations: map[string]string{annotationInjectJava: otherNs + "/java", annotationInjectPython: "python"},
			expected:       []string{pythonInitContainerName},
		},
		{
			name:           "disabled injects a reference that names the pod's own namespace",
			access:         config.CrossNamespaceAccessDisabled,
			podAnnotations: map[string]string{annotationInjectJava: podNs + "/java"},
			expected:       []string{javaInitContainerName},
		},
		{
			name:           "disabled injects a reference without a namespace",
			access:         config.CrossNamespaceAccessDisabled,
			podAnnotations: map[string]string{annotationInjectJava: "java"},
			expected:       []string{javaInitContainerName},
		},
		{
			name:           "a value other than Open or Disabled skips a reference to another namespace",
			access:         "Authorized",
			podAnnotations: map[string]string{annotationInjectJava: otherNs + "/java"},
		},
		{
			name:           "open injects a reference to another namespace",
			access:         config.CrossNamespaceAccessOpen,
			podAnnotations: map[string]string{annotationInjectJava: otherNs + "/java"},
			expected:       []string{javaInitContainerName},
		},
		{
			name:           "unset injects a reference to another namespace",
			podAnnotations: map[string]string{annotationInjectJava: otherNs + "/java"},
			expected:       []string{javaInitContainerName},
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			var otherNsReads int
			k8sClient := fake.NewClientBuilder().WithScheme(testScheme).WithInterceptorFuncs(interceptor.Funcs{
				Get: func(ctx context.Context, c client.WithWatch, key client.ObjectKey, obj client.Object, opts ...client.GetOption) error {
					if key.Namespace != podNs {
						otherNsReads++
					}
					return c.Get(ctx, key, obj, opts...)
				},
			}).Build()
			for i := range instruments {
				require.NoError(t, k8sClient.Create(t.Context(), instruments[i].DeepCopy()))
			}
			cfg := config.New()
			cfg.CrossNamespaceAccess = tt.access
			ns := corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: podNs, Annotations: tt.nsAnnotations}}
			// pod.Namespace is left empty: the check must use the request's namespace (ns.Name).
			pod := corev1.Pod{
				ObjectMeta: metav1.ObjectMeta{Name: "app", Annotations: tt.podAnnotations},
				Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: "app"}}},
			}

			mutated, err := NewMutator(logr.Discard(), k8sClient, events.NewFakeRecorder(10), cfg).Mutate(t.Context(), ns, pod)
			require.NoError(t, err)

			var initContainers []string
			for _, c := range mutated.Spec.InitContainers {
				initContainers = append(initContainers, c.Name)
			}
			assert.Equal(t, tt.expected, initContainers)
			if tt.access != "" && tt.access != config.CrossNamespaceAccessOpen {
				assert.Zero(t, otherNsReads, "the operator must not read an Instrumentation in another namespace")
			}
		})
	}
}
