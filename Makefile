CLUSTER ?= wisecow
IMAGE   ?= ghcr.io/prakhar23381/wisecow
HOST    ?= wisecow.local

.PHONY: all cluster addons build load deploy wait test dump clean kubearmor secure secure-test

all: cluster addons load deploy test

cluster:
	kind create cluster --name $(CLUSTER) --config k8s/kind-config.yaml

addons:
	helm repo add jetstack https://charts.jetstack.io --force-update
	helm repo add traefik https://traefik.github.io/charts --force-update
	helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
	  --version v1.22.0 --set crds.enabled=true --wait
	helm upgrade --install traefik traefik/traefik -n traefik --create-namespace --wait \
	  --version 43.3.1 \
	  --set service.spec.type=NodePort \
	  --set ports.web.nodePort=30080 \
	  --set ports.websecure.nodePort=30443 \
	  --set ports.web.http.redirections.entryPoint.to=websecure \
	  --set ports.web.http.redirections.entryPoint.scheme=https \
	  --set ports.web.http.redirections.entryPoint.permanent=true

build:
	docker build -t $(IMAGE):latest .

load: build
	kind load docker-image $(IMAGE):latest --name $(CLUSTER)

deploy:
	kubectl apply -k k8s/tls
	$(MAKE) wait

wait:
	kubectl -n wisecow rollout status deploy/wisecow --timeout=180s
	kubectl -n wisecow wait certificate/wisecow-tls --for=condition=Ready --timeout=120s

test:
	kubectl -n wisecow get secret wisecow-tls -o jsonpath='{.data.ca\.crt}' | base64 --decode > ca.crt
	python3 scripts/app_health_checker.py https://$(HOST)/ --resolve 127.0.0.1 --cacert ca.crt --retries 5
	@code=$$(curl -s -o /dev/null -w '%{http_code}' --resolve $(HOST):80:127.0.0.1 http://$(HOST)/); \
	  echo "http -> $$code"; case $$code in 301|302|307|308) ;; *) exit 1;; esac
	curl -s --retry 3 --cacert ca.crt --resolve $(HOST):443:127.0.0.1 https://$(HOST)/

dump:
	-kubectl get all,ingress,certificate -A
	-kubectl -n wisecow describe pods
	-kubectl -n wisecow logs -l app.kubernetes.io/name=wisecow --tail=50
	-kubectl -n traefik logs -l app.kubernetes.io/name=traefik --tail=50
	-kubectl get nodes -o jsonpath='{.items[0].metadata.labels}'
	-kubectl -n kubearmor logs deploy/kubearmor-relay --tail=30

# --- Optional: KubeArmor runtime security (process allowlist enforced by the kernel LSM) ---
kubearmor:
	helm repo add kubearmor https://kubearmor.github.io/charts --force-update
	helm upgrade --install kubearmor-operator kubearmor/kubearmor-operator -n kubearmor --create-namespace \
	  --version v1.7.8 --wait
	kubectl apply -f k8s/kubearmor/operator-config.yaml
	@echo "waiting for the KubeArmor daemon..."; \
	  until kubectl -n kubearmor get pods -l kubearmor-app=kubearmor 2>/dev/null | grep -q Running; do sleep 5; done
	@echo "enforcer: $$(kubectl get node -o jsonpath='{.items[0].metadata.labels.kubearmor\.io/enforcer}')"

# Pods must be (re)created after KubeArmor is running for the policy to apply.
secure:
	kubectl apply -k k8s/kubearmor
	kubectl -n wisecow rollout restart deploy/wisecow
	$(MAKE) wait test secure-test

secure-test:
	@pod=$$(kubectl -n wisecow get pod -l app.kubernetes.io/name=wisecow -o name | head -1); fail=0; \
	  for cmd in "ls" "bash -c id" "perl -e 1" "cat /etc/hostname" "tini -s -- env bash -c id" "apt-get --version"; do \
	    if kubectl -n wisecow exec $$pod -- $$cmd >/dev/null 2>&1; then echo "FAIL: '$$cmd' ran"; fail=1; \
	    else echo "blocked: $$cmd"; fi; \
	  done; \
	  [ $$fail -eq 0 ] && echo "PASS: every exec outside the app's process tree is denied by KubeArmor"

clean:
	kind delete cluster --name $(CLUSTER)
