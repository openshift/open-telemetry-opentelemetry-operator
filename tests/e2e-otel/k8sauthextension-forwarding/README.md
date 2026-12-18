# OpenTelemetry Kubernetes Auth Extension Forwarding Test

This test validates what a gateway collector with the `k8s_auth` extension (Technology Preview, planned for 3.13) sends on to a backend: a tenant header, fixed or taken from the header that the extension checked, and the token of the sender for a backend that checks the token itself.

## 🎯 What This Test Does

The test validates that a gateway collector with the `k8s_auth` and `headers_setter` extensions can:
- Send a fixed tenant header to the backend, also when the sender sets that header itself
- Forward the token of the sender unchanged to a backend that verifies the token and checks the access of the sender itself (token passthrough)
- Return the denial of the backend to the sender when the pipeline is synchronous, and keep the data of that sender out of the backend
- Serve two tenants that send at the same time through one pipeline (dynamic topology): every request to the backend holds the telemetry of one tenant only and has the tenant header of that tenant, which is the header that the extension checked
- Keep the token of a sender away from a backend when the pipeline is not set up to forward it
- Keep the tokens of the two token passthrough requests out of the logs of the gateway and the backend

## 📋 Test Resources

### 1. Tenants and RBAC
- **File**: [`rbac.yaml`](./rbac.yaml)
- **Contains**:
  - The tenant namespaces `chainsaw-k8sauth-fwd-team-a` and `chainsaw-k8sauth-fwd-team-b`. They are only destinations of the access check; nothing runs in them.
  - A ClusterRoleBinding of the service accounts of the gateway and the backend to `system:auth-delegator`, which allows both to create TokenReviews and SubjectAccessReviews
  - The ClusterRole `chainsaw-k8sauth-fwd-traces-writer`: `create` on `traces` of the API group `telemetry.opentelemetry.io`. No such resource exists; RBAC only compares the names that an access check asks about.
  - A RoleBinding in each tenant namespace for the sender collector of that tenant (the check of the gateway), and one in the namespace of the test for the service account `chainsaw-k8sauth-backend-allowed` (the check of the backend)
  - The service account `chainsaw-k8sauth-backend-denied`, which has no RoleBinding

### 2. Certificates
- **File**: [`generate_certs.sh`](./generate_certs.sh)
- **Creates**: a CA and one server certificate (ECDSA P-256 keys) for the Services of the gateway and the backend; a Secret for the two collectors, and a CA ConfigMap for the gateway, the senders and the client pod. It uses no OpenShift API.

### 3. Backend Collector
- **File**: [`otel-backend.yaml`](./otel-backend.yaml)
- **Contains**: one collector that stands in for a trace store. It stamps what the gateway sent with a request into resource attributes and prints them with the debug exporter:
  - `backend.tenant_header`: the `X-Scope-OrgID` header
  - `backend.token_sha256`: a SHA-256 digest of the `Authorization` header, made in one step from the request. The header itself is never put into an attribute.
  - `backend.receiver`: which of its two receivers took the request
  - The receiver `checked` (4317) has its own `k8s_auth` extension with an access check, as a backend with its own access control has. It also stamps `backend.subject`, the sender that it found in the forwarded token.
  - The receiver `open` (4327) has no authentication.

### 4. Gateway Collector
- **File**: [`otel-gateway.yaml`](./otel-gateway.yaml)
- **Key Features**:
  - The receivers 4317 and 4318 with `k8s_auth/passthrough` (authentication) in front of a synchronous pipeline: no batch processor and `sending_queue::enabled: false` on the exporter. `headers_setter/passthrough` sets `X-Scope-OrgID` to a fixed value and `Authorization` from the request (`from_context: authorization`).
  - The receivers 4327 and 4328 with `k8s_auth/tenant`, whose access check takes the namespace from the `x-tenant` header, in front of the one pipeline for every tenant. `headers_setter/tenant` sets `X-Scope-OrgID` from the same header (`from_context: x-tenant`), and the `batch` processor has `metadata_keys: [x-tenant]`.
  - `include_metadata: true` on all receivers, which the headers setter needs
  - A `resource` processor that stamps the verified identity before the batch processor
  - TLS on the receivers and on the connection to the backend, which carries the token
