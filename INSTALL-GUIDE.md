# AKS Autoscaling Demo — Complete Installation Guide
## Istio · KEDA · Prometheus · Grafana · K6 Operator (No Direct Helm on Cluster Required)

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [Offline Helm Chart Strategy (No Cluster Helm Access)](#3-offline-helm-chart-strategy)
4. [K6 Operator Installation](#4-k6-operator-installation)
5. [Prometheus + Grafana Installation](#5-prometheus--grafana-installation)
6. [Demo Node.js CRUD Application](#6-demo-nodejs-crud-application)
7. [KEDA Installation](#7-keda-installation)
8. [KEDA ScaledObject — Istio Metrics via Prometheus](#8-keda-scaledobject)
9. [K6 Performance Test Script](#9-k6-performance-test-script)
10. [Grafana Dashboard](#10-grafana-dashboard)
11. [Running the Demo End-to-End](#11-running-the-demo-end-to-end)
12. [Validation Checklist](#12-validation-checklist)
13. [Teardown](#13-teardown)
14. [Appendix: Key Prometheus Queries](#14-appendix-key-prometheus-queries)

---

## 1. Architecture Overview

```
┌───────────────────────────────────────────────────────────────────────────┐
│                              AKS Cluster                                  │
│                                                                           │
│  ┌─────────────────┐      ┌───────────────────────────────────────────┐  │
│  │  K6 Operator    │─────▶│            demo-app namespace             │  │
│  │  (k6-operator)  │      │  ┌──────────────────┐  ┌──────────────┐  │  │
│  │                 │      │  │  NodeJS CRUD App  │  │ Istio Sidecar│  │  │
│  │  TestRun CR     │      │  │  (auto-scaled)    │  │  (Envoy)     │  │  │
│  └─────────────────┘      │  └────────┬─────────┘  └──────┬───────┘  │  │
│                            │           │   HTTP traffic     │ :15020   │  │
│  ┌─────────────────┐      └───────────┼───────────────────┼───────────┘  │
│  │     KEDA        │                  │      Istio metrics │              │
│  │   (keda ns)     │◀── ScaledObject  │           ▼        │              │
│  │                 │    (prometheus   │  ┌────────────────────────────┐   │
│  └────────┬────────┘     trigger)     │  │  Prometheus  (monitoring)  │   │
│           │ manages HPA              │  │  scrapes :15020/stats/prom │   │
│           ▼                          │  └───────────┬────────────────┘   │
│  ┌─────────────────┐                 │              │                     │
│  │  Kubernetes HPA │                 │  ┌───────────▼────────────────┐   │
│  │  (auto-created) │                 │  │  Grafana   (monitoring)    │   │
│  └─────────────────┘                 │  │  Dashboard + Alerts        │   │
│                                       │  └────────────────────────────┘   │
└───────────────────────────────────────────────────────────────────────────┘

Data Flow:
  K6 VUs ──HTTP──▶ demo-crud-app ──▶ Istio sidecar captures all metrics
  Prometheus scrapes Istio sidecar :15020/stats/prometheus every 15s
  KEDA polls Prometheus: sum(rate(istio_requests_total[1m]))
  When RPS/pod > threshold → KEDA updates HPA desiredReplicas
  HPA scales Deployment up (adds pods) or down (removes pods)
  Grafana shows the whole story in real-time
```

**Namespace map:**

| Component          | Namespace    |
|--------------------|--------------|
| Istio              | istio-system |
| Prometheus/Grafana | monitoring   |
| KEDA               | keda         |
| K6 Operator        | k6-operator  |
| Demo App           | demo-app     |

---

## 2. Prerequisites

### 2.1 Required tools on your local machine / pipeline agent

```bash
kubectl version --client    # >= 1.28
docker --version            # for building the demo app image
az --version                # Azure CLI (for ACR push)
curl --version
# Helm is only needed on an internet-connected machine for chart rendering (Section 3)
```

### 2.2 Verify Istio is installed on AKS

```bash
kubectl get pods -n istio-system
# Must see: istiod-*, istio-ingressgateway-* in Running state
```

### 2.3 Verify AKS node pool has enough capacity

Recommended minimum for the demo:
- 3 nodes × Standard_D2s_v3 (2 vCPU, 8 GB RAM)
- The demo app will scale to up to 10 replicas

---

## 3. Offline Helm Chart Strategy

> **Constraint:** Helm cannot run directly on the AKS cluster.  
> **Solution:** Render charts to plain YAML on an internet-connected machine, transfer, then `kubectl apply`.

### 3.1 On an internet-connected machine (with Helm installed)

```bash
# Create a working directory
mkdir chart-render && cd chart-render

# ── Prometheus Community Stack ──────────────────────────────────────────
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm pull prometheus-community/kube-prometheus-stack \
  --version 61.3.2 \
  --untar --untardir ./charts

helm template prometheus-stack ./charts/kube-prometheus-stack \
  --namespace monitoring \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.retention=24h \
  --set grafana.enabled=true \
  --set grafana.adminPassword=admin123 \
  --set grafana.service.type=LoadBalancer \
  --set alertmanager.enabled=false \
  > prometheus-stack-rendered.yaml

# ── KEDA ────────────────────────────────────────────────────────────────
helm repo add kedacore https://kedacore.github.io/charts
helm repo update
helm pull kedacore/keda --version 2.16.0 --untar --untardir ./charts
helm template keda ./charts/keda --namespace keda > keda-rendered.yaml

# ── K6 Operator ─────────────────────────────────────────────────────────
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update
helm pull grafana/k6-operator --untar --untardir ./charts
helm template k6-operator ./charts/k6-operator \
  --namespace k6-operator > k6-operator-rendered.yaml
```

### 3.2 Transfer to AKS-accessible location and apply

```bash
# Copy rendered YAMLs to a storage location accessible from your kubectl context
# e.g., Azure Blob, a jump-box, CI pipeline artifact

# Apply
kubectl apply --server-side -f prometheus-stack-rendered.yaml
kubectl apply --server-side -f keda-rendered.yaml
kubectl apply --server-side -f k6-operator-rendered.yaml
```

### 3.3 Alternative: Direct manifest install (zero Helm required)

If rendering Helm charts is not feasible, use the official release manifests as shown in Sections 4 and 7 below. For Prometheus/Grafana, use the hand-crafted manifests in `manifests/prometheus-stack/`.

---

## 4. K6 Operator Installation

### Option A — Official bundle manifest (recommended)

```bash
# Download on internet-connected machine or directly if cluster has outbound internet:
curl -sL https://raw.githubusercontent.com/grafana/k6-operator/main/bundle.yaml \
  -o downloads/k6-operator-bundle.yaml

# Apply with server-side apply (avoids annotation size limits on CRDs)
kubectl apply --server-side -f downloads/k6-operator-bundle.yaml
```

### Option B — Air-gap with private registry

```bash
# Pull images on internet machine:
docker pull grafana/k6-operator:0.0.17
docker pull grafana/k6:0.52.0

# Retag and push to your ACR:
ACR="<your-acr>.azurecr.io"
docker tag grafana/k6-operator:0.0.17 ${ACR}/grafana/k6-operator:0.0.17
docker tag grafana/k6:0.52.0          ${ACR}/grafana/k6:0.52.0
az acr login --name <your-acr>
docker push ${ACR}/grafana/k6-operator:0.0.17
docker push ${ACR}/grafana/k6:0.52.0

# Patch image references in bundle.yaml then apply:
sed "s|grafana/k6-operator|${ACR}/grafana/k6-operator|g; \
     s|grafana/k6:|${ACR}/grafana/k6:|g" \
  downloads/k6-operator-bundle.yaml | kubectl apply --server-side -f -
```

### Verify K6 Operator

```bash
kubectl get pods -n k6-operator
# Expected: k6-operator-controller-manager-XXXXX  1/1  Running

kubectl get crd | grep k6
# Expected: testruns.k6.io
```

---

## 5. Prometheus + Grafana Installation

Use either the Helm-rendered manifest from Section 3, **or** the hand-crafted manifests:

### Apply manifests in order

```bash
kubectl apply -f manifests/prometheus-stack/01-rbac.yaml
kubectl apply -f manifests/prometheus-stack/02-prometheus-config.yaml
kubectl apply -f manifests/prometheus-stack/03-prometheus-deploy.yaml
kubectl apply -f manifests/prometheus-stack/04-grafana.yaml
```

### Key scrape jobs in the Prometheus config

| Job name              | What it scrapes                              |
|-----------------------|----------------------------------------------|
| `istio-mesh-pods`     | All pods with `prometheus.io/scrape: "true"` — catches Istio sidecar :15020 |
| `istiod`              | Istio control plane (istiod) metrics          |
| `kube-state-metrics`  | Kubernetes object state (HPA, Deployment replicas) |
| `kubernetes-nodes`    | Node-level cAdvisor metrics                  |

### Verify

```bash
kubectl get pods -n monitoring
# Expected:
#   prometheus-XXXXX   1/1  Running
#   grafana-XXXXX      1/1  Running

# Port-forward and test
kubectl port-forward -n monitoring svc/prometheus 9090:9090 &
curl -s 'http://localhost:9090/-/healthy'
# Output: Prometheus Server is Healthy.
```

---

## 6. Demo Node.js CRUD Application

Files are in `manifests/demo-app/`:
- `app.js` — Express CRUD server with `/stress` endpoint
- `package.json` — dependencies
- `Dockerfile` — node:20-alpine image
- `demo-app.yaml` — Deployment, Service, VirtualService, DestinationRule

### Build and push

```bash
ACR_NAME="<your-acr-name>"
IMAGE_TAG="demo-crud-app:1.0.0"

docker build -t ${ACR_NAME}.azurecr.io/${IMAGE_TAG} manifests/demo-app/
az acr login --name ${ACR_NAME}
docker push ${ACR_NAME}.azurecr.io/${IMAGE_TAG}
```

### Update image reference and deploy

```bash
# Replace placeholder image reference
sed -i "s|<YOUR_ACR>.azurecr.io/demo-crud-app:1.0.0|${ACR_NAME}.azurecr.io/${IMAGE_TAG}|g" \
  manifests/demo-app/demo-app.yaml

kubectl apply -f manifests/demo-app/demo-app.yaml
kubectl rollout status deployment/demo-crud-app -n demo-app

# Confirm 2/2 containers (app + istio-proxy sidecar):
kubectl get pods -n demo-app
```

### Available endpoints

| Method | Path          | Description                   |
|--------|---------------|-------------------------------|
| GET    | /health       | Liveness probe                |
| GET    | /ready        | Readiness probe               |
| POST   | /items        | Create item                   |
| GET    | /items        | List all items                |
| GET    | /items/:id    | Get single item               |
| PUT    | /items/:id    | Update item                   |
| DELETE | /items/:id    | Delete item                   |
| GET    | /stress       | CPU-intensive endpoint (50ms busy-wait) |

---

## 7. KEDA Installation

### Option A — Official release manifest (recommended, no Helm)

```bash
KEDA_VERSION="2.16.0"

# Download
curl -sL "https://github.com/kedacore/keda/releases/download/v${KEDA_VERSION}/keda-${KEDA_VERSION}.yaml" \
  -o "downloads/keda-${KEDA_VERSION}.yaml"

# Apply (server-side apply handles large CRD manifests cleanly)
kubectl apply --server-side -f "downloads/keda-${KEDA_VERSION}.yaml"
```

### Option B — Air-gap with private registry

```bash
KEDA_VERSION="2.16.0"
ACR="<your-acr>.azurecr.io"

# Pull images on internet machine:
for img in keda keda-metrics-apiserver keda-admission-webhooks; do
  docker pull ghcr.io/kedacore/${img}:${KEDA_VERSION}
  docker tag  ghcr.io/kedacore/${img}:${KEDA_VERSION} ${ACR}/kedacore/${img}:${KEDA_VERSION}
  docker push ${ACR}/kedacore/${img}:${KEDA_VERSION}
done

# Patch image references in the manifest:
sed -i "s|ghcr.io/kedacore|${ACR}/kedacore|g" "downloads/keda-${KEDA_VERSION}.yaml"
kubectl apply --server-side -f "downloads/keda-${KEDA_VERSION}.yaml"
```

### Verify KEDA

```bash
kubectl get pods -n keda
# Expected:
#   keda-admission-webhooks-XXXXX        1/1  Running
#   keda-operator-XXXXX                  2/2  Running
#   keda-operator-metrics-apiserver-XXXXX 1/1  Running

kubectl get crd | grep keda
# Expected CRDs:
#   clustertriggerauthentications.keda.sh
#   scaledjobs.keda.sh
#   scaledobjects.keda.sh
#   triggerauthentications.keda.sh
```

---

## 8. KEDA ScaledObject

### 8.1 Confirm Istio metrics reach Prometheus first

```bash
kubectl port-forward -n monitoring svc/prometheus 9090:9090 &
# Send some test traffic to the demo app first (see Section 11)

# Then query:
curl -s 'http://localhost:9090/api/v1/query?query=sum(rate(istio_requests_total{destination_workload="demo-crud-app"}[2m]))' \
  | python3 -m json.tool | grep '"value"'
# Should return a numeric result, not empty
```

### 8.2 Apply the ScaledObject

```bash
kubectl apply -f manifests/keda/scaledobject-demo-app.yaml
```

### 8.3 ScaledObject explained

```yaml
# Key parameters in manifests/keda/scaledobject-demo-app.yaml

minReplicaCount: 1       # Never scale below 1 pod
maxReplicaCount: 10      # Hard cap at 10 pods
pollingInterval: 15      # Query Prometheus every 15 seconds
cooldownPeriod:  60      # Wait 60s idle before considering scale-in

# Prometheus trigger:
#   query:     total successful RPS to demo-crud-app
#   threshold: 10 RPS per pod
#   → at 50 RPS total, KEDA targets 5 replicas
#   → at 100 RPS, KEDA targets 10 replicas (capped)

# Scale-up:  stabilize for 30s, add up to 2 pods per 30s window
# Scale-down: stabilize for 120s, remove 1 pod per 60s (slow scale-in)
```

### 8.4 Verify ScaledObject status

```bash
kubectl get scaledobject -n demo-app
# NAME                         SCALETARGETKIND       SCALETARGETNAME  MIN  MAX  TRIGGERS    READY  ACTIVE
# demo-crud-app-scaledobject  apps/v1.Deployment   demo-crud-app    1    10   prometheus  True   False

kubectl describe scaledobject demo-crud-app-scaledobject -n demo-app
# Check: Conditions — Active=True once load starts

# KEDA manages this HPA:
kubectl get hpa -n demo-app
# NAME                                REFERENCE              TARGETS   MINPODS  MAXPODS  REPLICAS
# keda-hpa-demo-crud-app-scaledobject  Deployment/demo-crud  0/10 RPS  1        10       1
```

---

## 9. K6 Performance Test Script

The test script is in `k6-scripts/load-test.js`.

### Load stages

| Stage    | Duration | VUs | Expected Behaviour |
|----------|----------|-----|--------------------|
| Warm-up  | 1 min    | 5   | No scaling (below activation threshold) |
| Ramp-up  | 2 min    | 20  | First scale-out event (~2 pods) |
| Peak     | 3 min    | 50  | Scale to ~5 pods, sustained load |
| Step-down| 2 min    | 20  | KEDA stabilizes, may scale down 1 pod |
| Wind-down| 2 min    | 5   | Scale-in begins after cooldown |
| Cool-off | 1 min    | 0   | Final scale-in back to 1 pod |

### Create ConfigMap from script file

```bash
kubectl create configmap demo-load-test-script \
  --from-file=load-test.js=k6-scripts/load-test.js \
  --namespace k6-operator \
  --dry-run=client -o yaml | kubectl apply -f -
```

### Run the test

```bash
kubectl apply -f manifests/k6-operator/k6-testrun.yaml

# Watch test progress:
kubectl get testrun -n k6-operator -w

# Follow runner logs:
kubectl logs -n k6-operator -l k6-job=demo-load-test-run -f --max-log-requests=10

# Watch scaling happen in real time (in another terminal):
watch -n 5 "kubectl get pods,hpa -n demo-app"
```

### Stop/delete the test

```bash
kubectl delete testrun demo-load-test-run -n k6-operator
```

---

## 10. Grafana Dashboard

### 10.1 Access Grafana

```bash
# Get the external IP of the Grafana LoadBalancer:
kubectl get svc grafana -n monitoring
# NAME     TYPE           CLUSTER-IP   EXTERNAL-IP      PORT(S)
# grafana  LoadBalancer   10.0.x.x     <EXTERNAL_IP>    3000:xxxxx/TCP

# Open in browser: http://<EXTERNAL_IP>:3000
# Login: admin / admin123

# Or port-forward if LoadBalancer IP is not available:
kubectl port-forward -n monitoring svc/grafana 3000:3000
# Open: http://localhost:3000
```

### 10.2 Import the dashboard

1. In Grafana, go to **Dashboards → Import**
2. Click **Upload JSON file**
3. Select `manifests/grafana/dashboard.json`
4. Select the **Prometheus** data source
5. Click **Import**

### 10.3 Dashboard panels

| Panel | What it shows |
|-------|---------------|
| Istio — Total Request Rate (RPS) | Per-response-code RPS to demo-crud-app, sourced from Istio sidecar metrics |
| Istio — Request Latency Percentiles | p50 / p95 / p99 in milliseconds |
| KEDA Trigger — RPS vs Scale Threshold | Actual trigger metric vs per-replica threshold line |
| HPA — Desired vs Current vs Max Replicas | HPA decision timeline, shows scale-out/in events |
| Running Pods (stat) | Instant pod count with colour thresholds |
| Current RPS (stat) | Real-time requests per second |
| 5xx Error Rate (stat) | Red when error rate > 5% |
| p95 Latency (stat) | Red when > 500ms |
| Pod Scale Timeline | All replica states over time — the main scaling story |
| Istio — Requests by HTTP Method | POST/GET/PUT/DELETE breakdown |
| K6 — Virtual Users Active | VU count and total request counter from K6 |

---

## 11. Running the Demo End-to-End

### Recommended sequence

```bash
# Terminal 1 — watch scaling
watch -n 5 "echo '── PODS ──'; kubectl get pods -n demo-app; \
            echo '── HPA ──';  kubectl get hpa -n demo-app; \
            echo '── SCALEDOBJECT ──'; kubectl get scaledobject -n demo-app"

# Terminal 2 — watch Prometheus metric value (KEDA trigger)
kubectl port-forward -n monitoring svc/prometheus 9090:9090 &
watch -n 10 "curl -s 'http://localhost:9090/api/v1/query?query=sum(rate(istio_requests_total{destination_workload=\"demo-crud-app\"}[1m]))' | python3 -c 'import json,sys; d=json.load(sys.stdin); print(\"RPS:\", d[\"data\"][\"result\"][0][\"value\"][1] if d[\"data\"][\"result\"] else \"0\")'"

# Terminal 3 — run the load test
kubectl apply -f manifests/k6-operator/k6-testrun.yaml
kubectl logs -n k6-operator -l k6-job=demo-load-test-run -f --max-log-requests=6

# Browser — Grafana dashboard (auto-refreshes every 10s)
```

### Quick manual trigger (no K6 needed)

```bash
kubectl port-forward -n demo-app svc/demo-crud-app 8080:80 &

# Flood with 200 concurrent requests
for i in $(seq 1 200); do
  curl -s -X POST http://localhost:8080/items \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"item$i\",\"value\":$i}" &
done
wait
echo "Done. Check pods:"
kubectl get pods -n demo-app
```

---

## 12. Validation Checklist

```bash
# ✅ All components Running
kubectl get pods -n monitoring   | grep -v Running && echo "FAIL" || echo "PASS: monitoring"
kubectl get pods -n keda         | grep -v Running && echo "FAIL" || echo "PASS: keda"
kubectl get pods -n k6-operator  | grep -v Running && echo "FAIL" || echo "PASS: k6-operator"
kubectl get pods -n demo-app     | grep -v Running && echo "FAIL" || echo "PASS: demo-app"

# ✅ Demo app has Istio sidecar (2/2 containers)
kubectl get pods -n demo-app -o custom-columns='NAME:.metadata.name,CONTAINERS:.spec.containers[*].name'
# Should show: demo-crud-app-XXXXX   demo-crud-app,istio-proxy

# ✅ Istio metrics visible in Prometheus (after sending some traffic)
curl -s 'http://localhost:9090/api/v1/label/__name__/values' \
  | python3 -c "import json,sys; names=json.load(sys.stdin)['data']; \
    istio=[n for n in names if 'istio' in n]; print(f'Istio metrics: {len(istio)}')"
# Should be > 0

# ✅ KEDA ScaledObject healthy
kubectl get scaledobject -n demo-app -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}'
# Should output: True

# ✅ HPA created by KEDA
kubectl get hpa -n demo-app
# Should show: keda-hpa-demo-crud-app-scaledobject

# ✅ Scaling works under load
# Run load test then check: kubectl get pods -n demo-app  (should be > 1)
```

---

## 13. Teardown

```bash
# 1. Stop load test
kubectl delete testrun demo-load-test-run -n k6-operator --ignore-not-found

# 2. Remove ScaledObject (KEDA will delete the HPA it manages)
kubectl delete -f manifests/keda/scaledobject-demo-app.yaml

# 3. Remove demo app
kubectl delete -f manifests/demo-app/demo-app.yaml

# 4. Remove KEDA
kubectl delete --server-side -f downloads/keda-2.16.0.yaml

# 5. Remove K6 Operator
kubectl delete --server-side -f downloads/k6-operator-bundle.yaml

# 6. Remove Prometheus / Grafana
kubectl delete -f manifests/prometheus-stack/04-grafana.yaml
kubectl delete -f manifests/prometheus-stack/03-prometheus-deploy.yaml
kubectl delete -f manifests/prometheus-stack/02-prometheus-config.yaml
kubectl delete -f manifests/prometheus-stack/01-rbac.yaml

# 7. Remove namespaces
kubectl delete namespace demo-app keda k6-operator monitoring
```

---

## 14. Appendix: Key Prometheus Queries

| Purpose | PromQL |
|---------|--------|
| Total RPS to demo-app | `sum(rate(istio_requests_total{destination_workload="demo-crud-app"}[1m]))` |
| RPS per running pod | `sum(rate(istio_requests_total{destination_workload="demo-crud-app"}[1m])) / count(kube_pod_status_phase{namespace="demo-app",pod=~"demo-crud-app.*",phase="Running"})` |
| 5xx error rate | `sum(rate(istio_requests_total{destination_workload="demo-crud-app",response_code=~"5.."}[1m]))` |
| p95 latency (ms) | `histogram_quantile(0.95, sum(rate(istio_request_duration_milliseconds_bucket{destination_workload="demo-crud-app"}[1m])) by (le))` |
| HPA desired replicas | `kube_horizontalpodautoscaler_status_desired_replicas{horizontalpodautoscaler=~"keda-hpa-demo-crud.*"}` |
| HPA current replicas | `kube_horizontalpodautoscaler_status_current_replicas{horizontalpodautoscaler=~"keda-hpa-demo-crud.*"}` |
| Active KEDA ScaledObject | `kube_horizontalpodautoscaler_spec_max_replicas{horizontalpodautoscaler=~"keda-hpa-demo-crud.*"}` |
| Replica change events | `changes(kube_deployment_status_replicas{namespace="demo-app",deployment="demo-crud-app"}[5m])` |
| K6 active VUs | `k6_vus` |
| K6 HTTP request rate | `rate(k6_http_reqs_total[1m])` |

---

*Document version: 1.0 — April 2026*
*Stack versions: KEDA 2.16.0 · Prometheus 2.52.0 · Grafana 11.1.0 · K6 Operator 0.0.17 · Node.js 20*
