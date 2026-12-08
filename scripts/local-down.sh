#!/usr/bin/env bash
# Removes everything scripts/local-up.sh created on the local cluster.
# The cluster itself is left running (Docker Desktop: disable Kubernetes in
# Settings to stop it; kind: `kind delete cluster --name <name>`).
set -euo pipefail

CTX="$(kubectl config current-context)"
case "$CTX" in
  docker-desktop|kind-*) ;;
  *) echo "Refusing to run against context '$CTX' - local clusters only." >&2; exit 1 ;;
esac

if ! helm version >/dev/null 2>&1; then
  for d in "${LOCALAPPDATA:-}"/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64 \
           /c/Users/*/AppData/Local/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64; do
    if [ -x "$d/helm.exe" ]; then export PATH="$d:$PATH"; break; fi
  done
fi

helm uninstall cv-platform -n devops-app-dev --wait 2>/dev/null || true
helm uninstall cv-platform -n devops-app --wait 2>/dev/null || true
helm uninstall jenkins-controller -n jenkins --wait 2>/dev/null || true
helm uninstall kube-prometheus-stack -n observability --wait 2>/dev/null || true
for ns in devops-app-dev devops-app jenkins observability registry; do
  kubectl delete namespace "$ns" --ignore-not-found --wait=false
done
kubectl delete clusterrolebinding jenkins-cd-deploy-namespaces --ignore-not-found
kubectl delete clusterrole cd-deployer-namespaces --ignore-not-found
echo "Local stack removed (namespaces finish terminating in the background)."
