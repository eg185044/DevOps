// Jenkinsfile - the local Jenkins (http://localhost:8080, job
// final_aws_devops_project). "Build with Parameters" -> pick ONE ACTION:
//
//   ci            validate + unit-test + build + Trivy + smoke-test the 3 images
//                 (no AWS needed; also what a plain "Build Now" does)
//   1-create-ec2  PATH A: Terraform apply (VPC, 4 EC2 Ubuntu 22.04, NLB, RDS,
//                 S3, SNS, 08:00-22:00 schedule) -> outputs -> Ansible on the
//                 controller -> SSH:22 -> configures frontend/backend/worker
//   2-remove-ec2  Terraform destroy of everything step 1 created
//   3-start-ec2   start the 4 EC2 servers now (AWS also does it daily at 08:00)
//   4-stop-ec2    stop the 4 EC2 servers now  (AWS also does it daily at 22:00)
//   plan          Terraform plan only - shows what 1-create-ec2 would change
//
// jenkins/local/create-jobs.sh also creates one job per step, named
// 1-create-ec2 ... 4-stop-ec2: one click each, same Jenkinsfile.
//
// Steps 1 and 2 print the plan and wait for a "Proceed" click (AUTO_APPROVE
// skips it). Terraform state lives in JENKINS_HOME, not in the workspace.
//
// PATH B (Kubernetes) is GitOps: ArgoCD pulls k8s/helm/ from Git into the
// cluster - see argocd/ and scripts/local-up.sh. It is not driven from here.
//
// Jenkins credentials (create with ./scripts/jenkins-credentials.sh):
//   aws-credentials        Secret file  (refresh after each `aws login`)
//   cv-platform-tfvars     Secret file  terraform/terraform.tfvars
//   ec2-ssh-key            SSH key      ~/.ssh/<key_name>.pem
//   ansible-vault-pass     Secret file  ansible/.vault_pass
//   ansible-secrets-vault  Secret file  encrypted secrets-vault.yml
//
// Every tool runs in a throwaway container; Jenkins only needs the Docker CLI.

