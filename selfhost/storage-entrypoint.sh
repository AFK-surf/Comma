#!/bin/sh
set -eu
# Releases that ran MinIO as root leave files that user 10001 cannot use. Look at every file:
# after a return to such a release, /data itself already belongs to 10001.
find /data \( ! -uid 10001 -o ! -gid 10001 \) -exec chown -h 10001:10001 {} +
MINIO_ROOT_PASSWORD="$(cat /config/storage-password)"
export HOME=/tmp MINIO_ROOT_USER=comma MINIO_ROOT_PASSWORD
exec setpriv --reuid=10001 --regid=10001 --clear-groups --no-new-privs minio server /data
