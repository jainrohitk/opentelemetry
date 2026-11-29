#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

collector="${1:-otel}"
if [[ "$#" -gt 1 || ( "$collector" != "otel" && "$collector" != "alloy" ) ]]; then
  printf 'Usage: bash setup.sh [otel|alloy]\n' >&2
  exit 1
fi

for tool in docker kind kubectl nohup curl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    printf 'Missing required command: %s\n' "$tool" >&2
    exit 1
  fi
done

for name in python python-client grafana prometheus; do
  if [[ -f ".port-forward/$name.pid" ]]; then
    if ! read -r pid < ".port-forward/$name.pid" || [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
      printf 'Invalid PID file: .port-forward/%s.pid. Inspect it before rerunning setup.\n' "$name" >&2
      exit 1
    fi
    if kill -0 "$pid" 2>/dev/null; then
      printf 'Recorded %s port-forward PID %s is still active. Inspect and stop it before rerunning setup.\n' \
        "$name" "$pid" >&2
      exit 1
    fi
  fi
done

kube() {
  kubectl --context kind-mykind "$@"
}

open_browser() {
  local url="$1"
  local -a browser
  case "$OSTYPE" in
    msys*|cygwin*)
      browser=(powershell.exe -NoProfile -NonInteractive -Command "Start-Process '$url'")
      ;;
    darwin*)
      browser=(open "$url")
      ;;
    linux*)
      browser=(xdg-open "$url")
      ;;
    *)
      printf 'Warning: automatic browser opening is not supported on %s. Open %s manually.\n' \
        "$OSTYPE" "$url" >&2
      return 0
      ;;
  esac
  if ! command -v "${browser[0]}" >/dev/null 2>&1; then
    printf 'Warning: %s is unavailable. Open %s manually.\n' "${browser[0]}" "$url" >&2
  elif ! "${browser[@]}"; then
    printf 'Warning: could not launch a browser. Open %s manually.\n' "$url" >&2
  fi
}

