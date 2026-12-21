# Wisecow on Kubernetes: containerised, CI/CD, TLS, runtime security

[![ci-cd](https://github.com/prakhar23381/wisecow/actions/workflows/ci-cd.yaml/badge.svg)](https://github.com/prakhar23381/wisecow/actions/workflows/ci-cd.yaml)

Accuknox DevOps Trainee practical assessment. The app is [nyrahul/wisecow](https://github.com/nyrahul/wisecow) (`wisecow.sh`, unmodified): a Bash/netcat web server that serves `fortune | cowsay` on port 4499.

| Requirement | Where |
|---|---|
| Dockerfile | [`Dockerfile`](Dockerfile) |
| Kubernetes manifests, exposed as a Service | [`k8s/base`](k8s/base) (Namespace, Deployment, Service) |
| CI: build + push the image on every commit | [`.github/workflows/ci-cd.yaml`](.github/workflows/ci-cd.yaml), jobs `lint`, `build` |
| CD *(challenge)*: deploy after a good build | same workflow, job `deploy` |
| TLS *(challenge)* | [`k8s/tls`](k8s/tls): cert-manager CA + Traefik Ingress, HTTP→HTTPS redirect |
| Runtime security *(extra)* | [`k8s/kubearmor`](k8s/kubearmor): KubeArmor process policy, enforced by the kernel and verified in CI |
| Problem Statement 2 (two scripts) | [`scripts/`](scripts): system health monitor (Bash), application health checker (Python) |
| Public repository | this repo; the image is public too: `docker pull ghcr.io/prakhar23381/wisecow:latest` |

## Architecture

```
                 ┌──────────────────────────── kind cluster ─────────────────────────────┐
client ─HTTPS──► │ Traefik (Ingress, TLS) ──HTTP──► Service wisecow:80 ──► Pods ×2 :4499 │
 ─HTTP──301/308► │        ▲ cert from Secret wisecow-tls ◄── cert-manager (private CA)   │
                 │ KubeArmor (BPF-LSM): execs allowed only inside the app's process tree │
                 └───────────────────────────────────────────────────────────────────────┘

push/PR ─► lint ─► build (multi-arch, push to GHCR) ─► deploy (main only: kind + Traefik + cert-manager,
                                                        deploy by digest, HTTPS smoke test,
                                                        KubeArmor policy enforced + verified)
```

## Quick start (local)

Needs Docker (or OrbStack), kind, kubectl, helm and python3. Host ports 80 and 443 must be free.

```bash
git clone https://github.com/prakhar23381/wisecow.git && cd wisecow
make all        # = cluster addons load deploy test
# or step by step:
make cluster    # kind cluster; host ports 80/443 map to Traefik
make addons     # cert-manager v1.22.0 + Traefik chart 43.3.1 (pinned)
make load       # docker build + kind load (no registry needed)
make deploy     # kubectl apply -k k8s/tls, wait for rollout and certificate
make test       # HTTPS check verified against the CA, plus HTTP→HTTPS redirect check
# optional runtime security:
make kubearmor  # install KubeArmor (operator v1.7.8)
make secure     # apply the KubeArmor policy, restart pods, rerun HTTPS + block tests
make clean      # delete the cluster
```

**Open it in a browser:**

```bash
printf '127.0.0.1 wisecow.local\n::1 wisecow.local\n' | sudo tee -a /etc/hosts
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ca.crt   # macOS; ca.crt is written by `make test`
```

Then visit https://wisecow.local. The `::1` line matters on macOS: `.local` names go through Bonjour first, and without it each lookup can stall for about 5 seconds. Recreating the cluster creates a new CA, so rerun `make test` and trust the new `ca.crt`.

## Verified output

Captured from a local `make all` run on 2026-12-21 (Apple Silicon, kind). The pipeline runs the same checks on every push to `main`: see the badge above or an [example green run](https://github.com/prakhar23381/wisecow/actions/runs/50839620698). The KubeArmor checks are shown in [their own section](#runtime-security-with-kubearmor-extra).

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
docker run -d --rm --name wisecow -p 4499:4499 wisecow
curl localhost:4499
docker stop wisecow
# or use the published multi-arch image:
docker run -d --rm --name wisecow -p 4499:4499 ghcr.io/prakhar23381/wisecow:latest
```

Design notes on [`Dockerfile`](Dockerfile):
- **`netcat-openbsd`**: `wisecow.sh` uses `nc -lN`. `-N` isn't in traditional/busybox netcat, so Alpine won't work without changing the app.
- **`PATH=/usr/games`**: Debian installs `fortune`/`cowsay` there.
- **Non-root** (UID 10001). The working dir `/app/run` is writable because the script creates a fifo in its CWD.
- **`tini -g`** as PID 1: Bash ignores SIGTERM as PID 1, so without it every pod shutdown would wait the full grace period. With it, `docker stop` takes under a second.
- Multi-arch (`linux/amd64`, `linux/arm64`).
- `wisecow.sh` is **not modified**. Its bare response (`HTTP/1.1 200`, no headers) was tested through Traefik before relying on it, and it works.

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
| `lint` | every push/PR | ShellCheck, Hadolint, kubeconform (incl. cert-manager and KubeArmor CRD schemas), ruff, pytest, Bash tests |
| `build` | every push/PR | Buildx multi-arch build with GHA cache. On push it goes to **GHCR**, tagged `sha-<commit>`, `latest` (main) and semver (`v*` tags); PRs build without pushing |
| `deploy` | push to `main` | Creates a kind cluster in the runner, installs Traefik + cert-manager, deploys **the exact image digest just built**, waits for rollout + certificate, then runs the HTTPS smoke test (`make test`, which uses `scripts/app_health_checker.py`). Then installs KubeArmor, enforces the runtime policy and checks the app still works while other execs are blocked |

**Why the deploy target is an ephemeral cluster:** GitHub-hosted runners can't reach a laptop cluster. A self-hosted runner on a *public* repo would let fork PRs run code on that machine, and a managed cloud cluster costs money. Deploying to a fresh cluster in every run proves the whole path (build → registry → deploy → TLS) on every commit, with results anyone can read. To deploy to a long-lived cluster instead, add a kubeconfig secret and repeat the `Deploy` step against it. The manifests and the digest-pinning step are already cluster-agnostic.

Only `GITHUB_TOKEN` is used: no stored secrets. Workflow permissions are least-privilege per job.

## Runtime security with KubeArmor (extra)

[KubeArmor](https://github.com/kubearmor/KubeArmor) enforces a **least-privilege process policy** on the Wisecow pods ([`k8s/kubearmor/policy.yaml`](k8s/kubearmor/policy.yaml)). The namespace annotation `kubearmor-file-posture: block` makes every exec that the policy doesn't allow a **denial**, not just a log line. KubeArmor applies the file posture to process execs as well. Enforcement happens in the kernel (BPF-LSM locally and on GitHub runners; AppArmor on other nodes).

The policy pins each program to the process that legitimately starts it (`fromSource`), following the app's real process tree:

```
tini (PID 1) ─► wisecow.sh ─► env ─► bash ─┬─► nc.openbsd, cat, sleep, rm, mkfifo, fortune
                                           └─► cowsay ─► perl
```

So `bash`, `perl`, `cat` and the rest run **only inside the app's own process tree**. Started any other way, for example by `kubectl exec`, where the parent is the container runtime, they are denied. `tini` has no rule on purpose. The container's first process starts before KubeArmor attaches rules to a new container, so the app still boots, while a later `kubectl exec -- tini …` (which would otherwise re-enter the allowed chain) is denied.

```bash
make kubearmor     # KubeArmor operator v1.7.8 + config; prints the detected enforcer
make secure        # apply k8s/kubearmor (= k8s/tls + policy), restart pods, run HTTPS + block tests
```

**Verified on every push to `main`** (CI `deploy` job, GitHub runner, enforcer `bpf`) and locally:

```console
$ make secure-test
blocked: ls
blocked: bash -c id
blocked: perl -e 1
blocked: cat /etc/hostname
blocked: tini -s -- env bash -c id
blocked: apt-get --version
PASS: every exec outside the app's process tree is denied by KubeArmor
$ make test        # the app itself keeps serving HTTPS under the policy (40/40 requests OK locally)
```

Notes:
- Pods must be created **after** KubeArmor is running, which is why `make secure` (and CI) restart the deployment.
- The policy is linted in CI with a strict JSON schema exported from KubeArmor's own CRD ([`k8s/schemas/`](k8s/schemas)). A typo such as `matchPath:` fails the build.
- Denied execs are logged as alerts by the KubeArmor relay: `kubectl -n kubearmor logs deploy/kubearmor-relay`.
- What remains possible: code that gets execution *inside* the app's own `bash` loop (for example, through a bug in `wisecow.sh`) can still run the allowlisted programs, because that bash is the legitimate parent. The policy limits it to those 11 programs. No other tools, no package installs, no shells started from outside.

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

On macOS (no `/proc`), run the monitor in a Linux container:

```bash
docker run --rm -v "$PWD/scripts:/s" ubuntu:24.04 bash /s/system_health_monitor.sh
docker run --rm -v "$PWD/scripts:/s" -w /s ubuntu:24.04 bash tests/test_system_health_monitor.sh
```

## Known limitations and trade-offs

| Item | Why it is like this |
|---|---|
| Wisecow serves **one connection at a time** | The upstream app's design (a single `nc` loop). Mitigated with 2 replicas and TCP probes; the app is kept unmodified on purpose. |
| CD deploys to a **temporary kind cluster** in the runner | GitHub-hosted runners can't reach a laptop cluster, and a self-hosted runner on a public repo is unsafe. See [CI/CD](#cicd) for pointing it at a long-lived cluster. |
| TLS uses a **private CA**, not Let's Encrypt | `wisecow.local` has no public DNS. The production issuer is shown in [TLS](#tls). |
| Image is **~207 MB** | Debian slim + Perl (needed by `cowsay`). Alpine isn't an option without changing the app (needs OpenBSD `nc -N`). |
| GitHub Actions are referenced by **version tag**, not commit SHA | Dependabot keeps them current; pinning to SHAs is the stricter option. |
| No image vulnerability scan in CI | Not part of the brief. Can be added with any scanner; pin it to a commit SHA. |
| NetworkPolicy not included | kind's default CNI doesn't enforce it, so it couldn't be verified here. |

## Troubleshooting

| Symptom | Fix |
|---|---|
| `wisecow.local` doesn't open in the browser | Add the `/etc/hosts` lines from [Quick start](#quick-start-local). `make test` works without them because it uses `--resolve`. |
| Browser certificate warning | Trust `ca.crt` (see Quick start), or accept the warning. Firefox uses its own certificate store. |
| `make cluster` fails on port 80/443 | Something else is listening. Free the port or change `hostPort` in [`k8s/kind-config.yaml`](k8s/kind-config.yaml). |
| KubeArmor doesn't block anything | Pods created before KubeArmor was running aren't covered. Run `make secure` (it restarts the deployment). |
| One `504` right after a rollout | Traefik briefly routes to a pod that is shutting down. It clears in seconds; `make test` retries. |

## Repository layout

```
wisecow.sh                 upstream app (unmodified)
Dockerfile, .dockerignore  image
k8s/kind-config.yaml       local/CI cluster
k8s/base/                  Namespace, Deployment, Service
k8s/tls/                   cert-manager issuers + Certificate, Ingress (kustomize overlay on base)
k8s/kubearmor/             KubeArmor process policy (overlay on tls) + operator config
k8s/schemas/               strict JSON schema for linting KubeArmorPolicy
.github/workflows/         CI/CD
scripts/                   Problem Statement 2 + tests
Makefile                   local workflow, also used by CI
LICENSE                    upstream licence
```

## Credits

The Wisecow app is by [nyrahul](https://github.com/nyrahul/wisecow) and is used unmodified. Upstream history is kept in this repo.
