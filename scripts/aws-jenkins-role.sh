#!/usr/bin/env bash
# One-time: create the IAM role the local Jenkins uses for Terraform/AWS.
#
# Why: `aws login` hands out 15-minute credentials - shorter than a
# Terraform apply (RDS alone takes ~10 min). scripts/jenkins-credentials.sh
# assumes this role for 1 hour instead and gives Jenkins those credentials.
#
# Least privilege for this project:
#   - trusted ONLY by your own sign-in role (the `aws login` identity)
#   - PowerUserAccess (everything except IAM/Organizations)
#   - IAM only on roles/instance-profiles/policies named <project>-*
#     (what Terraform creates), plus read-only IAM and service-linked roles
#
#   AWS_PROFILE=glikerez-eu-north-1 ./scripts/aws-jenkins-role.sh
#
# Idempotent. Remove with:
#   aws iam delete-role-policy --role-name jenkins-cv-platform-deployer --policy-name terraform-project-iam
#   aws iam detach-role-policy --role-name jenkins-cv-platform-deployer --policy-arn arn:aws:iam::aws:policy/PowerUserAccess
#   aws iam delete-role --role-name jenkins-cv-platform-deployer
set -euo pipefail
export AWS_PROFILE="${AWS_PROFILE:-glikerez-eu-north-1}"
ROLE="${JENKINS_AWS_ROLE:-jenkins-cv-platform-deployer}"
PROJECT="${PROJECT_NAME:-erez-cv-devops}"

ARN="$(aws sts get-caller-identity --query Arn --output text)"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
# arn:aws:sts::<acct>:assumed-role/<RoleName>/<session> -> the IAM role ARN
CALLER_ROLE="$(echo "$ARN" | sed -E 's#^arn:aws:sts::[0-9]+:assumed-role/([^/]+)/.*#\1#')"
CALLER_ROLE_ARN="$(aws iam get-role --role-name "$CALLER_ROLE" --query Role.Arn --output text)"
echo "Trusting: $CALLER_ROLE_ARN"

TRUST=$(cat <<J
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
  "Principal":{"AWS":"arn:aws:iam::${ACCOUNT}:root"},"Action":"sts:AssumeRole",
  "Condition":{"ArnEquals":{"aws:PrincipalArn":"${CALLER_ROLE_ARN}"}}}]}
J
)
IAM_POLICY=$(cat <<J
{"Version":"2012-10-17","Statement":[
 {"Sid":"ProjectIam","Effect":"Allow","Action":"iam:*","Resource":[
   "arn:aws:iam::${ACCOUNT}:role/${PROJECT}-*",
   "arn:aws:iam::${ACCOUNT}:instance-profile/${PROJECT}-*",
   "arn:aws:iam::${ACCOUNT}:policy/${PROJECT}-*",
   "arn:aws:iam::${ACCOUNT}:oidc-provider/*"]},
 {"Sid":"ReadIam","Effect":"Allow","Action":["iam:Get*","iam:List*"],"Resource":"*"},
 {"Sid":"ServiceLinkedRoles","Effect":"Allow","Action":"iam:CreateServiceLinkedRole","Resource":"*"}]}
J
)

if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE" --policy-document "$TRUST"
else
  aws iam create-role --role-name "$ROLE" --assume-role-policy-document "$TRUST" \
    --description "Local Jenkins: Terraform/Ansible deploys of ${PROJECT} (1h sessions)" >/dev/null
fi
aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/PowerUserAccess
aws iam put-role-policy --role-name "$ROLE" --policy-name terraform-project-iam --policy-document "$IAM_POLICY"
echo "Role ready: $(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text)"
echo "Next: ./scripts/jenkins-credentials.sh aws   (now gives Jenkins 1-hour credentials)"
