# nginx-unprivileged listens on 8080 and runs as uid 101 out of the box, so
# runAsNonRoot: true in deployment-frontend.yaml is real, not a workaround.
#
# 1.29 (mainline): the stable-line images (1.28 / stable-alpine) still ship an
# nginx build with fixable CRITICAL CVEs. The previous 1.25-alpine base sat on
# Alpine 3.19 (end of life) and failed the CI Trivy gate with fixable
# CRITICAL CVEs (libexpat, libxml2).
FROM nginxinc/nginx-unprivileged:1.29-alpine

# Upstream tags are rebuilt less often than Alpine ships security fixes, so
# pull in the latest patched packages (nginx, openssl, brotli, ...) at build
# time - this is what keeps the image under the CRITICAL-with-fix gate.
# Root only for this step; back to the unprivileged nginx user (101) after.
#
# The `touch` matters for the CI build: apk-tools 3 rewrites its package DB
# but keeps the old mtime, and kaniko's snapshotter then skips the file -
# the image got the patched libraries but the OLD /lib/apk/db/installed, so
# Trivy (which reads that DB) still reported the fixed CVEs.
USER root
RUN apk upgrade --no-cache && touch /lib/apk/db/installed
USER 101

RUN rm -f /etc/nginx/conf.d/default.conf
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY public/ /usr/share/nginx/html/

EXPOSE 8080