start_port_forward() {
  local name="$1" namespace="$2" resource="$3" ports="$4" url="$5"
  local log=".port-forward/$name.log" pid attempt
  nohup kubectl --context kind-mykind port-forward "$resource" "$ports" \
    -n "$namespace" --address 127.0.0.1 > "$log" 2>&1 < /dev/null &
  pid=$!
  printf '%s\n' "$pid" > ".port-forward/$name.pid"
  for ((attempt = 0; attempt < 30; attempt++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      printf '%s port-forward exited; see %s:\n' "$name" "$log" >&2
      cat "$log" >&2
      return 1
    fi
    if grep -q '^Forwarding from 127.0.0.1:' "$log" &&
      curl --silent --fail --max-time 2 "$url" > /dev/null; then
      printf '%s port-forward ready (PID %s).\n' "$name" "$pid"
      return 0
    fi
    sleep 1
  done
  printf '%s port-forward did not become healthy; see %s.\n' "$name" "$log" >&2
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid"
  fi
  return 1
}

echo "Checking Docker and kind cluster..."
docker info >/dev/null
clusters="$(kind get clusters)"
if ! grep -Fxq mykind <<< "$clusters"; then
  kind create cluster --name mykind
fi
kube get nodes

echo "Installing cert-manager..."
kube apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.21.3/cert-manager.yaml
for deployment in cert-manager cert-manager-cainjector cert-manager-webhook; do
  kube rollout status "deployment/$deployment" -n cert-manager --timeout=180s
done

echo "Checking OpenTelemetry Operator..."
operator_image="$(kube get deployment opentelemetry-operator-controller-manager \
  -n opentelemetry-operator-system --ignore-not-found \
  -o 'jsonpath={.spec.template.spec.containers[?(@.name=="manager")].image}')"
expected_image="ghcr.io/open-telemetry/opentelemetry-operator/opentelemetry-operator:0.163.0"
if [[ -z "$operator_image" ]]; then
  kube apply --server-side -f ./otel-operator.yaml
elif [[ "$operator_image" != "$expected_image" ]]; then
  printf 'Existing operator image differs from this sample: %s\nReview the installation before continuing.\n' \
    "$operator_image" >&2
  exit 1
else
  echo "Matching operator already installed; reusing it."
fi
kube rollout status deployment/opentelemetry-operator-controller-manager \
  -n opentelemetry-operator-system --timeout=180s
kube wait --for=condition=Established \
  crd/opentelemetrycollectors.opentelemetry.io \
  crd/instrumentations.opentelemetry.io --timeout=120s

echo "Deploying Tempo, Prometheus, Loki, and Grafana..."
kube apply -f ./tempo.yaml
# Reload metrics-generator settings when the ConfigMap changes.
kube rollout restart deployment/tempo -n default
kube rollout status deployment/tempo -n default --timeout=300s
kube apply -f ./prometheus.yaml
kube rollout restart deployment/prometheus -n default
kube rollout status deployment/prometheus -n default --timeout=300s
kube apply -f ./loki.yaml
# Reload Loki settings when the ConfigMap changes.
kube rollout restart deployment/loki -n default
kube rollout status deployment/loki -n default --timeout=300s
kube apply -f ./grafana.yaml
# Reload provisioned data sources when rerunning with an updated ConfigMap.
kube rollout restart deployment/grafana -n default
kube rollout status deployment/grafana -n default --timeout=300s

echo "Deploying Collector..."
if [[ "$collector" == "alloy" ]]; then
  kube apply -f ./alloy.yaml
  kube rollout restart deployment/alloy -n default
  kube rollout status deployment/alloy -n default --timeout=180s
  existing_collector="$(kube get opentelemetrycollector otel -n default --ignore-not-found -o name)"
  if [[ -n "$existing_collector" ]]; then
    kube patch opentelemetrycollector otel -n default --type merge -p '{"spec":{"replicas":0}}'
    kube wait --for=jsonpath='{.spec.replicas}'=0 deployment/otel-collector -n default --timeout=180s
    kube rollout status deployment/otel-collector -n default --timeout=180s
  fi
  collector_endpoint="http://alloy.default.svc.cluster.local:4318"
  collector_deployment="alloy"
else
  kube apply -f ./otel-collector.yaml
  kube wait --for=condition=Ready opentelemetrycollector/otel -n default --timeout=180s
  kube wait --for=jsonpath='{.spec.replicas}'=1 deployment/otel-collector -n default --timeout=180s
  kube rollout status deployment/otel-collector -n default --timeout=180s
  existing_alloy="$(kube get deployment alloy -n default --ignore-not-found -o name)"
  if [[ -n "$existing_alloy" ]]; then
    kube scale deployment/alloy -n default --replicas=0
  fi
  collector_endpoint="http://otel-collector.default.svc.cluster.local:4318"
  collector_deployment="otel-collector"
fi

echo "Configuring Python instrumentation..."
kube create namespace python --dry-run=client -o yaml | kube apply -f -
kube apply -f ./py-instrumentation.yaml
kube patch instrumentation python-instrumentation -n python --type merge \
  -p "{\"spec\":{\"exporter\":{\"endpoint\":\"$collector_endpoint\"}}}"

echo "Deploying Python service..."
kube apply -f ./py-server.yaml
# Existing Pods must be recreated to pick up Instrumentation changes.
kube rollout restart deployment/python-server -n python
kube rollout status deployment/python-server -n python --timeout=300s

echo "Deploying instrumented Python caller..."
kube apply -f ./py-client.yaml
kube rollout restart deployment/python-client -n python
kube rollout status deployment/python-client -n python --timeout=300s

echo "Installing KEDA..."
keda_image="$(kube get deployment keda-operator -n keda --ignore-not-found \
  -o 'jsonpath={.spec.template.spec.containers[0].image}')"
if [[ -z "$keda_image" ]]; then
  kube apply --server-side -f https://github.com/kedacore/keda/releases/download/v2.21.0/keda-2.21.0.yaml
elif [[ "$keda_image" != "ghcr.io/kedacore/keda:2.21.0" ]]; then
  printf 'Existing KEDA operator image differs from this sample: %s\nReview the installation before continuing.\n' \
    "$keda_image" >&2
  exit 1
fi
kube wait --for=condition=Established crd/scaledobjects.keda.sh --timeout=120s
for deployment in keda-operator keda-metrics-apiserver keda-admission; do
  kube rollout status "deployment/$deployment" -n keda --timeout=300s
done
kube wait --for=condition=Available apiservice/v1beta1.external.metrics.k8s.io --timeout=180s
kube apply -f ./keda-scaler.yaml
kube wait --for=condition=Ready scaledobject/python-server -n python --timeout=120s

echo "Starting background port-forwards..."
mkdir -p .port-forward
start_port_forward python python deployment/python-server 5000:5000 http://127.0.0.1:5000/
start_port_forward python-client python deployment/python-client 5001:5000 http://127.0.0.1:5001/health
start_port_forward grafana default service/grafana 3000:3000 http://127.0.0.1:3000/api/health
start_port_forward prometheus default service/prometheus 9090:9090 http://127.0.0.1:9090/-/ready

echo "Setup complete. Port-forward logs and PIDs are in .port-forward/."
echo "Collector: $collector"
echo "kubectl --context kind-mykind logs -n default deployment/$collector_deployment --follow --since=2m"
echo "Visit http://localhost:5000/otel-test to generate telemetry."
echo "Visit http://localhost:5001/otel-test to trace python-client -> python-server."
echo "Open http://localhost:3000 and use Explore > Tempo to search traces."
echo "Use Explore > Prometheus and query {service_name=\"python-server\"} to see app metrics."
echo "Use Explore > Loki and query {service_name=\"python-server\"} to see app logs."
echo "Prometheus UI: http://localhost:9090"
echo "Autoscaling: kubectl --context kind-mykind get hpa -n python --watch"

echo "Opening service URLs in your default browser..."
open_browser http://localhost:5000/otel-test
open_browser http://localhost:5001/otel-test
open_browser http://localhost:3000
open_browser http://localhost:9090
