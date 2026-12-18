# OpenTelemetry Kubernetes Auth Extension Test

This test validates the `k8s_auth` extension (Technology Preview, planned for 3.13): a gateway collector verifies the Kubernetes token of every sender with the TokenReview API and stamps the verified identity on the telemetry.

## 🎯 What This Test Does

The test validates that a gateway collector with the `k8s_auth` extension can:
- Accept a sender that presents the service account token of its pod, over gRPC and over HTTP, with TLS on the receivers
- Accept a token that was issued for the audience that the gateway asks for (`audiences`)
- Reject a sender with no token, with a token that is no Kubernetes token, and with a token for another audience (the default token where an audience is asked for, and the other way round)
- Stamp the verified identity into the resource attributes `sender.subject`, `sender.namespace` and `sender.service_account`, and remove values that the sender set for them
- Reject the token of a deleted pod once the cache time is over
- Reject the tokens that a pod gets for cloud credentials, for AWS STS (audience `sts.amazonaws.com`) and for OpenShift's STS credentials (audience `openshift`), on the HTTP receivers 4318 and 4328, so that such a token cannot be replayed to the gateway
- Accept the token of an OpenShift user and stamp only `sender.subject` for it (OpenShift only)

## 📋 Test Resources

### 1. Certificates
- **File**: [`generate_certs.sh`](./generate_certs.sh)
- **Creates**: a CA and a server certificate (ECDSA P-256 keys) for the gateway Service. The gateway gets the certificate and key in the Secret `chainsaw-k8sauth-server-cert`, the senders get the CA in the ConfigMap `chainsaw-k8sauth-ca`.
- It uses no OpenShift API, so the test can also run on upstream Kubernetes.

### 2. Gateway Collector
- **File**: [`otel-gateway.yaml`](./otel-gateway.yaml)
- **Key Features**:
  - A ClusterRoleBinding of the gateway's service account to `system:auth-delegator`, which allows it to create TokenReviews
  - `k8s_auth` on the OTLP receivers 4317 (gRPC) and 4318 (HTTP), with `cache::ttl: 10s` so that the deleted pod case stays short
  - `k8s_auth/audience` on a second pair of receivers, 4327 and 4328, which accepts only tokens for the audience `chainsaw-k8sauth-gateway`
  - A `resource` processor that deletes the `sender.*` attributes and inserts them from the verified identity (`from_context: auth.subject`, `auth.k8s.namespace.name`, `auth.k8s.serviceaccount.name`)
  - Debug exporter with detailed verbosity for verification
