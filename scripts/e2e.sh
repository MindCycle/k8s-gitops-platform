#!/usr/bin/env bash
# End-to-end check on a running cluster (kind in CI): install Kyverno and this repo's
# policies, deploy the chart into a restricted namespace, call /health, then prove the
# controls refuse what they should. Needs kubectl and helm on PATH.
set -euo pipefail

KYVERNO_CHART_VERSION="${KYVERNO_CHART_VERSION:-3.10.0}"
root="$(cd "$(dirname "$0")/.." && pwd)"
ns=inventory-dev
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "--- Kyverno ${KYVERNO_CHART_VERSION}"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno \
  --version "$KYVERNO_CHART_VERSION" -n kyverno --create-namespace --wait --timeout 5m \
  --set admissionController.replicas=1 --set backgroundController.enabled=false \
  --set cleanupController.enabled=false --set reportsController.enabled=false >/dev/null 2>&1

echo "--- Policies"
kubectl apply -k "$root/policies"
kubectl wait --for=jsonpath='{.status.conditionStatus.ready}'=true imagevalidatingpolicy/require-signed-images --timeout=2m

echo "--- Workload namespace (Pod Security 'restricted' + policies)"
kubectl apply -f "$root/scripts/workload-namespace.yaml"

echo "--- Deploy the chart (signed image, pinned by digest)"
helm upgrade --install inventory "$root/charts/inventory-api" -n "$ns" \
  -f "$root/charts/inventory-api/values-dev.yaml" --wait --timeout 5m
kubectl -n "$ns" rollout status deploy/inventory-inventory-api --timeout=2m
pass "signed image admitted and rolled out"

image=$(kubectl -n "$ns" get pod -l app.kubernetes.io/name=inventory-api -o jsonpath='{.items[0].spec.containers[0].image}')
[[ "$image" == *@sha256:* ]] && pass "running image is pinned by digest ($image)" || fail "image not pinned: $image"

echo "--- Call /health through the Service"
kubectl -n "$ns" port-forward svc/inventory-inventory-api 18080:80 >/dev/null 2>&1 &
pf=$!
trap 'kill $pf 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do
  if body=$(curl -fsS http://127.0.0.1:18080/health 2>/dev/null); then break; fi
  sleep 1
done
[[ "${body:-}" == "Healthy" ]] && pass "/health returned Healthy" || fail "/health returned '${body:-nothing}'"

echo "--- Controls refuse what they should"
expect_denied() {
  local what=$1; shift
  if out=$("$@" 2>&1); then
    fail "$what was admitted: $out"
  else
    pass "$what was refused: $(echo "$out" | tr '\n' ' ' | cut -c1-160)"
  fi
}
expect_denied "an image from another registry" \
  kubectl -n "$ns" run other-registry --image=docker.io/library/nginx:1.29 --restart=Never \
  --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":101,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"c","image":"docker.io/library/nginx:1.29","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
# A tag-less (or :latest) reference to our own registry is still safe: Kyverno verifies
# the signature and rewrites the reference to the verified digest before the built-in
# tag rule runs, so the pod can only ever run the signed image.
safe='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1654,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"c","image":"ghcr.io/mindcycle/secure-delivery-pipeline","securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}}]}}'
kubectl -n "$ns" run no-tag --image=ghcr.io/mindcycle/secure-delivery-pipeline --restart=Never --overrides="$safe" >/dev/null
pinned=$(kubectl -n "$ns" get pod no-tag -o jsonpath='{.spec.containers[0].image}')
kubectl -n "$ns" delete pod no-tag --wait=false >/dev/null
[[ "$pinned" == *@sha256:* ]] && pass "a tag-less image was pinned to its verified digest ($pinned)" || fail "tag-less image not pinned: $pinned"

expect_denied "a pod that may run as root" \
  kubectl -n "$ns" run root-pod --image=ghcr.io/mindcycle/secure-delivery-pipeline:1.0.0 --restart=Never
expect_denied "a privileged pod" \
  kubectl -n "$ns" run privileged --image=ghcr.io/mindcycle/secure-delivery-pipeline:1.0.0 --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"c","image":"ghcr.io/mindcycle/secure-delivery-pipeline:1.0.0","securityContext":{"privileged":true}}]}}'

echo "--- The signature check really checks the signer"
kubectl apply -f "$root/scripts/fixtures/canary-wrong-signer.yaml" >/dev/null
kubectl wait --for=jsonpath='{.status.conditionStatus.ready}'=true imagevalidatingpolicy/canary-wrong-signer --timeout=2m >/dev/null
expect_denied "the signed image under a policy that trusts a different signer" \
  kubectl -n signature-canary run canary --image=ghcr.io/mindcycle/secure-delivery-pipeline:1.0.0 --restart=Never --overrides="$safe"
kubectl delete -f "$root/scripts/fixtures/canary-wrong-signer.yaml" --wait=false >/dev/null

echo "All end-to-end checks passed."
