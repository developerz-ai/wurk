#!/usr/bin/env bash
# Opt-in local proof. Requires Docker with memory limits, the local Redis 7.4.9
# image, jq, GNU timeout and the repository bundle. Uses its own loopback
# port and volume. Keep both out of the worker's normal soak configuration.
set -euo pipefail
fixture=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$fixture" rev-parse --show-toplevel)
cd "$root"
d=$(mktemp -d "$root/tmp/w02-oom-verify.XXXXXXXX")
printf 'Evidence directory %s\n' "$d"
image=redis:7.4.9-alpine
docker image inspect "$image" >/dev/null
vol=$(docker volume create)
old='' new='' worker=''
cleanup() {
  if test -n "$worker"; then
    touch "$d/release"
    kill -TERM "$worker" 2>/dev/null || true
    wait "$worker" || true
  fi
  for container in "$old" "$new"; do
    if test -n "$container"; then
      docker stop -t 3 "$container" >/dev/null 2>&1 || true
      docker rm "$container" >/dev/null || true
    fi
  done
  docker volume rm "$vol" >/dev/null || true
}
trap cleanup EXIT
start() {
  docker run -d --pull never -p "$1" --memory "$2" --memory-swap "$2" \
    --pids-limit 32 --cpus 0.5 -v "$vol:/data" "$image" \
    redis-server --save '' --appendonly yes --appendfsync always --maxmemory 0
}
ready() {
  for _ in $(seq 1 100); do
    if docker exec "$1" redis-cli ping 2>/dev/null | grep -qx PONG; then return; fi
    sleep 0.1
  done
  return 1
}
await_lines() {
  for _ in $(seq 1 200); do
    if test -f "$1" && test "$(wc -l < "$1")" -ge "$2"; then return; fi
    kill -0 "$worker"
    sleep 0.1
  done
  return 1
}
old=$(start 127.0.0.1::6379 48m)
ready "$old"
endpoint=$(docker port "$old" 6379/tcp)
export REDIS_URL="redis://$endpoint/1" OOM_PROOF_DIR="$d"
bundle exec ruby -Ilib -r "$fixture/oom_recovery_job.rb" -e '5.times { jid = OomInflightJob.perform_async; abort "refused" unless jid; puts jid }' | sort > "$d/accepted"
bundle exec ruby -Ilib exe/wurk -r "$fixture/oom_recovery_job.rb" -q default -c 1 -t 5 > "$d/worker.log" 2>&1 &
worker=$!
await_lines "$d/started" 1
test "$(docker exec "$old" redis-cli -n 1 --raw LLEN queue:default)" -eq 4
docker exec "$old" redis-cli -n 1 --scan --pattern 'queue:default|*' > "$d/pre-oom-private"
test "$(wc -l < "$d/pre-oom-private")" -eq 1
docker exec "$old" redis-cli -n 1 --raw LINDEX "$(cat "$d/pre-oom-private")" 0 | jq -r .jid > "$d/private-jid"
cmp "$d/started" "$d/private-jid"
timeout 12 docker exec "$old" redis-benchmark --dbnum 1 -q -n 200 -c 1 -r 1000000 -d 524288 -t set > "$d/pressure.log" 2>&1 || true
test "$(timeout 8 docker wait "$old")" = 137
docker inspect --format '{{json .State}}' "$old" | jq -e '{OOMKilled,ExitCode,Status} | select(.OOMKilled)' | tee "$d/oom.json"
touch "$d/release"
await_lines "$d/completed" 1
test "$(wc -l < "$d/completed")" -eq 1
cp "$d/completed" "$d/completed-while-down"
await_lines "$d/offline-acks" 1
grep -Fxq -f "$d/private-jid" "$d/offline-acks"
kill -0 "$worker"
new=$(start "$endpoint:6379" 160m)
ready "$new"
await_lines "$d/completed" 5
kill -TERM "$worker"
wait "$worker"
worker=''
sort "$d/started" > "$d/starts.sorted"
sort "$d/completed" > "$d/completions.sorted"
cmp "$d/accepted" "$d/starts.sorted"
cmp "$d/accepted" "$d/completions.sorted"
test "$(docker exec "$new" redis-cli -n 1 --raw LLEN queue:default)" -eq 0
docker exec "$new" redis-cli -n 1 --scan --pattern 'queue:default|*' > "$d/post-drain-private"
test ! -s "$d/post-drain-private"
cmp "$d/private-jid" "$d/completed-while-down"
test "$(docker exec "$new" redis-cli -n 1 --raw ZCARD dead)" -eq 0
test "$(docker exec "$new" redis-cli -n 1 --raw ZCARD retry)" -eq 0
printf '5/5 completed once; one body completed during outage, evidence %s\n' "$d"
