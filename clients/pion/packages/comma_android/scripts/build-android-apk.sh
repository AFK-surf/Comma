#!/usr/bin/env bash
# Build a debug-signed APK of comma_android/app. Set PIONC, PION_SRC (the pion
# source pionc was built from: it builds its runtime for the phone) and
# ANDROID_HOME (SDK 36, build-tools 36.0.0, an NDK), and put JDK 17+ on PATH.
# --stage-only produces just the manifest and icon without the SDK or Pion.
set -euo pipefail
out=${1:?usage: build-android-apk.sh OUT [demo|staging|prod] [--stage-only]}
shift
channel=demo
if [[ $# -gt 0 && $1 != --stage-only ]]; then channel=$1; shift; fi
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --stage-only ) ]]; then exit 2; fi
id=dev.comma.pion.mobile
case "$channel" in
  demo) label="Comma Demo"; icon=dev; id+=.demo ;;
  staging) label="Comma Staging"; icon=staging; id+=.staging ;;
  prod) label=Comma; icon=prod ;;
  *) echo "Unknown channel: $channel" >&2; exit 2 ;;
esac
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$(dirname "$0")/../../.."
android=packages/comma_android
stage="$out/$channel"
mkdir -p "$stage/res/drawable-nodpi"
sed -e "s/@PACKAGE@/$id/g" -e "s/@LABEL@/$label/g" -e "s/@CHANNEL@/$channel/g" \
  "$android/android/AndroidManifest.xml" > "$stage/AndroidManifest.xml"
cp "../assets/brand/comma/$icon.png" "$stage/res/drawable-nodpi/comma_icon.png"
[[ ${1:-} != --stage-only ]] || exit 0

: "${PIONC:?set PIONC to pionc2}"
export PION_SRC=${PION_SRC:?set PION_SRC to the pion source tree pionc was built from}
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:?set ANDROID_HOME}}
bt="$sdk/build-tools/${ANDROID_BUILD_TOOLS:-36.0.0}"
api="$sdk/platforms/android-36/android.jar"
invar=${COMMA_ANDROID_INVAR:-}
if [[ -z $invar ]]; then
  invar=$("$PIONC" fetch --locked --json "$android/app" | python3 -c '
import json, pathlib, sys
host = next(p for p in json.load(sys.stdin)["packages"] if p["name"] == "host")
print(pathlib.Path(host["dir"]).parents[1])')
fi
ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-$sdk/ndk/$(ls "$sdk/ndk" | sort -V | tail -1)}
export ANDROID_NDK_HOME
case "$(uname -s)" in
  Darwin) llvm=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin ;;
  *) llvm=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin ;;
esac
# The channel is the manifest's: one library serves all three.
lib="$out/libcomma_android.so"
"$PIONC" build --release --target android_arm64 --emit-cdylib "$lib" "$android/app"
"$llvm/llvm-strip" --strip-unneeded -o "$out/libcomma_android.stripped.so" "$lib"
lib="$out/libcomma_android.stripped.so"
# Native.start silently skips the app if the weak invar_main reference is unresolved.
exports=$("$llvm/llvm-nm" -D --defined-only "$lib")
for symbol in JNI_OnLoad Java_dev_invar_Native_start invar_main; do
  grep -qE " T $symbol$" <<< "$exports" || { echo "Missing $symbol" >&2; exit 1; }
done
needed=$("$llvm/llvm-readelf" -d "$lib" | sed -n '/NEEDED/s/.*\[\(.*\)\]/\1/p')
echo "NEEDED: $(tr '\n' ' ' <<< "$needed")"
if grep -Eq 'libhermes|libc\+\+_shared' <<< "$needed"; then exit 1; fi
"$llvm/llvm-readelf" -lW "$lib" | awk '
  $1 == "LOAD" { count++; if ($NF != "0x4000") bad=1 }
  END { if (!count || bad) { print "Expected 16 KB ELF alignment"; exit 1 } }'
