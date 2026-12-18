# OpenTelemetry Kubernetes Auth Extension Metrics and Logs Test

This test validates the `k8s_auth` extension (Technology Preview, planned for 3.13) for the signals other than traces, and what the extension reports about itself: a gateway collector that verifies the token of every sender and asks Kubernetes RBAC whether the sender may use it takes metrics and logs, counts the requests it rejects, and logs them without a token.

## 🎯 What This Test Does

The test validates that a gateway collector with the `k8s_auth` extension can:
- Accept metrics and logs from a sender that presents the service account token of its pod, and stamp the verified identity into the resource attributes `sender.subject`, `sender.namespace` and `sender.service_account` of both signals
- Remove values that the sender set for these attributes
- Reject a metrics request and a logs request with no token, with a value that is no Kubernetes token, and with the token of a service account that RBAC does not allow to use the gateway
- Count every rejected request in its requests counter, under the outcome `unauthenticated` or `denied`, the first one and the repeated ones
- Write one log line for every rejected request, and never a token into its log or into an answer to a sender

## 📋 Test Resources

### 1. RBAC
- **File**: [`rbac.yaml`](./rbac.yaml)
- **Contains**:
  - The ClusterRole `chainsaw-k8sauth-metrics-logs-writer`: `create` on `telemetry` of the API group `telemetry.opentelemetry.io`. No such resource exists; RBAC only compares the names that the access check asks about.
  - A RoleBinding for the service account of the sender collector. It is created before the sender, so that the gateway never keeps a denied answer for the sender in its cache.
  - The service account `chainsaw-k8sauth-no-access`, which has no RoleBinding

### 2. Certificates
- **File**: [`generate_certs.sh`](./generate_certs.sh)
- **Creates**: a CA and a server certificate (ECDSA P-256 keys) for the gateway Service. The gateway gets the certificate and key in the Secret `chainsaw-k8sauth-server-cert`, the senders get the CA in the ConfigMap `chainsaw-k8sauth-ca`. It uses no OpenShift API.

### 3. Gateway Collector
- **File**: [`otel-gateway.yaml`](./otel-gateway.yaml)
- **Key Features**:
  - A ClusterRoleBinding of the gateway's service account to `system:auth-delegator`, which allows it to create TokenReviews and SubjectAccessReviews
  - One `k8s_auth` extension on the OTLP receiver 4317 (gRPC) and 4318 (HTTP), with an access check for the fixed `namespace` of the gateway. The extension does not know the signal, so the one check covers the metrics and the logs.
  - A metrics and a logs pipeline, each with a `resource` processor that deletes the `sender.*` attributes and inserts them from the verified identity
  - Debug exporter with detailed verbosity for verification
  - Log sampling is turned off, so that the line of every rejected request is kept
