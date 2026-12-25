#!/usr/bin/env bash
# Upgrade a root MinIO volume, return to root and write, then upgrade again.
# Each change is made in place, while the previous MinIO still runs.
set -euo pipefail
cd "$(dirname "$0")/../.."
export COMPOSE_PROJECT_NAME=comma-storage-ci
unset COMPOSE_FILE

current=(docker compose -f compose.yaml)
root=("${current[@]}" -f selfhost/ci/storage-root.yaml)
trap '"${current[@]}" down --volumes --remove-orphans' EXIT

start() { "$@" up -d --no-build --wait --wait-timeout 120 minio; }
in_minio() { "${current[@]}" exec -T minio "$@"; }
client() {
  "${current[@]}" run --rm --no-deps -T buckets \
    "mc alias set local http://minio:9000 comma \"\$(cat /config/storage-password)\" >/dev/null; $1"
}
write() { client "for name in $1; do echo \"\$name $2\" | mc pipe --quiet local/check/\$name; done"; }
expect() {
  local actual
  actual=$("${@:2}")
  if [ "$actual" != "$1" ]; then
    printf 'expected: %s\nactual:   %s\ncommand:  %s\n' "$1" "$actual" "${*:2}" >&2
    exit 1
  fi
}
expect_storage_user() {
  expect 10001 in_minio stat -c %u /proc/1
  expect "" in_minio find /data '(' '!' -uid 10001 -o '!' -gid 10001 ')'
}

start "${root[@]}"
expect 0 in_minio stat -c %u /proc/1
in_minio chown 0:0 /data
client "mc mb local/check"
write "old" 1
in_minio ln -s /etc/passwd /data/link

start "${current[@]}"
expect_storage_user
# The owner change must stop at a link, not reach its target.
expect 0 in_minio stat -c %u /etc/passwd
write "upgraded" 1

start "${root[@]}"
write "returned" 1
expect 10001 in_minio stat -c %u /data
expect 0 in_minio stat -c %u /data/check/returned

start "${current[@]}"
expect_storage_user
for name in old upgraded returned; do expect "$name 1" client "mc cat local/check/$name"; done
write "old upgraded returned new" 2
for name in old upgraded returned new; do expect "$name 2" client "mc cat local/check/$name"; done
echo "Storage upgrade and rollback passed"
