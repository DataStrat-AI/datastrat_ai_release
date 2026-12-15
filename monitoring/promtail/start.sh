#!/bin/sh
# Promtail's entrypoint: refuses to start when no Docker container log file is
# readable, so a server whose Docker keeps its data elsewhere stops loudly
# instead of collecting nothing (the alert rules read "no data" as "no error").
# PROMTAIL_BIN and CONTAINER_LOGS_DIR exist for the tests only.

folder="${CONTAINER_LOGS_DIR:-/var/lib/docker/containers}"
promtail="${PROMTAIL_BIN:-/usr/bin/promtail}"

for file in "$folder"/*/*-json.log; do
    if [ -r "$file" ]; then
        exec "$promtail" "$@"
    fi
done

echo "Promtail was not started: no readable container log file in the host folder mounted at ${folder}." >&2
echo "Docker keeps its data outside /var/lib/docker on this server (rootless Docker or a custom data-root)." >&2
echo "Set DOCKER_CONTAINERS_DIR in .env to the output of: docker info --format '{{.DockerRootDir}}' followed by /containers," >&2
echo "then run: docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d promtail" >&2
exit 1
