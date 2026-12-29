#!/usr/bin/env bash
# Mechanical zero-dynamic-SQLite verification gate for `sqlite_ffi`, `sql_db`,
# `station_store`, and `store_s2b_probe`.
#
# Checks:
#   1. Official SQLite 3.51.3 amalgamation SHA-256 matches pinned checksums.
#   2. Legacy Windows stub (`sqlite3_test_stub.c`) and temporary dynamic loader
#      (`sqlite3_dynload.c`) are absent, and none of `sqlite_ffi`, `sql_db`,
#      `station_store`, or `store_s2b_probe` manifests link dynamic `sqlite3` / `sqlite3.dll`.
#   3. Real compiled host Pion artifacts (`sqlite_ffi_test`, `sql_db_test`,
#      `station_store_test`, and `store_s2b_probe`) have zero dynamic `libsqlite3` /
#      `sqlite3.dll` dependency (fail-closed on empty `ldd`/`readelf -d`/`otool -L`/
#      PE import table) and on Linux/macOS statically define `sqlite3_open_v2` and
#      `sqlite3_libversion_number` with zero undefined `sqlite3_*` symbols.
#   4. Optional `--check-win-pe`: runs `pionc2 check --locked --include-tests --target amd64_win`
#      and cross-links a Windows PE binary from `station_sqlite.c` + `sqlite3_bundled.c`
#      with `-lkernel32` alone, asserting a non-empty PE import table with zero `sqlite3.dll`
#      (`objdump -p`) and static `sqlite3_*` text symbols.
#   5. Optional `--audit-pe <path>`: directly audit a single Windows PE binary's import table
#      (fail-closed on empty import table or any sqlite DLL import) and exit.
set -euo pipefail

PIONC="${PIONC:-pionc2}"
CHECK_WIN_PE=0
PROBE_BIN=""
AUDIT_PE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --pionc)
      PIONC="$2"
      shift 2
      ;;
    --probe-bin)
      PROBE_BIN="$2"
      shift 2
      ;;
    --check-win-pe)
      CHECK_WIN_PE=1
      shift
      ;;
    --audit-pe)
      AUDIT_PE="$2"
      shift 2
      ;;
    *)
      echo "usage: $0 [--pionc <path>] [--probe-bin <path>] [--check-win-pe] [--audit-pe <path>]" >&2
      exit 2
      ;;
  esac
done

OS="$(uname -s)"

