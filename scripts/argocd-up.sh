#!/usr/bin/env bash
# PATH B (GitOps): install ArgoCD on the local cluster and let it pull the
# cv-platform Helm chart from GitHub. Run after ./scripts/local-up.sh
# (which builds the :local images, the throwaway Postgres and the DB Secret).
# Idempotent.
#
#   ./scripts/argocd-up.sh
#   UI: kubectl -n argocd port-forward svc/argocd-server 8081:443  ->  https://localhost:8081
#       user admin, password:
#       kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root
ARGOCD_VERSION="${ARGOCD_VERSION:-stable}"

CTX="$(kubectl config current-context)"
case "$CTX" in
  docker-desktop|kind-*) echo "==> Local cluster: $CTX" ;;
  *) echo "Refusing to run against '$CTX' - this script is for the local cluster." >&2; exit 1 ;;
esac

echo "==> 1/3  ArgoCD ($ARGOCD_VERSION)"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# --server-side: ArgoCD's CRDs are too big for client-side apply annotations.
kubectl apply -n argocd --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s
kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

echo "==> 2/3  Application cv-platform-local (Git -> devops-app-dev)"
kubectl apply -n argocd -f k8s/argocd/cv-platform-local-application.yaml

echo "==> 3/3  Waiting for Synced + Healthy"
for _ in $(seq 1 60); do
  S="$(kubectl -n argocd get application cv-platform-local -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
  echo "    $S"; [ "$S" = "Synced/Healthy" ] && break; sleep 10
done
kubectl -n argocd get application cv-platform-local
cat <<MSG

ArgoCD UI : kubectl -n argocd port-forward svc/argocd-server 8081:443   ->  https://localhost:8081
Login     : admin / \$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
GitOps demo: change replicaCount in k8s/helm/cv-platform/values-dev.yaml, push -> ArgoCD syncs it;
             kubectl -n devops-app-dev scale deploy/<name> --replicas=0 -> ArgoCD self-heals it back.
MSG