- **Image**: the extension is not in the upstream contrib image. The gateway uses a test build of [openshift/redhat-opentelemetry-collector#381](https://github.com/openshift/redhat-opentelemetry-collector/pull/381); replace it with the product image once that has the extension.

### 4. Sender Collector
- **File**: [`otel-sender.yaml`](./otel-sender.yaml)
- **Contains**: `chainsaw-k8sauth-sender`. The `bearertokenauth` extension reads the service account token of the pod and adds it to the `otlp` (gRPC) exporter of the metrics and the logs pipeline.

### 5. Telemetry Generators
- **File**: [`generate-telemetry.yaml`](./generate-telemetry.yaml)
- **Contains**: one `telemetrygen` job for metrics (service `k8sauth-metrics`) and one for logs (service `k8sauth-logs`). Both also set the `sender.*` attributes to `spoofed` and `test.sender_set` to `kept`. The test creates the jobs instead of applying them, so jobs that a stopped earlier run left behind fail the test instead of passing without sending anything.

### 6. Client Pod
- **File**: [`curl-client.yaml`](./curl-client.yaml)
- **Contains**: `curl-client`, which sends the OTLP/HTTP requests of the check script and reads the metrics of the gateway. It has no service account token of its own and no place to write to.

### 7. Verification Scripts
- [`check_accepted.sh`](./check_accepted.sh): the metrics and the logs of the two services are in the gateway, every batch of them (every `ResourceMetrics` and `ResourceLog` block) has the three identity attributes, and no `spoofed` value passed, while the attribute `test.sender_set` that the sender also set is kept
- [`check_rejections.sh`](./check_rejections.sh): sends each rejected case twice to `/v1/metrics` and to `/v1/logs` with `curl`, and the same requests once with a token that may use the gateway. It then checks that:
  - every rejected answer has the expected HTTP status and the text of the extension (`authentication failed`, `access denied`), and every accepted one the status 200
  - the counter `otelcol_extension_k8s_auth_requests` of the gateway grew by exactly the number of rejected requests, for the outcomes `unauthenticated` and `denied`
  - the data of the accepted requests is in the gateway and the data of the rejected requests is not
  - the gateway log has one `Request rejected` line for every rejected request that the counter counted
  - no line of the gateway log and no answer has one of the tokens that were sent, or 30 characters in a row of one
  - no `spoofed` value is in the gateway at the end of the test either

## 🚀 Test Steps

1. **Create the RBAC** - [`rbac.yaml`](./rbac.yaml)
2. **Generate the certificates** - [`generate_certs.sh`](./generate_certs.sh)
3. **Create the gateway collector** - [`otel-gateway.yaml`](./otel-gateway.yaml)
4. **Create the sender collector** - [`otel-sender.yaml`](./otel-sender.yaml)
5. **Generate metrics and logs** - [`generate-telemetry.yaml`](./generate-telemetry.yaml)
6. **Check the accepted metrics and logs and the identity attributes** - [`check_accepted.sh`](./check_accepted.sh)
7. **Create the client pod** - [`curl-client.yaml`](./curl-client.yaml)
8. **Check the counter and the log for the rejected requests** - [`check_rejections.sh`](./check_rejections.sh)

## 📝 Notes

- The test uses the static namespace `chainsaw-k8sauth-metrics-logs`: the RBAC subjects, the access check and the certificate names contain it.
- The rejected requests are sent with `curl` and not by a sender collector, so that the test knows how many there are: only then can the counter be checked for an exact number. The check therefore expects that nothing else sends requests to the gateway that it rejects.
- The rejected requests go over HTTP only, and the metrics and the logs of the sender collector over gRPC. The extension checks a request the same way for both protocols; the rejections over gRPC are covered for traces by the two tests named at the end.
- Every rejected case is sent twice. The extension can answer the second request from its cache; the test checks that it is counted and logged, not where the answer came from.
- The check script never prints a token and never puts one on a command line: it goes to the client pod on standard input, where `curl` reads the request header from it. The script searches the log for short pieces of each service account token (every 20 characters that start at a multiple of 10), so that any 30 characters in a row of a token are found, also when the token was cut short. Before that it searches the same log in the same way for the user name of the denied sender, which must be found: a search that finds nothing at all cannot pass the test.
- A series of the counter exists only after the first request with its outcome. The script reads a missing series as 0 only when the metrics of the gateway were read and have the series for accepted requests.
- Over HTTP a collector answers every rejection of an authenticator with 401 until it has the upstream change that lets an authenticator set the status (403 for a denied access check). The check accepts both for a denied sender, and also matches the text of the extension, which is the same in both cases.
- The metrics of the gateway are read from the Service `chainsaw-k8sauth-gw-collector-monitoring` (port 8888) that the operator creates. The name of the counter has no `_total` ending with the tested image; the script also accepts the name with that ending.
- A check script never passes on a collector log or on metrics that it could not read: it reads them again.
- The collectors, the generator jobs and the client pod set a security context, with `runAsNonRoot`, and resource limits. The client pod uses a UBI image with the numeric user 1001, which `runAsNonRoot` needs on a cluster that does not assign a user; the test ran on OpenShift only.
- The gateway test image is pinned by digest. The digest decides which image runs, so change the tag and the digest together.
- The certificate script needs the `openssl` command where the test runs. The check script needs a `kubectl` that has `create token` (1.24 or later).
- The test image of the gateway exists for `amd64` only.
- The extension is new in 3.13. Jobs that test an older version must skip this test, and so must jobs on other architectures while the gateway uses the `amd64` test image.
- The authentication cases for traces (token, audience, deleted pod, identity attributes) are in [`../k8sauthextension`](../k8sauthextension), and the access check with a destination from a header and the routing in [`../k8sauthextension-authorization`](../k8sauthextension-authorization).
