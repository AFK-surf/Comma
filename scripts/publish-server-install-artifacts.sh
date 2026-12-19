#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <install-artifacts-directory>" >&2
  exit 2
fi

workspace="$1"
repo="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
descriptor_tool="$repo/scripts/server-release-descriptor.mjs"
node "$descriptor_tool" verify --root "$workspace" >/dev/null
build_id="$(node "$descriptor_tool" server-build-id --root "$workspace")"

: "${CLOUDFLARE_R2_ACCOUNT_ID:?required}"
: "${CLOUDFLARE_R2_BUCKET:?required}"
: "${AWS_ACCESS_KEY_ID:?required}"
: "${AWS_SECRET_ACCESS_KEY:?required}"
: "${AWS_DEFAULT_REGION:=auto}"

endpoint="https://${CLOUDFLARE_R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
# Objects publish at the same time, at most this many at once.
jobs="${PUBLISH_JOBS:-6}"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/r2-publish.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Creates the object, or checks that the existing object has the expected bytes.
publish() {
  local index="$1" expected="$2" path="$3"
  local key="server-install-artifacts/releases/${build_id}/${path}"
  local existing="$work/existing-$index"
  if aws --endpoint-url "$endpoint" s3api head-object --bucket "$CLOUDFLARE_R2_BUCKET" --key "$key" >/dev/null 2>&1; then
    aws --endpoint-url "$endpoint" s3api get-object --bucket "$CLOUDFLARE_R2_BUCKET" --key "$key" "$existing" >/dev/null || return 1
    local observed
    observed="$(sha256sum "$existing" | awk '{print $1}')" || return 1
    rm -f "$existing"
    if [[ "$observed" != "$expected" ]]; then
      echo "immutable R2 object differs: $key" >&2
      return 1
    fi
  else
    aws --endpoint-url "$endpoint" s3api put-object \
      --bucket "$CLOUDFLARE_R2_BUCKET" --key "$key" --body "$workspace/$path" \
      --if-none-match '*' >/dev/null || return 1
  fi
}

absolute="$(cd "$workspace" && pwd)"
node "$descriptor_tool" publication-list --root "$workspace" > "$work/list"
entries=()
while IFS=$'\t' read -r _source sha path; do
  relative="${path#"$absolute/"}"
  if [[ "$relative" = /* || "$relative" = ../* || "$relative" == *"/../"* ]]; then
    echo "publication path escapes workspace: $path" >&2
    exit 1
  fi
  entries+=("$sha"$'\t'"$relative")
done < "$work/list"

pids=()
failed=0
for ((index = 0; index < ${#entries[@]}; index++)); do
  IFS=$'\t' read -r sha relative <<<"${entries[$index]}"
  if (( ${#pids[@]} >= jobs )); then
    wait "${pids[0]}" || failed=1
    pids=("${pids[@]:1}")
  fi
  publish "$index" "$sha" "$relative" &
  pids+=("$!")
done
for pid in ${pids[@]+"${pids[@]}"}; do
  wait "$pid" || failed=1
done
exit "$failed"
