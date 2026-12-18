# OpenTelemetry Kubernetes Auth Extension with MLflow Test

This test validates a gateway collector with the `k8s_auth` extension (Technology Preview, planned for 3.13) in front of the MLflow that the Red Hat OpenShift AI (RHOAI) operator deploys. Agents send their traces to the gateway with their service account token. The gateway forwards the token, and MLflow checks with it whether the sender may write to the experiment.

## 🎯 What This Test Does

The test validates that a gateway collector with the `k8s_auth` and `headers_setter` extensions can:
- Forward the token of the sender to MLflow, which checks the access of the sender with it and stores the trace in the right experiment (token passthrough)
- Return the denial of MLflow to the sender, over HTTP (status 403) and over gRPC (`PermissionDenied`), and keep the data of that sender out of MLflow
- Check the MLflow workspace that the sender names in the `X-MLFLOW-WORKSPACE` header, as MLflow does, and stop the requests that it denies before they reach MLflow
- Forward the workspace and experiment headers of the sender, which MLflow checks itself: an experiment of another workspace is not found
- Keep the tokens out of the logs of the gateway and MLflow

It grants access only with RHOAI's and OpenShift's own roles, plus one Role that the test adds: the standard ClusterRoles `edit`, `admin` and `view`, which RHOAI extends with permissions on MLflow's experiments; RHOAI's own ClusterRole `mlflow-operator-mlflow-integration`, which it binds for workbenches; a service account with no binding at all; and a Role that names one experiment by name.

It also shows a limit of the access check of the gateway: a sender whose Role names a single experiment is accepted by MLflow but denied by the gateway, because the access check of the gateway names no experiment, so a grant with `resourceNames` does not match it. The gateway cannot name the experiment: the request carries only its ID, and MLflow looks up the name in its database.

## 📋 Test Resources

### 1. Workspaces and RBAC
- **File**: [`rbac.yaml`](./rbac.yaml)
- **Contains**:
  - The namespaces `chainsaw-k8sauth-mlflow-team-a` and `chainsaw-k8sauth-mlflow-team-b`. In MLflow on RHOAI every namespace is a workspace: there is no label to select them. Nothing runs in these namespaces; they only hold the RoleBindings that MLflow and the gateway check.
  - A ClusterRoleBinding of the service account of the gateway to `system:auth-delegator`, which allows it to create TokenReviews and SubjectAccessReviews.
  - RHOAI's MLflow checks every request with the token of the caller (SelfSubjectAccessReview) on the resource `experiments` of the API group `mlflow.kubeflow.org`, in the namespace of the workspace. RHOAI adds that check to the standard ClusterRoles: `edit` and `admin` get `create`, `update`, `get` and `list`; `view` gets `get` and `list`. Its own ClusterRole `mlflow-operator-mlflow-integration`, which it binds for workbenches, has the same permissions.
  - The senders, all in the namespace of the test:
    - `chainsaw-k8sauth-mlflow-editor-a`: `edit` in team-a. The gRPC sender collector of team-a runs with this account.
    - `chainsaw-k8sauth-mlflow-admin-b`: `admin` in team-b.
    - `chainsaw-k8sauth-mlflow-integration-a`: `mlflow-operator-mlflow-integration` in team-a.
    - `chainsaw-k8sauth-mlflow-viewer-a`: `view` in team-a. Its Role lacks the `update` verb that the gateway's access check needs.
    - `chainsaw-k8sauth-mlflow-nobind`: a valid token and no RoleBinding. The gRPC sender collector of the denied case runs with it.
    - `chainsaw-k8sauth-mlflow-named`: a Role in team-a with `update` on the experiment `chainsaw-team-a-traces` only, named by `resourceNames`. MLflow accepts it for that experiment; the gateway's access check cannot name an experiment, so it denies this sender on the forwarding pipeline.
    - `chainsaw-k8sauth-mlflow-reader`: `view` in both workspaces, for the check scripts.

### 2. Certificates and the MLflow Service CA
- **Files**: [`generate_certs.sh`](./generate_certs.sh), [`mlflow-ca.yaml`](./mlflow-ca.yaml)
- **Contains**:
  - `generate_certs.sh` creates a CA and one server certificate (ECDSA P-256 keys) for the gateway's own receivers: a Secret with the certificate and key, which the gateway mounts, and a CA ConfigMap, with which the sender collectors and the client pod check the certificate of the gateway. It uses no OpenShift API.
  - MLflow serves HTTPS with a certificate of the OpenShift service CA, not the test's own CA. `mlflow-ca.yaml` creates an empty ConfigMap with the annotation `service.beta.openshift.io/inject-cabundle: "true"`; OpenShift's service CA fills it with the bundle that signs the certificate of MLflow's Service. The gateway and the client pod mount this ConfigMap to trust MLflow; both run in later steps, after the ConfigMap is filled.

