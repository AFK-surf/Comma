#!/usr/bin/env bash
# Keep the throwaway signing settings out of the shared daemon environment
# and the configuration cache. The release job signs the APK again.
set -euo pipefail
umask 077
if [[ -e local.properties || -L local.properties ]]; then
  echo "Refusing to replace local.properties" >&2
  exit 1
fi
unset COMMA_INTERNAL_KEYSTORE COMMA_INTERNAL_KEY_ALIAS COMMA_INTERNAL_STORE_PASSWORD COMMA_INTERNAL_KEY_PASSWORD
tmp=$(mktemp -d "$RUNNER_TEMP/staging.XXXXXXXX")
trap 'rm -f local.properties "$tmp/internal.jks"; rmdir "$tmp"' EXIT
password=$(openssl rand -hex 24)
echo "::add-mask::$password"
COMMA_KEY_PASSWORD="$password" keytool -genkeypair -noprompt -storetype JKS -keystore "$tmp/internal.jks" \
  -alias ci-throwaway -keyalg RSA -keysize 2048 -validity 1 \
  -storepass:env COMMA_KEY_PASSWORD -keypass:env COMMA_KEY_PASSWORD \
  -dname "CN=CI throwaway" > /dev/null
cat > local.properties <<PROPERTIES
COMMA_INTERNAL_KEYSTORE=$tmp/internal.jks
COMMA_INTERNAL_KEY_ALIAS=ci-throwaway
COMMA_INTERNAL_STORE_PASSWORD=$password
COMMA_INTERNAL_KEY_PASSWORD=$password
PROPERTIES
unset password
scripts/ci-gradle.sh --no-configuration-cache :app:assembleStagingInternal -x :app:lintVitalStagingInternal \
  "-Pcomma.clientCore=true" ${STAGING_CODE:+"-Pcomma.stagingVersionCode=$STAGING_CODE"}
