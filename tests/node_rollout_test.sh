#!/usr/bin/env bash
# Integration test. Requires local redis:7-alpine, Docker Compose v2 and Python 3.
set -euo pipefail
tool=$(realpath "$(dirname "$0")/../node-rollout.py")
tmp=$(mktemp -d)
cd "$tmp"
project="npvpn-test-${tmp##*.}"
project=${project,,}
cleanup() {
    docker compose -p "$project" down
    for image in "${old:-}" "${new:-}" "$project:before" "$project:after"; do
        if [[ -n $image ]]; then docker image rm "$image" >/dev/null 2>&1 || true; fi
    done
    rm -rf -- "$tmp"
}
trap cleanup EXIT
docker image inspect redis:7-alpine >/dev/null
for version in before after; do
    printf 'FROM redis:7-alpine\nLABEL test=%s-%s\n' "$project" "$version" |
        docker build --network none -q -t "$project:$version" - >/dev/null
done
mkdir data alternate-data
sentinel='node state before rollout'
printf '%s\n' "$sentinel" >data/rollout-sentinel
data_env() {
    cat >.env <<ENV
ROLLOUT_DATA_SOURCE=$1
ROLLOUT_DATA_TARGET=$2
ROLLOUT_DATA_MODE=$3
ENV
}
data_env ./data /var/lib/marzban-node rw
cat >docker-compose.yml <<YAML
services:
  marzban-node:
    image: $project:before
    network_mode: host
    stop_grace_period: 1s
    entrypoint: ["sleep", "180"]
    environment:
      TEST_VALUE: \${ROLLOUT_TEST_VALUE:-initial}
    labels:
      - "com.centurylinklabs.watchtower.enable=true"
    volumes:
      - \${ROLLOUT_DATA_SOURCE}:\${ROLLOUT_DATA_TARGET}:\${ROLLOUT_DATA_MODE}
  other:
    image: redis:7-alpine
    network_mode: none
    stop_grace_period: 1s
    entrypoint: ["sleep", "180"]
YAML
run() { python3 "$tool" --project "$project" "$@"; }
cid() { docker compose -p "$project" ps -q "$1"; }
check_sentinel() {
    [[ $(docker exec "$1" cat /var/lib/marzban-node/rollout-sentinel) == "$sentinel" ]]
    [[ $(cat data/rollout-sentinel) == "$sentinel" ]]
    [[ ! -e alternate-data/rollout-sentinel ]]
}
reject_mount_drift() {
    local output
    if output=$(run prepare --image "$project:after" 2>&1); then
        printf 'prepare accepted %s\n' "$1" >&2
        exit 1
    fi
    if [[ $output != *'Data bind mount drift'* ]]; then
        printf 'unexpected error for %s: %s\n' "$1" "$output" >&2
        exit 1
    fi
    [[ ! -e .npvpn-2554 ]]
    [[ $(cid marzban-node) == "$first" ]]
}
docker compose -p "$project" up --pull never -d
other=$(cid other)
first=$(cid marzban-node)
previous=$(docker inspect -f '{{.Image}}' "$first")
old="npvpn-local/rollback:${previous#*:}"
new="npvpn-local/candidate:$(docker image inspect -f '{{.Id}}' "$project:after" | cut -d: -f2)"
check_sentinel "$first"
cp docker-compose.yml original-compose.yml
sed -i 's|${ROLLOUT_DATA_SOURCE}|./alternate-data|' docker-compose.yml
reject_mount_drift 'Compose bind source drift'
mv original-compose.yml docker-compose.yml
data_env ./alternate-data /var/lib/marzban-node rw
reject_mount_drift '.env bind source drift'
data_env ./data /wrong-target rw
reject_mount_drift '.env bind destination drift'
data_env ./data /var/lib/marzban-node ro
reject_mount_drift '.env read-only bind drift'
data_env ./data /var/lib/marzban-node rw
run prepare --image "$project:after" --net-admin
[[ $(cid marzban-node) == "$first" ]]
if run prepare --image "$project:after"; then exit 1; fi
echo '# drift' >>docker-compose.yml
if run deploy; then exit 1; fi
cp .npvpn-2554/original docker-compose.yml
if ROLLOUT_TEST_VALUE=changed run deploy; then exit 1; fi
run deploy
second=$(cid marzban-node)
[[ $first != "$second" ]]
check_sentinel "$second"
run deploy
[[ $(cid marzban-node) == "$second" ]]
docker image rm "$old" "$project:before"
mv .npvpn-2554/previous.tar ./saved.tar
echo broken > .npvpn-2554/previous.tar
if run rollback; then exit 1; fi
[[ $(cid marzban-node) == "$second" ]]
mv ./saved.tar .npvpn-2554/previous.tar
run rollback
[[ $(cid other) == "$other" ]]
restored=$(cid marzban-node)
[[ $(docker inspect -f '{{.Image}}' "$restored") == "$previous" ]]
check_sentinel "$restored"
grep -q 'watchtower.enable=false' docker-compose.yml
if grep -q NET_ADMIN docker-compose.yml; then exit 1; fi
echo 'Rollback OK'
