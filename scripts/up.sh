#!/usr/bin/env bash
# Local platform on kind: Argo CD, then everything else from this repo by GitOps.
# Needs docker, kind, kubectl and helm.
set -euo pipefail

CLUSTER="${CLUSTER:-platform}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.12}"
root="$(cd "$(dirname "$0")/.." && pwd)"

if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --name "$CLUSTER" --wait 120s
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null

echo "--- Argo CD ${ARGOCD_CHART_VERSION}"
helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version "$ARGOCD_CHART_VERSION" -n argocd --create-namespace --wait --timeout 10m \
  --set dex.enabled=false --set notifications.enabled=false

echo "--- Grafana admin secret (random password, never in git)"
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  kubectl -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
fi

echo "--- Projects and the root app"
kubectl apply -f "$root/gitops/bootstrap/projects.yaml"
kubectl apply -f "$root/gitops/bootstrap/root.yaml"

cat <<'MSG'

Argo CD is syncing the platform from GitHub. Watch it:
  kubectl -n argocd get applications -w

Argo CD UI:  kubectl -n argocd port-forward svc/argocd-server 8443:443   (https://localhost:8443)
  user: admin   password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
Grafana:     kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80   (http://localhost:3000)
  user: admin   password: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
API:         kubectl -n inventory-dev port-forward svc/inventory-inventory-api 8080:80 && curl localhost:8080/health
Remove:      kind delete cluster --name platform
MSG
