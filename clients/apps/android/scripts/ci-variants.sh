#!/usr/bin/env bash
# Isolation reads the finished debug and benchmark outputs. Compilation
# writes stagingInternal. Both must pass before any cache is published.
set -euo pipefail
unset COMMA_INTERNAL_KEYSTORE COMMA_INTERNAL_KEY_ALIAS COMMA_INTERNAL_STORE_PASSWORD COMMA_INTERNAL_KEY_PASSWORD
logs=$(mktemp -d)
compile_status=interrupted
isolation_status=interrupted
trap '
  echo "Release isolation (exit $isolation_status)"
  if [[ -f $logs/isolation ]]; then cat "$logs/isolation"; fi
  echo "Staging internal compile and lint (exit $compile_status)"
  if [[ -f $logs/compile ]]; then cat "$logs/compile"; fi
  rm -f "$logs/isolation" "$logs/compile"
  rmdir "$logs"
' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

python3 scripts/verify-release-isolation.py --dexdump "$ANDROID_HOME/build-tools/37.0.0/dexdump" "$@" \
  > "$logs/isolation" 2>&1 &
isolation=$!
# Reusing the daemon for staging peaked at 2,891 MiB RSS on four Linux cores.
# Run Client Checks manually on Tartelet to verify Kotlin memory use on macOS.
scripts/ci-gradle.sh "$CC_UNENCRYPTED" :app:compileStagingInternalJavaWithJavac :app:lintVitalStagingInternal \
  "-Pcomma.clientCore=true" "-Pcomma.fixedInternalVersion=true" > "$logs/compile" 2>&1 &
compile=$!

if wait "$compile"; then compile_status=0; else compile_status=$?; fi
if wait "$isolation"; then isolation_status=0; else isolation_status=$?; fi
if ((isolation_status)); then exit "$isolation_status"; fi
exit "$compile_status"
