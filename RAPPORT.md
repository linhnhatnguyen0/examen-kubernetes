# Rapport : examen Kubernetes

## Architecture finale

```mermaid
flowchart LR
  U[Navigateur] -->|HTTPS app.localhost| I[ingress-nginx]
  subgraph todolist
    F[frontend nginx]
    B[backend FastAPI]
  end
  I -->|/| F
  I -->|/api| B
  F -->|/health /ready /version| B
  B --> P[(PostgreSQL + PVC, ns db)]
  V[Vault, ns vault] -->|rôles temporaires| P
  CM[cert-manager] -->|Secret TLS| I
  V -.->|PKI, bonus| CM
  PR[Prometheus, ns monitoring] -->|/metrics| B
  G[Grafana] --> PR
  FB[Fluent Bit, ns logging] -->|logs todolist| OS[OpenSearch]
  D[OpenSearch Dashboards] --> OS
```

## Déploiement

Il faut Docker, Minikube, kubectl, Helm, kubeseal et jq.

```bash
scripts/deploy.sh
```

Le script crée un profil Minikube à part, `examen`. Il passe `--context` à chaque commande et ne touche donc pas au contexte kubectl courant.

Le script installe les cinq phases, initialise la table `items` et crée l'index pattern `todolist*` dans OpenSearch Dashboards. Il a été testé sur un cluster vide et peut être relancé.

Sur un cluster neuf, les SealedSecrets du dépôt ne se déchiffrent qu'avec la clé d'origine, transmise hors Git. Il faut la restaurer avant le déploiement :

```bash
minikube start -p examen --driver=docker --cpus=6 --memory=7168 --keep-context
kubectl --context examen apply -f sealed-secrets-key.yaml
scripts/deploy.sh
```

Si le contrôleur tourne déjà, il faut le redémarrer après avoir restauré la clé : `kubectl --context examen rollout restart deploy/sealed-secrets-controller -n kube-system`. Sans la clé, on installe d'abord le contrôleur, puis `scripts/seal-secrets.sh` génère de nouveaux secrets :

```bash
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets
helm --kube-context examen upgrade --install sealed-secrets sealed-secrets/sealed-secrets --version 2.22.0 -n kube-system --set fullnameOverride=sealed-secrets-controller --wait
scripts/seal-secrets.sh
```

Pour exporter la clé à transmettre au correcteur :

```bash
kubectl --context examen get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml
```

Cette clé déchiffre tous les secrets et ne doit pas être commitée. `.gitignore` exclut le fichier.

### Accès

| Service | Commande | URL |
|---|---|---|
| Application | `sudo -E minikube tunnel -p examen` | https://app.localhost |
| Application (sans sudo) | `kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 8443:443` | https://app.localhost:8443 |
| Prometheus | `kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-prometheus 9090` | http://localhost:9090 |
| Grafana | `kubectl -n monitoring port-forward svc/prometheus-grafana 3000:80` | http://localhost:3000 |
| Vault | `kubectl -n vault port-forward svc/vault 8200` | http://localhost:8200 |
| OpenSearch Dashboards | `kubectl -n logging port-forward svc/opensearch-dashboards 5601` | http://localhost:5601 |

Les commandes kubectl du tableau prennent aussi `--context examen`.

Le mot de passe `admin` de Grafana se trouve dans un Secret :

```bash
kubectl --context examen get secret prometheus-grafana -n monitoring -o jsonpath="{.data.admin-password}" | base64 -d
```

`minikube tunnel` demande sudo pour ouvrir le port 443. Les tests ont utilisé à la place un conteneur relais, limité à 127.0.0.1, qui donne la même URL `https://app.localhost` :

```bash
docker run -d --rm --name examen-https --network examen -p 127.0.0.1:443:443 --entrypoint socat gcr.io/k8s-minikube/kicbase:v0.0.51 TCP-LISTEN:443,fork,reuseaddr TCP:$(minikube -p examen ip):443
```

## Décisions techniques

### Phase 1 : application

La base est PostgreSQL. CockroachDB était possible, mais l'application passe par `psycopg2` et n'a qu'une table. Sur un seul nœud, une base distribuée n'apporterait rien et prendrait la mémoire dont OpenSearch a besoin. Le moteur Vault et les requêtes SQL de l'énoncé visent aussi PostgreSQL.

