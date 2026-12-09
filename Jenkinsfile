// Jenkinsfile - pipeline for a STANDALONE Jenkins with access to a Docker
// daemon (the local docker-compose Jenkins on http://localhost:8080).
//
// One parameterised job drives the whole project ("Build with Parameters"):
//
//   RUN_CI     Terraform fmt/validate -> Ansible syntax check -> unit tests ->
//              docker build (3 images) -> Trivy scan -> smoke test of all 3
//              services together. Needs no AWS access.
//   TF_ACTION  none | plan | apply | destroy  - Terraform against AWS.
//              apply/destroy always show the plan first and wait for a human
//              "Proceed" click (unless AUTO_APPROVE). State lives in
//              JENKINS_HOME, so it survives the per-build workspace cleanup.
//   DEPLOY     none | ansible | k8s | both - what runs on the infrastructure:
//                ansible = Projects 1-2: Ansible (via the controller EC2)
//                          configures nginx/backend/worker on the 3 EC2s
//                k8s     = EKS: ingress-nginx, namespaces, DB secret, the
//                          in-cluster Jenkins (ci-/cd-Jenkinsfile) that builds
//                          to ECR and deploys the Helm chart
//
// Jenkins credentials it uses (create them once with
// scripts/jenkins-credentials.sh - nothing secret is in Git):
//   aws-credentials        Secret file  AWS shared-credentials file
//   cv-platform-tfvars     Secret file  terraform/terraform.tfvars
//   ec2-ssh-key            SSH key      ~/.ssh/<key_name>.pem       (ansible)
//   ansible-vault-pass     Secret file  ansible/.vault_pass         (ansible)
//   ansible-secrets-vault  Secret file  encrypted secrets-vault.yml (ansible)
//
// The Kubernetes-native pipelines (ci-Jenkinsfile / cd-Jenkinsfile) are what
// the Jenkins INSIDE the cluster runs after DEPLOY=k8s installs it.
//
// Every tool (terraform, ansible, python, trivy, aws, kubectl, helm) runs in
// a throwaway container; Jenkins itself only needs the Docker CLI.

// Terraform against the persistent state file in JENKINS_HOME.
def TF_INIT = '''
    mkdir -p "$TF_STATE_DIR"
    terraform -chdir=terraform init -input=false -no-color -reconfigure \\
      -backend-config="path=$TF_STATE_DIR/terraform.tfstate" >/dev/null
'''
// One file per output in .tfout/ for the deploy scripts (TF_OUTPUT_DIR), plus
// a readable copy as a build artifact (the grading "terraform output").
def TF_OUTPUTS = '''
    rm -rf .tfout && mkdir -p .tfout
    for o in aws_region eks_cluster_name ecr_registry jenkins_ci_role_arn \\
             rds_endpoint db_username helm_values_aws ansible_inventory \\
             ansible_controller_public_ip website_url_nlb; do
      terraform -chdir=terraform output -raw "$o" > ".tfout/$o" 2>/dev/null || : > ".tfout/$o"
    done
    terraform -chdir=terraform output -no-color > tf-outputs.txt 2>/dev/null || true
'''

// AWS + tfvars for every stage that talks to AWS. The credentials file holds
// a [default] and a [cv-platform] profile, so Terraform (default profile) and
// the scripts (AWS_PROFILE=cv-platform) both find it.
def withAws(Closure body) {
    withCredentials([file(credentialsId: 'aws-credentials', variable: 'AWS_SHARED_CREDENTIALS_FILE'),
                     file(credentialsId: 'cv-platform-tfvars', variable: 'TFVARS')]) {
        body()
    }
}

