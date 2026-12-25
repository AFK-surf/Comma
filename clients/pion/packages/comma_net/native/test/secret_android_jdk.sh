#!/usr/bin/env bash
# secret_android.c on the runner's JDK: compiled with warnings as errors against the JDK's jni.h and libjvm, then run
# (test/secret_android_jdk.c: seal, open, a new IV each write, a changed byte and damage told from a
# Keystore or a file that cannot be read now, a key gone bad renewed, a plain file sealed in place). JAVA_HOME (or JAVA_HOME_17_X64) names the JDK.
set -euo pipefail
J="${JAVA_HOME_17_X64:-${JAVA_HOME:-}}"
if [ ! -f "$J/include/jni.h" ]; then
  echo "no JDK jni.h (JAVA_HOME_17_X64 / JAVA_HOME)" >&2
  exit 1
fi
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
LIBJVM="$(dirname "$(find "$J" -name 'libjvm.*' -path '*server*' | head -n 1)")"
cc -std=gnu11 -Wall -Wextra -Werror -I"$J/include" -I"$J/include/linux" -I"$J/include/darwin" \
  -o "$OUT/secret_android_jdk" "$HERE/secret_android_jdk.c" -L"$LIBJVM" -ljvm -Wl,-rpath,"$LIBJVM" -lpthread
"$OUT/secret_android_jdk" "$OUT"
