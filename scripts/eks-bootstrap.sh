#!/usr/bin/env bash
# After `terraform apply` (enable_eks = true): wire the new EKS cluster up so
# the Helm chart, Jenkins CI/CD and (optionally) observability run on it.
# Idempotent - safe to re-run.
#
#   export AWS_PROFILE=glikerez-eu-north-1
#   DB_PASSWORD='<same as terraform.tfvars db_password>' ./scripts/eks-bootstrap.sh [--observability]
#
# Steps:
#   1. kubeconfig for the cluster
#   2. gp3 StorageClass (EBS CSI; the repo's charts all ask for "gp3")
#   3. ingress-nginx (internet-facing NLB) - the chart's Ingress uses className nginx
#   4. App namespaces + DB Secret pointing at RDS (cd-Jenkinsfile deploys
#      with secrets.create=false, so the Secret must exist beforehand)
#   5. ConfigMap jenkins/cv-platform-helm-overlay = `terraform output helm_values_aws`
#      (mounted into the CD agent at /helm-overlay - AWS ARNs never go into Git)
#   6. Jenkins (ECR registry + IRSA role for kaniko) and the two pipeline jobs
#   7. Optional: Prometheus/Grafana/Alertmanager
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root

WITH_OBS=false
for arg in "$@"; do
  case "$arg" in
    --observability) WITH_OBS=true ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

export AWS_PROFILE="${AWS_PROFILE:-glikerez-eu-north-1}"
DB_PASSWORD="${DB_PASSWORD:?Set DB_PASSWORD to the RDS password (terraform.tfvars db_password)}"
RELEASE=cv-platform
APP_NAMESPACES="devops-app-dev devops-app"
GIT_REPO_URL="${GIT_REPO_URL:-$(git remote get-url origin | sed -E 's#^git@github.com:#https://github.com/#')}"

# Git Bash on Windows can't execute winget's symlinked helm.exe.
if ! helm version >/dev/null 2>&1; then
  for d in "${LOCALAPPDATA:-}"/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64 \
           /c/Users/*/AppData/Local/Microsoft/WinGet/Packages/Helm.Helm_*/windows-amd64; do
    [ -x "$d/helm.exe" ] && export PATH="$d:$PATH" && break
  done
fi

# TF_OUTPUT_DIR (set by the Jenkinsfile): one file per output, so this script
# needs no Terraform/state of its own.
tfout() {
  if [ -n "${TF_OUTPUT_DIR:-}" ]; then cat "$TF_OUTPUT_DIR/$1"
  else ./scripts/tf.sh output -raw "$1" | tr -d '\r'; fi
}

echo "==> Reading Terraform outputs"
REGION="$(tfout aws_region)"
CLUSTER="$(tfout eks_cluster_name)"
ECR_REGISTRY="$(tfout ecr_registry)"
CI_ROLE="$(tfout jenkins_ci_role_arn)"
RDS_HOST="$(tfout rds_endpoint)"
DB_USER="$(tfout db_username)"
OVERLAY="$(mktemp)"; trap 'rm -f "$OVERLAY"' EXIT
tfout helm_values_aws > "$OVERLAY"
[ -n "$CLUSTER" ] && [ "$CLUSTER" != "null" ] || { echo "enable_eks is false - nothing to bootstrap." >&2; exit 1; }
echo "    cluster=$CLUSTER region=$REGION registry=$ECR_REGISTRY rds=$RDS_HOST"

echo "==> 1/7  kubeconfig"
aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" --profile "$AWS_PROFILE" --alias "$CLUSTER"
kubectl get nodes -o wide

echo "==> 2/7  gp3 StorageClass (default)"
kubectl apply -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
parameters:
  type: gp3
  encrypted: "true"
YAML
kubectl annotate storageclass gp2 storageclass.kubernetes.io/is-default-class=false --overwrite 2>/dev/null || true

echo "==> 3/7  ingress-nginx (NLB)"
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null 2>&1 || true
helm repo update ingress-nginx >/dev/null
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress-nginx --create-namespace \
  --set controller.service.annotations."service\.beta\.kubernetes\.io/aws-load-balancer-type"=nlb \
  --set controller.metrics.enabled=true \
  --wait --timeout 10m >/dev/null

echo "==> 4/7  App namespaces + DB Secret (RDS)"
for ns in $APP_NAMESPACES; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # Let the cv-platform Helm release adopt the pre-created namespace.
  kubectl label namespace "$ns" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
  kubectl annotate namespace "$ns" meta.helm.sh/release-name="$RELEASE" \
    meta.helm.sh/release-namespace="$ns" --overwrite >/dev/null
  kubectl -n "$ns" create secret generic "${RELEASE}-db-credentials" \
    --from-literal=DB_HOST="$RDS_HOST" \
    --from-literal=DB_USERNAME="$DB_USER" \
    --from-literal=DB_PASSWORD="$DB_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done

echo "==> 5/7  Helm overlay ConfigMap for the CD agent"
kubectl apply -f jenkins/namespace.yaml >/dev/null
kubectl -n jenkins create configmap cv-platform-helm-overlay \
  --from-file=values.yaml="$OVERLAY" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

echo "==> 6/7  Jenkins + jobs"
GIT_REPO_URL="$GIT_REPO_URL" \
ECR_REGISTRY="$ECR_REGISTRY" \
CI_IAM_ROLE_ARN="$CI_ROLE" \
AWS_REGION="$REGION" \
STORAGE_CLASS=gp3 \
REGISTRY_INSECURE=false \
HELM_EXTRA_VALUES=/helm-overlay/values.yaml \
HELM_RELEASE_NAME="$RELEASE" \
  ./jenkins/scripts/install-jenkins.sh
./jenkins/scripts/create-jobs.sh

if $WITH_OBS; then
  echo "==> 7/7  Observability"
  STORAGE_CLASS=gp3 ./observability/scripts/install-observability.sh
else
  echo "==> 7/7  Observability skipped (pass --observability)"
fi

LB="$(kubectl -n ingress-nginx get svc ingress-nginx-controller -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
cat <<MSG

Done. CI (ci-application) builds -> pushes to ECR -> triggers CD into devops-app-dev.
  Jenkins UI : kubectl -n jenkins port-forward svc/jenkins-controller 8080:8080
  App (dev)  : curl -H 'Host: cv-dev.example.com' http://${LB}/
Tear everything down (stops the bill): ./scripts/eks-down.sh
MSG
