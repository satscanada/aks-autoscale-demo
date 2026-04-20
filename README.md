# AKS Autoscaling Demo
### Istio · KEDA · Prometheus · Grafana · K6 Operator

A production-style demo that shows Kubernetes autoscaling in action on AKS — driven by real HTTP traffic metrics from Istio, processed by KEDA, and visualised in Grafana. No direct Helm access on the cluster required.

---

## What This Demo Does

1. **K6 Operator** generates a realistic load pattern (ramp up → peak → wind down) against a Node.js CRUD app
2. **Istio** captures every request through its Envoy sidecar and exposes metrics on `:15020`
3. **Prometheus** scrapes those Istio sidecar metrics every 15 seconds
4. **KEDA** queries Prometheus and drives a Kubernetes HPA using two scaling strategies:
   - **Request-rate scaling** — scales when average RPS per pod exceeds a threshold (`scaledobject-demo-app.yaml`)
   - **Concurrent-request scaling** — scales when average in-flight requests per pod exceeds a threshold (`scaledobject-concurrent-requests.yaml`)
5. **HPA** scales the Node.js Deployment from 1 → 10 pods as load increases, then back down as it drops
6. **Grafana** shows the whole story: RPS, latency, HPA decisions, and pod count changes in real time

---

## Repository Structure

```
aks-autoscale-demo/
├── README.md                               ← You are here
├── INSTALL-GUIDE.md                        ← Full step-by-step installation document
├── install.sh                              ← Master install script (automated)
│
├── k6-scripts/
│   └── load-test.js                        ← K6 staged load test (all CRUD endpoints)
│
└── manifests/
    ├── demo-app/
    │   ├── app.js                          ← Node.js Express CRUD application
    │   ├── package.json
    │   ├── Dockerfile                      ← node:20-alpine image
    │   └── demo-app.yaml                   ← Deployment + Service + Istio VirtualService + DestinationRule
    │
    ├── prometheus-stack/
    │   ├── 01-rbac.yaml                    ← ServiceAccount + ClusterRole for metric scraping
    │   ├── 02-prometheus-config.yaml       ← Scrape jobs targeting Istio sidecars + kube-state-metrics
    │   ├── 03-prometheus-deploy.yaml       ← Prometheus deployment with remote-write receiver enabled
    │   └── 04-grafana.yaml                 ← Grafana with Prometheus datasource auto-provisioned
    │
    ├── istio/
    │   └── envoyfilter-active-requests.yaml ← EnvoyFilter: renames HCM stat_prefix to expose downstream_rq_active gauge
    │
    ├── keda/
    │   ├── scaledobject-demo-app.yaml      ← KEDA ScaledObject (Prometheus trigger on Istio RPS)
    │   └── scaledobject-concurrent-requests.yaml ← KEDA ScaledObject (concurrent / in-flight request gauge)
    │
    ├── k6-operator/
    │   ├── k6-testrun.yaml                 ← K6 TestRun CR (3 parallel workers)
    │   └── k6-script-configmap.yaml        ← Instructions to create the script ConfigMap
    │
    └── grafana/
        └── dashboard.json                  ← Import-ready Grafana dashboard (12 panels)
```

---

## Architecture

```
K6 Operator  ──HTTP load──▶  Node.js CRUD App  ◀──  Istio Sidecar (Envoy)
                                                           │ :15020/stats/prometheus
                                                           ▼
                                                      Prometheus
                                                           │ PromQL query
                                                           ▼
                                                         KEDA
                                                           │ manages
                                                           ▼
                                                      Kubernetes HPA
                                                           │ scales
                                                           ▼
                                                    Node.js Deployment
                                                    (1 → 10 replicas)
                                                           │
                                                           ▼
                                                        Grafana
                                                    (live dashboard)
```

---

## Prerequisites

| Requirement | Details |
|---|---|
| AKS cluster | 3+ nodes, Standard_D2s_v3 or larger |
| Istio | Pre-installed (AKS managed add-on or self-managed) |
| kubectl | v1.28+ connected to the cluster |
| Docker | For building and pushing the demo app image |
| Azure CLI | For pushing to ACR |
| Helm (optional) | Only needed on an **internet-connected machine** for chart rendering — not on the cluster |

---

## Quick Start

### 1 — Set up namespaces and enable Istio injection

```bash
for ns in monitoring keda k6-operator demo-app; do
  kubectl create namespace $ns --dry-run=client -o yaml | kubectl apply -f -
done
kubectl label namespace demo-app istio-injection=enabled --overwrite
```