### 3. MLflow via RHOAI
- **Files**: [`setup_rhoai.sh`](./setup_rhoai.sh), [`rhoai-dsci.yaml`](./rhoai-dsci.yaml), [`rhoai-dsc.yaml`](./rhoai-dsc.yaml), [`rhoai-mlflow.yaml`](./rhoai-mlflow.yaml), [`cleanup_rhoai.sh`](./cleanup_rhoai.sh)
- **Contains**:
  - `setup_rhoai.sh` fails the test early, with a clear message, when the RHOAI operator is not installed (no `DataScienceCluster` CRD). The RHOAI operator itself must be installed by CI or by hand; this script does not install it.
  - It creates, only when missing, and labels everything it creates with `chainsaw-k8sauth-mlflow/created: "true"`:
    - a `DSCInitialization` (`rhoai-dsci.yaml`) with monitoring `Removed` and the trusted CA bundle `Managed`;
    - a `DataScienceCluster` (`rhoai-dsc.yaml`) with only the `mlflowoperator` component `Managed`, every other component `Removed`;
    - the cluster-scoped `MLflow` resource named `mlflow` (`rhoai-mlflow.yaml`), with SQLite on a 10Gi volume and `serveArtifacts: true`. RHOAI 3.5's docs call this storage setup unsupported with artifact serving, but the CRD validation rejects the resource without `serveArtifacts: true`; artifacts are not otherwise used by this test.
  - It reuses an existing `DSCInitialization` or `MLflow` resource as it is. It reuses an existing `DataScienceCluster` only when its `mlflowoperator` component is already `Managed`; otherwise it fails the test and never changes that `DataScienceCluster`.
  - It also fails the test, without changing that resource, when a resource that it would reuse is being deleted, or when the existing `DSCInitialization` has another `applicationsNamespace` than `redhat-ods-applications`, the namespace of the MLflow URL of the test. It may have created a `DSCInitialization` or `DataScienceCluster` before it finds such a problem; what it created carries the label, so `cleanup_rhoai.sh` deletes it. When a call of `kubectl` fails, it prints the error of `kubectl`.
  - Before creating the `MLflow` resource, it waits for the `MLflowOperator` component CR owned by that `DataScienceCluster` to be `Ready` with no `deletionTimestamp` (see the RHOAI race note below), then for the `MLflow` CRD to be `Established`, then for the `MLflow` resource itself to become `Available`.
  - `cleanup_rhoai.sh` deletes only the resources that carry the label `chainsaw-k8sauth-mlflow/created=true`, in this order: the `MLflow` resource, then the `DataScienceCluster`, then the `DSCInitialization`. It never touches a `DataScienceCluster`, `DSCInitialization` or `MLflow` resource without that label. A labeled one that an earlier run left over, and that `setup_rhoai.sh` reused, is deleted too. When it cannot ask the `mlflowoperator` component of the labeled `DataScienceCluster` to be `Removed` first, because the listing or the patch fails, it deletes no `DataScienceCluster` and no `DSCInitialization` and fails. Then run `./cleanup_rhoai.sh` again, until it succeeds, before the next run: setup refuses a labeled `DataScienceCluster` whose `mlflowoperator` is no longer `Managed`.

### 4. Client Pod
- **File**: [`curl-client.yaml`](./curl-client.yaml)
- **Contains**: a pod with no token of its own, used by `create_experiments.sh`, `check_http.sh` and `check_grpc.sh` to send requests with a token on standard input. It mounts both CA ConfigMaps: the gateway's own, and MLflow's service CA.

### 5. Experiments
- **File**: [`create_experiments.sh`](./create_experiments.sh)
- **Contains**: creates one experiment in each workspace, as the editor of team-a and the admin of team-b, through the REST API. MLflow can take a moment to see the workspaces after it starts, so the script retries for 2 minutes. MLflow numbers the experiments itself, so the script puts their IDs into the ConfigMap `chainsaw-k8sauth-mlflow-experiments`. It also puts a new 8-character lowercase-hex run ID there (key `run-id`), which it generates with `openssl` in every run, also when the ConfigMap of an interrupted run is left over.

