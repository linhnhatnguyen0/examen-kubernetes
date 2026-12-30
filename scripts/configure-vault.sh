#!/usr/bin/env bash
# Configure Vault (mode dev, stockage en mémoire : à relancer si vault-0 redémarre).
set -euo pipefail
cd "$(dirname "$0")/.."
k() { kubectl --context "${KUBE_CONTEXT:-examen}" "$@"; }
v() { k exec -i -n vault vault-0 -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root vault "$@"; }
enable() { v "$1" list -format=json </dev/null | grep -q "\"$2/\"" || v "$1" enable "$2" </dev/null; }

v audit list -format=json </dev/null 2>/dev/null | grep -q '"file/"' || v audit enable file file_path=stdout </dev/null

# --- Database Secrets Engine ---
enable secrets database
PGUSER_="$(k get secret postgres-secret -n db -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)"
# Le mot de passe passe par stdin : il n'apparaît pas dans la liste des processus
k get secret postgres-secret -n db -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d |
  v write database/config/postgres plugin_name=postgresql-database-plugin allowed_roles=ro \
    connection_url='postgresql://{{username}}:{{password}}@postgres.db.svc.cluster.local:5432/tpkubernetes?sslmode=disable' \
    username="$PGUSER_" password=-
v write database/roles/ro db_name=postgres default_ttl=1h max_ttl=24h \
  creation_statements="$(cat manifests/vault/ro-creation.sql)" \
  revocation_statements="$(cat manifests/vault/ro-revocation.sql)" \
  rollback_statements="$(cat manifests/vault/ro-rollback.sql)" </dev/null

# --- Bonus : authentification Kubernetes ---
enable auth kubernetes
v write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc </dev/null
v policy write db-ro - <<'P'
path "database/creds/ro" { capabilities = ["read"] }
P
v write auth/kubernetes/role/todolist bound_service_account_names=todolist-app \
  bound_service_account_namespaces=todolist policies=db-ro ttl=1h </dev/null

# --- Bonus : PKI ---
enable secrets pki
v secrets tune -max-lease-ttl=8760h pki </dev/null
v read pki/cert/ca >/dev/null 2>&1 </dev/null && [ -n "$(v read -field=certificate pki/cert/ca </dev/null 2>/dev/null)" ] ||
  v write -field=issuer_name pki/root/generate/internal common_name="Examen Kubernetes Root CA" issuer_name=root ttl=8760h </dev/null
v write pki/roles/app-localhost allowed_domains=app.localhost allow_bare_domains=true max_ttl=720h </dev/null
v policy write pki-app - <<'P'
path "pki/sign/app-localhost" { capabilities = ["create", "update"] }
P
v write auth/kubernetes/role/cert-manager bound_service_account_names=vault-issuer \
  bound_service_account_namespaces=todolist audience="vault://todolist/vault-issuer" policies=pki-app ttl=10m </dev/null