to_native_path() {
  case "$OS" in
    MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

resolve_pe_dumper() {
  if [ -n "${WIN_OBJDUMP:-}" ]; then
    printf 'objdump|%s\n' "$WIN_OBJDUMP"
    return 0
  fi
  if [ -n "${WIN_DUMPBIN:-}" ]; then
    printf 'dumpbin|%s\n' "$WIN_DUMPBIN"
    return 0
  fi
  if [ -x "/c/Program Files/LLVM/bin/llvm-objdump.exe" ]; then
    printf 'objdump|/c/Program Files/LLVM/bin/llvm-objdump.exe\n'
    return 0
  fi
  if command -v llvm-objdump >/dev/null 2>&1; then
    printf 'objdump|%s\n' "$(command -v llvm-objdump)"
    return 0
  fi
  if command -v x86_64-w64-mingw32-objdump >/dev/null 2>&1; then
    printf 'objdump|%s\n' "$(command -v x86_64-w64-mingw32-objdump)"
    return 0
  fi
  if command -v objdump >/dev/null 2>&1; then
    printf 'objdump|%s\n' "$(command -v objdump)"
    return 0
  fi
  if command -v dumpbin >/dev/null 2>&1; then
    printf 'dumpbin|%s\n' "$(command -v dumpbin)"
    return 0
  fi
  echo "FAIL: no Windows PE import dumper found (tried WIN_OBJDUMP, llvm-objdump, objdump, dumpbin)" >&2
  exit 1
}

check_win_pe_imports() {
  local pe_bin="$1"
  local name="$2"
  local dump_file="$3"
  local tool_spec kind tool_bin dlls
  tool_spec="$(resolve_pe_dumper)"
  kind="${tool_spec%%|*}"
  tool_bin="${tool_spec#*|}"

  if [ ! -f "$pe_bin" ]; then
    echo "FAIL: PE binary not found for $name: $pe_bin" >&2
    exit 1
  fi

  if [ "$kind" = "objdump" ]; then
    "$tool_bin" -p "$pe_bin" > "$dump_file"
    dlls="$(tr -d '\r' < "$dump_file" | awk '/DLL Name:/ {print $3}' | paste -sd, -)"
  else
    MSYS_NO_PATHCONV=1 "$tool_bin" /nologo /dependents "$(to_native_path "$pe_bin")" > "$dump_file"
    dlls="$(tr -d '\r' < "$dump_file" | awk 'tolower($1) ~ /\.dll$/ {print $1}' | paste -sd, -)"
  fi

  if [ -z "$dlls" ]; then
    echo "FAIL: $name PE import table is empty (no imported DLLs found via $tool_bin); refusing fail-open pass" >&2
    exit 1
  fi
  if printf '%s\n' "$dlls" | grep -qi sqlite; then
    echo "FAIL: $name PE imports a sqlite DLL: [$dlls]" >&2
    exit 1
  fi
  echo "  OK (Windows PE) $name: zero sqlite DLL imports, DLL imports=[$dlls]"
}

TMPB="$(mktemp -d)"
trap 'rm -rf "$TMPB"' EXIT

if [ -n "$AUDIT_PE" ]; then
  check_win_pe_imports "$AUDIT_PE" "$(basename "$AUDIT_PE")" "$TMPB/audit.pe"
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQLITE_PKG="$(cd "$SCRIPT_DIR/.." && pwd)"
PION_WS="$(cd "$SQLITE_PKG/../.." && pwd)"
SQLDB_PKG="$PION_WS/packages/sql_db"
STORE_PKG="$PION_WS/packages/station_store"
PROBE_PKG="$PION_WS/store_s2b_probe"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

echo "[1/4] Verifying SQLite 3.51.3 amalgamation checksums..."
EXPECT_C="9512509b1bccb7461f79bea8aad6280ae4699e925fa4804381b71f59e7efb0c5"
EXPECT_H="19585c8b5230e9d4f223bf31b709ece7b6a0bb3faf00d8310625d8e58cda1b1d"
GOT_C="$(sha256_of "$SQLITE_PKG/native/sqlite3.c")"
GOT_H="$(sha256_of "$SQLITE_PKG/native/sqlite3.h")"
if [ "$GOT_C" != "$EXPECT_C" ]; then
  echo "FAIL: sqlite3.c sha256 mismatch: got $GOT_C want $EXPECT_C" >&2
  exit 1
fi
if [ "$GOT_H" != "$EXPECT_H" ]; then
  echo "FAIL: sqlite3.h sha256 mismatch: got $GOT_H want $EXPECT_H" >&2
  exit 1
fi

echo "[2/4] Auditing manifests and ensuring legacy stub / dynload files are removed..."
if [ -e "$SQLITE_PKG/native/sqlite3_test_stub.c" ]; then
  echo "FAIL: legacy sqlite3_test_stub.c must be deleted" >&2
  exit 1
fi
if [ -e "$STORE_PKG/native/sqlite3_dynload.c" ]; then
  echo "FAIL: legacy sqlite3_dynload.c must be deleted" >&2
  exit 1
fi
for mf in \
  "$SQLITE_PKG/pion.toml" \
  "$SQLDB_PKG/pion.toml" \
  "$STORE_PKG/pion.toml" \
  "$PROBE_PKG/pion.toml"; do
  if [ ! -f "$mf" ]; then
    echo "FAIL: expected manifest missing: $mf" >&2
    exit 1
  fi
  if grep -Eqi -- '(-lsqlite3|"(lib)?sqlite3(\.(dll|lib|so|dylib))?"|sqlite3_test_stub\.c|sqlite3_dynload\.c)' "$mf"; then
    echo "FAIL: forbidden dynamic sqlite3, stub, or dynload reference in $mf" >&2
    exit 1
  fi
done

BIN_EXT=""
case "$OS" in
  MINGW*|MSYS*|CYGWIN*) BIN_EXT=".exe" ;;