### 6. Gateway Collector
- **File**: [`otel-gateway.yaml`](./otel-gateway.yaml)
- **Key Features**:
  - The receivers 4317 and 4318 with `k8s_auth/authn` (authentication only) in front of the fixed pipeline. `headers_setter/fixed` sets the workspace and the experiment of team-a and forwards `Authorization`. MLflow makes the access check.
  - The receivers 4327 and 4328 with `k8s_auth/workspace`, the access check that MLflow makes for OTLP traces, for the namespace in the `X-MLFLOW-WORKSPACE` header: `update` on `experiments` of `mlflow.kubeflow.org`. `headers_setter/forward` forwards both MLflow headers and `Authorization`.
  - Both pipelines are synchronous: no batch processor and `sending_queue::enabled: false`, so the answer of MLflow reaches the sender. No retries, so each request reaches MLflow once.
  - The `health_check` extension, so the pod gets a readiness probe.
  - `include_metadata: true` on all receivers, which the headers setter needs.
  - TLS on the receivers, and on the connection to MLflow (`https://mlflow.redhat-ods-applications.svc:8443`) which carries the token; the CA for that connection is the OpenShift service CA bundle of `mlflow-ca.yaml`, not the test's own CA.
- **Image**: the extension is not in the upstream contrib image. The gateway uses a test build of [openshift/redhat-opentelemetry-collector#381](https://github.com/openshift/redhat-opentelemetry-collector/pull/381); replace it with the product image once that has the extension.

### 7. gRPC Senders and Trace Generators
- **Files**: [`otel-senders.yaml`](./otel-senders.yaml), [`generate-traces.yaml`](./generate-traces.yaml)
- **Contains**: two sender collectors, each with the service account of a sender and the `bearertokenauth` extension on the token of its pod, and the `health_check` extension, so that the pod gets a readiness probe and the assert waits until the receivers take requests. The editor of team-a has three pipelines: one to the forwarding pipeline of the gateway with the workspace and experiment of team-a, one to the same gateway pipeline with those of team-b (which the gateway must deny), and one to the fixed pipeline of the gateway without MLflow headers (the gateway sets those of team-a). The sender without a RoleBinding sends to the fixed pipeline. Each pipeline stamps the resource attribute `test.case`, which MLflow turns into a tag of the trace; the value carries the run ID, so traces of an earlier run on a reused MLflow do not match this run's search. One job has a `telemetrygen` container for each of the four gRPC cases, which sends 3 traces each.

### 8. Verification Scripts
- [`lib.sh`](./lib.sh): the functions of the scripts: tokens, requests from the client pod with the token on standard input, the lookup and search of traces in MLflow, and the search for tokens.
- [`check_http.sh`](./check_http.sh): sends one trace with `curl` for each of the 16 cases, each with a new trace ID, from the pod in [`curl-client.yaml`](./curl-client.yaml), and checks the answer of the gateway and where MLflow stored the trace:

  | # | Case | Sender / grant | Pipeline | Answer | In MLflow |
  |---|---|---|---|---|---|
  | 1 | `fixed-editor` | editor of team-a (`edit`) | fixed | 200 | experiment of team-a |
  | 2 | `fixed-viewer` | viewer of team-a (`view`) | fixed | 403 from MLflow | no |
  | 3 | `fixed-nobind` | no RoleBinding | fixed | 403 from MLflow | no |
  | 4 | `fixed-named` | Role names the experiment of team-a | fixed | 200 | experiment of team-a |
  | 5 | `forward-editor` | editor of team-a, to team-a | forward | 200 | experiment of team-a |
  | 6 | `forward-admin` | admin of team-b (`admin`), to team-b | forward | 200 | experiment of team-b |
  | 7 | `forward-integration` | `mlflow-operator-mlflow-integration` of team-a, to team-a | forward | 200 | experiment of team-a |
  | 8 | `forward-experiment-of-other-workspace` | editor of team-a, workspace team-a with the experiment of team-b | forward | 404 from MLflow | no |
  | 9 | `forward-editor-to-team-b` | editor of team-a, to team-b | forward | 401 or 403, "access denied" (gateway) | no |
  | 10 | `forward-viewer` | viewer of team-a, to team-a | forward | 401 or 403, "access denied" (gateway) | no |
  | 11 | `forward-nobind` | no RoleBinding, to team-a | forward | 401 or 403, "access denied" (gateway) | no |
  | 12 | `forward-named` | Role names the experiment of team-a, to team-a | forward | 401 or 403, "access denied" (gateway) | no |
  | 13 | `forward-unknown-workspace` | editor of team-a, to a workspace that does not exist | forward | 401 or 403, "access denied" (gateway) | no |
  | 14 | `forward-no-workspace-header` | editor of team-a, no `X-MLFLOW-WORKSPACE` header | forward | 401 or 400, "destination header is missing" (gateway) | no |
  | 15 | `forward-workspace-header-twice` | editor of team-a, the header sent twice | forward | 401 or 400, "destination header is repeated" (gateway) | no |
  | 16 | `forward-editor-after-rejections` | editor of team-a, to team-a | forward | 200 | experiment of team-a |

  Cases 9 to 15 are the ones the gateway itself rejects. The script reads the access log of MLflow before case 9 and after case 16, and the count of OTLP requests it answered must have grown by exactly 1 (case 16 only): none of cases 9 to 15 may reach MLflow. It also checks that the answer to a case the gateway rejects never carries the gateway exporter's own "HTTP Status Code" text, which would mean MLflow, not the gateway, had answered. Last, it checks that no line of the logs of the gateway and of every container of the MLflow pod has one of its tokens, and that the same search still finds the sender the gateway denied in the gateway's log and the OTLP requests in MLflow's logs, so a search that finds nothing at all cannot pass the test.
- [`check_grpc.sh`](./check_grpc.sh): checks the four gRPC cases:

  | Case (tag of the traces) | Sender | Pipeline | In MLflow |
  |---|---|---|---|
  | `grpc-allowed-<run-id>` | editor of team-a, to team-a | forward | 3 traces in the experiment of team-a |
  | `grpc-fixed-<run-id>` | editor of team-a, no MLflow headers | fixed | 3 traces in the experiment of team-a, none in the experiment of team-b |
  | `grpc-other-workspace-<run-id>` | editor of team-a, to team-b | forward | none in the experiments of team-a and team-b |
  | `grpc-nobind-<run-id>` | no RoleBinding | fixed | none in the experiments of team-a and team-b |

  The sender collector of team-a must log no failed export of its two allowed pipelines. The sender to the workspace of team-b must log the denial of the gateway (`PermissionDenied`, `access denied`), and the sender without a RoleBinding the denial of MLflow (`PermissionDenied` with the status 403 of MLflow). Last, no line of the logs of the gateway, of every container of the MLflow pod and of the sender collectors may have a token.

## 🚀 Test Steps

1. **Create the MLflow workspaces and the RBAC of the gateway and the senders** - [`rbac.yaml`](./rbac.yaml)
2. **Generate the certificates of the gateway and get the CA bundle of MLflow** - [`generate_certs.sh`](./generate_certs.sh), [`mlflow-ca.yaml`](./mlflow-ca.yaml)
3. **Create MLflow with RHOAI** - [`setup_rhoai.sh`](./setup_rhoai.sh) (cleanup: [`cleanup_rhoai.sh`](./cleanup_rhoai.sh))
4. **Create the pod for the requests that are sent with curl** - [`curl-client.yaml`](./curl-client.yaml)
5. **Create one experiment in each workspace** - [`create_experiments.sh`](./create_experiments.sh)
6. **Create the gateway collector with a fixed pipeline and a forwarding pipeline** - [`otel-gateway.yaml`](./otel-gateway.yaml)
7. **Check the HTTP senders, the denials of the gateway and of MLflow, and the logs** - [`check_http.sh`](./check_http.sh)
8. **Create the gRPC sender collectors** - [`otel-senders.yaml`](./otel-senders.yaml)
9. **Send traces from the gRPC senders** - [`generate-traces.yaml`](./generate-traces.yaml)
10. **Check the gRPC senders** - [`check_grpc.sh`](./check_grpc.sh)

## 📝 Notes

- All RBAC is created in the first step, before any sender sends its first request. MLflow keeps each answer of its access check for 300 seconds, so a RoleBinding that came after the first request of a sender would not count for the rest of the test.
- The experiment names are fixed (`chainsaw-team-a-traces`, `chainsaw-team-b-traces`): the named Role needs a fixed name to name. Each run gets its own run ID instead (the ConfigMap key `run-id`), which the gRPC senders put into the `test.case` tag of their traces, so that traces of an earlier run on a reused MLflow do not match this run's search.
- After an interrupted run, run `./cleanup_rhoai.sh` from this directory and wait for it to finish, then delete the namespace `chainsaw-k8sauth-mlflow` before running the test again. The script deletes only the labeled RHOAI resources, also a `DataScienceCluster` whose `mlflowoperator` an interrupted cleanup already set to `Removed`, which the next setup would refuse. Without the namespace delete, the test fails, by design, at the step that creates the gateway collector: the collectors of the interrupted run would keep its run ID and experiment IDs.
- The RHOAI operator must be installed; `setup_rhoai.sh` fails early with a clear message otherwise. CI follow-up (not done by this change): the jobs that test the extension must install `rhods-operator` with `DISABLE_DSC_CONFIG=true`, so that RHOAI creates no `DSCInitialization` with monitoring, which would create collectors on the OpenTelemetry operator under test:
  ```json
  {"name": "rhods-operator", "source": "redhat-operators", "channel": "stable-3.x", "install_namespace": "redhat-ods-operator", "target_namespaces": "", "operator_group": "rhods-operator", "config": "{\"env\": [{\"name\": \"DISABLE_DSC_CONFIG\", \"value\": \"true\"}]}"}
  ```
- CI: the upstream OCP CI jobs `e2e-ocp-4-22`, `e2e-ocp-4-23` and `e2e-ocp-5-0` in openshift/release run all of `tests/e2e-otel`. Before they are triggered, they must skip this test, or install RHOAI where it ships.
- OCP versions: RHOAI 3.x (channel `stable-3.x`) is in the Red Hat catalog for OCP 4.19 to 4.22 only (checked 2026-12-08). 4.18 and older have only older channels; 4.23 and 5.0 have no RHOAI channel yet. Jobs on other OCP versions must skip this test.
- Deleting the `DataScienceCluster` directly can leave its `MLflowOperator` component stuck `Terminating` on RHOAI 3.5.4: the component's finalizer belongs to the mlflow-operator, which is itself removed before it drops that finalizer, and the next run then hangs creating `MLflow` because the new mlflow-operator keeps the finalizer while any `MLflow` resource exists. `setup_rhoai.sh` and `cleanup_rhoai.sh` work around it: setup waits for the component to be `Ready` before creating `MLflow`; cleanup asks the component to be `Removed` and waits up to 180 seconds for it to clear before deleting the `DataScienceCluster`. When the component is still there after that, cleanup deletes the `DataScienceCluster` anyway, waits up to 120 seconds more, and only as a last resort strips that one finalizer, and only from a component with no `MLflow` resource left anywhere. At the end, cleanup fails when the component is still there. This is a bug of RHOAI.
- On a dev cluster the MLflow may be shared with other work. Another client sending traces to it while `check_http.sh` runs breaks its count of requests in the access log. The log checks also expect exactly one MLflow pod and fail clearly when there are zero or more than one.
- Forwarding the experiment header of the sender unchecked is safe only because MLflow checks it with the forwarded token. For a backend that trusts such a header, the gateway must check it or set it itself.
- With per-experiment grants (`resourceNames`), the gateway can only authenticate and leave the check to MLflow, as the fixed pipeline does.
- The cases that MLflow denies match the error text of the `otlphttp` exporter of the gateway (`responded with HTTP Status Code 403`). Check that text when the gateway image changes.
- The status 401 is what this collector returns for every rejection of the extension over HTTP. With the change of the collector that lets an authenticator set the HTTP status, the denials become 403 and the header errors 400; the script accepts both and checks the text of the extension.
- The HTTP check runs before the gRPC senders exist, so that no other request reaches MLflow while it counts the requests in the access log of MLflow.
- A token never appears in the output of the test and never on a command line: it goes to the client pod on standard input. The scripts search every answer before they print anything from it. `check_http.sh` searches the logs of the gateway and of every container of the MLflow pod for short pieces of all its tokens, and every search also looks for the shape of a token. The tokens of the gRPC sender collectors are in their pods, so `check_grpc.sh` searches the logs of the gateway, of every container of the MLflow pod and of both sender collectors for the shape of a token. To show that a log was read and searched, `check_http.sh` must find the sender that the gateway denied in the log of the gateway and the OTLP requests in the logs of MLflow, and `check_grpc.sh` must find the editor of team-a, whom the gateway denied, in the log of the gateway. So a search that finds nothing at all cannot pass the test. The denial of the gRPC sender itself is shown by the log of that sender, not by the log of the gateway, which already has a denial of the editor of team-a from `check_http.sh`.
- MLflow needs no audience setting and the gateway sets none: senders use the default token of their service account, whose audience the API server accepts. The test ran on an AWS cluster with STS, where that audience is the URL of the issuer, and should work the same with the default audience of other clusters, which it was not run on.
- The extension is new in 3.13. Jobs that test an older version must skip this test.
- The gateway test image exists for `amd64` only. Jobs on other architectures must skip this test too.
- The certificate script and the check scripts need the `openssl` command where the test runs, and a `kubectl` that has `create token` (1.24 or later).
- The test ran on OpenShift 4.21 (AWS, STS) with RHOAI 3.5.4 and the upstream OpenTelemetry operator 0.164.0.
