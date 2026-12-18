# k8s-gitops-platform

A small Kubernetes platform, run by GitOps, that only runs images it can prove were built by
a known release workflow. It deploys the signed API from
[secure-delivery-pipeline](https://github.com/MindCycle/secure-delivery-pipeline) and
tests every control on a throwaway [kind](https://kind.sigs.k8s.io/) cluster in CI. It needs
no cloud account and costs nothing to run.

```
 secure-delivery-pipeline                         this repo (main)
 ┌──────────────────────────┐                     ┌──────────────────────────────┐
 │ release.yml on a v* tag  │                     │ gitops/apps/*.yaml           │
 │  build → push to GHCR    │                     │ charts/inventory-api         │
 │  cosign keyless signing  │                     │ policies/                    │
 │  SLSA provenance         │                     └──────────────┬───────────────┘
 └────────────┬─────────────┘                                    │ watched by
              │ ghcr.io/mindcycle/...@sha256                     ▼
              │                        ┌──────────────────── kind cluster ───────────────────┐
              │                        │ Argo CD (app of apps)                                │
              │                        │   ├─ kyverno            (wave -2)                    │
              │                        │   ├─ policies           (wave -1)                    │
              │                        │   ├─ monitoring         kube-prometheus-stack        │
              └───────── pulled by ───▶│   ├─ inventory-dev      Helm chart, values-dev       │
                                       │   └─ inventory-prod     Helm chart, values-prod      │
                                       │                                                      │
                                       │ admission: Kyverno signature check → digest pinning  │
                                       │            ValidatingAdmissionPolicy (registry, tag) │
                                       │            Pod Security Admission "restricted"       │
                                       └──────────────────────────────────────────────────────┘
```

## Controls and how each one is tested

Every row below has a check in [`scripts/e2e.sh`](scripts/e2e.sh), which CI runs on every
push.

| Control | Where | Test in CI |
| --- | --- | --- |
| Only images signed by the release workflow of `secure-delivery-pipeline`, on a `vX.Y.Z` tag, are admitted (Sigstore keyless: Fulcio issuer + workflow identity, Rekor log) | [`policies/require-signed-images.yaml`](policies/require-signed-images.yaml) (Kyverno `ImageValidatingPolicy`) | The signed image is admitted, rolls out and answers `/health` |
| The signer check is real, not a pass-through | same | A canary policy that expects a different workflow ref refuses the same signed image |
| Admitted images run by digest, so a moved tag can't change what runs | Kyverno `mutateDigest` | The running pod's image is `...@sha256:...`. An image given without a tag is pinned to its verified digest |
| Images come only from `ghcr.io/mindcycle/`, and never as `:latest` | [`policies/restrict-images.yaml`](policies/restrict-images.yaml) (built-in `ValidatingAdmissionPolicy`, CEL) | An image from another registry is refused |
| No root, no privilege, no extra capabilities | Pod Security Admission `restricted` on workload namespaces | A root pod and a privileged pod are both refused |
| The workload itself is locked down | [`charts/inventory-api`](charts/inventory-api) | Non-root UID 1654, read-only root filesystem, all capabilities dropped, `RuntimeDefault` seccomp, no service-account token, NetworkPolicy (ingress on 8080, egress to DNS only) |
| Availability | chart, prod values | 2–5 replicas (HPA at 70% CPU), PodDisruptionBudget, readiness and liveness probes |
| Teams can't widen their own access | [`gitops/bootstrap/projects.yaml`](gitops/bootstrap/projects.yaml) | The `apps` Argo CD project may only deploy this repo to `inventory-*` namespaces and may create no cluster resource except Namespaces |
| Git is the source of truth | Argo CD automated sync with prune and self-heal | The `gitops` CI job installs Argo CD, points the dev app at the pushed commit and waits for it to be Synced and Healthy |

## CI

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) has three jobs. Every action is
pinned to a commit SHA, and Dependabot keeps actions and Helm charts current.

- **lint**: `helm lint --strict` for dev and prod values, then
  [kubeconform](https://github.com/yannh/kubeconform) (downloaded with a checksum check)
  validates the rendered chart, the policies and every Argo CD manifest against Kubernetes
  and CRD schemas.
- **e2e**: a kind cluster, Kyverno, the policies and the chart, then every check in the
  table above.
- **gitops**: a kind cluster with Argo CD, which deploys the chart from this repo at the
  pushed commit through the restricted `apps` project.

## Run it yourself

You need Docker, [kind](https://kind.sigs.k8s.io/), kubectl and Helm.

```bash
# The full platform: Argo CD syncs Kyverno, policies, monitoring and the API from GitHub
bash scripts/up.sh

# Or only the admission checks, on any cluster your kubectl points at
kind create cluster --name e2e
bash scripts/e2e.sh
```

`up.sh` prints how to open Argo CD, Grafana and the API. Grafana's admin password is random
and lives in a Secret, never in Git. Remove everything with `kind delete cluster --name platform`.

## Things worth knowing

- **Signature checks need the internet.** Kyverno fetches the signature from GHCR and
  checks it against the public Sigstore services. The first check can take several seconds,
  so the policy's webhook timeout is 30 seconds (the default is 10). On an offline cluster
  you would mirror the image and the Sigstore trust root.
- **An image without a tag is not refused; it is pinned.** Kyverno resolves it, verifies the
  signature and rewrites it to `@sha256:...` before the registry rule sees it. What runs is
  still exactly the signed image, and the test asserts that.
- **The prod app is a second namespace on the same cluster.** In real use it would point at
  a separate cluster. The Argo CD `Application` would change only in its destination.
- **kind is not production.** No ingress, no external secrets store, and etcd and the
  control-plane scrape targets are switched off in kube-prometheus-stack because kind does
  not expose them.

## Built with

Kubernetes 1.37 on kind · Kyverno 1.20 · Argo CD 3.6 · kube-prometheus-stack · Helm ·
Sigstore cosign (keyless) · GitHub Actions

## What's next

- Progressive delivery with Argo Rollouts: a canary step gated on an error-rate query to
  Prometheus.
- Alert rules and a dashboard for the API, shipped with the chart.
- Kyverno policy reports surfaced in Grafana.

## License

[MIT](LICENSE)
