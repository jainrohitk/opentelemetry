# OpenTelemetry on Kubernetes

A hands-on demo of **traces, metrics, logs, service graphs, and autoscaling**.
Two auto-instrumented Python services run on a local kind cluster, with Grafana
bringing their telemetry together. No application image build is needed.

OpenTelemetry standardizes telemetry collection and export; Tempo, Prometheus,
and Loki store the data, while Grafana visualizes it.

## Architecture

**Choose your collector:** both options work with the same Python services and
Grafana stack. Only the selected collector runs.

- **OpenTelemetry Collector (default):** `bash setup.sh otel`
- **Grafana Alloy:** `bash setup.sh alloy`

```mermaid
flowchart LR
    Request["Incoming request"] --> Caller["Python caller"]
    Caller -->|HTTP| Backend["Python backend"]

    Caller -->|OTLP telemetry| Collector["OTel Collector / Alloy"]
    Backend -->|OTLP telemetry| Collector
    Collector -->|Traces| Tempo[("Tempo")]
    Prometheus[("Prometheus")] -->|Scrape metrics| Collector
    Collector -->|Remote write: Alloy| Prometheus
    Collector -->|Logs| Loki[("Loki")]
    Tempo -->|Trace-derived metrics| Prometheus

    Grafana["Grafana"] -->|Query traces| Tempo
    Grafana -->|Query metrics| Prometheus
    Grafana -->|Query logs| Loki
    KEDA["KEDA"] -->|Query request rate| Prometheus
    KEDA -.->|Autoscale: 1-8 replicas| Backend

    classDef services fill:#DBEAFE,stroke:#2563EB,color:#0F172A
    classDef pipeline fill:#FEF3C7,stroke:#D97706,color:#0F172A
    classDef storage fill:#DCFCE7,stroke:#16A34A,color:#0F172A
    class Caller,Backend services
    class Collector,Grafana,KEDA pipeline
    class Tempo,Prometheus,Loki storage
```

The **OpenTelemetry Operator** injects Python instrumentation into annotated Pods.
The **Collector** receives their telemetry and routes it to the backends.
Use the default OpenTelemetry Collector or the optional **Grafana Alloy** collector.

### How zero-code instrumentation works

With an `Instrumentation` resource configured, add this annotation to the
Deployment's **Pod template**, as in [py-server.yaml](./py-server.yaml):

```yaml
spec:
  template:
    metadata:
      annotations:
        instrumentation.opentelemetry.io/inject-python: "true"
```

When a Pod is created, the Operator's mutating webhook:

1. Adds an init container that copies bundled Python instrumentation libraries
   from its image into a shared volume.
2. Mounts those libraries into the app container and configures `PYTHONPATH` and
   OpenTelemetry environment variables.
3. Enables instrumentation to load when Python starts, without app source changes
   or manually installing OpenTelemetry SDKs.

Existing Pods must be recreated to pick up injection changes.

**Performance impact**

