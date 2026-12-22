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
mkdir data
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
      - ./data:/var/lib/marzban-node
  other:
    image: redis:7-alpine
    network_mode: none
    stop_grace_period: 1s
    entrypoint: ["sleep", "180"]
YAML
run() { python3 "$tool" --project "$project" "$@"; }
cid() { docker compose -p "$project" ps -q "$1"; }
docker compose -p "$project" up --pull never -d
other=$(cid other)
first=$(cid marzban-node)
previous=$(docker inspect -f '{{.Image}}' "$first")
run prepare --image "$project:after" --net-admin
old="npvpn-local/rollback:$(docker inspect -f '{{.Image}}' "$first" | cut -d: -f2)"
new="npvpn-local/candidate:$(docker image inspect -f '{{.Id}}' "$project:after" | cut -d: -f2)"
[[ $(cid marzban-node) == "$first" ]]
if run prepare --image "$project:after"; then exit 1; fi
echo '# drift' >>docker-compose.yml
if run deploy; then exit 1; fi
cp .npvpn-2554/original docker-compose.yml
if ROLLOUT_TEST_VALUE=changed run deploy; then exit 1; fi
run deploy
second=$(cid marzban-node)
[[ $first != "$second" ]]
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
[[ $(docker inspect -f '{{.Image}}' "$(cid marzban-node)") == "$previous" ]]
grep -q 'watchtower.enable=false' docker-compose.yml
if grep -q NET_ADMIN docker-compose.yml; then exit 1; fi
echo 'Rollback OK'