- **Image**: the extension is not in the upstream contrib image. The gateway and the backend use a test build of [openshift/redhat-opentelemetry-collector#381](https://github.com/openshift/redhat-opentelemetry-collector/pull/381); replace it with the product image once that has the extension.

### 5. Sender Collectors
- **File**: [`otel-senders.yaml`](./otel-senders.yaml)
- **Contains**: one sender collector for each tenant, `chainsaw-k8sauth-sender-a` and `chainsaw-k8sauth-sender-b`. The `bearertokenauth` extension adds the service account token of the pod, and the exporter sets the `x-tenant` header to the namespace of the tenant. It also sets `x-scope-orgid: spoofed`, which must not reach the backend. The senders run in the namespace of the test and not in the tenant namespaces, so no identity attribute of a sender has the name of its tenant: the backend can only have it from the forwarded header.

### 6. Trace Generators
- **File**: [`generate-traces.yaml`](./generate-traces.yaml)
- **Contains**: one job whose pod has a `telemetrygen` container for each tenant. The two start together and each sends traces for 20 seconds, without batching, so every span is a request of its own and the requests of the two tenants reach the gateway mixed. The test creates the job instead of applying it, so a job that a stopped earlier run left behind fails the test instead of passing without sending anything.

### 7. Verification Scripts
- [`resource_blocks.awk`](./resource_blocks.awk): turns the output of the backend into one line for every `ResourceSpans` block, with the number of the request that the block came in. Both check scripts use it.
- [`check_tenants.sh`](./check_tenants.sh): the two generators ran at the same time; no request to the backend holds blocks of more than one sender; every block of a sender has the tenant header of its tenant, the verified identity of that sender and no digest of a token; each tenant arrived in several requests, at least one of them with more than one block; no `spoofed` value passed
- [`check_passthrough.sh`](./check_passthrough.sh): sends two requests with `curl` from the pod in [`curl-client.yaml`](./curl-client.yaml), each with a valid token and with `X-Scope-OrgID: spoofed`. It then checks that:
  - the request of the sender that the backend allows gets 200, and the backend shows the fixed tenant header, the sender as the gateway and as the backend found it in the token, and the same SHA-256 digest of the `Authorization` header that the script made of what it sent
  - the request of the sender that the backend denies gets 403 with the text `access denied`, the backend logged the denial for that sender, the exporter of the gateway logged the rejected request, the gateway did not reject the sender itself, and the data is not in the backend
  - no line of the logs of the gateway and the backend and no answer has one of the two tokens, or 30 characters in a row of one

## 🚀 Test Steps

1. **Create the tenant namespaces and the RBAC** - [`rbac.yaml`](./rbac.yaml)
2. **Generate the certificates** - [`generate_certs.sh`](./generate_certs.sh)
3. **Create the backend collector** - [`otel-backend.yaml`](./otel-backend.yaml)
4. **Create the gateway collector** - [`otel-gateway.yaml`](./otel-gateway.yaml)
5. **Create the sender collectors** - [`otel-senders.yaml`](./otel-senders.yaml)
6. **Generate traces of two tenants at the same time** - [`generate-traces.yaml`](./generate-traces.yaml)
7. **Check the tenant headers at the backend** - [`check_tenants.sh`](./check_tenants.sh)
8. **Create the client pod** - [`curl-client.yaml`](./curl-client.yaml)
9. **Check the fixed tenant header, the forwarded token and the denial of the backend** - [`check_passthrough.sh`](./check_passthrough.sh)

## 📝 Notes

- The test uses the static namespace `chainsaw-k8sauth-fwd` for the gateway and the backend: the RBAC subjects, the access checks and the certificate names contain it.
- Forwarding the checked header is safe only because the extension rejects a request without the header or with more than one, and has checked the one value that remains. The rejections are covered by the test `k8sauthextension-authorization`.
- The headers setter uses `from_context` only. `from_attribute` can crash the collector until it has the upstream fix for requests without authentication data.
- After a batch processor only the request headers listed in `metadata_keys` are left. That is why the pipeline for every tenant lists `x-tenant`, and why its backend gets no token.
- A sender sees the denial of a backend only through a synchronous pipeline. With a batch processor or a sending queue the gateway answers 200 before the backend is asked, and the data is dropped. The test does not keep such a pipeline; turning the queue on in this test makes it fail.
- The two generators are containers of one pod, so that they start together. The check script still reads their start and finish times and fails when they did not overlap.
- The tenant pipeline is tested over gRPC with sender collectors, and the token passthrough pipeline over HTTP with `curl`, because the script must know the token to compare the digest. The gateway sends to the backend over gRPC in both.
- `check_passthrough.sh` never puts a token on a command line: it goes to the client pod on standard input, where `curl` reads the request header from it. The script searches every answer and the two logs for short pieces of its two tokens (every 20 characters that start at a multiple of 10), so that any 30 characters in a row of a token are found, and it does so before it prints anything from an answer or a log. The same search must find the name of the denied sender: a search that finds nothing at all cannot pass the test.
- `check_tenants.sh` does not know the tokens of the sender collectors, so it cannot search for them. It prints a value from the output of the backend only when the value is short.
- A check script never passes on a collector log that it could not read: it reads it again. `check_tenants.sh` judges the output of the backend only when two reads in a row, five seconds apart, show the same number of blocks, so that the last batches are checked too.
- The collectors, the generator job and the client pod set a security context, with `runAsNonRoot`, and resource limits. The client pod uses a UBI image with the numeric user 1001, which `runAsNonRoot` needs on a cluster that does not assign a user; the test ran on OpenShift only.
- The test image is pinned by digest. The digest decides which image runs, so change the tag and the digest together.
- The certificate script and `check_passthrough.sh` need the `openssl` command where the test runs. `check_passthrough.sh` needs a `kubectl` that has `create token` (1.24 or later).
- The test image exists for `amd64` only.
- The extension is new in 3.13. Jobs that test an older version must skip this test, and so must jobs on other architectures while the collectors use the `amd64` test image.
