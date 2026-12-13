#!/usr/bin/env bash
# Create / update the Jenkins credentials the Jenkinsfile uses, from files on
# this laptop. Secrets go straight from disk into Jenkins over localhost:
# never printed, never written into the repo.
#
#   ./scripts/jenkins-credentials.sh          # everything that can be created
#   ./scripts/jenkins-credentials.sh aws      # only refresh AWS (after each `aws login`)
#
#   aws-credentials        <- `aws configure export-credentials --profile $AWS_PROFILE`
#                             (short-lived: re-run with `aws` after every `aws login`)
#   cv-platform-tfvars     <- terraform/terraform.tfvars
#   ec2-ssh-key            <- $SSH_KEY (default ~/.ssh/glikerez-eu-north-1), user ubuntu
#   ansible-vault-pass     <- ansible/.vault_pass            (generated if missing)
#   ansible-secrets-vault  <- ansible/group_vars/secrets-vault.yml, encrypted
#                             (generated if missing: db_password from tfvars +
#                             a random Flask secret, encrypted with ansible-vault)
#
# Env: JENKINS_URL (http://localhost:8080), JENKINS_USER (admin),
#      JENKINS_PASSWORD (default: JENKINS_ADMIN_PASSWORD in ~/jenkins-server/.env),
#      AWS_PROFILE (glikerez-eu-north-1), SSH_KEY.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root

ONLY="${1:-all}"
JENKINS_URL="${JENKINS_URL:-http://localhost:8080}"
JENKINS_USER="${JENKINS_USER:-admin}"
if [ -z "${JENKINS_PASSWORD:-}" ] && [ -f "$HOME/jenkins-server/.env" ]; then
  JENKINS_PASSWORD="$(sed -n 's/^JENKINS_ADMIN_PASSWORD=//p' "$HOME/jenkins-server/.env" | tr -d '\r"')"
fi
: "${JENKINS_PASSWORD:?Set JENKINS_PASSWORD (Jenkins admin password)}"
AWS_PROFILE="${AWS_PROFILE:-glikerez-eu-north-1}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/glikerez-eu-north-1}"
TFVARS=terraform/terraform.tfvars
PY="$(command -v python3 || command -v python)"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
GROOVY="$WORK/creds.groovy"
cat > "$GROOVY" <<'G'
import com.cloudbees.plugins.credentials.CredentialsScope
import com.cloudbees.plugins.credentials.SecretBytes
import com.cloudbees.plugins.credentials.SystemCredentialsProvider
import org.jenkinsci.plugins.plaincredentials.impl.FileCredentialsImpl
import com.cloudbees.jenkins.plugins.sshcredentials.impl.BasicSSHUserPrivateKey
def p = SystemCredentialsProvider.getInstance()
// The list is copy-on-write (no iterator.remove), so replace by find + remove.
def put = { c ->
  def old = p.getCredentials().find { it.id == c.id }
  if (old != null) { p.getCredentials().remove(old) }
  p.getCredentials().add(c); println "saved ${c.id}" }
def b64 = { String s -> Base64.getDecoder().decode(s) }
def file = { String id, String name, String desc, String data ->
  put(new FileCredentialsImpl(CredentialsScope.GLOBAL, id, desc, name, SecretBytes.fromBytes(b64(data)))) }
def sshKey = { String id, String user, String desc, String data ->
  put(new BasicSSHUserPrivateKey(CredentialsScope.GLOBAL, id, user,
      new BasicSSHUserPrivateKey.DirectEntryPrivateKeySource(new String(b64(data), 'UTF-8')), null, desc)) }
G
ADDED=0
add() {  # add <file|sshKey> <id> <name-or-user> <description> <path>
  printf '%s("%s", "%s", "%s", "%s")\n' "$1" "$2" "$3" "$4" "$("$PY" -c 'import base64,sys;print(base64.b64encode(open(sys.argv[1],"rb").read()).decode())' "$5")" >> "$GROOVY"
  ADDED=$((ADDED + 1))
}
skip() { echo "SKIP  $1"; }

# --- AWS -> shared-credentials file with [default], [cv-platform], [glikerez-eu-north-1]
if [ "$ONLY" = all ] || [ "$ONLY" = aws ]; then
  # Preferred: 1-hour credentials of the Jenkins deploy role
  # (scripts/aws-jenkins-role.sh). Fallback: the 15-minute `aws login` session.
  ROLE_ARN="$(aws iam get-role --profile "$AWS_PROFILE" --role-name "${JENKINS_AWS_ROLE:-jenkins-cv-platform-deployer}" \
    --query Role.Arn --output text 2>/dev/null || true)"
  GOT=false
  if [ -n "$ROLE_ARN" ] && [ "$ROLE_ARN" != None ] &&
     aws sts assume-role --profile "$AWS_PROFILE" --role-arn "$ROLE_ARN" --role-session-name jenkins-local \
       --duration-seconds 3600 --query Credentials --output json > "$WORK/aws.json" 2>/dev/null; then
    echo "AWS   using role $ROLE_ARN (1 hour)"; GOT=true
  elif aws configure export-credentials --profile "$AWS_PROFILE" --format process > "$WORK/aws.json" 2>/dev/null; then
    echo "AWS   WARNING: short-lived sign-in credentials - run scripts/aws-jenkins-role.sh once for 1-hour sessions"; GOT=true
  fi
  if $GOT; then
    "$PY" - "$WORK/aws.json" "$WORK/aws-credentials" <<'P'