- **Deployment time**: Expect a small increase due to init container execution.
- **Cold start**: First request after pod creation may see a small delay from agent initialization.
- **Steady state**: Under normal workloads, latency impact is **insignificant** — the design is to be “drop‑in” without affecting application performance [kubernetes.recipes](https://kubernetes.recipes/recipes/observability/kubernetes-opentelemetry-auto-instrumentation/).

## 1. Start the demo

Install and start Docker (Linux containers), and install
[kind](https://kind.sigs.k8s.io/docs/user/quick-start/) and
[kubectl](https://kubernetes.io/docs/tasks/tools/). Internet access is required
for image pulls and Python dependency installation at Pod startup.

From the repository root, use **Git Bash on Windows**, or Bash on Linux/macOS:

```bash
bash setup.sh
```

[setup.sh](./setup.sh) creates the `mykind` cluster if needed, installs the stack,
waits for readiness, and starts localhost port-forwards. All Kubernetes commands
in the script target `kind-mykind`.

| Open | URL |
| --- | --- |
| Python caller (calls the backend) | http://localhost:5001/otel-test |
| Python backend (direct access) | http://localhost:5000/otel-test |
| Grafana (no login for this demo) | http://localhost:3000 |
| Prometheus | http://localhost:9090 |

**Rerunning setup:** first inspect and stop the recorded port-forward processes
in `.port-forward/`. Setup restarts components, clearing temporary telemetry data.
If an existing Operator or KEDA version differs from the pinned version, the
script stops for manual review.

The OTel resource is named `otel`; the Operator generates the Service and
Deployment `otel-collector`, with OTLP HTTP at
`http://otel-collector.default.svc.cluster.local:4318`.
If upgrading from the old `demo` resource, remove it after setup succeeds:
`kubectl --context kind-mykind delete opentelemetrycollector demo -n default`.

### Optional: use Grafana Alloy

```bash
bash setup.sh alloy
```

Switch back with `bash setup.sh otel`. The script starts the selected collector,
scales the inactive one to zero if installed, updates the Instrumentation's OTLP
endpoint, and recreates the Python Pods. Stop recorded port-forwards before switching.

**What changes?** [alloy.yaml](./alloy.yaml) uses Alloy's native configuration
syntax and remote-writes metrics to Prometheus, instead of exposing a scrape
endpoint. Resource labels and metric suffixes are preserved for the existing
Grafana queries and KEDA scaler.

**What stays the same?** Python code, injection annotations, OTLP protocol,
Tempo, Loki, Grafana data sources, and KEDA configuration. Prometheus already
enables remote-write ingestion; its unused OTel scrape target shows down in Alloy mode.
Alloy logs report operational errors rather than the OTel Collector's debug signal counts.

## 2. Generate traffic

In **PowerShell**, run:

```powershell
.\generate-traffic.ps1
```

This sends 5,000 requests through the caller at a target rate of 10-20 requests
per second. For a shorter run:

```powershell
.\generate-traffic.ps1 -Count 1500 -MinRequestsPerSecond 15 -MaxRequestsPerSecond 20 -Concurrency 5
```

Use port `5001` to produce cross-service traces and service-graph edges.
Direct backend traffic on port `5000` bypasses the caller.

## 3. Explore in Grafana

Open http://localhost:3000, select **Explore**, and use the last 15 minutes.
All three data sources are already configured.

| Signal | Data source | Query |
| --- | --- | --- |
| Cross-service traces | Tempo | `{ resource.service.name = "python-client" }` |
| Backend metrics | Prometheus | `{service_name="python-server"}` |
| Application logs | Loki | `{service_name=~"python-client|python-server"}` |

Open a trace to inspect spans and timing from both services. Expand a log entry
to inspect its metadata, including trace and span IDs when present.

For dependencies, choose **Explore > Tempo > Service Graph** to see
`python-client -> python-server`. Tempo generates the graph metrics and sends
them to Prometheus.

Allow a few seconds for traces/logs, 15-30 seconds for backend metrics, and
60-90 seconds for caller metrics and service graphs.

## 4. Watch autoscaling

KEDA uses the backend's application request-rate metric in Prometheus to manage
an HPA: **1-8 replicas**, targeting **5 requests/second per replica**.
Health-probe requests to `/` are excluded.

While the traffic generator runs, watch in another PowerShell terminal:

```powershell
kubectl --context kind-mykind get hpa -n python --watch
```

Allow 30-60 seconds for metrics and scaling decisions, plus Pod startup time.
Scale-down uses the default five-minute stabilization window.

## Configuration

| Files | Purpose |
| --- | --- |
| [setup.sh](./setup.sh) | Install and start the demo |
| [otel-operator.yaml](./otel-operator.yaml), [py-instrumentation.yaml](./py-instrumentation.yaml) | Operator installation and Python auto-instrumentation |
| [py-client.yaml](./py-client.yaml), [py-server.yaml](./py-server.yaml) | Communicating Python services |
| [otel-collector.yaml](./otel-collector.yaml) | Receive and route traces, metrics, and logs |
| [alloy.yaml](./alloy.yaml) | Optional Alloy collector using the same telemetry backends |
| [tempo.yaml](./tempo.yaml), [prometheus.yaml](./prometheus.yaml), [loki.yaml](./loki.yaml) | Telemetry storage and service-graph metrics |
| [grafana.yaml](./grafana.yaml) | Grafana with provisioned data sources |
| [keda-scaler.yaml](./keda-scaler.yaml) | Request-rate autoscaling |
| [generate-traffic.ps1](./generate-traffic.ps1) | Configurable demo traffic |

## If something is missing

- **No telemetry:** send fresh traffic, check Grafana's time range and Collector logs.
- **Pod failures:** check events and app logs for dependency-download or load issues.
- **Broken URLs:** check `.port-forward/` logs; stop surviving forwards before rerunning setup.
- **No scaling:** inspect the ScaledObject and confirm non-root backend traffic.

## Local demo only

- **Temporary storage:** data is lost when storage Pods are replaced.
- **Keep access local:** anonymous Grafana Editor access, unauthenticated telemetry,
  and Flask's development server are not production-ready.
- **Application logs only:** Python logging records, not arbitrary container stdout.

Learn more: [OpenTelemetry](https://opentelemetry.io/docs/what-is-opentelemetry/),
[Python auto-instrumentation](https://opentelemetry.io/docs/platforms/kubernetes/operator/automatic/),
[Tempo service graphs](https://grafana.com/docs/grafana/latest/datasources/tempo/service-graph/),
and [KEDA Prometheus scaling](https://keda.sh/docs/2.21/scalers/prometheus/).
