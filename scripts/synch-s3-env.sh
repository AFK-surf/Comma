#!/usr/bin/env bash
# The Synchronicity S3 gateway's credentials, read from the runner host's
# s3.env WITHOUT sourcing it. That file lives on a cache mount every guest of
# the host can write — untrusted pull_request jobs too — so it must never run
# as Bash: only plain SYNCH_S3_<NAME>=VALUE lines are read, values limited to
# what a URL or an HTTP header can hold (no quoting, expansion, whitespace or
# shell metacharacters), and anything else under that prefix refuses the load,
# so the caller keeps its local-only behaviour.
#
#   source "$(dirname "$0")/../synch-s3-env.sh"   # or the path from your dir
#   synch_s3_load "$config" || exit 0
synch_s3_load() {
  local file="${1:?synch_s3_load needs the s3.env path}" line name value
  local name_pattern='^SYNCH_S3_[A-Z0-9_]+$' value_pattern='^[A-Za-z0-9:/._~?&=%+@-]+$'
  [[ -f "$file" && ! -L "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == SYNCH_S3_*=* ]] || continue
    name="${line%%=*}" value="${line#*=}"
    if [[ ! "$name" =~ $name_pattern || ! "$value" =~ $value_pattern ]]; then
      echo "::warning::s3.env has an unusable $name line; the peer cache stays off" >&2
      return 1
    fi
    export "$name=$value"
  done < "$file"
  [[ -n "${SYNCH_S3_ENDPOINT:-}" && -n "${SYNCH_S3_ACCESS_KEY:-}" && -n "${SYNCH_S3_SECRET_KEY:-}" && -n "${SYNCH_S3_READ_BUCKET:-}" ]]
}
