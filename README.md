# Wisecow on Kubernetes: containerised, CI/CD, TLS

[![ci-cd](https://github.com/prakhar23381/wisecow/actions/workflows/ci-cd.yaml/badge.svg)](https://github.com/prakhar23381/wisecow/actions/workflows/ci-cd.yaml)

Accuknox DevOps Trainee practical assessment. The app is [nyrahul/wisecow](https://github.com/nyrahul/wisecow) (`wisecow.sh`, unmodified): a Bash/netcat web server that serves `fortune | cowsay` on port 4499.

| Requirement | Where |
|---|---|
| Dockerfile | [`Dockerfile`](Dockerfile) |
| Kubernetes manifests, exposed as a Service | [`k8s/base`](k8s/base) (Namespace, Deployment, Service) |
| CI: build + push the image on every commit | [`.github/workflows/ci-cd.yaml`](.github/workflows/ci-cd.yaml), jobs `lint`, `build` |
| CD *(challenge)*: deploy after a good build | same workflow, job `deploy` |
| TLS *(challenge)* | [`k8s/tls`](k8s/tls): cert-manager CA + Traefik Ingress, HTTP→HTTPS redirect |
| Runtime security *(extra)* | [`k8s/kubearmor`](k8s/kubearmor): KubeArmor process allowlist, enforced by the kernel |
| Problem Statement 2 (two scripts) | [`scripts/`](scripts): system health monitor (Bash), application health checker (Python) |

## Architecture

```
                 ┌──────────────────────────── kind cluster ─────────────────────────────┐
client ─HTTPS──► │ Traefik (Ingress, TLS) ──HTTP──► Service wisecow:80 ──► Pods ×2 :4499 │
   ─HTTP:80─308► │        ▲ cert from Secret wisecow-tls ◄── cert-manager (private CA)   │
                 └───────────────────────────────────────────────────────────────────────┘

push/PR ─► lint ─► build (multi-arch, push to GHCR) ─► deploy (main only: kind + Traefik + cert-manager,
                                                        deploy by digest, HTTPS smoke test)
```

## Quick start (local)

Needs Docker, kind, kubectl, helm and python3.

```bash
make all        # = cluster addons load deploy test
# or step by step:
make cluster    # kind cluster; host ports 80/443 map to Traefik
make addons     # cert-manager v1.22.0 + Traefik chart 43.3.1 (pinned)
make load       # docker build + kind load (no registry needed)
make deploy     # kubectl apply -k k8s/tls, wait for rollout and certificate
make test       # HTTPS check verified against the CA, plus HTTP→HTTPS redirect check
make clean      # delete the cluster
```

Open it in a browser: add `127.0.0.1 wisecow.local` to `/etc/hosts` and trust `ca.crt` (written by `make test`). Then visit https://wisecow.local.

## Verified output

Captured from a local `make all` run on 2026-12-21 (Apple Silicon, kind). The pipeline runs the same checks on every push to `main`: see the badge above or the [latest green run](https://github.com/prakhar23381/wisecow/actions/runs/50819713223).

```console
$ kubectl -n wisecow get deploy,pods,svc,ingress,certificate
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/wisecow   2/2     2            2           36m

NAME                           READY   STATUS    RESTARTS   AGE
pod/wisecow-5967fb4b69-jmt96   1/1     Running   0          36m
pod/wisecow-5967fb4b69-zdfl2   1/1     Running   0          36m

NAME              TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
service/wisecow   ClusterIP   10.96.194.196   <none>        80/TCP    36m

NAME                                CLASS     HOSTS           ADDRESS   PORTS     AGE
ingress.networking.k8s.io/wisecow   traefik   wisecow.local             80, 443   36m

NAME                                      READY   SECRET        AGE
certificate.cert-manager.io/wisecow-tls   True    wisecow-tls   36m

$ curl --cacert ca.crt https://wisecow.local/        # TLS verified against the cluster CA

<pre> ___________________________________
/ You have literary talent that you \
\ should take pains to develop.     /
 -----------------------------------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\
                ||----w |
                ||     ||</pre>

$ curl -sI http://wisecow.local/ | head -2
HTTP/1.1 308 Permanent Redirect
Location: https://wisecow.local/

$ openssl s_client -connect wisecow.local:443 -servername wisecow.local | openssl x509 -noout -subject -issuer -enddate
subject=
issuer=CN=wisecow-root-ca
notAfter=Mar 21 14:10:46 2027 GMT
```

## Docker

```bash
docker build -t wisecow .
docker run --rm -p 4499:4499 wisecow && curl localhost:4499
```

Design notes on [`Dockerfile`](Dockerfile):
- **`netcat-openbsd`**: `wisecow.sh` uses `nc -lN`. `-N` isn't in traditional/busybox netcat, so Alpine won't work without changing the app.
- **`PATH=/usr/games`**: Debian installs `fortune`/`cowsay` there.
- **Non-root** (UID 10001). The working dir `/app/run` is writable because the script creates a fifo in its CWD.
- **`tini -g`** as PID 1: Bash ignores SIGTERM as PID 1, so without it every pod shutdown would wait the full grace period. With it, `docker stop` takes under a second.
- Multi-arch (`linux/amd64`, `linux/arm64`).

## Kubernetes

[`k8s/base/deployment.yaml`](k8s/base/deployment.yaml):
- **2 replicas**, rolling update with `maxUnavailable: 0`. The netcat loop serves **one connection at a time**, so replicas give it concurrency and keep it up during rollouts.
- **TCP probes**, not HTTP: an HTTP probe would occupy the single-threaded server.
- Hardened: the namespace enforces Pod Security `restricted`. The pod runs non-root with `readOnlyRootFilesystem` (an emptyDir is mounted at `/app/run` for the fifo), all capabilities dropped, `RuntimeDefault` seccomp, no service-account token, and resource requests/limits.
- **Service** `wisecow`: ClusterIP, port 80 → container port 4499. Without the Ingress: `kubectl -n wisecow port-forward svc/wisecow 8080:80`.

## TLS

- **cert-manager** bootstraps a private CA (`selfsigned-bootstrap` → `wisecow-root-ca` → ClusterIssuer `wisecow-ca`) and issues `wisecow-tls` for `wisecow.local` (ECDSA, 90 days, auto-renewed). Clients **verify** the certificate against that CA; nothing uses `curl -k`.
- **Traefik** terminates TLS and redirects HTTP to HTTPS permanently (`301` for GET, `308` otherwise). Traefik was chosen because the Kubernetes project has retired ingress-nginx.
- **Production:** on a public cluster with a real domain, swap the issuer for Let's Encrypt and change the hostname. Nothing else changes:

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: { name: letsencrypt-prod }
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: you@example.com
    privateKeySecretRef: { name: letsencrypt-prod }
    solvers: [{ http01: { ingress: { ingressClassName: traefik } } }]
```

## CI/CD

[`.github/workflows/ci-cd.yaml`](.github/workflows/ci-cd.yaml): `lint → build → deploy`

| Job | Runs on | What it does |
|---|---|---|
| `lint` | every push/PR | ShellCheck, Hadolint, kubeconform (incl. cert-manager CRD schemas), ruff, pytest, Bash tests |
| `build` | every push/PR | Buildx multi-arch build with GHA cache. On push it goes to **GHCR**, tagged `sha-<commit>`, `latest` (main) and semver (`v*` tags); PRs build without pushing |
| `deploy` | push to `main` | Creates a kind cluster in the runner, installs Traefik + cert-manager, deploys **the exact image digest just built**, waits for rollout + certificate, then runs the HTTPS smoke test (`make test`, which uses `scripts/app_health_checker.py`) |

**Why the deploy target is an ephemeral cluster:** GitHub-hosted runners can't reach a laptop cluster. A self-hosted runner on a *public* repo would let fork PRs run code on that machine, and a managed cloud cluster costs money. Deploying to a fresh cluster in every run proves the whole path (build → registry → deploy → TLS) on every commit, with results anyone can read. To deploy to a long-lived cluster instead, add a kubeconfig secret and repeat the `Deploy` step against it. The manifests and the digest-pinning step are already cluster-agnostic.

Only `GITHUB_TOKEN` is used: no stored secrets. Workflow permissions are least-privilege per job.

## Runtime security with KubeArmor (extra)

[KubeArmor](https://github.com/kubearmor/KubeArmor) enforces a **least-privilege process allowlist** on the Wisecow pods ([`k8s/kubearmor/policy.yaml`](k8s/kubearmor/policy.yaml)). Only the 12 programs `wisecow.sh` actually runs may execute: `tini`, `env`, `bash`, `nc.openbsd`, `cat`, `sleep`, `rm`, `mkfifo`, `fortune`, `cowsay`, `perl`, and the script itself. The namespace annotation `kubearmor-file-posture: block` makes every other exec a **denial**, not just a log line. KubeArmor applies the file posture to process execs as well. Enforcement happens in the kernel (BPF-LSM here; AppArmor on other nodes).

```bash
make kubearmor     # KubeArmor operator v1.7.8 + config; prints the detected enforcer
make secure        # apply k8s/kubearmor (= k8s/tls + policy), restart pods, run HTTPS + block tests
```

Verified on the local cluster (enforcer `bpf`):

```console
$ kubectl -n wisecow exec $POD -- ls /
exec /usr/bin/ls: permission denied
$ kubectl -n wisecow exec $POD -- bash -c id          # bash is allowed, id is not
bash: line 1: /usr/bin/id: Permission denied
$ kubectl -n wisecow exec $POD -- apt-get update
exec /usr/bin/apt-get: permission denied
$ curl --cacert ca.crt https://wisecow.local/         # the app itself: 40/40 requests OK under the policy
```

Notes:
- Pods must be created **after** KubeArmor is running, which is why `make secure` restarts the deployment.
- `bash` and `perl` are needed by the app, so they stay allowed. An attacker who gets code execution in the pod can still use them, but can't run any other tool, install packages, or use any binary that isn't on the list. Tighter rules using `fromSource` (for example, `perl` only when started by `cowsay`) are a possible next step.
- KubeArmor isn't part of the CI deploy job: GitHub runner kernels don't enable BPF-LSM by default. The policy is verified locally with `make secure-test`.

## Problem Statement 2

Chosen: **1. System Health Monitoring** (Bash) and **4. Application Health Checker** (Python, standard library only). The health checker is also the CD pipeline's smoke test.

### `scripts/system_health_monitor.sh`

Linux only (reads `/proc`). Measures CPU (two `/proc/stat` samples), memory (`MemAvailable`), disk use per mount, and process count. Lines are written to the console and a log file. On a CPU or memory alert it also logs the top 5 processes.

```
$ ./scripts/system_health_monitor.sh --cpu 80 --mem 80 --disk 90 --procs 500 --log /var/log/sys_health.log
2026-12-21T14:08:43Z [OK] CPU usage 13.6% (threshold 80%)
2026-12-21T14:08:43Z [OK] Memory usage 14.9% (threshold 80%)
2026-12-21T14:08:43Z [OK] Disk usage / 54% (threshold 90%)
2026-12-21T14:08:44Z [ALERT] Disk usage /data 95% exceeds threshold 90%
```

- Thresholds can be set by flags or env vars (`CPU_THRESHOLD`, …).
- `--interval N` keeps monitoring; the default is a single run, suitable for cron.
- Exit codes: `0` OK, `1` alert, `2` usage error.

### `scripts/app_health_checker.py`

Reports each URL as **UP** when its HTTP status is in the expected set (default 200–399). It's **DOWN** on any other status, timeout, refused connection, DNS failure or TLS failure; the output gives the reason.

```
$ ./scripts/app_health_checker.py https://wisecow.local/ --resolve 127.0.0.1 --cacert ca.crt
2026-12-21T14:11:53Z  UP    HTTP 200     41.7 ms  https://wisecow.local/

$ ./scripts/app_health_checker.py https://example.com http://localhost:9 --interval 30   # watch mode
```

- Retries with backoff.
- `--expect 200,204`, `--timeout`, `--cacert`/`--insecure`, and `--resolve` (like curl's).
- Watch mode prints only status changes, then uptime % per URL at the end.
- `--json` output.
- Exit codes: `0` all UP, `1` any DOWN, `2` usage error.

Tests: `pytest scripts/tests` (local HTTP server returning 200/404/500, a slow endpoint, a closed port) and `bash scripts/tests/test_system_health_monitor.sh`. Both run in CI.

## Repository layout

```
wisecow.sh                 upstream app (unmodified)
Dockerfile, .dockerignore  image
k8s/kind-config.yaml       local/CI cluster
k8s/base/                  Namespace, Deployment, Service
k8s/tls/                   cert-manager issuers + Certificate, Ingress (kustomize overlay on base)
k8s/kubearmor/             KubeArmor allowlist policy (overlay on tls) + operator config
.github/workflows/         CI/CD
scripts/                   Problem Statement 2 + tests
Makefile                   local workflow, also used by CI
```
