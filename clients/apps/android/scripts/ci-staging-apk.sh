#!/usr/bin/env bash
set -euo pipefail
apk=app/build/outputs/apk/staging/internal/app-staging-internal
version=$(PYTHONPATH=scripts python3 -c 'from internal_build import build_version; print(*build_version()[1:3])')
exec python3 scripts/stamp-android-version.py --apk "$apk-unsigned.apk" --out "$apk.apk" \
  --aapt2 "$ANDROID_HOME/build-tools/37.0.0/aapt2" --expected-package surf.comma.android.staging \
  --version-code "${STAGING_CODE:-${version%% *}}" --version-name "${version#* }"