### 2 — Install K6 Operator

```bash
curl -sL https://raw.githubusercontent.com/grafana/k6-operator/main/bundle.yaml \
  -o downloads/k6-operator-bundle.yaml
kubectl apply --server-side -f downloads/k6-operator-bundle.yaml
```

### 3 — Install Prometheus + Grafana

```bash
kubectl apply -f manifests/prometheus-stack/01-rbac.yaml
kubectl apply -f manifests/prometheus-stack/02-prometheus-config.yaml
kubectl apply -f manifests/prometheus-stack/03-prometheus-deploy.yaml
kubectl apply -f manifests/prometheus-stack/04-grafana.yaml
```

### 4 — Build and deploy the demo app

```bash
ACR_NAME="<your-acr>"
docker build -t ${ACR_NAME}.azurecr.io/demo-crud-app:1.0.0 manifests/demo-app/
az acr login --name ${ACR_NAME}
docker push ${ACR_NAME}.azurecr.io/demo-crud-app:1.0.0

sed -i "s|<YOUR_ACR>|${ACR_NAME}|g" manifests/demo-app/demo-app.yaml
kubectl apply -f manifests/demo-app/demo-app.yaml
```

### 5 — Install KEDA

```bash
curl -sL https://github.com/kedacore/keda/releases/download/v2.16.0/keda-2.16.0.yaml \
  -o downloads/keda-2.16.0.yaml
kubectl apply --server-side -f downloads/keda-2.16.0.yaml
```

### 6 — Apply the Istio EnvoyFilter and ScaledObjects

The EnvoyFilter patches the Envoy sidecar to expose a clean `downstream_rq_active` gauge needed for concurrent-request scaling:

```bash
# Istio EnvoyFilter (must be applied before the concurrent-request ScaledObject)
kubectl apply -f manifests/istio/envoyfilter-active-requests.yaml

# Restart pods so Envoy picks up the patched stat_prefix
kubectl rollout restart deployment/demo-crud-app -n demo-app
kubectl rollout status deployment/demo-crud-app -n demo-app

# KEDA ScaledObjects — apply one or both
kubectl apply -f manifests/keda/scaledobject-demo-app.yaml             # RPS-based
kubectl apply -f manifests/keda/scaledobject-concurrent-requests.yaml  # Concurrent-request-based
```

### 7 — Run the load test

```bash
kubectl create configmap demo-load-test-script \
  --from-file=load-test.js=k6-scripts/load-test.js \
  --namespace k6-operator --dry-run=client -o yaml | kubectl apply -f -

kubectl apply -f manifests/k6-operator/k6-testrun.yaml
```

### 8 — Import the Grafana dashboard

```bash
# Get Grafana's external IP
kubectl get svc grafana -n monitoring
# Open http://<EXTERNAL-IP>:3000  →  Dashboards → Import → Upload manifests/grafana/dashboard.json
```

### Watch scaling happen

```bash
watch -n 5 "kubectl get pods,hpa -n demo-app"
```

---

## No Helm on Cluster — Offline Chart Strategy

If Helm cannot run on the AKS cluster, render charts to plain YAML on any internet-connected machine and transfer:

```bash
# On internet machine:
helm template prometheus-stack ./charts/kube-prometheus-stack \
  --namespace monitoring > prometheus-stack-rendered.yaml

# On cluster:
kubectl apply --server-side -f prometheus-stack-rendered.yaml
```

See **Section 3** of `INSTALL-GUIDE.md` for the full offline workflow including KEDA and K6 Operator.

---

## Air-Gap / Private Registry

All three components support image retagging to your ACR:

```bash
ACR="<your-acr>.azurecr.io"

# KEDA
for img in keda keda-metrics-apiserver keda-admission-webhooks; do
  docker pull ghcr.io/kedacore/${img}:2.16.0
  docker tag  ghcr.io/kedacore/${img}:2.16.0 ${ACR}/kedacore/${img}:2.16.0
  docker push ${ACR}/kedacore/${img}:2.16.0
done
sed -i "s|ghcr.io/kedacore|${ACR}/kedacore|g" downloads/keda-2.16.0.yaml
```

See `INSTALL-GUIDE.md` Sections 4 and 7 for K6 Operator and KEDA respectively.

---

## Scaling Parameters

### RPS-based ScaledObject (`scaledobject-demo-app.yaml`)

Scales on the **request rate** (requests per second) measured from `istio_requests_total`.