- **Image**: the extension is not in the upstream contrib image. The gateway uses a test build of [openshift/redhat-opentelemetry-collector#381](https://github.com/openshift/redhat-opentelemetry-collector/pull/381); replace it with the product image once that has the extension.

### 3. Sender Collectors
- **File**: [`otel-senders.yaml`](./otel-senders.yaml)
- **Contains**:
  - `chainsaw-k8sauth-sender`: the `bearertokenauth` extension reads the service account token of the pod and adds it to the `otlp` (gRPC) and `otlphttp` (HTTP) exporters. A second `bearertokenauth` reads a projected token for the audience `chainsaw-k8sauth-gateway` and adds it to the exporters for the receivers 4327 and 4328.
  - `chainsaw-k8sauth-sender-rejected`: eight exporters that the gateway must reject, each case over gRPC and HTTP: no token, a token that is no Kubernetes token, the default token on the receivers that ask for the audience, and the audience token on the receivers that accept the default one. Log sampling is turned off in this collector so that the error line of every exporter is kept.

### 4. Trace Generators
- **File**: [`generate-traces.yaml`](./generate-traces.yaml)
- **Contains**: `telemetrygen` jobs for the services `k8sauth-grpc`, `k8sauth-http`, `k8sauth-audience-grpc`, `k8sauth-audience-http` and `k8sauth-rejected`. The first four also set the `sender.*` attributes to `spoofed` and `test.sender_set` to `kept`. The test creates the jobs instead of applying them, so jobs that a stopped earlier run left behind fail the test instead of passing without sending anything.

### 5. Direct Clients
- **File**: [`direct-clients.yaml`](./direct-clients.yaml)
- **Contains**: `curl-client`, which sends OTLP/HTTP requests with a token that a check script passes on standard input, `token-holder`, whose token is used after the pod is deleted, and `cloud-token-holder`, which has four tokens of one service account that differ only in their audience: the default token, a token for `chainsaw-k8sauth-gateway`, a token for `sts.amazonaws.com` and a token for `openshift`. `curl-client` has no service account token of its own, so a request can only carry the token that the script gave it.

### 6. Verification Scripts
- [`check_accepted.sh`](./check_accepted.sh): the traces of the four accepted services are in the gateway, every batch of them (every `ResourceSpans` block) has the three identity attributes, and no `spoofed` value passed, while the attribute `test.sender_set` that the sender also set is kept
- [`check_rejected.sh`](./check_rejected.sh): every rejected exporter dropped its data with `Unauthenticated` (gRPC) or HTTP status 401 and the text `authentication failed` of the extension, and no trace of `k8sauth-rejected` reached the gateway pipeline
- [`check_deleted_pod_token.sh`](./check_deleted_pod_token.sh): the token of `token-holder` gets 200 while the pod runs, and 401 with `authentication failed` after the pod is deleted and the cache time is over
- [`check_cloud_tokens.sh`](./check_cloud_tokens.sh): checks the audience of each token of `cloud-token-holder`, then sends them with `curl`: the default token and the `chainsaw-k8sauth-gateway` token get 200 on their receivers, and the `sts.amazonaws.com` and `openshift` tokens get 401 with `authentication failed` on the HTTP receivers 4318 and 4328
- [`check_user_token.sh`](./check_user_token.sh): creates a temporary OpenShift user and token, sends one trace with it, and checks `sender.subject` and the absence of `sender.namespace` and `sender.service_account`. Skipped when the cluster has no OpenShift OAuth API. [`cleanup_user_token.sh`](./cleanup_user_token.sh) removes the user and the token.

## 🚀 Test Steps

1. **Generate the certificates** - [`generate_certs.sh`](./generate_certs.sh)
2. **Create the gateway collector** - [`otel-gateway.yaml`](./otel-gateway.yaml)
3. **Create the sender collectors** - [`otel-senders.yaml`](./otel-senders.yaml)
4. **Generate traces** - [`generate-traces.yaml`](./generate-traces.yaml)
5. **Check the accepted traces and the identity attributes** - [`check_accepted.sh`](./check_accepted.sh)
6. **Check the rejected senders** - [`check_rejected.sh`](./check_rejected.sh)
7. **Create the direct clients** - [`direct-clients.yaml`](./direct-clients.yaml)
8. **Check the token of a deleted pod** - [`check_deleted_pod_token.sh`](./check_deleted_pod_token.sh)
9. **Check the tokens for cloud credentials** - [`check_cloud_tokens.sh`](./check_cloud_tokens.sh)
10. **Check an OpenShift user token** - [`check_user_token.sh`](./check_user_token.sh)

## 📝 Notes

- The test uses the static namespace `chainsaw-k8sauth`: the identity attributes, the ClusterRoleBinding and the certificate names contain it.
- The check scripts never print a token: it goes to the client pod on standard input, where `curl` reads it from a file that only the pod can read and that is removed after the request.
- The deleted pod case, the cloud token case and the user token case send their requests with `curl` over HTTP only. The extension checks a token the same way for both protocols; the difference between the protocols is covered by the sender collector cases.
- A check script never passes on a collector log that it could not read: it reads the log again.
- The collectors, the trace jobs and the client pods set a security context, with `runAsNonRoot`, and resource limits. The client pods use a UBI image with the numeric user 1001, which `runAsNonRoot` needs on a cluster that does not assign a user; the test ran on OpenShift only.
- The gateway test image is pinned by digest. The digest decides which image runs, so change the tag and the digest together.
- The certificate script and the user token script need the `openssl` command where the test runs.
- The test image of the gateway exists for `amd64` only.
- The extension is new in 3.13. Jobs that test an older version must skip this test, and so must jobs on other architectures while the gateway uses the `amd64` test image.
- Every rejection in this test is an authentication failure, so the HTTP status is 401 on every collector version. The access check, with its other status codes, is covered by a separate test.
