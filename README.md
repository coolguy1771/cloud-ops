# cloud-ops

Kubernetes GitOps for a Talos cluster on Hetzner Cloud, managed with Flux and bootstrapped via Helmfile.

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│  Hetzner Cloud (Terraform)                                      │
│  Network, servers, load balancers, firewalls                    │
└────────────────────────────┬────────────────────────────────────┘
                             │
┌────────────────────────────▼────────────────────────────────────┐
│  Talos Linux (Omni)                                             │
│  kube-proxy disabled · KubePrism :7445 · CNI none (Flux)        │
└────────────────────────────┬────────────────────────────────────┘
                             │
┌────────────────────────────▼────────────────────────────────────┐
│  Cilium 1.20 (full KPR)                                         │
│  VXLAN tunnel · socketLB · Hubble                               │
└────────────┬───────────────────────────────┬────────────────────┘
             │                               │
┌────────────▼────────────┐    ┌─────────────▼────────────────────┐
│  CiliumNetworkPolicies  │    │  Envoy Gateway (ingress)         │
│  port + identity scoped │    │  external-dns · Cloudflare proxy │
└─────────────────────────┘    └──────────────────────────────────┘
```

| Layer | Components |
|-------|------------|
| Infrastructure | Terraform (`infrastructure/terraform`) — Hetzner Cloud + Omni cluster |
| Bootstrap | Helmfile (`bootstrap/helmfile`) installs CRDs and core platform charts before Flux takes over |
| GitOps | Flux Operator + FluxInstance sync `kubernetes/flux/cluster` |
| Networking | Cilium KPR + network policies, Envoy Gateway ingress |
| Secrets | External Secrets Operator + 1Password Connect |
| Observability | Grafana Operator, Mimir, Loki |
| CI/CD | GitHub Actions (flux-local, renovate) + ARC v2 self-hosted runners |

## Repository layout

```
.
├── bootstrap/              # Helmfile bootstrap (CRDs + platform charts); see bootstrap/README.md
├── infrastructure/
│   ├── omni/               # Talos config patches (applied by Terraform)
│   └── terraform/          # Hetzner Cloud + Omni cluster (single apply)
├── kubernetes/
│   ├── apps/               # Application namespaces (Flux Kustomizations)
│   ├── components/         # Shared Kustomize components
│   └── flux/cluster/       # Root Flux Kustomization entrypoint
└── .github/workflows/      # CI pipelines
```

## Prerequisites

- [Terraform](https://www.terraform.io/) >= 1.5
- [Helm](https://helm.sh/) >= 3.14 and [Helmfile](https://github.com/helmfile/helmfile)
- [talosctl](https://www.talos.dev/) and [omnictl](https://omni.siderolabs.com/)
- [flux](https://fluxcd.io/) CLI (optional, for local validation)
- 1Password Connect credentials and a GitHub App for automation

## Getting started

### 1. Provision infrastructure and configure Omni

Remote state and applies use **HCP Terraform VCS** (`coolguy1771` / `cloud-ops`,
working directory `infrastructure/terraform`). Speculative plans run on PRs;
merges to `main` auto-apply. Worker MachineClasses live under
`infrastructure/omni/workers/` and are applied with `omnictl` (see that README)
before the first apply that manages fsn1 workers.

```bash
cd infrastructure/terraform
# Local CLI against the same workspace (optional)
terraform init
terraform plan
```

See `infrastructure/omni/README.md` for import steps if migrating an existing
cluster. GitHub Actions only validates (fmt/tflint/trivy); it does not apply.

### 2. Bootstrap the cluster

```bash
just bootstrap cluster
```

Helmfile installs Cilium, cert-manager, external-secrets, 1Password Connect, and
Flux. Chart versions and values are read from `kubernetes/apps/` (same sources
Flux uses). See [bootstrap/README.md](bootstrap/README.md).

### 3. Verify GitOps reconciliation

```bash
flux get kustomizations -A
flux get helmreleases -A
```

Key namespaces to check:

- `kube-system/cilium` — KPR healthz on `:10256`
- `network` — `envoy-gateway` controller and `envoy-external` proxies running; `kubectl -n network get gateway envoy-external` is `Programmed`
- `actions-runner-system` — ARC controller and `cloud-ops-runner` scale set

## Ingress (Envoy Gateway)

Envoy Gateway (`kubernetes/apps/network/envoy-gateway/`) runs one Gateway, `envoy-external`, reachable only through a Cloudflare Tunnel (`network/cloudflare-tunnel`; no public load balancer), serving `*.cloud.witl.xyz` (Authentik on its own `https-auth` listener).

- TLS 1.3 only with post-quantum key exchange (`X25519MLKEM768`, `MLKEM1024`) — `config/clienttrafficpolicy.yaml`.
- The Gateway's SecurityPolicy denies by default: every HTTPRoute needs its own `securitypolicy.yaml` beside it (JWT + scope rules for Mimir/Loki/Tempo, OIDC for Hubble, explicit allow for apps that authenticate themselves).
- Cloudflare-aware real client IP via a Lua EnvoyExtensionPolicy.

To expose an app: add an HTTPRoute with `parentRefs: [{name: envoy-external, namespace: network, sectionName: https}]`, a SecurityPolicy targeting it, and allow the proxies (`app.kubernetes.io/name: envoy`, `app.kubernetes.io/component: proxy` in `network`) to the backend port in the namespace's CiliumNetworkPolicy.

## Cilium kube-proxy replacement

Cilium is configured for full KPR as the sole CNI:

| Setting | Value | Purpose |
|---------|-------|---------|
| `kubeProxyReplacement` | `true` | Replace kube-proxy entirely |
| `socketLB.hostNamespaceOnly` | `false` | Socket-level service load balancing in every pod |
| `cni.exclusive` | `true` | Cilium is the only CNI; foreign CNI configs are removed |
| `bpf.masquerade` | `true` | eBPF masquerading instead of iptables |
| `envoy.enabled` | `true` | L7 network policy and Hubble L7 visibility |
| `k8sServiceHost` / `k8sServicePort` | `127.0.0.1:7445` | Route API traffic through KubePrism |

## GitHub Actions runners

Self-hosted runners use [Actions Runner Controller v2](https://github.com/actions/actions-runner-controller) (`gha-runner-scale-set`).

| Resource | Details |
|----------|---------|
| Scale set | `cloud-ops-runner` (0–3 runners) |
| Runner image | `ghcr.io/home-operations/actions-runner` |
| Storage | `hcloud-volumes` (25 Gi work volume) |
| Secrets | 1Password item `actions-runner` via External Secrets |

### Required secrets

| Secret | Used by |
|--------|---------|
| `BOT_APP_ID` / `BOT_APP_PRIVATE_KEY` | Renovate, flux-local, Tag workflows |
| 1Password Connect (`actions-runner` item) | Runner GitHub App credentials |

## CI/CD workflows

| Workflow | Trigger | Purpose |
|----------|---------|---------|
| `flux-local.yaml` | PR to `main` | Validate and diff Kubernetes manifests |
| `renovate.yaml` | Hourly cron, push, manual | Dependency updates |
| `tag.yaml` | Monthly cron, manual | Create `YYYY.M.patch` release tags |
| `label-sync.yaml` | Daily cron, push | Sync GitHub labels from `.github/labels.yaml` |

## Local development

Validate manifests before pushing:

```bash
# Build a specific Flux Kustomization locally
just kube render-local-ks flux-system cluster-apps

# Run flux-local test (same as CI)
docker run --rm -v "$(pwd):/github/workspace" \
  -e GITHUB_TOKEN ghcr.io/allenporter/flux-local:v8.0.1 \
  test --all-namespaces --enable-helm \
  --path /github/workspace/kubernetes/flux/cluster --verbose
```

## Upgrading

Renovate opens PRs for Helm chart and container image updates. Platform upgrades (Talos, Kubernetes) are set in `infrastructure/terraform/terraform.tfvars` (`talos_version`, `kubernetes_version`).

When upgrading Envoy Gateway, bump the chart `tag` in `kubernetes/apps/network/envoy-gateway/app/ocirepository.yaml`, the dashboard URLs in `grafanadashboard.yaml`, and `envoy-gateway-crds` in `bootstrap/helmfile/crds.yaml` together.

## License

See repository license file if present.
