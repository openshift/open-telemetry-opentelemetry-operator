# OpenTelemetry Kubernetes Auth Extension Access Check Test

This test validates the access check of the `k8s_auth` extension (Technology Preview, planned for 3.13) in a gateway with one pipeline for each tenant: after the gateway has verified the token of a sender, it asks Kubernetes RBAC whether that sender may write to the destination it named, and routes the telemetry on the approved destination.

## 🎯 What This Test Does

The test validates that a gateway collector with the `k8s_auth` access check can:
- Accept a sender that names its own namespace in the `x-tenant` header, over gRPC and over HTTP
- Reject a sender that names the namespace of another tenant, with `PermissionDenied` over gRPC
- Reject a request with no destination header, and one whose header value holds two destinations, with `InvalidArgument` over gRPC
- Reject a request that carries the destination header twice (sent with `curl` over HTTP, because a collector exporter cannot repeat a header)
- Check a fixed destination (`namespace`) as well as one from a header (`namespace_from_header`): a sender with the RoleBinding is accepted, one without it is rejected
- Route on the approved destination, so that the traces of each tenant reach only the pipeline of that tenant
- Send the traces of a sender that RBAC allows but that has no pipeline to the unmatched pipeline

## 📋 Test Resources

### 1. Tenants and RBAC
- **File**: [`tenants.yaml`](./tenants.yaml)
- **Contains**:
  - The tenant namespaces `chainsaw-k8sauth-team-a`, `chainsaw-k8sauth-team-b` and `chainsaw-k8sauth-team-c`
  - The ClusterRole `chainsaw-k8sauth-traces-writer`: `create` on `traces` of the API group `telemetry.opentelemetry.io`. No such resource exists; RBAC only compares the names that the access check asks about.
  - A RoleBinding in each tenant namespace for the sender of that tenant, and one in the gateway namespace for the sender of team-a (the fixed access check)

### 2. Certificates
- **File**: [`generate_certs.sh`](./generate_certs.sh)
- **Creates**: a CA and a server certificate (ECDSA P-256 keys) for the gateway Service; a Secret for the gateway and a CA ConfigMap in each tenant namespace. It uses no OpenShift API.

### 3. Backend Collectors
- **File**: [`otel-backends.yaml`](./otel-backends.yaml)
- **Contains**: one collector for team-a and one for team-b with a debug exporter. They stand in for the trace stores of the tenants. They run with a service account that mounts no token, because they do not use the Kubernetes API.

### 4. Gateway Collector
- **File**: [`otel-gateway.yaml`](./otel-gateway.yaml)
- **Key Features**:
  - A ClusterRoleBinding of the gateway's service account to `system:auth-delegator`, which allows it to create TokenReviews and SubjectAccessReviews
  - `k8s_auth/tenant` on the receivers 4317 (gRPC) and 4318 (HTTP): `authorization::resource_attributes` with `namespace_from_header: x-tenant`
  - `k8s_auth/fixed` on the receivers 4327 and 4328: the same check with the fixed `namespace` of the gateway
  - A `routing` connector that routes on `otelcol.client.auth.attributes["authorized.namespace"]`, the destination that the access check approved, with `default_pipelines: [traces/unmatched]`
  - One pipeline for team-a and one for team-b, each with an exporter to the backend of that tenant
- **Image**: the extension is not in the upstream contrib image. The gateway uses a test build of [openshift/redhat-opentelemetry-collector#381](https://github.com/openshift/redhat-opentelemetry-collector/pull/381); replace it with the product image once that has the extension.

### 5. Sender Collectors
- **File**: [`otel-senders.yaml`](./otel-senders.yaml)
- **Contains**: one sender collector in each tenant namespace. The `bearertokenauth` extension adds the service account token of the pod, and each exporter sets the `x-tenant` header.
  - team-a: its own namespace over gRPC and HTTP, and exporters that must be rejected: the namespace of team-b, no header, and two namespaces joined in one header value. It also sends to the receivers with the fixed access check, which it may use.
  - team-b: its own namespace, and the receivers with the fixed access check, which it may not use
  - team-c: its own namespace, for which the gateway has no pipeline
  - Log sampling is turned off in the senders so that the error line of every exporter is kept.

### 6. Trace Generators
- **File**: [`generate-traces.yaml`](./generate-traces.yaml)
- **Contains**: `telemetrygen` jobs in the tenant namespaces. The service name says which case the traces belong to. The test creates the jobs instead of applying them, so jobs that a stopped earlier run left behind fail the test instead of passing without sending anything.

### 7. Verification Scripts
- [`check_accepted.sh`](./check_accepted.sh): each backend holds only the traces of its tenant, and every batch of them (every `ResourceSpans` block) has the `sender.*` identity attributes; the traces of team-c and the ones for the fixed access check are in the gateway output; no rejected trace is anywhere
- [`check_rejected.sh`](./check_rejected.sh): every exporter without access dropped its data with the expected gRPC code or HTTP status and the text of the extension (`access denied`, `destination header is missing`, `destination header is repeated`); the exporters of team-a, team-b and team-c that have access dropped nothing
- [`check_repeated_header.sh`](./check_repeated_header.sh): a request sent with `curl` from the pod in [`curl-client.yaml`](./curl-client.yaml) is accepted with one `x-tenant` header and rejected with two, with the text `destination header is repeated`

## 🚀 Test Steps

1. **Create the tenants and the RBAC** - [`tenants.yaml`](./tenants.yaml)
2. **Generate the certificates** - [`generate_certs.sh`](./generate_certs.sh)
3. **Create the backend collectors** - [`otel-backends.yaml`](./otel-backends.yaml)
4. **Create the gateway collector** - [`otel-gateway.yaml`](./otel-gateway.yaml)
5. **Create the sender collectors** - [`otel-senders.yaml`](./otel-senders.yaml)
6. **Generate traces** - [`generate-traces.yaml`](./generate-traces.yaml)
7. **Check the accepted traces and the tenant isolation** - [`check_accepted.sh`](./check_accepted.sh)
8. **Check the rejected senders** - [`check_rejected.sh`](./check_rejected.sh)
9. **Check a repeated destination header** - [`check_repeated_header.sh`](./check_repeated_header.sh)

## 📝 Notes

- The test uses the static namespace `chainsaw-k8sauth-authz` for the gateway: the RBAC subjects, the fixed access check and the certificate names contain it.
- Over HTTP a collector answers every rejection of an authenticator with 401 until it has the upstream change that lets an authenticator set the status (403 for a denied access check, 400 for a bad destination header). The checks accept both, so the test passes with and without that change, and they also match the text of the extension, which is the same in both cases. Over gRPC the codes are always distinct.
- Adding a tenant to a gateway with one pipeline for each tenant needs a RoleBinding and a route. A tenant with a RoleBinding but no route is not rejected: its telemetry lands in the unmatched pipeline, as team-c shows.
- A check script never passes on a collector log that it could not read: it reads the log again.
- The collectors, the trace jobs and the client pod set a security context, with `runAsNonRoot`, and resource limits. The client pod uses a UBI image with the numeric user 1001, which `runAsNonRoot` needs on a cluster that does not assign a user; the test ran on OpenShift only.
- The gateway test image is pinned by digest. The digest decides which image runs, so change the tag and the digest together.
- The certificate script needs the `openssl` command where the test runs.
- The test image of the gateway exists for `amd64` only.
- The extension is new in 3.13. Jobs that test an older version must skip this test, and so must jobs on other architectures while the gateway uses the `amd64` test image.
- The authentication cases (token, audience, deleted pod, identity attributes) are in [`../k8sauthextension`](../k8sauthextension).
