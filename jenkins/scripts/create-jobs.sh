#!/usr/bin/env bash
# Idempotently (re)creates ci-application and cd-application by triggering
# the "seed-job" pipeline (defined inline in jenkins/jcasc/jenkins.yaml),
# which runs Job DSL against jenkins/jobs/seed.groovy. This is the CLI/API
# script referenced by the task's "jobs created as code" requirement -
# nothing here is a manual click through the Jenkins UI.
#
# Talks to Jenkins over a temporary `kubectl port-forward` (no Ingress
# required) using the admin credential already stored in the
# jenkins-admin-credentials Secret - never prints the password.
set -euo pipefail

LOCAL_PORT="${LOCAL_PORT:-18080}"
NAMESPACE="jenkins"

command -v curl >/dev/null || { echo "curl is required" >&2; exit 1; }

ADMIN_USER="$(kubectl get secret jenkins-admin-credentials -n "$NAMESPACE" -o jsonpath='{.data.admin-user}' | base64 -d)"
ADMIN_PASSWORD="$(kubectl get secret jenkins-admin-credentials -n "$NAMESPACE" -o jsonpath='{.data.admin-password}' | base64 -d)"

echo "==> Starting temporary port-forward on 127.0.0.1:${LOCAL_PORT}"
kubectl port-forward -n "$NAMESPACE" svc/jenkins-controller "${LOCAL_PORT}:8080" >/tmp/create-jobs-portforward.log 2>&1 &
PF_PID=$!
trap 'kill "$PF_PID" 2>/dev/null || true' EXIT

BASE_URL="http://127.0.0.1:${LOCAL_PORT}"
# Since Jenkins 2.176 a CSRF crumb is only valid together with the session
# cookie it was issued under - without a shared cookie jar the POST below
# is rejected with HTTP 403 even though the crumb header is present.
COOKIE_JAR="$(mktemp)"
trap 'kill "$PF_PID" 2>/dev/null || true; rm -f "$COOKIE_JAR"' EXIT
jcurl() { curl -s -u "${ADMIN_USER}:${ADMIN_PASSWORD}" -c "$COOKIE_JAR" -b "$COOKIE_JAR" "$@"; }
# Prints a field of the seed-job's last build, or a default if there is none yet.
last_build_field() {
  jcurl "${BASE_URL}/job/seed-job/lastBuild/api/json" \
    | python3 -c "import json,sys
try: print(json.load(sys.stdin).get('$1'))
except Exception: print('$2')" 2>/dev/null || echo "$2"
}

echo "==> Waiting for Jenkins to answer..."
for _ in $(seq 1 60); do
  [ "$(jcurl -o /dev/null -w '%{http_code}' "${BASE_URL}/login")" = "200" ] && break
  sleep 2
done

echo "==> Fetching CSRF crumb"
CRUMB_HEADER="$(jcurl "${BASE_URL}/crumbIssuer/api/json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["crumbRequestField"] + ": " + d["crumb"])')"

PREV_BUILD="$(last_build_field number 0)"
echo "==> Triggering seed-job (creates/updates ci-application + cd-application)"
HTTP="$(jcurl -H "${CRUMB_HEADER}" -X POST "${BASE_URL}/job/seed-job/build" -o /dev/null -w '%{http_code}')"
echo "    HTTP ${HTTP}"
case "$HTTP" in 2*) ;; *) echo "Could not trigger seed-job (HTTP ${HTTP})." >&2; exit 1 ;; esac

# The first run has to schedule an agent Pod and pull its images - allow 10 min.
echo "==> Waiting for seed-job to finish..."
for _ in $(seq 1 300); do
  if [ "$(last_build_field number 0)" != "$PREV_BUILD" ] && [ "$(last_build_field building True)" = "False" ]; then
    break
  fi
  sleep 2
done

RESULT="$(last_build_field result NONE)"
echo "==> seed-job result: ${RESULT}"

jcurl "${BASE_URL}/job/ci-application/api/json" -o /dev/null -w "ci-application job exists: HTTP %{http_code}\n"
jcurl "${BASE_URL}/job/cd-application/api/json" -o /dev/null -w "cd-application job exists: HTTP %{http_code}\n"

if [ "$RESULT" != "SUCCESS" ]; then
  echo "seed-job did not succeed - check ${BASE_URL}/job/seed-job/lastBuild/console (via port-forward)." >&2
  exit 1
fi
echo "Done: ci-application and cd-application are created/updated."
