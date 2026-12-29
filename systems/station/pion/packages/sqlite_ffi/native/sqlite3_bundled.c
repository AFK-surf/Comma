// Static bundled SQLite 3.51.3 amalgamation compilation unit for `sqlite_ffi`.
//
// Upstream provenance:
//   Version:          3.51.3 (SQLITE_VERSION_NUMBER = 3051003)
//   Source ID:        2026-03-13 10:38:09 737ae4a34738ffa0c3ff7f9bb18df914dd1cad163f28fd6b6e114a344fe6d618
//   Official URL:     https://www.sqlite.org/2026/sqlite-amalgamation-3510300.zip
//   Archive SHA-256:  acb1e6f5d832484bf6d32b681e858c38add8b2acdfd42ac5df24b8afb46552b4
//   sqlite3.c SHA256: 9512509b1bccb7461f79bea8aad6280ae4699e925fa4804381b71f59e7efb0c5
//   sqlite3.h SHA256: 19585c8b5230e9d4f223bf31b709ece7b6a0bb3faf00d8310625d8e58cda1b1d
//
// Keeping compile-time flags in this wrapper lets `sqlite3.c` and `sqlite3.h` remain
// byte-for-byte unmodified upstream files while guaranteeing identical feature flags
// across Linux (GCC/Clang), macOS (Apple Clang), and Windows (MSVC Clang/MinGW).

#ifndef SQLITE_CORE
#define SQLITE_CORE 1
#endif
#ifndef SQLITE_THREADSAFE
#define SQLITE_THREADSAFE 1
#endif
#ifndef SQLITE_DEFAULT_WAL_SYNCHRONOUS
#define SQLITE_DEFAULT_WAL_SYNCHRONOUS 1
#endif
#ifndef SQLITE_DQS
#define SQLITE_DQS 0
#endif
#ifndef SQLITE_OMIT_LOAD_EXTENSION
#define SQLITE_OMIT_LOAD_EXTENSION 1
#endif
#ifndef SQLITE_ENABLE_FTS5
#define SQLITE_ENABLE_FTS5 1
#endif
#ifndef SQLITE_ENABLE_JSON1
#define SQLITE_ENABLE_JSON1 1
#endif
#ifndef SQLITE_USE_URI
#define SQLITE_USE_URI 1
#endif
#ifndef SQLITE_DEFAULT_FOREIGN_KEYS
#define SQLITE_DEFAULT_FOREIGN_KEYS 1
#endif
#ifndef SQLITE_ENABLE_API_ARMOR
#define SQLITE_ENABLE_API_ARMOR 1
#endif
#ifndef SQLITE_ENABLE_COLUMN_METADATA
#define SQLITE_ENABLE_COLUMN_METADATA 1
#endif
#ifndef SQLITE_ENABLE_DBSTAT_VTAB
#define SQLITE_ENABLE_DBSTAT_VTAB 1
#endif
#ifndef SQLITE_ENABLE_FTS3
#define SQLITE_ENABLE_FTS3 1
#endif
#ifndef SQLITE_ENABLE_FTS3_PARENTHESIS
#define SQLITE_ENABLE_FTS3_PARENTHESIS 1
#endif
#ifndef SQLITE_ENABLE_MEMORY_MANAGEMENT
#define SQLITE_ENABLE_MEMORY_MANAGEMENT 1
#endif
#ifndef SQLITE_ENABLE_RTREE
#define SQLITE_ENABLE_RTREE 1
#endif
#ifndef SQLITE_ENABLE_STAT4
#define SQLITE_ENABLE_STAT4 1
#endif
#ifndef SQLITE_SOUNDEX
#define SQLITE_SOUNDEX 1
#endif

#if !defined(_WIN32)
#ifndef HAVE_LOCALTIME_R
#define HAVE_LOCALTIME_R 1
#endif
#ifndef HAVE_GMTIME_R
#define HAVE_GMTIME_R 1
#endif
#endif

#include "sqlite3.c"
