#!/usr/bin/env bash
# Jobs as code for the LOCAL docker-compose Jenkins (http://localhost:8080).
# Creates / updates, all from the root Jenkinsfile in Git:
#
#   final_aws_devops_project  CI (build, test, scan, smoke test) + ACTION menu
#   1-create-ec2              PATH A: Terraform apply -> Ansible (create)
#   2-remove-ec2              Terraform destroy (delete)
#   3-start-ec2               start the 4 EC2 servers
#   4-stop-ec2                stop the 4 EC2 servers
#
# and a "CV Platform" view listing them. A job named after an action always
# runs that action (see "Check inputs" in the Jenkinsfile). Idempotent.
#
#   ./jenkins/local/create-jobs.sh
# Env: JENKINS_URL, JENKINS_USER, JENKINS_PASSWORD (default: ~/jenkins-server/.env),
#      GIT_REPO_URL (default: this repo's origin), GIT_BRANCH (main)
set -euo pipefail
cd "$(dirname "$0")/../.."   # repo root

JENKINS_URL="${JENKINS_URL:-http://localhost:8080}"
JENKINS_USER="${JENKINS_USER:-admin}"
if [ -z "${JENKINS_PASSWORD:-}" ] && [ -f "$HOME/jenkins-server/.env" ]; then
  JENKINS_PASSWORD="$(sed -n 's/^JENKINS_ADMIN_PASSWORD=//p' "$HOME/jenkins-server/.env" | tr -d '\r"')"
fi
: "${JENKINS_PASSWORD:?Set JENKINS_PASSWORD (Jenkins admin password)}"
GIT_REPO_URL="${GIT_REPO_URL:-$(git remote get-url origin | sed -E 's#^git@github.com:#https://github.com/#')}"
GIT_BRANCH="${GIT_BRANCH:-main}"
PY="$(command -v python3 || command -v python)"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/jobs.groovy" <<G
import jenkins.model.Jenkins
import hudson.model.ListView
import hudson.plugins.git.GitSCM
import hudson.plugins.git.BranchSpec
import org.jenkinsci.plugins.workflow.job.WorkflowJob
import org.jenkinsci.plugins.workflow.cps.CpsScmFlowDefinition

def j = Jenkins.get()
def jobs = [
  'final_aws_devops_project': 'CI: Terraform validate, Ansible syntax, unit tests, build 3 images, Trivy, smoke test. Build with Parameters -> ACTION for the other steps.',
  '1-create-ec2'            : 'PATH A (create): Terraform plan -> approve -> apply (VPC, 4 Ubuntu 22.04 EC2, NLB, RDS, S3, SNS, 08:00-22:00 schedule) -> Ansible controller -> SSH:22 -> app servers -> NLB smoke test.',
  '2-remove-ec2'            : 'PATH A (delete): Terraform destroy plan -> approve -> destroy everything 1-create-ec2 created.',
  '3-start-ec2'             : 'Start the 4 EC2 servers now (AWS also starts them daily at 08:00 Asia/Jerusalem).',
  '4-stop-ec2'              : 'Stop the 4 EC2 servers now (AWS also stops them daily at 22:00 Asia/Jerusalem).',
]
jobs.each { name, desc ->
  def job = j.getItem(name) ?: j.createProject(WorkflowJob, name)
  def scm = new GitSCM(GitSCM.createRepoList('${GIT_REPO_URL}', null),
                       [new BranchSpec('*/${GIT_BRANCH}')], null, null, [])
  def flow = new CpsScmFlowDefinition(scm, 'Jenkinsfile')
  flow.setLightweight(true)
  job.setDefinition(flow)
  job.setDescription(desc)
  job.save()
  println "job  \${name}"
}
def view = j.getView('CV Platform')
if (view == null) { view = new ListView('CV Platform'); j.addView(view) }
jobs.keySet().each { view.add(j.getItem(it)) }
view.save()
println 'view CV Platform'
G

JAR="$WORK/cookies"
CRUMB="$(curl -fsS -u "$JENKINS_USER:$JENKINS_PASSWORD" -c "$JAR" -b "$JAR" "$JENKINS_URL/crumbIssuer/api/json" |
  "$PY" -c 'import json,sys;d=json.load(sys.stdin);print(d["crumbRequestField"]+":"+d["crumb"])')"
curl -fsS -u "$JENKINS_USER:$JENKINS_PASSWORD" -c "$JAR" -b "$JAR" -H "$CRUMB" \
  --data-urlencode "script@$(cygpath -m "$WORK/jobs.groovy" 2>/dev/null || echo "$WORK/jobs.groovy")" \
  "$JENKINS_URL/scriptText"
echo "Open $JENKINS_URL/view/CV%20Platform/"
