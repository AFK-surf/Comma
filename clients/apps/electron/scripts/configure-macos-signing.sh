#!/usr/bin/env bash
# Import the Developer ID P12 into a temporary keychain and, unless
# COMMA_MACOS_SIGN_ONLY=1, store an App Store Connect notary profile in it.
# Writes the COMMA_MACOS_* signing environment to $GITHUB_ENV.
# Run with --cleanup (COMMA_MACOS_SIGNING_STATE set) to remove the keychain.
set +x
set -euo pipefail
umask 077

usage() {
  printf 'Usage: configure-macos-signing.sh [--cleanup]\n' >&2
  exit 1
}

cleanup() {
  python3 - "$1" <<'PY'
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

if not sys.argv[1]:
    raise SystemExit(0)
state_path = Path(sys.argv[1])
if not state_path.exists():
    raise SystemExit(0)
state = json.loads(state_path.read_text())
keychain = state["keychain"]
errors = []
try:
    listed = subprocess.check_output(["security", "list-keychains", "-d", "user"], text=True)
    current = shlex.split(listed)
    if keychain in current:
        subprocess.run(["security", "list-keychains", "-d", "user", "-s",
                        *[entry for entry in current if entry != keychain]], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if Path(keychain).exists():
        subprocess.run(["security", "delete-keychain", keychain], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except (OSError, subprocess.CalledProcessError) as error:
    errors.append(f"temporary keychain: {error}")
try:
    shutil.rmtree(state["work_dir"])
except FileNotFoundError:
    pass
except OSError as error:
    errors.append(f"temporary signing directory: {error}")
if errors:
    print("macOS signing cleanup failed: " + "; ".join(errors), file=sys.stderr)
    raise SystemExit(1)
PY
}

if [[ "${1:-}" == --cleanup ]]; then
  [[ $# == 1 ]] || usage
  cleanup "${COMMA_MACOS_SIGNING_STATE:-}"
  exit
elif [[ $# != 0 ]]; then
  usage
fi

required() {
  if [[ -z "${!1:-}" ]]; then
    printf 'Missing required environment variable: %s\n' "$1" >&2
    exit 1
  fi
}

sign_only=0
if [[ "${COMMA_MACOS_SIGN_ONLY:-}" == "1" ]]; then
  sign_only=1
fi
required MAC_DEVELOPER_P12_B64
required MAC_DEVELOPER_P12_PASSWORD
if [[ $sign_only != 1 ]]; then
  required ASC_KEY_ID
  required ASC_ISSUER_ID
  required ASC_PRIVATE_KEY_B64
fi
MAC_SIGNING_SHA1="${MAC_SIGNING_SHA1:-}"
MAC_SIGNING_SHA1="${MAC_SIGNING_SHA1//[[:space:]]/}"
if [[ -n "$MAC_SIGNING_SHA1" && ! "$MAC_SIGNING_SHA1" =~ ^[0-9A-Fa-f]{40}$ ]]; then
  printf 'MAC_SIGNING_SHA1 must be a 40-character hexadecimal SHA-1 fingerprint.\n' >&2
  exit 1
fi
export MAC_SIGNING_SHA1

temp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work_dir=$(mktemp -d "${temp_root%/}/comma-macos-signing.XXXXXX")
# security lists keychains by their resolved path.
work_dir=$(cd "$work_dir" && pwd -P)
KEYCHAIN_DB="$work_dir/signing.keychain-db"
signing_state="$work_dir/cleanup-state.json"
configured=0

finish() {
  local result=$?
  trap - EXIT INT TERM
  if [[ $configured != 1 ]]; then
    if ! cleanup "$signing_state"; then
      printf '::warning::Cannot fully remove the temporary signing keychain; check the user keychain search list.\n' >&2
    fi
    # The state file may not exist yet; key material lives only in this directory.
    rm -rf -- "$work_dir"
    if [[ $result -eq 0 ]]; then result=1; fi
  fi
  exit "$result"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

python3 - "$work_dir" "$signing_state" "$KEYCHAIN_DB" "$sign_only" <<'PY'
import base64
import json
import os
from pathlib import Path
import sys

work, state_path, keychain, sign_only = sys.argv[1:]
Path(state_path).write_text(json.dumps({"work_dir": work, "keychain": keychain}))
inputs = [("MAC_DEVELOPER_P12_B64", "developer-id.p12")]
if sign_only != "1":
    inputs.append(("ASC_PRIVATE_KEY_B64", "AuthKey.p8"))
for variable, filename in inputs:
    try:
        decoded = base64.b64decode("".join(os.environ[variable].split()), validate=True)
    except ValueError:
        raise SystemExit(f"{variable} is not valid base64")
    if not decoded:
        raise SystemExit(f"{variable} is empty")
    path = Path(work) / filename
    path.write_bytes(decoded)
    path.chmod(0o600)
PY
unset MAC_DEVELOPER_P12_B64 ASC_PRIVATE_KEY_B64

KEYCHAIN_PASS=$(openssl rand -hex 32)
security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_DB" >/dev/null
security set-keychain-settings -lut 21600 "$KEYCHAIN_DB"
security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_DB"
status=0
security import "$work_dir/developer-id.p12" -k "$KEYCHAIN_DB" -f pkcs12 \
  -P "$MAC_DEVELOPER_P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security -T /usr/bin/productsign \
  >/dev/null 2>&1 || status=$?
if [[ $status != 0 ]]; then
  printf 'security import exited %s: check MAC_DEVELOPER_P12_B64 and MAC_DEVELOPER_P12_PASSWORD.\n' "$status" >&2
  exit 1
fi
# Later build steps run repository code; leave them no exportable key file.
rm -f "$work_dir/developer-id.p12"
unset MAC_DEVELOPER_P12_PASSWORD
security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
  -k "$KEYCHAIN_PASS" "$KEYCHAIN_DB" >/dev/null 2>&1 || status=$?
if [[ $status != 0 ]]; then
  printf 'security set-key-partition-list exited %s for the temporary keychain.\n' "$status" >&2
  exit 1
fi
unset KEYCHAIN_PASS

identity=$(python3 - "$KEYCHAIN_DB" <<'PY'
import os
import re
import shlex
import subprocess
import sys

keychain = sys.argv[1]
output = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning", keychain], text=True)
identities = re.findall(
    r'^\s*\d+\)\s+([A-Fa-f0-9]{40})\s+"Developer ID Application:[^"]*\(([A-Z0-9]{10})\)"',
    output, re.MULTILINE)
expected = os.environ["MAC_SIGNING_SHA1"].upper()
if expected:
    identities = [identity for identity in identities if identity[0].upper() == expected]
    if not identities:
        raise SystemExit("MAC_SIGNING_SHA1 does not match a Developer ID Application identity in the P12")
elif len(identities) != 1:
    raise SystemExit("The P12 must contain one valid Developer ID Application identity, or set MAC_SIGNING_SHA1")
current = shlex.split(subprocess.check_output(["security", "list-keychains", "-d", "user"], text=True))
subprocess.run(["security", "list-keychains", "-d", "user", "-s", keychain,
                *[entry for entry in current if entry != keychain]], check=True)
print(identities[0][0].upper(), identities[0][1])
PY
)
read -r CODE_SIGNING_IDENTITY_HASH CODE_SIGNING_TEAM <<<"$identity"

if [[ $sign_only == 1 ]]; then
  {
    echo "COMMA_MACOS_SIGN=1"
    echo "COMMA_MACOS_KEYCHAIN=$KEYCHAIN_DB"
    echo "COMMA_MACOS_SIGN_IDENTITY=$CODE_SIGNING_IDENTITY_HASH"
    echo "COMMA_MACOS_TEAM_ID=$CODE_SIGNING_TEAM"
    echo "COMMA_MACOS_SIGNING_STATE=$signing_state"
  } >>"${GITHUB_ENV:-/dev/null}"
  configured=1
  trap - EXIT INT TERM
  echo "Configured macOS signing identity: $CODE_SIGNING_IDENTITY_HASH (sign only)"
  echo "Configured macOS signing team: $CODE_SIGNING_TEAM"
  echo "Signing cleanup state: $signing_state"
  exit 0
fi

NOTARIZE_KEYCHAIN_PROFILE="comma-notary-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
if ! xcrun notarytool store-credentials "$NOTARIZE_KEYCHAIN_PROFILE" \
  --key "$work_dir/AuthKey.p8" \
  --key-id "$ASC_KEY_ID" \
  --issuer "$ASC_ISSUER_ID" \
  --keychain "$KEYCHAIN_DB" \
  --validate >/dev/null; then
  printf 'notarytool cannot validate ASC_KEY_ID, ASC_ISSUER_ID and ASC_PRIVATE_KEY_B64.\n' >&2
  exit 1
fi
rm -f "$work_dir/AuthKey.p8"
# Callers such as agent-vmm pass only --keychain-profile: find the profile through the search list.
if ! xcrun notarytool history \
  --keychain-profile "$NOTARIZE_KEYCHAIN_PROFILE" \
  --output-format json >/dev/null; then
  printf 'notarytool cannot use the stored keychain profile from the keychain search list: %s\n' "$NOTARIZE_KEYCHAIN_PROFILE" >&2
  exit 1
fi

{
  echo "COMMA_MACOS_SIGN=1"
  echo "COMMA_MACOS_NOTARIZE=1"
  echo "COMMA_MACOS_KEYCHAIN=$KEYCHAIN_DB"
  echo "COMMA_MACOS_SIGN_IDENTITY=$CODE_SIGNING_IDENTITY_HASH"
  echo "COMMA_MACOS_TEAM_ID=$CODE_SIGNING_TEAM"
  echo "COMMA_MACOS_NOTARY_PROFILE=$NOTARIZE_KEYCHAIN_PROFILE"
  echo "COMMA_MACOS_SIGNING_STATE=$signing_state"
} >>"${GITHUB_ENV:-/dev/null}"
configured=1
trap - EXIT INT TERM
echo "Configured macOS signing identity: $CODE_SIGNING_IDENTITY_HASH"
echo "Configured macOS signing team: $CODE_SIGNING_TEAM"
echo "Configured notarization profile: $NOTARIZE_KEYCHAIN_PROFILE"
echo "Signing cleanup state: $signing_state"
