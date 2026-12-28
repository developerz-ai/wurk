#!/usr/bin/env bash
# run.sh <empty folder>: one crash test, in containers of its own on a network
# without a way out, removed afterwards. CHECK=ask makes the job ask the mailbox first.
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 <empty folder>" >&2; exit 64; }
out=$(realpath -m "$1")
mkdir -p "$out"
[ -z "$(ls -A "$out")" ] || { echo "$out is not empty" >&2; exit 64; }
here=$(cd "$(dirname "$0")" && pwd)
id=wurk-crash-test-$$

end() {
  docker rm -f "$id-app" "$id-redis" "$id-mailbox" >/dev/null 2>&1 || true
  docker network rm "$id" >/dev/null 2>&1 || true
}
trap end EXIT

docker build -q -t wurk-crash-test "$here" >/dev/null
docker network create --internal "$id" >/dev/null
docker run -d --name "$id-redis" --network "$id" --network-alias redis --memory 512m redis:7.4.12 >/dev/null
docker run -d --name "$id-mailbox" --network "$id" --network-alias mailbox --memory 1g \
  -e MP_MAX_MESSAGES=0 axllent/mailpit:v1.35.1 >/dev/null
sleep 2
docker run --rm --name "$id-app" --hostname hall --network "$id" --memory 4g \
  --user "$(id -u):$(id -g)" -v "$out:/out" -e HOME=/tmp -e REDIS_URL=redis://redis:6379/0 \
  -e SEATS="${SEATS:-1000}" -e WORKERS="${WORKERS:-5}" -e KILLS="${KILLS:-9}" \
  -e FIRST="${FIRST:-4.0}" -e EVERY="${EVERY:-0.5}" -e CHECK="${CHECK:-}" \
  wurk-crash-test bundle exec ruby run.rb
