#!/usr/bin/env bash
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lock_file="${repository_root}/systems/runtime-images/runtime-dependencies.lock.json"
release_revision="${SALIX_APP_REVISION:-}"
output_dir="${RUNTIME_IMAGE_OUTPUT_DIR:-${repository_root}/systems/runtime-images/dist}"
meetnative_source_dir="${MEETNATIVE_SOURCE_DIR:-${repository_root}/../meetnative}"
reuse_bundle_dir="${RUNTIME_REUSE_BUNDLE_DIR:-}"

mode="full"
case "${1:-}" in
  "") ;;
  --reuse-only) mode="reuse-only" ;;
  --reuse-prepared) mode="reuse-prepared" ;;
  *)
    echo "usage: $0 [--reuse-only|--reuse-prepared]" >&2
    exit 2
    ;;
esac

if [[ "${mode}" != "reuse-only" && -z "${release_revision}" ]]; then
  echo "SALIX_APP_REVISION is required" >&2
  exit 1
fi
if [[ "${mode}" != "reuse-only" ]]; then
  command -v docker >/dev/null
  command -v jq >/dev/null
fi

mkdir -p "${output_dir}"
if [[ "${mode}" == "reuse-prepared" ]]; then
  if [[ ! -f "${output_dir}/inputs.json" ]]; then
    echo "missing prepared runtime inputs at ${output_dir}/inputs.json" >&2
    exit 1
  fi
  rm -f \
    "${output_dir}/shell.oci.tar" "${output_dir}/station.oci.tar" \
    "${output_dir}/manifest.json"
else
  rm -f \
    "${output_dir}/shell.erofs.zst" "${output_dir}/station.erofs.zst" \
    "${output_dir}/shell.oci.tar" "${output_dir}/station.oci.tar" \
    "${output_dir}/manifest.json" "${output_dir}/inputs.json"
fi

if [[ "${mode}" != "reuse-prepared" ]]; then
  go -C "${repository_root}/systems/runtime-images" run ./cmd/runtime-inputs \
    --root "${repository_root}" \
    --output "${output_dir}/inputs.json"

  go -C "${repository_root}/systems/runtime-images" run ./cmd/runtime-reuse \
    --inputs "${output_dir}/inputs.json" \
    --approved "${reuse_bundle_dir}" \
    --output "${output_dir}"

  if [[ "${mode}" == "reuse-only" ]]; then
    exit 0
  fi
fi

build_context="$(mktemp -d)"
meetnative_context="$(mktemp -d)"
station_context="$(mktemp -d)"
erofs_work_root="$(mktemp -d)"
erofs_tools_ready=""
cleanup() {
  rm -rf "${build_context}" "${meetnative_context}" "${station_context}" "${erofs_work_root}"
}
trap cleanup EXIT

mkdir -p "${build_context}/systems/runtime-images"
cp \
  "${repository_root}/systems/runtime-images/go.mod" \
  "${build_context}/systems/runtime-images/go.mod"
cp -R \
  "${repository_root}/systems/runtime-images/cmd" \
  "${build_context}/systems/runtime-images/cmd"
mkdir -p "${build_context}/systems/runtime-images/station"
cp \
  "${repository_root}/systems/runtime-images/station/apt-package-recovery.mjs" \
  "${repository_root}/systems/runtime-images/station/entrypoint.sh" \
  "${repository_root}/systems/runtime-images/station/initialize-access.mjs" \
  "${repository_root}/systems/runtime-images/station/silk2wav" \
  "${repository_root}/systems/runtime-images/station/file-tools-packages" \
  "${repository_root}/systems/runtime-images/station/file-tools-requirements.txt" \
  "${build_context}/systems/runtime-images/station/"
cp -R \
  "${repository_root}/systems/runtime-images/station/npm-tar" \
  "${build_context}/systems/runtime-images/station/npm-tar"

lock_value() {
  jq -er "${1}" "${lock_file}"
}

