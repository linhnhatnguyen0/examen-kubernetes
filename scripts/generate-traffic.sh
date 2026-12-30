#!/usr/bin/env bash
# Trafic varié (lectures, écritures, erreurs 500) pour alimenter Grafana et OpenSearch.
B="https://app.localhost:${PORT:-8443}" N="${N:-60}"
c() { curl -sk -o /dev/null --max-time 8 --resolve "app.localhost:${PORT:-8443}:127.0.0.1" "$@"; }
for i in $(seq "$N"); do
  c "$B/"; c "$B/api/items"; c "$B/version"
  ((i % 5)) || c -XPOST -H 'content-type: application/json' -d "{\"title\":\"Item trafic $i\"}" "$B/api/items"
  ((i % 12)) || c "$B/api/error"
  sleep 0.5
done
