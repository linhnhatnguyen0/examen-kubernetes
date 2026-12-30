#!/usr/bin/env bash
# Vérifie l'Ingress. PORT=443 HTTP_PORT=80 avec "minikube tunnel", sinon port-forward 8443/8080.
PORT="${PORT:-8443}" HTTP_PORT="${HTTP_PORT:-8080}"
c() { curl -sk --max-time 8 --resolve "app.localhost:$PORT:127.0.0.1" --resolve "app.localhost:$HTTP_PORT:127.0.0.1" "$@"; }
B="https://app.localhost:$PORT"
c -o /dev/null -w "/ -> %{http_code} %{content_type}\n" "$B/"
c -w "\n/api/items -> %{http_code}\n" "$B/api/items"
c -w "\n/ready -> %{http_code}\n" "$B/ready"
c -o /dev/null -w "http -> %{http_code} vers %{redirect_url}\n" "http://app.localhost:$HTTP_PORT/"
openssl s_client -connect "127.0.0.1:$PORT" -servername app.localhost </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
