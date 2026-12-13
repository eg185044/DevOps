#!/usr/bin/env bash
# One-time: put your Grafana Cloud metrics credentials into the Ansible Vault
# (ansible/group_vars/secrets-vault.yml, stays encrypted) and refresh the
# Jenkins credential. The next 1-create-ec2 run then installs Grafana Alloy
# on the 3 servers and the dashboard fills with data.
#
# Where to find the 3 values (Grafana Cloud portal -> your stack ->
# Prometheus "Details" / "Send Metrics"):
#   URL   Remote Write Endpoint, e.g. https://prometheus-prod-XX-....grafana.net/api/prom/push
#   USER  Username / Instance ID (a number)
#   TOKEN an access-policy token with the metrics:write scope
#
#   ./scripts/grafana-cloud-setup.sh        (asks; the token is not echoed)
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root
VAULT=ansible/group_vars/secrets-vault.yml
[ -f "$VAULT" ] && [ -f ansible/.vault_pass ] || { echo "Run ./scripts/jenkins-credentials.sh first (creates the vault)" >&2; exit 1; }

read -r -p "Grafana Cloud remote_write URL: " URL
read -r -p "Grafana Cloud username / instance ID: " GUSER
read -r -s -p "Grafana Cloud token (hidden): " TOKEN; echo
case "$URL" in https://*/api/prom/push) ;; *) echo "URL must look like https://.../api/prom/push" >&2; exit 1 ;; esac
[ -n "$GUSER" ] && [ -n "$TOKEN" ] || { echo "username and token are required" >&2; exit 1; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PY="$(command -v python3 || command -v python)"
"$PY" - "$URL" "$GUSER" "$TOKEN" > "$WORK/grafana.yml" <<'P'
import json, sys
print("vault_grafana_cloud_url: " + json.dumps(sys.argv[1]))
print("vault_grafana_cloud_user: " + json.dumps(sys.argv[2]))
print("vault_grafana_cloud_token: " + json.dumps(sys.argv[3]))
P
DIR="$(pwd -W 2>/dev/null || pwd)"; WDIR="$(cd "$WORK" && (pwd -W 2>/dev/null || pwd))"
MSYS_NO_PATHCONV=1 docker run --rm -v "$DIR/ansible:/a" -v "$WDIR:/w:ro" -w /a python:3.12-slim sh -c '
  pip install -q --disable-pip-version-check --retries 10 ansible-core==2.17.7 >/dev/null 2>&1 &&
  install -m 600 .vault_pass /tmp/vp &&
  ansible-vault decrypt --vault-password-file /tmp/vp --output /tmp/v.yml group_vars/secrets-vault.yml &&
  grep -v "^vault_grafana_cloud_" /tmp/v.yml > /tmp/new.yml; cat /w/grafana.yml >> /tmp/new.yml &&
  ansible-vault encrypt --vault-password-file /tmp/vp --output group_vars/secrets-vault.yml /tmp/new.yml'
head -1 "$VAULT" | grep -q '^\$ANSIBLE_VAULT' || { echo "vault is not encrypted - aborting" >&2; exit 1; }
echo "Vault updated (still encrypted)."
./scripts/jenkins-credentials.sh >/dev/null && echo "Jenkins credential ansible-secrets-vault refreshed."
echo "Next: run the Jenkins job 1-create-ec2 (plan = no changes) -> Ansible installs Grafana Alloy."
echo "Then import observability/dashboards/ec2-grafana-cloud.json in Grafana Cloud."
