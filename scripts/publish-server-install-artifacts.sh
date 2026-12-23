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
  local expected_b64 expected_size head_json check
  expected_b64="$(node -e 'process.stdout.write(Buffer.from(process.argv[1], "hex").toString("base64"))' "$expected")" || return 1
  expected_size="$(wc -c < "$workspace/$path" | tr -d '[:space:]')" || return 1
  if head_json="$(aws --endpoint-url "$endpoint" s3api head-object \
    --bucket "$CLOUDFLARE_R2_BUCKET" --key "$key" --checksum-mode ENABLED 2>/dev/null)"; then
    check="$(printf '%s' "$head_json" | node -e '
      const fs = require("node:fs");
      const raw = fs.readFileSync(0, "utf8").trim();
      const expectedB64 = process.argv[1];
      const expectedSize = Number(process.argv[2]);
      if (!raw) process.stdout.write("fallback");
      else {
        const meta = JSON.parse(raw);
        if (!meta.ChecksumSHA256) process.stdout.write("fallback");
        else if (meta.ChecksumSHA256 === expectedB64 && meta.ContentLength === expectedSize) process.stdout.write("match");
        else process.stdout.write("mismatch");
      }
    ' "$expected_b64" "$expected_size")" || return 1
    if [[ "$check" == "match" ]]; then
      return 0
    fi
    if [[ "$check" == "mismatch" ]]; then
      echo "immutable R2 object differs: $key" >&2
      return 1
    fi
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
      --if-none-match '*' --checksum-algorithm SHA256 --checksum-sha256 "$expected_b64" >/dev/null || return 1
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
