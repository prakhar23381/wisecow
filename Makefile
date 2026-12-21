CLUSTER ?= wisecow
IMAGE   ?= ghcr.io/prakhar23381/wisecow
HOST    ?= wisecow.local

.PHONY: all cluster addons build load deploy wait test dump clean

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
	curl -s --cacert ca.crt --resolve $(HOST):443:127.0.0.1 https://$(HOST)/

dump:
	-kubectl get all,ingress,certificate -A
	-kubectl -n wisecow describe pods
	-kubectl -n wisecow logs -l app.kubernetes.io/name=wisecow --tail=50
	-kubectl -n traefik logs -l app.kubernetes.io/name=traefik --tail=50

clean:
	kind delete cluster --name $(CLUSTER)
