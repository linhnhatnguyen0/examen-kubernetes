#!/usr/bin/env bash
# Déploie tout l'examen sur un profil Minikube dédié. Relançable.
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBE_CONTEXT="${KUBE_CONTEXT:-examen}"
k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
h() { helm --kube-context "$KUBE_CONTEXT" upgrade --install --create-namespace "$@"; }

minikube status -p "$KUBE_CONTEXT" >/dev/null 2>&1 ||
  minikube start -p "$KUBE_CONTEXT" --driver=docker --cpus=6 --memory=7168 --keep-context
minikube -p "$KUBE_CONTEXT" addons enable ingress

# Les deux images sont indépendantes : construction et chargement en parallèle
image() { docker build -t "$1" "${@:2}" && minikube -p "$KUBE_CONTEXT" image load "$1"; }
image exam-kubernetes-backend:latest ./backend & B=$!
image exam-kubernetes-frontend:latest --build-arg VITE_API_BASE_URL="" ./frontend & F=$!
wait "$B"; wait "$F"

helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo add jetstack https://charts.jetstack.io
helm repo add opensearch https://opensearch-project.github.io/helm-charts/
helm repo add fluent https://fluent.github.io/helm-charts
helm repo update

# Phase 1 — sur un cluster neuf, restaurer d'abord la clé Sealed Secrets
# (voir RAPPORT.md) ou régénérer les secrets avec scripts/seal-secrets.sh
h sealed-secrets sealed-secrets/sealed-secrets --version 2.22.0 -n kube-system --set fullnameOverride=sealed-secrets-controller --wait
k apply -f manifests/namespaces.yaml
k apply -f manifests/rbac -f manifests/database -f manifests/backend -f manifests/frontend
k rollout status deploy/postgres -n db --timeout=180s
k rollout status deploy/backend -n todolist --timeout=180s
POD="$(k get pod -n todolist -l app=backend -o jsonpath='{.items[0].metadata.name}')"
k cp resources/init_db.py "$POD":/tmp/init_db.py -n todolist
k exec -n todolist "$POD" -- python3 /tmp/init_db.py

# Phase 5 (lancée tôt : OpenSearch est long à démarrer et ne dépend pas du reste)
k apply -f manifests/logging/parsers-configmap.yaml
h opensearch opensearch/opensearch --version 3.11.0 -n logging \
  -f resources/values-opensearch.yaml -f manifests/logging/values-opensearch-override.yaml
h opensearch-dashboards opensearch/opensearch-dashboards --version 3.10.0 -n logging -f resources/values-opensearch-dashboards.yaml
h fluent-bit fluent/fluent-bit --version 0.59.1 -n logging \
  -f resources/values-fluentbit.yaml -f manifests/logging/values-fluentbit-override.yaml

# Phase 2
h prometheus prometheus-community/kube-prometheus-stack --version 96.11.1 -n monitoring \
  -f manifests/monitoring/values-kube-prometheus-stack.yaml --wait --timeout 10m
k apply -f manifests/monitoring/servicemonitor.yaml -f manifests/monitoring/prometheusrule.yaml
k create configmap todolist-dashboard -n monitoring --from-file=todolist.json=manifests/monitoring/dashboard.json \
  --dry-run=client -o yaml | kubectl label --local -f - grafana_dashboard=1 -o yaml | k apply -f -

# Phase 4 (avant Vault : le bonus PKI utilise cert-manager)
h cert-manager jetstack/cert-manager --version v1.22.0 -n cert-manager --set crds.enabled=true --wait
k apply -f manifests/cert-manager -f manifests/ingress

# Phase 3
h vault hashicorp/vault --version 0.35.0 -n vault --set server.dev.enabled=true --set injector.enabled=false --wait
# Le StatefulSet de Vault est en OnDelete : "helm --wait" n'attend pas que le pod soit prêt
k wait --for=create pod/vault-0 -n vault --timeout=60s
k wait --for=condition=Ready pod/vault-0 -n vault --timeout=180s
scripts/configure-vault.sh
k apply -f manifests/vault/issuer-vault.yaml

# Phase 5, fin : index pattern todolist* (équivalent du formulaire "Create index pattern")
k rollout status statefulset/opensearch-cluster-master -n logging --timeout=300s
k rollout status deploy/opensearch-dashboards -n logging --timeout=300s
k rollout status ds/fluent-bit -n logging --timeout=300s
k exec -n logging deploy/opensearch-dashboards -- curl -sSf --retry 20 --retry-delay 3 --retry-all-errors \
  -XPOST 'http://localhost:5601/api/saved_objects/index-pattern/todolist?overwrite=true' \
  -H 'osd-xsrf: true' -H 'content-type: application/json' \
  -d '{"attributes":{"title":"todolist*","timeFieldName":"@timestamp"}}'
echo
