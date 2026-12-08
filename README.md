---
 
# Problem Statement 2: monitoring scripts
 
Two of the four objectives, in `scripts/`:
 
| Objective | Script | Language |
|---|---|---|
| 1. System Health Monitoring | [`scripts/system_health.sh`](scripts/system_health.sh) | Bash |
| 4. Application Health Checker | [`scripts/app_health_check.py`](scripts/app_health_check.py) | Python 3.8+ (standard library only) |
 
Both scripts write to the console and to a log file, include the timezone in every timestamp, and use the same exit codes, so cron, CI or another monitor can act on the result without parsing text:



# Problem Statement 1: Wisecow on Kubernetes: containerised, TLS-secured, GitOps-deployed

> **Fork notice:** This repository is a fork of [nyrahul/wisecow](https://github.com/nyrahul/wisecow) by Rahul Jadhav, licensed under Apache-2.0. The application (`wisecow.sh`) is the original author's work. This fork adds containerisation, Kubernetes manifests, CI/CD and TLS for the **AccuKnox DevOps Trainee** assignment (Problem Statement 1).

## What is Wisecow?

Wisecow is a tiny web server written in Bash. Each HTTP request gets a random quote from `fortune`, drawn as ASCII art by `cowsay`, and the server listens on port **4499**. It's built from a `netcat` loop and a named pipe (FIFO):

```
cat response | nc -lN 4499 | handleRequest
```

1. `nc` listens on the port and passes the client's request to `handleRequest`.
2. `handleRequest` runs `fortune | cowsay` and writes an HTTP response into the FIFO `response`.
3. `cat` feeds that response back into nc, which sends it to the client.
4. `-N` closes the socket when the response is finished.

The server handles **one connection at a time** (it is single-threaded), and it creates the FIFO in its working directory. Both facts shape the design choices below.

## What this repo delivers

| Requirement | Implementation |
|---|---|
| Dockerization | `Dockerfile`: Ubuntu 22.04, non-root UID 10001, `tini` as PID 1, allowlist `.dockerignore` |
| Kubernetes deployment | `k8s/`: namespace with Pod Security `restricted`, hardened Deployment (2 replicas, TCP probes, read-only root filesystem), ClusterIP Service |
| CI: build and push on every commit | `.github/workflows/ci-cd.yaml`: multi-arch image (amd64 + arm64) pushed to **GHCR**, tagged with the commit SHA and `latest` |
| CD challenge: auto-deploy | **GitOps with Argo CD**: CI commits the new image tag to `k8s/deployment.yaml`, and Argo CD syncs it to the cluster |
| TLS challenge | **Traefik** Ingress controller + **cert-manager** ClusterIssuer that issues the certificate for `wisecow.local` automatically |

## Architecture

```mermaid
flowchart LR
    dev[Developer<br/>git push to main] --> gha

    subgraph GitHub
      gha[GitHub Actions<br/>job 1: build amd64+arm64<br/>job 2: bump image tag]
      ghcr[(GHCR<br/>ghcr.io/subhranilraha/wisecow:sha)]
      repo[(Git repo<br/>k8s/ manifests)]
    end

    gha -- push image --> ghcr
    gha -- "commit tag [skip ci]" --> repo

    subgraph kind["kind cluster (laptop)"]
      argo[Argo CD<br/>auto-sync, prune, selfHeal]
      traefik[Traefik<br/>TLS termination]
      cm[cert-manager<br/>self-signed ClusterIssuer]
      svc[Service wisecow<br/>ClusterIP 80]
      pods[Deployment wisecow<br/>2 pods :4499]
    end

    repo -- "pull (polls Git)" --> argo
    argo -- apply --> pods
    ghcr -- image pull --> pods
    cm -- "Secret wisecow-tls" --> traefik
    user[curl https://wisecow.local] --> traefik --> svc --> pods
```

**Path of a request:** `https://wisecow.local` → `/etc/hosts` resolves it to 127.0.0.1 → kind's `extraPortMappings` forward 443 into the node → Traefik's hostPort terminates TLS using the `wisecow-tls` secret → Ingress rule for `wisecow.local` → Service `wisecow:80` → a Ready pod on `4499`.

**Path of a deploy:** push to `main` → Actions builds and pushes `:<sha>` → Actions commits the new tag into `k8s/deployment.yaml` with `[skip ci]` → Argo CD sees the change and syncs → zero-downtime rolling update. No cluster credentials are stored in GitHub.

## Repository layout

```
.
├── wisecow.sh                    # the app (original author)
├── Dockerfile / .dockerignore    # container image
├── k8s/                          # everything Argo CD syncs
│   ├── namespace.yaml            # PSA 'restricted'
│   ├── deployment.yaml           # image tag is bumped by CI
│   ├── service.yaml              # ClusterIP 80 -> 4499
│   ├── clusterissuer.yaml        # cert-manager self-signed issuer
│   └── ingress.yaml              # wisecow.local, TLS
├── kind/                         # local cluster setup (not synced by Argo)
│   ├── kind-config.yaml          # ports 80/443, ingress-ready label
│   └── traefik-values.yaml       # Traefik Helm values for kind
├── argocd/application.yaml       # Argo CD Application (auto-sync)
├── .github/workflows/ci-cd.yaml  # build, push, bump tag
└── docs/screenshots/
```

## Run it locally (macOS, also works on Linux)

### Prerequisites
- Docker Desktop (running), `kind`, `kubectl`, `helm`, `git`
- On macOS: `brew install kind kubectl helm`
- Free ports 80 and 443 on your machine

### 1. Clone
```bash
git clone https://github.com/SubhranilRaha/wisecow.git
cd wisecow
```

### 2. Create the cluster
```bash
kind create cluster --config kind/kind-config.yaml
kubectl get nodes
```

### 3. Install cert-manager and Traefik
```bash
helm repo add jetstack https://charts.jetstack.io
helm repo add traefik https://traefik.github.io/charts
helm repo update

helm install cert-manager jetstack/cert-manager \
  -n cert-manager --create-namespace --set crds.enabled=true --wait

helm install traefik traefik/traefik \
  -n traefik --create-namespace -f kind/traefik-values.yaml --wait
```

### 4. Install Argo CD and deploy the app through GitOps
```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update
helm install argocd argo/argo-cd -n argocd --create-namespace --wait

kubectl apply -f argocd/application.yaml
kubectl -n argocd get application wisecow -w      # wait for Synced / Healthy, then Ctrl+C
```

Argo CD UI (optional):
```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n argocd port-forward svc/argocd-server 8081:443
# open https://localhost:8081  (user: admin)
```

> Without Argo CD you can deploy directly with: `kubectl apply -f k8s/namespace.yaml && kubectl apply -f k8s/`

### 5. Point `wisecow.local` at your machine
```bash
echo "127.0.0.1 wisecow.local" | sudo tee -a /etc/hosts
echo "::1 wisecow.local" | sudo tee -a /etc/hosts      # macOS: avoids slow .local (mDNS) lookups
```

### 6. Test over HTTPS
```bash
curl -k https://wisecow.local

# inspect the certificate issued by cert-manager
openssl s_client -connect wisecow.local:443 -servername wisecow.local </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
kubectl -n wisecow get certificate       # READY = True
```
`-k` is needed because the certificate is self-signed (see [Production](#what-id-change-for-production)).

### Clean up
```bash
kind delete cluster --name wisecow
```

## CI/CD

The workflow `.github/workflows/ci-cd.yaml` runs on every push to `main`. It has two jobs.

1. **Build and push image** (`packages: write`)
   - Sets up QEMU and Buildx.
   - Logs in to GHCR with the built-in `GITHUB_TOKEN`, so no secrets are stored.
   - Builds for `linux/amd64` and `linux/arm64`.
   - Tags the image with the short commit SHA and `latest`.
   - Uses the GitHub Actions layer cache.
2. **Bump image tag** (`contents: write`)
   - Rewrites the image tag in `k8s/deployment.yaml` to the new SHA.
   - Commits it with `[skip ci]` and pushes. It runs `git pull --rebase` first, in case `main` moved.

Argo CD watches `k8s/` on `main` and applies the change. Two things prevent a CI loop: pushes made with `GITHUB_TOKEN` don't trigger new workflow runs, and `[skip ci]` covers the case where a different token is used later.

## Screenshots

| | |
|---|---|
| **HTTPS with a cert-manager certificate** | ![HTTPS curl](docs/screenshots/https-curl.png) |
| **Green CI/CD run** | ![GitHub Actions](docs/screenshots/actions-green.png) |
| **Argo CD: Synced and Healthy** | ![Argo CD](docs/screenshots/argocd-synced.png) |

## Design choices and why

| Choice | Why |
|---|---|
| **Ubuntu 22.04 base** | The script needs OpenBSD netcat (`nc -N`), `fortune` and `cowsay`. These are standard apt packages on Ubuntu, and the base image is published for amd64 and arm64. Alpine's BusyBox `nc` and distroless (which has no shell) don't fit a Bash app. |
| **`fortunes-min` listed explicitly** | With `--no-install-recommends`, `fortune-mod` doesn't pull in its quote database. Without it, `cowsay` gets no input and reads stdin instead, which hangs the server. |
| **Non-root, numeric UID 10001** | Least privilege. The UID is numeric so Kubernetes' `runAsNonRoot` check can verify it. |
| **`tini` as PID 1 (`-g -e 143`)** | Forwards SIGTERM to the process group and reaps zombie children, so pods stop in about 1 second instead of after the 30-second grace period. Exit code 143 (stopped by SIGTERM) is reported as success. |
| **tcpSocket probes** | The server is a single-threaded netcat loop that returns a bare response with no headers. A TCP check confirms it's alive without using up its only request slot. `failureThreshold: 3` tolerates the brief gap between loop iterations. |
| **Read-only root filesystem + `emptyDir` at `/tmp`** | The script creates its FIFO in the working directory, so the container runs with `workingDir: /tmp` on a writable `emptyDir`. Everything else is read-only. |
| **Pod Security Admission `restricted`** | The namespace enforces it, so the API server itself rejects any pod that isn't hardened. |
| **Rolling update `maxUnavailable: 0`** | New pods must be Ready before old ones are removed, so updates cause no downtime. |
| **GHCR + `GITHUB_TOKEN`** | The registry sits next to the code, the token is scoped per run with nothing stored, and public images can be pulled anonymously by the cluster. |
| **Commit-SHA image tags** | The tags never change, so rollbacks are exact and Argo CD sees a real Git change. `latest` is only a convenience. |
| **Multi-arch image** | Developed on Apple Silicon (arm64), while GitHub runners are amd64. One manifest list serves both. |
| **Traefik, not ingress-nginx** | The community ingress-nginx controller was retired in March 2026 and no longer receives security patches. Traefik is maintained and still uses the standard Ingress API. |
| **Self-signed ClusterIssuer locally** | `wisecow.local` isn't a public domain, so no public CA can issue a certificate for it. This still proves the automated issuing works. |
| **Pull-based GitOps (Argo CD)** | GitHub-hosted runners can't reach a laptop cluster, and pushing from CI would mean storing cluster credentials in GitHub. Argo CD pulls from Git, corrects drift (`selfHeal`), and makes Git the audit log. |

## Problems hit and fixed

- **"No fortunes found", hanging server, liveness restarts.** `--no-install-recommends` skipped the `fortunes-min` package. Fixed by listing it explicitly.
- **Traefik Helm install rejected.** The chart's values schema no longer accepts `service.type`. Removed the key.
- **Argo CD stuck on "Progressing".** An Ingress counts as healthy only once its status has an address, and on kind the LoadBalancer Service never gets one. Traefik now publishes `127.0.0.1` as the Ingress address.
- **Traefik upgrade deadlock.** On a single node, the surge-first rolling update couldn't schedule a second pod needing hostPorts 80 and 443. Changed to `maxSurge: 0`, `maxUnavailable: 1`.

## What I'd change for production

- **TLS:** a Let's Encrypt (ACME) ClusterIssuer with a real domain (HTTP-01, or DNS-01 for wildcards), an HTTP→HTTPS redirect, and HSTS.
- **Ingress:** move to the **Gateway API**, with the controller behind a cloud LoadBalancer instead of hostPorts.
- **GitOps:** keep manifests in a separate config repo, use Kustomize overlays per environment with promotion by PR, configure a webhook for instant syncs, use an AppProject to limit what the app can touch, and use SSO/RBAC instead of the Argo admin user.
- **Supply chain:** Trivy image scanning that fails on critical CVEs, cosign signing, SBOM and provenance attestations, actions pinned by SHA with Dependabot, and the base image pinned by digest.
- **Runtime:** a HorizontalPodAutoscaler, a PodDisruptionBudget, NetworkPolicies (default deny), monitoring and alerts (Prometheus/Grafana), and Argo Rollouts for canary releases.
- **App:** rewrite the netcat loop as a real concurrent HTTP server, so it can handle parallel requests and HTTP health checks.

## Credits and licence

The original application is by [Rahul Jadhav (nyrahul)](https://github.com/nyrahul/wisecow), licensed under **Apache-2.0** (see `LICENSE`). The containerisation, Kubernetes, CI/CD and TLS work in this fork was done by [Subhranil Raha](https://github.com/SubhranilRaha).


# Cow wisdom web server

## Prerequisites

```
sudo apt install fortune-mod cowsay -y
```

## How to use?

1. Run `./wisecow.sh`
2. Point the browser to server port (default 4499)

## What to expect?
![wisecow](https://github.com/nyrahul/wisecow/assets/9133227/8d6bfde3-4a5a-480e-8d55-3fef60300d98)

# Problem Statement
Deploy the wisecow application as a k8s app

## Requirement
1. Create Dockerfile for the image and corresponding k8s manifest to deploy in k8s env. The wisecow service should be exposed as k8s service.
2. Github action for creating new image when changes are made to this repo
3. [Challenge goal]: Enable secure TLS communication for the wisecow app.

## Expected Artifacts
1. Github repo containing the app with corresponding dockerfile, k8s manifest, any other artifacts needed.
2. Github repo with corresponding github action.
3. Github repo should be kept private and the access should be enabled for following github IDs: nyrahul