go_image="$(lock_value '.baseImages.go')"
station_image="$(lock_value '.baseImages.station')"
coding_sandbox_image="$(lock_value '.baseImages.codingSandbox')"
package_snapshot="$(lock_value '.packageSnapshot')"
npm_version="$(lock_value '.npm.version')"
npm_tarball="$(lock_value '.npm.tarball')"
npm_integrity="$(lock_value '.npm.integrity')"
npm_brace_expansion_version="$(lock_value '.npmSecurityPatches.braceExpansion.version')"
npm_brace_expansion_tarball="$(lock_value '.npmSecurityPatches.braceExpansion.tarball')"
npm_brace_expansion_integrity="$(lock_value '.npmSecurityPatches.braceExpansion.integrity')"
npm_undici_version="$(lock_value '.npmSecurityPatches.undici.version')"
npm_undici_tarball="$(lock_value '.npmSecurityPatches.undici.tarball')"
npm_undici_integrity="$(lock_value '.npmSecurityPatches.undici.integrity')"
npm_http_cache_semantics_version="$(lock_value '.npmSecurityPatches.httpCacheSemantics.version')"
npm_http_cache_semantics_tarball="$(lock_value '.npmSecurityPatches.httpCacheSemantics.tarball')"
npm_http_cache_semantics_integrity="$(lock_value '.npmSecurityPatches.httpCacheSemantics.integrity')"
npm_ip_address_version="$(lock_value '.npmSecurityPatches.ipAddress.version')"
npm_ip_address_tarball="$(lock_value '.npmSecurityPatches.ipAddress.tarball')"
npm_ip_address_integrity="$(lock_value '.npmSecurityPatches.ipAddress.integrity')"
npm_tar_version="$(lock_value '.npmSecurityPatches.tar.version')"
npm_tar_tarball="$(lock_value '.npmSecurityPatches.tar.tarball')"
npm_tar_integrity="$(lock_value '.npmSecurityPatches.tar.integrity')"
codex_tarball="$(lock_value '.codex.tarball')"
codex_integrity="$(lock_value '.codex.integrity')"
claude_version="$(lock_value '.claude.version')"
claude_tarball="$(lock_value '.claude.tarball')"
claude_integrity="$(lock_value '.claude.integrity')"
claude_platform_tarball="$(lock_value '.claude.platformTarball')"
claude_platform_integrity="$(lock_value '.claude.platformIntegrity')"
silk_v3_decoder_tarball="$(lock_value '.silkV3Decoder.tarball')"
silk_v3_decoder_integrity="$(lock_value '.silkV3Decoder.integrity')"
meetnative_repository="$(lock_value '.meetnative.repository')"
meetnative_revision="$(lock_value '.meetnative.revision')"

if [[ ! -f "${output_dir}/station.erofs.zst" ]]; then
  if [[ ! -d "${meetnative_source_dir}/.git" ]]; then
    echo "meetnative checkout not found at ${meetnative_source_dir}" >&2
    echo "check out ${meetnative_repository} and set MEETNATIVE_SOURCE_DIR" >&2
    exit 1
  fi
  if ! git -C "${meetnative_source_dir}" cat-file -e "${meetnative_revision}^{commit}"; then
    echo "meetnative checkout does not contain locked revision ${meetnative_revision}" >&2
    exit 1
  fi
  git -C "${meetnative_source_dir}" archive "${meetnative_revision}" | tar -x -C "${meetnative_context}"
fi

ensure_erofs_tools_image() {
  if [[ -n "${erofs_tools_ready}" ]]; then
    return
  fi
  # Use the locked trixie image tools (erofs-utils 1.8) to avoid Ubuntu 24.04's 1.7.1 bugs.
  printf '%s\n' \
    "FROM ${coding_sandbox_image}" \
    "RUN --mount=type=bind,source=systems/runtime-images/station/apt-package-recovery.mjs,target=/tmp/apt-package-recovery.mjs printf 'Types: deb\\nURIs: http://snapshot.debian.org/archive/debian/${package_snapshot}\\nSuites: trixie\\nComponents: main\\nCheck-Valid-Until: no\\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\\n' > /etc/apt/sources.list.d/debian.sources && apt-get update && node /tmp/apt-package-recovery.mjs ${package_snapshot} install -y --no-install-recommends erofs-utils zstd && rm -rf /var/lib/apt/lists/*" |
    docker build -t comma-runtime-erofs-tools -f - "${build_context}"
  erofs_tools_ready=1
}

build_archive() {
  local image_class="$1"
  shift
  if [[ -f "${output_dir}/${image_class}.erofs.zst" ]]; then
    return
  fi
  local input_digest
  input_digest="$(jq -er --arg class "${image_class}" '
    [.images[] | select(.class == $class) | .inputDigest] |
    if length == 1 then .[0] else error("missing or duplicate runtime input") end
  ' "${output_dir}/inputs.json")"
  local work_dir="${erofs_work_root}/${image_class}"
  # EROFS-internal zstd level. The station archive is rebuilt whenever the station
  # changes: at level 15 mkfs.erofs ran past 600 s on 4 CPUs for its tree, while
  # level 6 with the outer pass took about 93 s for an archive about 7% larger.
  # The shell is reused on most runs and keeps level 15. The outer zstd below
  # stays at level 15 for download size.
  local erofs_zstd_level=15
  if [[ "${image_class}" == station ]]; then
    erofs_zstd_level=6
  fi
  rm -rf "${work_dir}"
  mkdir -p "${work_dir}"

  docker buildx build \
    --file "${repository_root}/systems/runtime-images/station/Dockerfile" \
    --target "${image_class/station/vmm-station}" \
    --platform linux/arm64 \
    --provenance=false \
    --tag "comma.local/runtime/${image_class}:sha256-${input_digest#sha256:}" \
    --output "type=oci,dest=${work_dir}/${image_class}.oci.tar" \
    --build-arg "GO_IMAGE=${go_image}" \
    --build-arg "PACKAGE_SNAPSHOT=${package_snapshot}" \
    "$@" \
    "${build_context}"

  ensure_erofs_tools_image

  go -C "${repository_root}/systems/runtime-images" run ./cmd/erofs-bundle flatten-oci \
    --oci "${work_dir}/${image_class}.oci.tar" \
    --tar-out - \
    --meta-out "${work_dir}/${image_class}.meta.json" |
    docker run --rm -i -e "EROFS_ZSTD_LEVEL=${erofs_zstd_level}" -v "${work_dir}:/work" comma-runtime-erofs-tools sh -euc '
      if mkfs.erofs --help 2>&1 | grep -q "zstd"; then
        compress="-zzstd,level=${EROFS_ZSTD_LEVEL}"
      elif mkfs.erofs --help 2>&1 | grep -q "lzma"; then
        compress="-zlzma,level=6"
      else
        compress="-zlz4hc,level=12"
      fi
      mkfs.erofs --quiet -T0 --tar=f "$compress" -b4096 /work/rootfs.erofs
      size=$(stat -c %s /work/rootfs.erofs)
      rem=$((size % 4096))
      if [ "$rem" -ne 0 ]; then
        truncate -s $((size + 4096 - rem)) /work/rootfs.erofs
      fi
      fsck.erofs /work/rootfs.erofs
      zstd -q -15 --long=27 -T0 --no-check -f /work/rootfs.erofs -o /work/rootfs.erofs.zst
    '

  go -C "${repository_root}/systems/runtime-images" run ./cmd/erofs-bundle pack \
    --meta "${work_dir}/${image_class}.meta.json" \
    --erofs "${work_dir}/rootfs.erofs" \
    --zstd-erofs "${work_dir}/rootfs.erofs.zst" \
    --output "${output_dir}/${image_class}.erofs.zst"

  rm -rf "${work_dir}"
}