esac

SQLITE_FFI_BIN="$TMPB/sqlite_ffi_test${BIN_EXT}"
SQL_DB_BIN="$TMPB/sql_db_test${BIN_EXT}"
STATION_STORE_BIN="$TMPB/station_store_test${BIN_EXT}"
if [ -n "$PROBE_BIN" ]; then
  STORE_PROBE_BIN="$PROBE_BIN"
else
  STORE_PROBE_BIN="$TMPB/store_s2b_probe${BIN_EXT}"
fi

echo "[3/4] Building and auditing host ($OS) Pion artifacts via $PIONC..."
(
  cd "$PION_WS"
  "$PIONC" test --locked -p sqlite_ffi --no-run -o "$(to_native_path "$SQLITE_FFI_BIN")"
  "$PIONC" test --locked -p sql_db --no-run -o "$(to_native_path "$SQL_DB_BIN")"
  "$PIONC" test --locked -p station_store --no-run -o "$(to_native_path "$STATION_STORE_BIN")"
  if [ -z "$PROBE_BIN" ]; then
    "$PIONC" build --locked store_s2b_probe -o "$(to_native_path "$STORE_PROBE_BIN")"
  fi
)

check_host_bin() {
  local bin="$1"
  local name="$2"
  if [ ! -f "$bin" ]; then
    echo "FAIL: expected compiled Pion artifact not found: $bin" >&2
    exit 1
  fi
  case "$OS" in
    Linux)
      ldd "$bin" > "$TMPB/$name.ldd"
      readelf -d "$bin" > "$TMPB/$name.readelf"
      nm "$bin" > "$TMPB/$name.nm"
      if [ ! -s "$TMPB/$name.ldd" ]; then
        echo "FAIL: ldd output is empty for $name; refusing fail-open pass" >&2
        exit 1
      fi
      if grep -qi sqlite "$TMPB/$name.ldd"; then
        echo "FAIL: $name dynamically links sqlite in ldd:" >&2
        cat "$TMPB/$name.ldd" >&2
        exit 1
      fi
      needed="$(awk '/\(NEEDED\)/ {print $NF}' "$TMPB/$name.readelf" | paste -sd, -)"
      if [ -z "$needed" ]; then
        echo "FAIL: readelf -d returned zero NEEDED entries for $name; refusing fail-open pass" >&2
        exit 1
      fi
      if printf '%s\n' "$needed" | grep -qi sqlite; then
        echo "FAIL: $name has NEEDED sqlite entry in readelf -d: [$needed]" >&2
        exit 1
      fi
      if grep -Eq ' U sqlite3_' "$TMPB/$name.nm"; then
        echo "FAIL: $name has undefined sqlite3_* symbols:" >&2
        grep -E ' U sqlite3_' "$TMPB/$name.nm" >&2
        exit 1
      fi
      for sym in sqlite3_open_v2 sqlite3_libversion_number; do
        if ! grep -Eq " [Tt] ${sym}$" "$TMPB/$name.nm"; then
          echo "FAIL: $name missing static text definition for $sym" >&2
          exit 1
        fi
      done
      echo "  OK (Linux) $name: static sqlite3_* present, NEEDED=[$needed]"
      ;;
    Darwin)
      otool -L "$bin" > "$TMPB/$name.otool"
      nm -u "$bin" > "$TMPB/$name.nmu"
      nm "$bin" > "$TMPB/$name.nm"
      dylibs="$(tail -n +2 "$TMPB/$name.otool" | awk '{print $1}' | paste -sd, -)"
      if [ -z "$dylibs" ]; then
        echo "FAIL: otool -L returned zero linked dylibs for $name; refusing fail-open pass" >&2
        exit 1
      fi
      if printf '%s\n' "$dylibs" | grep -qi sqlite; then
        echo "FAIL: $name dynamically links sqlite in otool -L: [$dylibs]" >&2
        exit 1
      fi
      if grep -Eq '^_?sqlite3_' "$TMPB/$name.nmu"; then
        echo "FAIL: $name has undefined sqlite3_* symbols:" >&2
        grep -E '^_?sqlite3_' "$TMPB/$name.nmu" >&2
        exit 1
      fi
      for sym in _sqlite3_open_v2 _sqlite3_libversion_number; do
        if ! grep -Eq " [Tt] ${sym}$" "$TMPB/$name.nm"; then
          echo "FAIL: $name missing static text definition for $sym" >&2
          exit 1
        fi
      done
      echo "  OK (macOS) $name: static sqlite3_* present, dylibs=[$dylibs]"
      ;;
    MINGW*|MSYS*|CYGWIN*)
      check_win_pe_imports "$bin" "$name" "$TMPB/$name.pe"
      ;;
    *)
      echo "Unsupported host OS for binary audit: $OS" >&2
      exit 1
      ;;
  esac
}

