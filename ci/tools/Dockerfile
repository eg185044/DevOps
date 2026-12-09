# Deploy toolbox for the Jenkinsfile's Kubernetes/Ansible stages:
# aws CLI, kubectl, helm, bash, curl, git (from alpine/k8s) + ssh/scp/tar for
# shipping the repo to the Ansible controller. Built once by Jenkins
# (`agent { dockerfile { dir 'ci/tools' } }`) and cached afterwards.
FROM alpine/k8s:1.31.13
RUN apk add --no-cache openssh-client tar