// Fail fast, with the fix, when a credential this run needs is missing.
def checkCredentials(List ids) {
    def missing = []
    for (id in ids) {
        try {
            if (id == 'ec2-ssh-key') {
                withCredentials([sshUserPrivateKey(credentialsId: id, keyFileVariable: 'K')]) { }
            } else {
                withCredentials([file(credentialsId: id, variable: 'F')]) { }
            }
        } catch (err) {
            missing << id
        }
    }
    if (missing) {
        error("Missing Jenkins credentials: ${missing.join(', ')}.\n" +
              "Create them with: ./scripts/jenkins-credentials.sh (see the header of this Jenkinsfile).")
    }
}

pipeline {
    // The controller node: it has the Docker CLI. (A Windows agent can't run
    // the Linux `sh` steps below.)
    agent { label 'built-in' }

    parameters {
        booleanParam(name: 'RUN_CI', defaultValue: true,
            description: 'Validate, unit-test, build, scan and smoke-test the 3 images (no AWS needed).')
        choice(name: 'TF_ACTION', choices: ['none', 'plan', 'apply', 'destroy'],
            description: 'Terraform against AWS. apply/destroy show the plan and wait for approval.')
        booleanParam(name: 'ENABLE_EC2_STACK', defaultValue: true,
            description: 'Terraform: VPC + 3 app EC2s + Ansible controller + NLB + RDS (Projects 1-2).')
        booleanParam(name: 'ENABLE_EKS', defaultValue: false,
            description: 'Terraform: EKS cluster + node group + ECR + IRSA (~$7/day extra). Needed for DEPLOY=k8s.')
        choice(name: 'DEPLOY', choices: ['none', 'ansible', 'k8s', 'both'],
            description: 'After Terraform: ansible = configure the EC2 servers; k8s = bootstrap EKS (ingress, Jenkins, Helm chart).')
        booleanParam(name: 'K8S_OBSERVABILITY', defaultValue: false,
            description: 'DEPLOY=k8s only: also install Prometheus/Grafana/Alertmanager.')
        booleanParam(name: 'AUTO_APPROVE', defaultValue: false,
            description: 'Skip the manual approval before terraform apply/destroy.')
    }

    options {
        timestamps()
        timeout(time: 120, unit: 'MINUTES')   // an EKS create/destroy alone takes ~20 min
        buildDiscarder(logRotator(numToKeepStr: '20'))
        disableConcurrentBuilds()             // one writer for the Terraform state
    }

    environment {
        SERVICES  = 'backend frontend worker'
        IMAGE_TAG = "ci-${env.BUILD_NUMBER}"
        TF_IMAGE  = 'hashicorp/terraform:1.13.5'
        PY_IMAGE  = 'python:3.12-slim'
        TRIVY_IMAGE = 'aquasec/trivy:0.56.2'
        TF_STATE_DIR = '/var/jenkins_home/tf-state/cv-platform'
        TF_IN_AUTOMATION = '1'
        AWS_EC2_METADATA_DISABLED = 'true'    // not on EC2 - don't wait for IMDS
    }

    stages {
        stage('Run plan') {
            steps {
                script {
                    def ansible = params.DEPLOY in ['ansible', 'both']
                    def k8s = params.DEPLOY in ['k8s', 'both']
                    echo "RUN_CI=${params.RUN_CI}  TF_ACTION=${params.TF_ACTION}  DEPLOY=${params.DEPLOY}  " +
                         "ENABLE_EC2_STACK=${params.ENABLE_EC2_STACK}  ENABLE_EKS=${params.ENABLE_EKS}"
                    if (params.TF_ACTION == 'destroy' && params.DEPLOY != 'none') {
                        error('DEPLOY must be "none" when TF_ACTION=destroy.')
                    }
                    if (params.TF_ACTION == 'apply' && ansible && !params.ENABLE_EC2_STACK) {
                        error('DEPLOY=ansible needs ENABLE_EC2_STACK=true.')
                    }
                    if (params.TF_ACTION == 'apply' && k8s && !params.ENABLE_EKS) {
                        error('DEPLOY=k8s needs ENABLE_EKS=true.')
                    }
                    def needed = []
                    if (params.TF_ACTION != 'none' || params.DEPLOY != 'none') {
                        needed += ['aws-credentials', 'cv-platform-tfvars']
                    }
                    if (ansible) {
                        needed += ['ec2-ssh-key', 'ansible-vault-pass', 'ansible-secrets-vault']
                    }
                    checkCredentials(needed)
                    sh 'git log -1 --format="Commit %h by %an: %s"'
                }
            }
        }

        stage('CI') {
            when { expression { params.RUN_CI } }
            stages {
                stage('Terraform fmt + validate') {
                    agent {
                        docker {
                            image "${TF_IMAGE}"
                            args '--entrypoint='
                            reuseNode true
                        }
                    }
                    steps {
                        sh '''
                            set -eu
                            cd terraform
                            terraform fmt -check -recursive
                            # -backend=false: no AWS credentials or state needed to
                            # prove the configuration is valid.
                            terraform init -backend=false -input=false -no-color >/dev/null
                            terraform validate -no-color
                        '''
                    }
                }

                stage('Ansible syntax check') {
                    agent {
                        docker {
                            image "${PY_IMAGE}"
                            args '-u root'
                            reuseNode true
                        }
                    }
                    steps {
                        sh '''
                            set -eu
                            pip install -q --disable-pip-version-check ansible-core==2.17.7
                            # Work on a scratch copy: the checks need placeholder
                            # inventory/vault files that must never land in the workspace.
                            rm -rf /tmp/ansible-check && cp -r ansible /tmp/ansible-check
                            cd /tmp/ansible-check
                            cp inventory.ini.example inventory.ini
                            cp group_vars/secrets-vault.yml.example group_vars/secrets-vault.yml
                            echo placeholder > .vault_pass && chmod 600 .vault_pass
                            chmod 755 .   # Ansible ignores ansible.cfg in world-writable dirs
                            for pb in site.yml nginx-role-playbook.yml; do
                              ansible-playbook -i inventory.ini --syntax-check "$pb"
                            done
                        '''
                    }
                }

                stage('Unit tests') {
                    agent {
                        docker {
                            image "${PY_IMAGE}"
                            args '-u root'
                            reuseNode true
                        }
                    }
                    steps {
                        sh '''
                            set -eu
                            mkdir -p test-results
                            for svc in backend worker; do
                              echo "== ${svc} =="
                              pip install -q --disable-pip-version-check -r "app/${svc}/requirements.txt" pytest
                              (cd "app/${svc}" && python -m pytest -q --junitxml="../../test-results/${svc}.xml")
                            done
                        '''
                    }
                    post {
                        always {
                            junit allowEmptyResults: true, testResults: 'test-results/*.xml'
                        }
                    }
                }

                stage('Docker build') {
                    steps {
                        sh '''
                            set -eu
                            retry() {  # retry <attempts> <command...>: survive flaky downloads
                              max="$1"; shift; n=1
                              until "$@"; do
                                [ "$n" -ge "$max" ] && return 1
                                echo "attempt $n failed - retrying in $((n * 10))s"; sleep $((n * 10)); n=$((n + 1))
                              done
                            }
                            for svc in ${SERVICES}; do
                              # Refresh the base image first (picks up security fixes).
                              # If the registry is unreachable, fall back to the cached copy.
                              base="$(awk 'toupper($1)=="FROM" {print $2; exit}' "app/${svc}/Dockerfile")"
                              retry 3 docker pull -q "$base" || echo "WARNING: could not refresh ${base}; using cached image"
                              echo "== Building erez-cv-devops-${svc}:${IMAGE_TAG} =="
                              retry 2 docker build -t "erez-cv-devops-${svc}:${IMAGE_TAG}" "app/${svc}"
                            done
                        '''
                    }
                }

                stage('Image scan (Trivy)') {
                    steps {
                        // Same gate as ci-Jenkinsfile: fail on CRITICAL vulnerabilities
                        // that already have a fix available.
                        // Exit codes: 2 = CRITICAL vulnerabilities found (gate fails, no
                        // retry). Trivy itself exits 1 on scanner trouble (DB download or
                        // image-read timeout on a slow Docker socket) -> retry.
                        sh '''
                            set -u
                            for svc in ${SERVICES}; do
                              echo "== Scanning erez-cv-devops-${svc}:${IMAGE_TAG} =="
                              for attempt in 1 2 3; do
                                docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
                                  -v trivy-cache:/root/.cache "${TRIVY_IMAGE}" image \
                                  --timeout 15m --severity CRITICAL --ignore-unfixed \
                                  --exit-code 2 --no-progress \
                                  "erez-cv-devops-${svc}:${IMAGE_TAG}"
                                rc=$?
                                [ "$rc" -eq 0 ] && break
                                [ "$rc" -eq 2 ] && { echo "CRITICAL vulnerabilities in ${svc}"; exit 1; }
                                [ "$attempt" -eq 3 ] && { echo "Trivy failed 3 times (rc=$rc)"; exit "$rc"; }
                                echo "Trivy error (rc=$rc), retrying in 15s..."; sleep 15
                              done
                            done
                        '''
                    }
                }

                stage('Smoke test (all 3 services together)') {
                    steps {
                        // Run the three images the way they run in production: on one
                        // private network where the frontend's nginx reaches the others
                        // by the names "backend" and "worker" (see app/frontend/nginx.conf).
                        // Checks each service's /health, then the frontend -> backend and
                        // frontend -> worker reverse-proxy routes end to end.
                        // No host ports are published, so parallel builds never collide.
                        sh '''
                            set -eu
                            NET="ci-net-${BUILD_NUMBER}"
                            docker network create "$NET" >/dev/null
                            run() {  # $1=service, $2=network alias (optional)
                              docker run -d --name "ci-${1}-${BUILD_NUMBER}" --network "$NET" \
                                ${2:+--network-alias "$2"} "erez-cv-devops-${1}:${IMAGE_TAG}" >/dev/null
                            }
                            run backend backend
                            run worker worker
                            run frontend

                            probe() {  # $1=container service, $2=client (python|wget), $3=URL, $4=label
                              name="ci-${1}-${BUILD_NUMBER}"
                              for i in $(seq 1 30); do
                                if [ "$2" = python ]; then
                                  # urlopen raises on any non-2xx status -> non-zero exit
                                  docker exec "$name" python -c "import urllib.request; urllib.request.urlopen('$3')" >/dev/null 2>&1 && ok=1 || ok=0
                                else
                                  docker exec "$name" wget -q -O /dev/null "$3" >/dev/null 2>&1 && ok=1 || ok=0
                                fi
                                if [ "$ok" = 1 ]; then echo "OK    $4  ($3)"; return 0; fi
                                sleep 2
                              done
                              echo "FAIL  $4  ($3)"; docker logs "$name" 2>&1 | tail -20; return 1
                            }
                            probe backend  python http://127.0.0.1:5000/health  "backend  /health"
                            probe worker   python http://127.0.0.1:5002/health  "worker   /health"
                            probe frontend wget   http://127.0.0.1:8080/health  "frontend /health"
                            probe frontend wget   http://127.0.0.1:8080/api/health    "nginx -> backend (/api/health)"
                            probe frontend wget   http://127.0.0.1:8080/worker/health "nginx -> worker  (/worker/health)"
                        '''
                    }
                }
            }
        }

        stage('Terraform plan') {
            when {
                beforeAgent true
                expression { params.TF_ACTION in ['plan', 'apply', 'destroy'] }
            }
            agent {
                docker {
                    image "${TF_IMAGE}"
                    args '--entrypoint='
                    reuseNode true
                }
            }
            steps {
                script {
                    withAws {
                        sh TF_INIT + '''
                            set -eu
                            [ "$TF_ACTION" = destroy ] && MODE=-destroy || MODE=
                            terraform -chdir=terraform plan -input=false -no-color -lock-timeout=5m $MODE \\
                              -var-file="$TFVARS" \\
                              -var "enable_ec2_stack=$ENABLE_EC2_STACK" -var "enable_eks=$ENABLE_EKS" \\
                              -out=tfplan
                            terraform -chdir=terraform show -no-color tfplan > tfplan.txt
                        ''' + TF_OUTPUTS   // outputs of the CURRENT state (needed by the cleanup before destroy)
                    }
                }
            }
            post {
                always { archiveArtifacts artifacts: 'tfplan.txt, tf-outputs.txt', allowEmptyArchive: true }
            }
        }

        stage('Approve') {
            when { expression { params.TF_ACTION in ['apply', 'destroy'] && !params.AUTO_APPROVE } }
            steps {
                timeout(time: 30, unit: 'MINUTES') {
                    input message: "terraform ${params.TF_ACTION}: review the plan above (or tfplan.txt under Build Artifacts). Proceed?",
                          ok: "Yes - ${params.TF_ACTION}"
                }
            }
        }

        // Kubernetes creates AWS resources Terraform doesn't know about (the
        // ingress NLB, EBS volumes for PVCs). Remove them through Kubernetes
        // before Terraform deletes the cluster, or the VPC delete hangs.
        stage('Kubernetes cleanup') {
            when {
                beforeAgent true
                expression { params.TF_ACTION == 'destroy' || (params.TF_ACTION == 'apply' && !params.ENABLE_EKS) }
                expression { fileExists('.tfout/eks_cluster_name') && readFile('.tfout/eks_cluster_name').trim() != '' }
            }
            agent {
                dockerfile {
                    dir 'ci/tools'
                    args '--entrypoint='
                    reuseNode true
                }
            }
            environment { KUBECONFIG = "${env.WORKSPACE}/.kube/config" }
            steps {
                script {
                    withAws {
                        sh 'SKIP_TERRAFORM=1 TF_OUTPUT_DIR="$WORKSPACE/.tfout" ./scripts/eks-down.sh'
                    }
                }
            }
        }

        stage('Terraform apply') {
            when {
                beforeAgent true
                expression { params.TF_ACTION in ['apply', 'destroy'] }
            }
            agent {
                docker {
                    image "${TF_IMAGE}"
                    args '--entrypoint='
                    reuseNode true
                }
            }
            steps {
                script {
                    withAws {
                        sh '''
                            set -eu
                            terraform -chdir=terraform apply -input=false -no-color -lock-timeout=5m tfplan
                        ''' + TF_OUTPUTS
                    }
                }
            }
            post {
                always { archiveArtifacts artifacts: 'tf-outputs.txt', allowEmptyArchive: true }
            }
        }

        stage('Terraform outputs') {
            when {
                beforeAgent true
                expression { params.TF_ACTION == 'none' && params.DEPLOY != 'none' }
            }
            agent {
                docker {
                    image "${TF_IMAGE}"
                    args '--entrypoint='
                    reuseNode true
                }
            }
            steps {
                script {
                    withAws { sh TF_INIT + TF_OUTPUTS }
                }
            }
            post {
                always { archiveArtifacts artifacts: 'tf-outputs.txt', allowEmptyArchive: true }
            }
        }

        stage('Deploy: Ansible -> EC2') {
            when {
                beforeAgent true
                expression { params.DEPLOY in ['ansible', 'both'] && params.TF_ACTION != 'destroy' }
            }
            agent {
                dockerfile {
                    dir 'ci/tools'
                    args '--entrypoint='
                    reuseNode true
                }
            }
            steps {
                withCredentials([sshUserPrivateKey(credentialsId: 'ec2-ssh-key', keyFileVariable: 'SSH_KEY'),
                                 file(credentialsId: 'ansible-vault-pass', variable: 'VAULT_PASS_FILE'),
                                 file(credentialsId: 'ansible-secrets-vault', variable: 'VAULT_SECRETS_FILE')]) {
                    // bootstrap_all.sh steps 2-6: inventory from the outputs, ship the
                    // repo to the Ansible controller, run site.yml there (backend,
                    // worker and RDS are private), smoke-test the public NLB.
                    sh '''#!/bin/bash
                        set -euo pipefail
                        install -m 600 "$VAULT_PASS_FILE" ansible/.vault_pass
                        install -m 600 "$VAULT_SECRETS_FILE" ansible/group_vars/secrets-vault.yml
                        SKIP_TERRAFORM=1 TF_OUTPUT_DIR="$WORKSPACE/.tfout" \\
                        SSH_EXTRA_OPTS="-o UserKnownHostsFile=$WORKSPACE/.known_hosts" \\
                          ./scripts/bootstrap_all.sh 2>&1 | tee ansible-deploy.txt
                    '''
                }
            }
            post {
                always {
                    sh 'rm -f ansible/.vault_pass ansible/group_vars/secrets-vault.yml'
                    archiveArtifacts artifacts: 'ansible-deploy.txt, ansible/inventory.ini', allowEmptyArchive: true
                }
            }
        }

        stage('Deploy: Kubernetes -> EKS') {
            when {
                beforeAgent true
                expression { params.DEPLOY in ['k8s', 'both'] && params.TF_ACTION != 'destroy' }
            }
            agent {
                dockerfile {
                    dir 'ci/tools'
                    args '--entrypoint='
                    reuseNode true
                }
            }
            environment { KUBECONFIG = "${env.WORKSPACE}/.kube/config" }
            steps {
                script {
                    withAws {
                        sh '''#!/bin/bash
                            set -euo pipefail
                            [ -s .tfout/eks_cluster_name ] || { echo "No EKS cluster in the Terraform state - run TF_ACTION=apply with ENABLE_EKS=true" >&2; exit 1; }
                            DB_PASSWORD="$(sed -n -E 's/^[[:space:]]*db_password[[:space:]]*=[[:space:]]*"([^"]*)".*/\\1/p' "$TFVARS" | head -1)"
                            [ -n "$DB_PASSWORD" ] || { echo "db_password not found in the cv-platform-tfvars credential" >&2; exit 1; }
                            export DB_PASSWORD
                            OBS=""; [ "$K8S_OBSERVABILITY" = true ] && OBS=--observability
                            TF_OUTPUT_DIR="$WORKSPACE/.tfout" GIT_REPO_URL="$GIT_URL" ./scripts/eks-bootstrap.sh $OBS
                        '''
                    }
                }
            }
        }
    }

    post {
        always {
            sh '''
                for svc in backend worker frontend; do
                  docker rm -f "ci-${svc}-${BUILD_NUMBER}" >/dev/null 2>&1 || true
                done
                docker network rm "ci-net-${BUILD_NUMBER}" >/dev/null 2>&1 || true
                # Keep only this build's images; older ci-* tags are pruned.
                docker images --format '{{.Repository}}:{{.Tag}}' \
                  | grep -E '^erez-cv-devops-(backend|frontend|worker):ci-' \
                  | grep -v ":${IMAGE_TAG}$" | xargs -r docker rmi >/dev/null 2>&1 || true
            '''
            cleanWs()
        }
        success {
            script {
                if (params.RUN_CI) {
                    echo "CI OK - images erez-cv-devops-{${env.SERVICES.replace(' ', ',')}}:${env.IMAGE_TAG}"
                }
                if (params.TF_ACTION != 'none') {
                    echo "terraform ${params.TF_ACTION} OK - see tfplan.txt / tf-outputs.txt under Build Artifacts"
                }
            }
        }
    }
}