check_host_bin "$SQLITE_FFI_BIN" "sqlite_ffi_test"
check_host_bin "$SQL_DB_BIN" "sql_db_test"
check_host_bin "$STATION_STORE_BIN" "station_store_test"
check_host_bin "$STORE_PROBE_BIN" "store_s2b_probe"

if [ "$CHECK_WIN_PE" -eq 1 ]; then
  echo "[4/4] Checking amd64_win target & auditing cross-linked Windows PE binary..."
  WIN_CC="${WIN_CC:-x86_64-w64-mingw32-gcc}"
  WIN_OBJDUMP="${WIN_OBJDUMP:-x86_64-w64-mingw32-objdump}"
  WIN_NM="${WIN_NM:-x86_64-w64-mingw32-nm}"
  (
    cd "$PION_WS"
    "$PIONC" check --locked --include-tests --target amd64_win >/dev/null
  )
  cat > "$TMPB/win_smoke.c" <<'CEOF'
#include "station_sqlite.h"
int main(void) {
  int v = stq_libversion_number();
  int64_t db = stq_open(":memory:", 6, 5000);
  if (db <= 0) return 2;
  int rc = stq_exec(db, "CREATE VIRTUAL TABLE docs USING fts5(body); INSERT INTO docs VALUES('ok');");
  stq_close(db);
  return (v == 3051003 && rc == 0) ? 0 : 3;
}
CEOF
  "$WIN_CC" -O2 -Wa,-mbig-obj -I"$SQLITE_PKG/native" \
    "$TMPB/win_smoke.c" \
    "$SQLITE_PKG/native/station_sqlite.c" \
    "$SQLITE_PKG/native/sqlite3_bundled.c" \
    -lkernel32 -o "$TMPB/win_smoke.exe"
  WIN_OBJDUMP="$WIN_OBJDUMP" check_win_pe_imports "$TMPB/win_smoke.exe" "win_smoke.exe" "$TMPB/win_smoke.pe"
  "$WIN_NM" "$TMPB/win_smoke.exe" > "$TMPB/win_smoke.nm"
  for sym in sqlite3_open_v2 sqlite3_libversion_number; do
    if ! grep -Eq " [Tt] ${sym}$" "$TMPB/win_smoke.nm"; then
      echo "FAIL: Windows PE missing static text definition for $sym" >&2
      exit 1
    fi
  done
  echo "  OK (Windows PE) win_smoke.exe: static sqlite3_* symbols verified"
else
  echo "[4/4] Skipping Windows PE cross-link check (pass --check-win-pe to enable)."
fi

echo "PASS: static bundled SQLite 3.51.3 verified with zero dynamic sqlite3 dependency."
