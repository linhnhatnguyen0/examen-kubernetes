#!/usr/bin/env bash
# Génère un mot de passe aléatoire et écrit les SealedSecrets (jamais le secret en clair).
# À lancer une seule fois : le relancer change le mot de passe, pas celui déjà stocké dans le PVC.
set -euo pipefail
cd "$(dirname "$0")/.."
CTX="${KUBE_CONTEXT:-examen}"
DB=tpkubernetes USER_=tpuser
PW="$(openssl rand -hex 20)"
seal() { kubeseal --context "$CTX" --controller-namespace kube-system --controller-name sealed-secrets-controller -o yaml; }
kubectl create secret generic postgres-secret -n db --dry-run=client -o yaml \
  --from-file=POSTGRES_DB=<(printf %s "$DB") --from-file=POSTGRES_USER=<(printf %s "$USER_") \
  --from-file=POSTGRES_PASSWORD=<(printf %s "$PW") | seal > manifests/database/postgres-sealedsecret.yaml
kubectl create secret generic backend-secret -n todolist --dry-run=client -o yaml \
  --from-file=DB_USER=<(printf %s "$USER_") --from-file=DB_PASSWORD=<(printf %s "$PW") \
  | seal > manifests/backend/sealedsecret.yaml
