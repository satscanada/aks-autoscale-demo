#!/usr/bin/env bash
# =============================================================================
# AKS Autoscaling Demo — Master Install Script
# Components: Istio (pre-installed), K6 Operator, Prometheus+Grafana,
#             Demo NodeJS App, KEDA, ScaledObject
# =============================================================================
set -euo pipefail

# ── Configuration — edit these ───────────────────────────────────────────────
ACR_NAME="${ACR_NAME:-<YOUR_ACR_NAME>}"
IMAGE_TAG="${IMAGE_TAG:-demo-crud-app:1.0.0}"
KEDA_VERSION="${KEDA_VERSION:-2.16.0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()    { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
section() { echo -e "\n${GREEN}══════════════════════════════════════════${NC}"; \
            echo -e "${GREEN}  $*${NC}"; \
            echo -e "${GREEN}══════════════════════════════════════════${NC}"; }

# ── Pre-flight checks ─────────────────────────────────────────────────────────
section "Pre-flight checks"
kubectl cluster-info >/dev/null 2>&1 || error "kubectl not connected to cluster"
kubectl get pods -n istio-system >/dev/null 2>&1  || error "Istio not installed — install it first"
info "Cluster and Istio OK"

# ── Step 1: Create namespaces ─────────────────────────────────────────────────
section "Step 1: Namespaces"
for ns in monitoring keda k6-operator demo-app; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
done
kubectl label namespace demo-app istio-injection=enabled --overwrite
info "Namespaces ready, Istio injection enabled for demo-app"

# ── Step 2: K6 Operator ──────────────────────────────────────────────────────
section "Step 2: K6 Operator"
K6_BUNDLE="$SCRIPT_DIR/downloads/k6-operator-bundle.yaml"
if [[ ! -f "$K6_BUNDLE" ]]; then
  info "Downloading K6 Operator bundle..."
  mkdir -p "$SCRIPT_DIR/downloads"
  curl -sL https://raw.githubusercontent.com/grafana/k6-operator/main/bundle.yaml \
    -o "$K6_BUNDLE"
fi
kubectl apply --server-side -f "$K6_BUNDLE"
info "K6 Operator applied"

# ── Step 3: Prometheus + Grafana ─────────────────────────────────────────────
section "Step 3: Prometheus + Grafana"
kubectl apply -f "$SCRIPT_DIR/manifests/prometheus-stack/01-rbac.yaml"
kubectl apply -f "$SCRIPT_DIR/manifests/prometheus-stack/02-prometheus-config.yaml"
kubectl apply -f "$SCRIPT_DIR/manifests/prometheus-stack/03-prometheus-deploy.yaml"
kubectl apply -f "$SCRIPT_DIR/manifests/prometheus-stack/04-grafana.yaml"
info "Prometheus and Grafana applied"

# ── Step 4: Build and push demo app ──────────────────────────────────────────
section "Step 4: Demo App — Build & Push"
if [[ "$ACR_NAME" == "<YOUR_ACR_NAME>" ]]; then
  warn "ACR_NAME not set — skipping image build. Set ACR_NAME env var and re-run."
else
  info "Building image: ${ACR_NAME}.azurecr.io/${IMAGE_TAG}"
  docker build -t "${ACR_NAME}.azurecr.io/${IMAGE_TAG}" "$SCRIPT_DIR/manifests/demo-app/"
  az acr login --name "$ACR_NAME"
  docker push "${ACR_NAME}.azurecr.io/${IMAGE_TAG}"
  # Patch image in manifest
  sed -i "s|<YOUR_ACR>.azurecr.io/demo-crud-app:1.0.0|${ACR_NAME}.azurecr.io/${IMAGE_TAG}|g" \
    "$SCRIPT_DIR/manifests/demo-app/demo-app.yaml"
fi

# ── Step 5: Deploy demo app ───────────────────────────────────────────────────
section "Step 5: Deploy Demo App"
kubectl apply -f "$SCRIPT_DIR/manifests/demo-app/demo-app.yaml"
info "Demo app deployed — waiting for rollout..."
kubectl rollout status deployment/demo-crud-app -n demo-app --timeout=120s
kubectl get pods -n demo-app

# ── Step 6: KEDA ─────────────────────────────────────────────────────────────
section "Step 6: KEDA"
KEDA_YAML="$SCRIPT_DIR/downloads/keda-${KEDA_VERSION}.yaml"
if [[ ! -f "$KEDA_YAML" ]]; then
  info "Downloading KEDA ${KEDA_VERSION} manifest..."
  mkdir -p "$SCRIPT_DIR/downloads"
  curl -sL "https://github.com/kedacore/keda/releases/download/v${KEDA_VERSION}/keda-${KEDA_VERSION}.yaml" \
    -o "$KEDA_YAML"
fi
kubectl apply --server-side -f "$KEDA_YAML"
info "KEDA applied — waiting for pods..."
kubectl rollout status deployment/keda-operator -n keda --timeout=120s
kubectl get pods -n keda

# ── Step 7: KEDA ScaledObject ─────────────────────────────────────────────────
section "Step 7: KEDA ScaledObject"
info "Waiting 30s for Prometheus to scrape initial metrics..."
sleep 30
kubectl apply -f "$SCRIPT_DIR/manifests/keda/scaledobject-demo-app.yaml"
info "ScaledObject applied"
kubectl get scaledobject -n demo-app
kubectl get hpa -n demo-app

# ── Step 8: K6 ConfigMap + TestRun ───────────────────────────────────────────
section "Step 8: K6 Test Setup"
kubectl create configmap demo-load-test-script \
  --from-file=load-test.js="$SCRIPT_DIR/k6-scripts/load-test.js" \
  --namespace k6-operator \
  --dry-run=client -o yaml | kubectl apply -f -
info "K6 script ConfigMap created"

# ── Step 9: Grafana Dashboard import hint ────────────────────────────────────
section "Step 9: Grafana"
GRAFANA_IP=""
info "Waiting for Grafana LoadBalancer IP..."
for i in $(seq 1 12); do
  GRAFANA_IP=$(kubectl get svc grafana -n monitoring -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [[ -n "$GRAFANA_IP" ]] && break
  sleep 10
done

if [[ -n "$GRAFANA_IP" ]]; then
  info "Grafana available at: http://${GRAFANA_IP}:3000  (admin/admin123)"
  info "Import dashboard: Dashboards → Import → Upload JSON → manifests/grafana/dashboard.json"
else
  warn "LoadBalancer IP not ready yet. Run: kubectl get svc grafana -n monitoring"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
section "Install Complete — Summary"
echo ""
echo "  Namespaces:"
kubectl get pods -n monitoring   --no-headers | awk '{print "  monitoring   | " $1 " | " $3}'
kubectl get pods -n keda         --no-headers | awk '{print "  keda         | " $1 " | " $3}'
kubectl get pods -n k6-operator  --no-headers | awk '{print "  k6-operator  | " $1 " | " $3}'
kubectl get pods -n demo-app     --no-headers | awk '{print "  demo-app     | " $1 " | " $3}'
echo ""
echo "  Next steps:"
echo "  1. Import manifests/grafana/dashboard.json into Grafana"
echo "  2. Run the load test:"
echo "     kubectl apply -f manifests/k6-operator/k6-testrun.yaml"
echo "  3. Watch scaling:"
echo "     watch kubectl get pods,hpa -n demo-app"
echo ""
