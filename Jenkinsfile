// Jenkinsfile - pipeline for a STANDALONE Jenkins with access to a Docker
// daemon (e.g. the local docker-compose Jenkins on http://localhost:8080).
//
// It validates and builds the whole project without needing AWS or
// Kubernetes:
//   Terraform fmt/validate -> Ansible syntax check -> unit tests ->
//   docker build (3 images) -> Trivy scan -> smoke test of all 3 services
//   together (health checks + nginx reverse-proxy routes)
//
// The Kubernetes-native pipelines live next to it and are used by the Jenkins
// that runs INSIDE the cluster (jenkins/): ci-Jenkinsfile builds with kaniko
// and pushes to a registry/ECR, cd-Jenkinsfile deploys the Helm chart.
//
// Requirements on the Jenkins node: Docker CLI + access to a Docker daemon,
// plugins: workflow-aggregator, docker-workflow, git, junit, timestamper,
// ws-cleanup. Every tool (terraform, ansible, python, trivy) runs in a
// throwaway container, so nothing has to be installed on Jenkins itself.
pipeline {
    // The controller node: it has the Docker CLI. (A Windows agent can't run
    // the Linux `sh` steps below.)
    agent { label 'built-in' }

    options {
        timestamps()
        timeout(time: 45, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '20'))
        disableConcurrentBuilds()
    }

    environment {
        SERVICES  = 'backend frontend worker'
        IMAGE_TAG = "ci-${env.BUILD_NUMBER}"
        TF_IMAGE  = 'hashicorp/terraform:1.13.5'
        PY_IMAGE  = 'python:3.12-slim'
        TRIVY_IMAGE = 'aquasec/trivy:0.56.2'
    }

    stages {
        stage('Checkout info') {
            steps {
                sh 'git log -1 --format="Commit %h by %an: %s"'
            }
        }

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

        stage('Smoke test images') {
            steps {
                // Start each image and hit its health endpoint from inside the
                // container (no host ports needed, so builds never collide).
                sh '''
                    set -eu
                    check() {  # $1=service $2=port $3=client inside the image (python|wget)
                      name="ci-${1}-${BUILD_NUMBER}"
                      url="http://127.0.0.1:${2}/health"
                      docker run -d --name "$name" "erez-cv-devops-${1}:${IMAGE_TAG}" >/dev/null
                      for i in $(seq 1 20); do
                        if [ "$3" = python ]; then
                          # urlopen raises on any non-2xx status -> non-zero exit
                          docker exec "$name" python -c "import urllib.request; urllib.request.urlopen('$url')" >/dev/null 2>&1 && ok=1 || ok=0
                        else
                          docker exec "$name" wget -q -O /dev/null "$url" >/dev/null 2>&1 && ok=1 || ok=0
                        fi
                        if [ "$ok" = 1 ]; then echo "${1}: healthy (${url})"; return 0; fi
                        sleep 2
                      done
                      echo "${1}: NOT healthy"; docker logs "$name" | tail -20; return 1
                    }
                    check backend  5000 python
                    check worker   5002 python
                    check frontend 8080 wget
                '''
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
            echo "Build #${env.BUILD_NUMBER} OK - images erez-cv-devops-{${env.SERVICES.replace(' ', ',')}}:${env.IMAGE_TAG}"
        }
    }
}