import json, sys
d = json.load(open(sys.argv[1]))
lines = []
for profile in ("default", "cv-platform", "glikerez-eu-north-1"):
    lines += [f"[{profile}]", f"aws_access_key_id = {d['AccessKeyId']}",
              f"aws_secret_access_key = {d['SecretAccessKey']}"]
    if d.get("SessionToken"):
        lines.append(f"aws_session_token = {d['SessionToken']}")
    lines.append("")
open(sys.argv[2], "w").write("\n".join(lines))
print("AWS   session expires:", d.get("Expiration", "never (long-lived keys)"))
P
    add file aws-credentials credentials "AWS credentials for Terraform/EKS (from aws configure export-credentials)" "$WORK/aws-credentials"
  else
    skip "aws-credentials - no AWS session for profile $AWS_PROFILE. Run: aws login --profile $AWS_PROFILE, then: $0 aws"
  fi
fi

if [ "$ONLY" = all ]; then
  if [ -f "$TFVARS" ]; then
    add file cv-platform-tfvars terraform.tfvars "terraform/terraform.tfvars" "$TFVARS"
  else
    skip "cv-platform-tfvars - $TFVARS not found (copy terraform.tfvars.example)"
  fi

  if [ -f "$SSH_KEY" ]; then
    add sshKey ec2-ssh-key ubuntu "EC2 SSH key ($(basename "$SSH_KEY"))" "$SSH_KEY"
  else
    skip "ec2-ssh-key - $SSH_KEY not found (set SSH_KEY=...)"
  fi

  if [ ! -f ansible/.vault_pass ]; then
    "$PY" -c 'import secrets;print(secrets.token_urlsafe(32))' > ansible/.vault_pass
    chmod 600 ansible/.vault_pass
    echo "NEW   ansible/.vault_pass (random; gitignored - keep it)"
  fi
  add file ansible-vault-pass .vault_pass "Ansible Vault password" ansible/.vault_pass

  VAULT=ansible/group_vars/secrets-vault.yml
  if [ ! -f "$VAULT" ] && [ -f "$TFVARS" ]; then
    DBP="$(sed -n -E 's/^[[:space:]]*db_password[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$TFVARS" | head -1)"
    [ -n "$DBP" ] || { echo "db_password not found in $TFVARS" >&2; exit 1; }
    "$PY" - "$DBP" > "$VAULT" <<'P'
import json, secrets, sys
print("# Created by scripts/jenkins-credentials.sh - encrypted with ansible/.vault_pass")
print("vault_db_password: " + json.dumps(sys.argv[1]))
print("vault_flask_secret_key: " + json.dumps(secrets.token_urlsafe(32)))
P
    chmod 600 "$VAULT"
    echo "NEW   $VAULT (db_password from tfvars + random Flask secret) - encrypting..."
  fi
  if [ -f "$VAULT" ] && ! head -1 "$VAULT" | grep -q '^\$ANSIBLE_VAULT'; then
    DIR="$(pwd -W 2>/dev/null || pwd)"
    MSYS_NO_PATHCONV=1 docker run --rm -v "$DIR/ansible:/a" -w /a python:3.12-slim sh -c \
      'pip install -q --disable-pip-version-check ansible-core==2.17.7 >/dev/null 2>&1 &&
       install -m 600 .vault_pass /tmp/vp &&   # Windows mounts look executable -> Ansible would run it
       ansible-vault encrypt --vault-password-file /tmp/vp group_vars/secrets-vault.yml'
  fi
  if [ -f "$VAULT" ]; then
    add file ansible-secrets-vault secrets-vault.yml "Ansible Vault-encrypted group_vars/secrets-vault.yml" "$VAULT"
  else
    skip "ansible-secrets-vault - $VAULT not found and no tfvars to generate it from"
  fi
fi

[ "$ADDED" -gt 0 ] || { echo "Nothing to upload."; exit 1; }
echo 'p.save()' >> "$GROOVY"

JAR="$WORK/cookies"
CRUMB="$(curl -fsS -u "$JENKINS_USER:$JENKINS_PASSWORD" -c "$JAR" -b "$JAR" "$JENKINS_URL/crumbIssuer/api/json" |
  "$PY" -c 'import json,sys;d=json.load(sys.stdin);print(d["crumbRequestField"]+":"+d["crumb"])')"
curl -fsS -u "$JENKINS_USER:$JENKINS_PASSWORD" -c "$JAR" -b "$JAR" -H "$CRUMB" \
  --data-urlencode "script@$(cygpath -m "$GROOVY" 2>/dev/null || echo "$GROOVY")" "$JENKINS_URL/scriptText"
