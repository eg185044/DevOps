#!/usr/bin/env bash
# One command to run the whole platform on a laptop Kubernetes cluster
# (Docker Desktop Kubernetes in "kind" mode, or plain kind) - no AWS at all.
# Idempotent: safe to re-run after any change.
#
#   ./scripts/local-up.sh                 # app only (build images + Helm deploy)
#   ./scripts/local-up.sh --all           # app + Jenkins CI/CD + observability
#   ./scripts/local-up.sh --jenkins       # app + Jenkins
#   ./scripts/local-up.sh --observability # app + Prometheus/Grafana/Alertmanager
#
# What stands in for AWS locally:
#   ECR  -> k8s/local-dev/registry.yaml   (plain-HTTP registry in the cluster)
#   RDS  -> k8s/local-dev/postgres-local.yaml
#   EBS  -> the cluster's default local-path StorageClass ("standard")
#   NLB  -> LoadBalancer Service via cloud-provider-kind, or kubectl port-forward
#   S3/SNS -> not available; /api/s3/upload and /api/sns/publish return "skipped"
#
# Tear down with ./scripts/local-down.sh.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root

WITH_JENKINS=false
WITH_OBS=false
for arg in "$@"; do
  case "$arg" in
    --all) WITH_JENKINS=true; WITH_OBS=true ;;
    --jenkins) WITH_JENKINS=true ;;
    --observability) WITH_OBS=true ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

NS=devops-app-dev
RELEASE=cv-platform               # same release cd-Jenkinsfile upgrades
CHART=k8s/helm/cv-platform
REGISTRY_HOST=registry.registry.svc.cluster.local:5000
REGISTRY_CLUSTER_IP=10.96.200.200 # fixed in k8s/local-dev/registry.yaml
GIT_REPO_URL="${GIT_REPO_URL:-$(git remote get-url origin 2>/dev/null | sed -E 's#^git@github.com:#https://github.com/#')}"
DB_PASSWORD="${DB_PASSWORD:-localtest123}"   # throwaway local Postgres only

# Git Bash on Windows can't execute winget's symlinked helm.exe - fall back
# to the real binary inside the winget package folder.
if ! helm version >/dev/null 2>&1; then
  for d in "${LOCALAPPDATA:-}"/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64 \
           /c/Users/*/AppData/Local/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64; do
    if [ -x "$d/helm.exe" ]; then export PATH="$d:$PATH"; break; fi
  done
fi
for tool in docker kubectl helm; do
  command -v "$tool" >/dev/null && "$tool" version >/dev/null 2>&1 \
    || { echo "Missing or broken required tool: $tool" >&2; exit 1; }
done

CTX="$(kubectl config current-context)"
case "$CTX" in
  docker-desktop|kind-*) echo "==> Using local cluster context: $CTX" ;;
  *) echo "Refusing to run against context '$CTX' - this script is for a local cluster only." >&2; exit 1 ;;
esac

echo "==> 1/5  Local registry (ECR stand-in) + node-side pull mapping"
kubectl apply -f k8s/local-dev/registry.yaml >/dev/null
kubectl -n registry rollout status deploy/registry --timeout=180s >/dev/null
# Nodes can't resolve cluster DNS, so tell each node's containerd that
# $REGISTRY_HOST lives at the registry Service's fixed ClusterIP.
for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  docker exec "$node" sh -c "
    mkdir -p '/etc/containerd/certs.d/${REGISTRY_HOST}' &&
    printf 'server = \"http://${REGISTRY_HOST}\"\n\n[host.\"http://${REGISTRY_CLUSTER_IP}:5000\"]\n  capabilities = [\"pull\", \"resolve\"]\n' \
      > '/etc/containerd/certs.d/${REGISTRY_HOST}/hosts.toml'"
  echo "    node $node -> ${REGISTRY_HOST} mapped"
done

echo "==> 2/5  Build application images (tag :local)"
for svc in frontend backend worker; do
  docker build -q -t "erez-cv-devops-${svc}:local" "app/${svc}" >/dev/null
  echo "    erez-cv-devops-${svc}:local"
done
if [[ "$CTX" == kind-* ]] && command -v kind >/dev/null; then
  # Plain kind doesn't share the host image store the way Docker Desktop does.
  for svc in frontend backend worker; do
    kind load docker-image "erez-cv-devops-${svc}:local" --name "${CTX#kind-}"
  done
fi

echo "==> 3/5  Namespace, throwaway Postgres (RDS stand-in), DB Secret"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# The chart renders its own Namespace object - let Helm adopt this one.
kubectl label namespace "$NS" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
kubectl annotate namespace "$NS" meta.helm.sh/release-name="$RELEASE" \
  meta.helm.sh/release-namespace="$NS" --overwrite >/dev/null
sed "s/namespace: devops-app$/namespace: ${NS}/" k8s/local-dev/postgres-local.yaml | kubectl apply -f - >/dev/null
kubectl -n "$NS" rollout status deploy/postgres-local --timeout=180s >/dev/null
kubectl -n "$NS" create secret generic "${RELEASE}-db-credentials" \
  --from-literal=DB_HOST="postgres-local.${NS}.svc.cluster.local" \
  --from-literal=DB_USERNAME=erezadmin \
  --from-literal=DB_PASSWORD="${DB_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

echo "==> 4/5  Helm deploy ($RELEASE -> $NS)"
helm upgrade --install "$RELEASE" "$CHART" -n "$NS" \
  -f "$CHART/values-dev.yaml" -f "$CHART/values-local.yaml" \
  --wait --timeout 6m >/dev/null
kubectl -n "$NS" get pods

echo "==> 5/5  Optional components"
if $WITH_JENKINS; then
  GIT_REPO_URL="$GIT_REPO_URL" \
  ECR_REGISTRY="$REGISTRY_HOST" \
  REGISTRY_INSECURE=true \
  STORAGE_CLASS=standard \
  HELM_EXTRA_VALUES="$CHART/values-local.yaml" \
  HELM_RELEASE_NAME="$RELEASE" \
    ./jenkins/scripts/install-jenkins.sh
  ./jenkins/scripts/create-jobs.sh
fi
if $WITH_OBS; then
  STORAGE_CLASS=standard ./observability/scripts/install-observability.sh
fi

cat <<EOF

Done. Open the CV site:
  kubectl -n $NS port-forward svc/${RELEASE}-frontend-svc 8080:80
  -> http://localhost:8080   (API: /api/health, /api/db/init, /api/db/events)
EOF
if $WITH_JENKINS; then cat <<EOF
Jenkins:
  kubectl -n jenkins port-forward svc/jenkins-controller 8081:8080
  -> http://localhost:8081   user: admin
  password: kubectl -n jenkins get secret jenkins-admin-credentials -o jsonpath='{.data.admin-password}' | base64 -d
EOF
fi
if $WITH_OBS; then cat <<EOF
Grafana:
  kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80
  -> http://localhost:3000   user: admin
  password: kubectl -n observability get secret grafana-admin-credentials -o jsonpath='{.data.admin-password}' | base64 -d
EOF
fi