shared_args=(
  --build-arg "STATION_IMAGE=${station_image}"
  --build-arg "NPM_VERSION=${npm_version}"
  --build-arg "NPM_TARBALL=${npm_tarball}"
  --build-arg "NPM_INTEGRITY=${npm_integrity}"
  --build-arg "NPM_BRACE_EXPANSION_VERSION=${npm_brace_expansion_version}"
  --build-arg "NPM_BRACE_EXPANSION_TARBALL=${npm_brace_expansion_tarball}"
  --build-arg "NPM_BRACE_EXPANSION_INTEGRITY=${npm_brace_expansion_integrity}"
  --build-arg "NPM_UNDICI_VERSION=${npm_undici_version}"
  --build-arg "NPM_UNDICI_TARBALL=${npm_undici_tarball}"
  --build-arg "NPM_UNDICI_INTEGRITY=${npm_undici_integrity}"
  --build-arg "NPM_HTTP_CACHE_SEMANTICS_VERSION=${npm_http_cache_semantics_version}"
  --build-arg "NPM_HTTP_CACHE_SEMANTICS_TARBALL=${npm_http_cache_semantics_tarball}"
  --build-arg "NPM_HTTP_CACHE_SEMANTICS_INTEGRITY=${npm_http_cache_semantics_integrity}"
  --build-arg "NPM_IP_ADDRESS_VERSION=${npm_ip_address_version}"
  --build-arg "NPM_IP_ADDRESS_TARBALL=${npm_ip_address_tarball}"
  --build-arg "NPM_IP_ADDRESS_INTEGRITY=${npm_ip_address_integrity}"
  --build-arg "NPM_TAR_VERSION=${npm_tar_version}"
  --build-arg "NPM_TAR_TARBALL=${npm_tar_tarball}"
  --build-arg "NPM_TAR_INTEGRITY=${npm_tar_integrity}"
)

build_archive shell "${shared_args[@]}"
# The station release (systems/station/scripts/bundle.sh) is built only when the
# station archive is not reused: it needs the station's pnpm dependencies and
# its published linux-arm64 native parts.
if [[ ! -f "${output_dir}/station.erofs.zst" ]]; then
  rm -rf "${station_context}"
  sh "${repository_root}/systems/station/scripts/bundle.sh" "${station_context}" linux-arm64
fi
build_archive station "${shared_args[@]}" \
  --build-context "station=${station_context}" \
  --build-context "meetnative=${meetnative_context}" \
  --build-arg "CODEX_TARBALL=${codex_tarball}" \
  --build-arg "CODEX_INTEGRITY=${codex_integrity}" \
  --build-arg "CLAUDE_VERSION=${claude_version}" \
  --build-arg "CLAUDE_TARBALL=${claude_tarball}" \
  --build-arg "CLAUDE_INTEGRITY=${claude_integrity}" \
  --build-arg "CLAUDE_PLATFORM_TARBALL=${claude_platform_tarball}" \
  --build-arg "CLAUDE_PLATFORM_INTEGRITY=${claude_platform_integrity}" \
  --build-arg "SILK_V3_DECODER_TARBALL=${silk_v3_decoder_tarball}" \
  --build-arg "SILK_V3_DECODER_INTEGRITY=${silk_v3_decoder_integrity}"

go -C "${repository_root}/systems/runtime-images" run ./cmd/bundle-manifest \
  --revision "${release_revision}" \
  --inputs "${output_dir}/inputs.json" \
  --output "${output_dir}/manifest.json" \
  --image "shell=${output_dir}/shell.erofs.zst" \
  --image "station=${output_dir}/station.erofs.zst"
