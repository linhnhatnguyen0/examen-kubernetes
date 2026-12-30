#!/usr/bin/env bash
# Prouve que les identifiants dynamiques du rôle Vault "ro" lisent mais n'écrivent pas.
set -euo pipefail
k() { kubectl --context "${KUBE_CONTEXT:-examen}" "$@"; }
v() { k exec -i -n vault vault-0 -- env VAULT_ADDR=http://127.0.0.1:8200 "$@"; }
echo "# Login Vault avec le ServiceAccount todolist-app (auth Kubernetes, aucun token statique)"
TOKEN="$(k create token todolist-app -n todolist --duration=10m | v vault write -field=token auth/kubernetes/login role=todolist jwt=-)"
CREDS="$(v env VAULT_TOKEN="$TOKEN" vault read -format=json database/creds/ro </dev/null)"
U="$(jq -r .data.username <<<"$CREDS")"; P="$(jq -r .data.password <<<"$CREDS")"
echo "username=$U  password=(masqué)  ttl=$(jq -r .lease_duration <<<"$CREDS")s"
k delete pod psql-test -n todolist --ignore-not-found >/dev/null
k run psql-test -n todolist --image=alpine/psql --restart=Never --env="PGPASSWORD=$P" --command -- sleep 120 >/dev/null
trap 'k delete pod psql-test -n todolist --wait=false >/dev/null' EXIT
k wait --for=condition=Ready pod/psql-test -n todolist --timeout=60s >/dev/null
for q in "SELECT * FROM items;" "INSERT INTO items (title) VALUES ('Test item');" "DELETE FROM items WHERE title = 'Test item';"; do
  echo "tpkubernetes=> $q"
  k exec -n todolist psql-test -- psql -h postgres.db.svc.cluster.local -U "$U" -d tpkubernetes -c "$q" 2>&1 | grep -v "exit code" || true
done
