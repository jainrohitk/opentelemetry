# OpenTelemetry: From Telemetry to Action

OpenTelemetry was a major theme at this year's KubeCon + CloudNativeCon Europe and North America. Its appeal is clear: a vendor-neutral way to instrument applications and collect traces, metrics, and logs.

**OpenTelemetry standardizes telemetry, not dashboards.** It connects your applications to the observability tools you choose.

To see how it works, I put together a hands-on Kubernetes demo:

- **Two Python services** communicate over HTTP, with auto-instrumentation injected by the OpenTelemetry Operator.
- **OpenTelemetry Collector** receives and routes all three telemetry signals.
- **Grafana Tempo** stores traces, **Prometheus** stores metrics, and **Grafana Loki** stores application logs.
- **Grafana** lets you explore those signals and visualize service dependencies.
- **KEDA** uses request-rate metrics from Prometheus to autoscale the backend between 1 and 8 replicas.

```mermaid
flowchart LR
    Request["Incoming request"] --> Caller["Python caller"]
    Caller -->|HTTP| Backend["Python backend"]

    Caller -->|OTLP telemetry| Collector["OpenTelemetry Collector"]
    Backend -->|OTLP telemetry| Collector
    Collector -->|Traces| Tempo[("Tempo")]
    Prometheus[("Prometheus")] -->|Scrape metrics| Collector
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

Follow a request across both services, inspect its timing, explore metrics and logs, and watch replicas respond to traffic. Tempo also generates trace-derived metrics that power Grafana's service graph.

The repo includes setup automation, a traffic generator, and a step-by-step walkthrough. It's a local learning demo, not a production-ready deployment.

**Instrument. Collect. Visualize. Act.**

Explore the project: https://github.com/jainrohitk/opentelemetry

**Follow me for more hands-on Kubernetes, cloud-native, and observability content, with practical demos you can explore yourself.**

#OpenTelemetry #Kubernetes #Observability #Grafana #Prometheus #CloudNative