// Everything this Jenkinsfile can do; a job with one of these names runs it.
def ACTIONS = ['ci', '1-create-ec2', '2-remove-ec2', '3-start-ec2', '4-stop-ec2', 'plan']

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
    agent { label 'built-in' }   // the controller has the Docker CLI

    parameters {
        choice(name: 'ACTION',
               choices: ['ci', '1-create-ec2', '2-remove-ec2', '3-start-ec2', '4-stop-ec2', 'plan'],   // = ACTIONS
               description: 'ci = build/test only. 1 = create EC2 + Ansible, 2 = remove EC2, 3 = start EC2, 4 = stop EC2, plan = Terraform plan only.')
        booleanParam(name: 'AUTO_APPROVE', defaultValue: false,
               description: 'Skip the manual approval before terraform apply/destroy.')
    }

    options {
        timestamps()
        timeout(time: 90, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '30'))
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
        AWS_EC2_METADATA_DISABLED = 'true'
    }

    stages {
        stage('Check inputs') {
            steps {
                script {
                    // A job NAMED after an action always runs that action (the 4
                    // one-click jobs made by jenkins/local/create-jobs.sh); any
                    // other job uses the ACTION parameter (default: ci).
                    def jobAction = env.JOB_NAME.tokenize('/').last()
                    def a = (jobAction in ACTIONS) ? jobAction : (params.ACTION ?: 'ci')
                    env.RUN_ACTION = a
                    echo "ACTION=${a}  AUTO_APPROVE=${params.AUTO_APPROVE}"
                    def needed = []
                    if (a != 'ci') { needed += ['aws-credentials', 'cv-platform-tfvars'] }
                    if (a == '1-create-ec2') { needed += ['ec2-ssh-key', 'ansible-vault-pass', 'ansible-secrets-vault'] }
                    checkCredentials(needed)
                    sh 'git log -1 --format="Commit %h by %an: %s"'
                }
            }
        }

        stage('CI') {
            when { expression { env.RUN_ACTION == 'ci' } }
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
                            pip install -q --disable-pip-version-check --retries 10 --timeout 60 ansible-core==2.17.7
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
                              pip install -q --disable-pip-version-check --retries 10 --timeout 60 -r "app/${svc}/requirements.txt" pytest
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
                expression { env.RUN_ACTION in ['plan', '1-create-ec2', '2-remove-ec2'] }
            }
            agent { docker { image "${TF_IMAGE}"; args '--entrypoint='; reuseNode true } }
            steps {
                script {
                    withAws {
                        sh TF_INIT + '''
                            set -eu
                            [ "$RUN_ACTION" = 2-remove-ec2 ] && MODE=-destroy || MODE=
                            # SSH (and the EKS API) are open only to ONE IP: the public IP
                            # Jenkins runs behind right now. Home IPs change, so detect it on
                            # every run instead of trusting the value saved in tfvars.
                            MYIP="$(wget -qO- -T 10 https://checkip.amazonaws.com | tr -d '[:space:]' || true)"
                            if echo "$MYIP" | grep -Eq '^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$'; then
                              echo "allowed_ssh_cidr = $MYIP/32 (detected)"; CIDR="-var allowed_ssh_cidr=$MYIP/32"
                            else
                              echo "WARNING: could not detect the public IP - using allowed_ssh_cidr from tfvars"; CIDR=
                            fi
                            terraform -chdir=terraform plan -input=false -no-color -lock-timeout=5m $MODE \\
                              -var-file="$TFVARS" -var enable_ec2_stack=true -var enable_eks=false $CIDR \\
                              -out=tfplan
                            terraform -chdir=terraform show -no-color tfplan > tfplan.txt
                        '''
                    }
                }
            }
            post { always { archiveArtifacts artifacts: 'tfplan.txt', allowEmptyArchive: true } }
        }

        stage('Approve') {
            when { expression { env.RUN_ACTION in ['1-create-ec2', '2-remove-ec2'] && !params.AUTO_APPROVE } }
            steps {
                timeout(time: 30, unit: 'MINUTES') {
                    input message: "${env.RUN_ACTION}: review the Terraform plan above (tfplan.txt under Build Artifacts). Proceed?",
                          ok: "Yes - ${env.RUN_ACTION}"
                }
            }
        }

        stage('Terraform apply') {
            when {
                beforeAgent true
                expression { env.RUN_ACTION in ['1-create-ec2', '2-remove-ec2'] }
            }
            agent { docker { image "${TF_IMAGE}"; args '--entrypoint='; reuseNode true } }
            steps {
                script {
                    withAws {
                        // tfapply.txt = grading evidence ("Apply complete! Resources: ...")
                        sh '''
                            set -eu -o pipefail
                            terraform -chdir=terraform apply -input=false -no-color -lock-timeout=5m tfplan | tee tfapply.txt
                        ''' + TF_OUTPUTS
                    }
                }
            }
            post { always { archiveArtifacts artifacts: 'tfapply.txt, tf-outputs.txt', allowEmptyArchive: true } }
        }

        stage('Start EC2') {
            when {
                beforeAgent true
                // 1-create-ec2 too: after 22:00 the servers may be stopped by the schedule.
                expression { env.RUN_ACTION in ['1-create-ec2', '3-start-ec2'] }
            }
            agent { dockerfile { dir 'ci/tools'; args '--entrypoint='; reuseNode true } }
            steps {
                script { withAws { sh 'bash ./scripts/ec2-power.sh start' } }
            }
        }

        stage('Ansible -> EC2 (SSH 22)') {
            when {
                beforeAgent true
                expression { env.RUN_ACTION == '1-create-ec2' }
            }
            agent { dockerfile { dir 'ci/tools'; args '--entrypoint='; reuseNode true } }
            steps {
                withCredentials([sshUserPrivateKey(credentialsId: 'ec2-ssh-key', keyFileVariable: 'SSH_KEY'),
                                 file(credentialsId: 'ansible-vault-pass', variable: 'VAULT_PASS_FILE'),
                                 file(credentialsId: 'ansible-secrets-vault', variable: 'VAULT_SECRETS_FILE')]) {
                    // bootstrap_all.sh steps 2-6: inventory from Terraform outputs,
                    // ship the repo to the Ansible controller, run site.yml there
                    // (backend/worker/RDS are private), smoke-test the public NLB.
                    sh '''#!/bin/bash
                        set -euo pipefail
                        install -m 600 "$VAULT_PASS_FILE" ansible/.vault_pass
                        install -m 600 "$VAULT_SECRETS_FILE" ansible/group_vars/secrets-vault.yml
                        SKIP_TERRAFORM=1 TF_OUTPUT_DIR="$WORKSPACE/.tfout" \\
                        SSH_EXTRA_OPTS="-o UserKnownHostsFile=$WORKSPACE/.known_hosts" \\
                          bash ./scripts/bootstrap_all.sh 2>&1 | tee ansible-deploy.txt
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

        stage('Stop EC2') {
            when {
                beforeAgent true
                expression { env.RUN_ACTION == '4-stop-ec2' }
            }
            agent { dockerfile { dir 'ci/tools'; args '--entrypoint='; reuseNode true } }
            steps {
                script { withAws { sh 'bash ./scripts/ec2-power.sh stop' } }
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
            echo "${env.RUN_ACTION} OK"
        }
    }
}
