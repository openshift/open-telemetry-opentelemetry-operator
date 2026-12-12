// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

package podmutation

import (
	"context"
	"errors"

	authorizationv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/tools/events"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	"github.com/open-telemetry/opentelemetry-operator/internal/rbac"
)

var errNoReviewer = errors.New("no SubjectAccessReview client is configured")

// PodCanGet reports whether a pod in podNamespace may use the resource that ref names. Injection
// copies the resource's configuration into the pod, so a resource in another namespace needs the
// pod's ServiceAccount to be allowed to get it. The subject is the pod's ServiceAccount, not the
// admission requester, which is the ReplicaSet controller for a Deployment's pods.
func PodCanGet(ctx context.Context, reviewer rbac.SAReviewer, podNamespace string, pod corev1.Pod, resource schema.GroupResource, ref types.NamespacedName) (bool, error) {
	if ref.Namespace == podNamespace {
		return true, nil
	}
	if reviewer == nil {
		return false, errNoReviewer
	}
	username, groups := rbac.ServiceAccountUserInfo(podNamespace, ServiceAccountName(pod))
	sar, err := reviewer.CanAccessAsUser(ctx, username, groups, &authorizationv1.ResourceAttributes{
		Namespace: ref.Namespace,
		Verb:      "get",
		Group:     resource.Group,
		Resource:  resource.Resource,
		Name:      ref.Name,
	}, nil)
	if err != nil {
		return false, err
	}
	return sar != nil && sar.Status.Allowed && !sar.Status.Denied, nil
}

// ServiceAccountName returns the name of the ServiceAccount the pod runs as.
func ServiceAccountName(pod corev1.Pod) string {
	if pod.Spec.ServiceAccountName == "" {
		return "default"
	}
	return pod.Spec.ServiceAccountName
}

// RecordWarning records a Warning event about the pod. It records nothing for a dry-run request,
// because the webhook declares no side effects.
func RecordWarning(ctx context.Context, recorder events.EventRecorder, pod corev1.Pod, reason, note string, args ...any) {
	if recorder == nil {
		return
	}
	if req, err := admission.RequestFromContext(ctx); err == nil && req.DryRun != nil && *req.DryRun {
		return
	}
	recorder.Eventf(pod.DeepCopy(), nil, corev1.EventTypeWarning, reason, reason, note, args...)
}