| Parameter | Value | Effect |
|---|---|---|
| `minReplicaCount` | 1 | Always keep at least 1 pod running |
| `maxReplicaCount` | 10 | Hard ceiling on pod count |
| `threshold` | 10 RPS/pod | Scale out when average RPS per pod exceeds this |
| `activationThreshold` | 5 RPS | Don't activate KEDA until total RPS exceeds this |
| `pollingInterval` | 15s | How often KEDA queries Prometheus |
| `cooldownPeriod` | 60s | Idle time before considering scale-in |
| Scale-up stabilisation | 30s | Prevents thrashing on short spikes |
| Scale-down stabilisation | 120s | Ensures scale-in is gradual |

### Concurrent-request ScaledObject (`scaledobject-concurrent-requests.yaml`)

Scales on **in-flight (concurrent) HTTP requests** measured from Envoy's `downstream_rq_active` gauge, exposed via the companion EnvoyFilter.

| Parameter | Value | Effect |
|---|---|---|
| `minReplicaCount` | 1 | Always keep at least 1 pod running |
| `maxReplicaCount` | 10 | Hard ceiling on pod count |
| `threshold` | 5 concurrent req/pod | Scale out when average concurrent requests per pod exceeds this |
| `activationThreshold` | 2 concurrent req | Don't activate KEDA until total in-flight count exceeds this |
| `metricType` | AverageValue | KEDA divides total gauge value by replica count before comparing |
| `pollingInterval` | 15s | How often KEDA queries Prometheus |
| `cooldownPeriod` | 60s | Idle time before considering scale-in |
| Scale-up stabilisation | 30s | Prevents thrashing on short spikes |
| Scale-down stabilisation | 120s | Ensures scale-in is gradual |

> **Which one to use?** RPS-based scaling reacts to throughput (requests arriving). Concurrent-request scaling reacts to saturation (requests actively being processed) — it responds faster when requests take a long time to complete, e.g. under CPU pressure.

To trigger scaling faster during a demo, lower `threshold` to `"3"` and `activationThreshold` to `"1"`.

---

## Grafana Dashboard Panels

| Panel | Metric source |
|---|---|
| Istio — Request Rate by Response Code | `istio_requests_total` |
| Istio — Latency Percentiles (p50/p95/p99) | `istio_request_duration_milliseconds_bucket` |
| KEDA Trigger vs Scale Threshold | `istio_requests_total` + threshold overlay |
| HPA Desired / Current / Max Replicas | `kube_horizontalpodautoscaler_status_*` |
| Pod Scale Timeline | `kube_deployment_status_replicas_*` |
| Running Pods (stat) | `kube_pod_status_phase` |
| Current RPS (stat) | `istio_requests_total` |
| 5xx Error Rate (stat) | `istio_requests_total{response_code=~"5.."}` |
| p95 Latency (stat) | histogram_quantile on Istio duration bucket |
| Requests by HTTP Method | `istio_requests_total` by `request_method` |
| K6 Active VUs | `k6_vus` |

---

## Component Versions

| Component | Version |
|---|---|
| KEDA | 2.16.0 |
| Prometheus | 2.52.0 |
| Grafana | 11.1.0 |
| K6 Operator | latest (bundle.yaml) |
| Node.js | 20 (Alpine) |
| Express | 4.19.x |

---

## Teardown

```bash
kubectl delete testrun demo-load-test-run -n k6-operator --ignore-not-found
kubectl delete -f manifests/keda/scaledobject-concurrent-requests.yaml --ignore-not-found
kubectl delete -f manifests/keda/scaledobject-demo-app.yaml
kubectl delete -f manifests/istio/envoyfilter-active-requests.yaml --ignore-not-found
kubectl delete -f manifests/demo-app/demo-app.yaml
kubectl delete --server-side -f downloads/keda-2.16.0.yaml
kubectl delete --server-side -f downloads/k6-operator-bundle.yaml
kubectl delete -f manifests/prometheus-stack/04-grafana.yaml
kubectl delete -f manifests/prometheus-stack/03-prometheus-deploy.yaml
kubectl delete -f manifests/prometheus-stack/02-prometheus-config.yaml
kubectl delete -f manifests/prometheus-stack/01-rbac.yaml
kubectl delete namespace demo-app keda k6-operator monitoring
```

---

*For the full installation guide including troubleshooting, validation checklist, and all PromQL queries, see [INSTALL-GUIDE.md](./INSTALL-GUIDE.md).*