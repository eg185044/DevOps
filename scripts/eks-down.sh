#!/usr/bin/env bash
# Tear down the AWS environment cleanly.
#
# Order matters: Kubernetes creates AWS resources Terraform doesn't know
# about - the ingress-nginx NLB and the EBS volumes behind PVCs. If they still
# exist, `terraform destroy` hangs on the VPC/subnets and the volumes keep
# billing. So: remove them through Kubernetes first, then destroy.
#
#   AWS_PROFILE=glikerez-eu-north-1 ./scripts/eks-down.sh
#   SKIP_TERRAFORM=1 TF_OUTPUT_DIR=.tfout ./scripts/eks-down.sh   # Kubernetes cleanup only (Jenkinsfile)
set -euo pipefail
cd "$(dirname "$0")/.."
export AWS_PROFILE="${AWS_PROFILE:-glikerez-eu-north-1}"

if ! helm version >/dev/null 2>&1; then
  for d in "${LOCALAPPDATA:-}"/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64 \
           /c/Users/*/AppData/Local/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64; do
    [ -x "$d/helm.exe" ] && export PATH="$d:$PATH" && break
  done
fi

tfout() {
  if [ -n "${TF_OUTPUT_DIR:-}" ]; then cat "$TF_OUTPUT_DIR/$1" 2>/dev/null || true
  else ./scripts/tf.sh output -raw "$1" 2>/dev/null | tr -d '\r' || true; fi
}
CLUSTER="$(tfout eks_cluster_name)"
REGION="$(tfout aws_region)"
if [ -n "$CLUSTER" ] && [ "$CLUSTER" != "null" ] && ! kubectl config use-context "$CLUSTER" >/dev/null 2>&1; then
  aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" --alias "$CLUSTER" >/dev/null 2>&1 || true
fi
if [ -n "$CLUSTER" ] && [ "$CLUSTER" != "null" ] && kubectl config use-context "$CLUSTER" >/dev/null 2>&1; then
  echo "==> Removing Kubernetes-created AWS resources on $CLUSTER"
  for r in "cv-platform devops-app-dev" "cv-platform devops-app" "jenkins-controller jenkins" \
           "kube-prometheus-stack observability" "ingress-nginx ingress-nginx"; do
    set -- $r; helm uninstall "$1" -n "$2" --wait 2>/dev/null || true
  done
  kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' |
    while read -r ns name; do [ -n "$name" ] && kubectl -n "$ns" delete svc "$name" --wait=true; done || true
  kubectl delete pvc --all-namespaces --all --wait=true --timeout=5m 2>/dev/null || true
  echo "    waiting for load balancers / volumes to be released..."; sleep 60
else
  echo "==> No reachable EKS context - skipping Kubernetes cleanup"
fi

if [ "${SKIP_TERRAFORM:-0}" = 1 ]; then
  echo "==> SKIP_TERRAFORM=1 - the caller (Jenkinsfile) runs terraform destroy itself"
else
  echo "==> terraform destroy"
  ./scripts/tf.sh destroy
fi