La version retenue est PostgreSQL 17, avec le volume monté sur `/var/lib/postgresql/data` (l'image 18 a changé ce chemin). `PGDATA` pointe vers un sous-dossier. La stratégie `Recreate` évite que deux instances ouvrent le même volume pendant une mise à jour.

Les secrets sont chiffrés avec Sealed Secrets, l'un des bonus. Le mot de passe de la base est aléatoire et n'apparaît jamais en clair dans le dépôt.

Côté RBAC, le Role n'autorise que `create` sur les pods. Le frontend partage le ServiceAccount, comme demandé, mais son jeton n'est pas monté : nginx n'appelle pas l'API Kubernetes.

La probe `/health` ne dépend pas de la base. Si PostgreSQL tombe, le backend sort du Service sans que ses pods redémarrent. Les probes du frontend interrogent sa page statique.

Le conteneur du backend tourne sans root et sans capabilities Linux.

### Phase 2 : observabilité

Prometheus lit les ServiceMonitors et les PrometheusRules de tous les namespaces (`*SelectorNilUsesHelmValues: false`), ce qui évite d'ajouter un label `release` à chaque ressource. Le dashboard vient d'un ConfigMap que le sidecar Grafana charge tout seul. Il est donc recréé à chaque déploiement, sans import manuel. La PrometheusRule est celle de l'énoncé, sans modification.

Les fichiers fournis contiennent deux défauts, laissés tels quels :

- `HighErrorRate` multiplie par 100, puis `humanizePercentage` multiplie encore par 100. Le seuil est correct, mais le pourcentage affiché dans la description est 100 fois trop grand.
- La variable d'exclusion du dashboard prend la valeur littérale `Oui:|/health|/ready`. `/health` et `/ready` sont bien exclus, mais `/metrics` reste visible.

### Phase 3 : Vault

Le rôle `ro` crée un utilisateur PostgreSQL en lecture seule, valable 1 h et renouvelable jusqu'à 24 h. Le mot de passe de l'utilisateur principal n'est pas soumis à rotation.

La requête de révocation de l'énoncé échoue sur `DROP ROLE`, car le rôle garde des privilèges par défaut. Un `ALTER DEFAULT PRIVILEGES ... REVOKE` ajouté avant corrige le problème.

En bonus, `todolist-app` s'authentifie auprès de Vault avec son jeton de ServiceAccount (auth Kubernetes) et n'a accès qu'à `database/creds/ro`. L'application, elle, utilise toujours son SealedSecret, car le rôle `ro` ne lui permettrait pas d'écrire.

### Phase 4 : HTTPS

L'Ingress utilise `app-localhost-tls`, un certificat émis par l'Issuer auto-signé, et redirige HTTP vers HTTPS.

En bonus, la PKI de Vault signe un second certificat, `app-localhost-vault-tls`. cert-manager s'y authentifie avec un jeton de courte durée, donc sans token statique. L'Ingress ne se sert pas de ce certificat ; pour l'activer, il suffit d'y remplacer `secretName`.

### Phase 5 : logs

Les fichiers de `resources/` sont utilisés sans modification. Les corrections sont dans des fichiers `*-override.yaml` :

- Le nœud utilise containerd, qui écrit les logs au format CRI. Sans `multiline.parser docker, cri`, les parsers applicatifs ne reconnaissent aucune ligne.
- La regex fournie pour uvicorn exige un horodatage absent de son format par défaut. Il est devenu optionnel.
- `Health_Check On` est ajouté à Fluent Bit pour la readinessProbe du chart.
- Dans Discover, `kubernetes.pod_name` est un champ texte découpé en mots. Pour filtrer par pod avec un joker, il faut écrire `kubernetes.pod_name.keyword:backend-*`.
- Le chart OpenSearch ne connaît pas la clé `javaOpts` ; la bonne est `opensearchJavaOpts`. L'installeur de sécurité de démonstration est désactivé.

## CRD utilisés

| CRD | Fourni par | Rôle ici |
|---|---|---|
| `ServiceMonitor` | Prometheus Operator | Déclare la collecte de `/metrics` toutes les 15 s, avec les labels `pod_name` et `namespace` |
| `PrometheusRule` | Prometheus Operator | Déclare les 5 alertes du backend |
| `Prometheus`, `Alertmanager` | Prometheus Operator | Instances créées par le chart |
| `Issuer` | cert-manager | Source des certificats : auto-signée, et Vault pour le bonus |
| `Certificate` | cert-manager | Certificat voulu ; produit et renouvelle le Secret TLS |
| `ClusterIssuer` | cert-manager | Équivalent de l'Issuer pour tout le cluster ; non utilisé, un seul namespace a besoin de certificats |
| `CertificateRequest` | cert-manager | Demande interne créée pour chaque émission |
| `Order`, `Challenge` | cert-manager | Validation ACME (Let's Encrypt) ; installés mais non utilisés |
| `SealedSecret` | Sealed Secrets | Secret chiffré, déchiffrable seulement par le contrôleur |

## Limites

Le cluster n'a qu'un nœud, donc pas de haute disponibilité. L'index OpenSearch reste `yellow`, faute d'un second nœud pour le réplica. Les volumes sont de type `hostPath` : les données disparaissent avec le profil Minikube.

Vault tourne en mode dev, avec un stockage en mémoire et le token `root`. Après un redémarrage de `vault-0`, il faut relancer `scripts/configure-vault.sh`. OpenSearch n'a ni authentification ni TLS, comme dans les fichiers fournis.

Avec le driver Docker sur macOS, l'accès passe par `minikube tunnel` (sudo) ou par un port-forward. Le certificat étant auto-signé, le navigateur affiche un avertissement.

Les métriques du control plane sont désactivées, car ces composants n'écoutent que sur localhost.

Les bonus Terraform/OpenTofu et CockroachDB n'ont pas été réalisés.

## Preuves

Tout est dans `captures/`. Les images `phase3-vault-ro.png`, `phase4-https.png` et `pods.png` sont le rendu des fichiers texte du même nom.

| Phase | Fichiers |
|---|---|
| Ensemble | `pods.txt` (pods, DaemonSet Fluent Bit, releases Helm) |
| 1 | `phase1-db-indisponible.txt` (503 sans base), `phase1-validation.txt` (création et lecture d'items, pod de test, RBAC), `phase1-persistance.txt` |
| 2 | `phase2-prometheus.txt` et les captures ci-dessous |
| 3 | `phase3-vault-config.txt` (moteurs, rôle `ro`, rôle Kubernetes, PKI), `phase3-vault-ro.txt` |
| 4 | `phase4-https.txt` (routage, redirection, certificats, Secrets, adresse de l'Ingress) |
| 5 | `phase5-opensearch.txt` (index, logs par pod et par statut) |

### Pods en cours d'exécution

Tous les pods du cluster :

![Tous les pods du cluster](captures/pods.png)

### Phase 2

ServiceMonitor découvert, cible UP :

![ServiceMonitor découvert, cible UP](captures/phase2-prometheus-target.png)

Métriques du backend :

![Métriques du backend](captures/phase2-prometheus-metriques.png)

PrometheusRule chargée :

![PrometheusRule chargée](captures/phase2-prometheus-alertes.png)

Alerte BackendDown déclenchée, backend arrêté :

![Alerte BackendDown déclenchée, backend arrêté](captures/phase2-alerte-backenddown.png)

Dashboard Grafana :

![Dashboard Grafana](captures/phase2-grafana-dashboard.png)

### Phase 3

Moteurs de secrets Vault, dont PostgreSQL (database) :

![Moteurs de secrets Vault, dont PostgreSQL (database)](captures/phase3-vault-secrets-engines.png)

Authentification Kubernetes dans Vault :

![Authentification Kubernetes dans Vault](captures/phase3-vault-auth-kubernetes.png)

Identifiants dynamiques générés pour le rôle ro :

![Identifiants dynamiques générés pour le rôle ro](captures/phase3-vault-credentials.png)

Pod alpine/psql : lecture acceptée, INSERT et DELETE refusés :

![Pod alpine/psql : lecture acceptée, INSERT et DELETE refusés](captures/phase3-vault-ro.png)

### Phase 4

Application dans le navigateur, sur https://app.localhost :

![Application dans le navigateur, sur https://app.localhost](captures/phase4-app-https-navigateur.png)

Chrome affiche « Not Secure » parce que le certificat est auto-signé.

Tests sur https://app.localhost, port 443 :

![Tests sur https://app.localhost, port 443](captures/phase4-https.png)

Application ouverte sur https://app.localhost, pod de test créé :

![Application ouverte sur https://app.localhost, pod de test créé](captures/phase4-app-https.png)

### Phase 5

Index pattern todolist* :

![Index pattern todolist*](captures/phase5-opensearch-index-pattern.png)

Logs du backend et du frontend :

![Logs du backend et du frontend](captures/phase5-opensearch-discover.png)

Filtre par namespace et pod : backend :

![Filtre par namespace et pod : backend](captures/phase5-opensearch-filtre-backend.png)

Filtre par namespace et pod : frontend :

![Filtre par namespace et pod : frontend](captures/phase5-opensearch-filtre-frontend.png)