main="$invar/android/app/src/main"
fetch="$invar/scripts/fetch-android-compile-jars.py"
python3 "$fetch"
work=$(mktemp -d "$stage/build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{gen,classes,dex,lib/arm64-v8a}
"$bt/aapt2" compile --dir "$main/res" -o "$work/host.zip"
"$bt/aapt2" compile --dir "$stage/res" -o "$work/app.zip"
"$bt/aapt2" link -o "$work/base.apk" -I "$api" --manifest "$stage/AndroidManifest.xml" \
  --java "$work/gen" --custom-package dev.invar "$work/host.zip" "$work/app.zip"
python3 "$fetch" --print-jars > "$work/jars"
# Invar pins the compile classpath. WindowInfoTracker also needs Kotlin,
# coroutines and AndroidX collections at runtime, before the first frame.
runtime="$out/runtime"
mkdir -p "$runtime"
if command -v sha256sum >/dev/null; then
  checksum=(sha256sum -c -)
else
  checksum=(shasum -a 256 -c -)
fi
runtime_jar() {
  local repo=$1 group=$2 artifact=$3 version=$4 digest=$5
  local file="$artifact-$version.jar"
  if [[ ! -f $runtime/$file ]]; then
    curl -fsSL "$repo/$group/$artifact/$version/$file" -o "$work/$file"
    mv "$work/$file" "$runtime/$file"
  fi
  (cd "$runtime" && echo "$digest  $file" | "${checksum[@]}")
  echo "$runtime/$file" >> "$work/jars"
}
central=https://repo.maven.apache.org/maven2
runtime_jar "$central" org/jetbrains/kotlin kotlin-stdlib 2.2.10 \
  9c67cc79efd6b9215b49d2a4308f5f3433537376c7c88e89bdd6729bd096e61a
runtime_jar "$central" org/jetbrains/kotlinx kotlinx-coroutines-android 1.10.2 \
  e713f1f874244115a07571065cffa0f24f5e78300e9720fea16de3af1d75fd41
runtime_jar "$central" org/jetbrains/kotlinx kotlinx-coroutines-core-jvm 1.10.2 \
  5ca175b38df331fd64155b35cd8cae1251fa9ee369709b36d42e0a288ccce3fd
runtime_jar https://dl.google.com/dl/android/maven2 androidx/collection collection-jvm 1.4.2 \
  984ce9bd780055eafb8a105aca3f514686bf7b1b6272ec7c645a98ce40fc7db4
unzip -q "$runtime/kotlinx-coroutines-android-1.10.2.jar" 'META-INF/services/*' -d "$work/dex"
jars=()
while IFS= read -r jar; do jars+=("$jar"); done < "$work/jars"
sources=("$main"/java/dev/invar/*.java "$work/gen/dev/invar/R.java")
while IFS= read -r src; do sources+=("$src"); done < <(find "$invar/android/jzlib/src" -name '*.java')
javac -proc:none -Xlint:none --release 17 -cp "$api:$(paste -sd: "$work/jars")" \
  -d "$work/classes" "${sources[@]}"
jar cf "$work/host.jar" -C "$work/classes" .
"$bt/d8" --min-api 30 --output "$work/dex" --lib "$api" "$work/host.jar" "${jars[@]}"
# dev.invar.Native loads "invar_android".
cp "$lib" "$work/lib/arm64-v8a/libinvar_android.so"
(cd "$work/dex" && zip -q ../base.apk classes*.dex META-INF/services/*)
(cd "$work" && zip -q -0 base.apk lib/arm64-v8a/libinvar_android.so)
"$bt/zipalign" -P 16 4 "$work/base.apk" "$work/aligned.apk"
key="$out/debug.keystore"
if [[ ! -f $key ]]; then
  keytool -genkeypair -keystore "$key" -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
fi
apk="$stage/Comma.apk"
"$bt/apksigner" sign --ks "$key" --ks-pass pass:android --out "$apk" "$work/aligned.apk"
"$bt/apksigner" verify "$apk"
"$bt/zipalign" -c -P 16 4 "$apk"
wc -c "$lib" "$apk"
