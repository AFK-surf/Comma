# Code-Act QuickJS-NG Runtime

Minimal vendored core of [QuickJS-NG](https://github.com/quickjs-ng/quickjs) `v0.19.0` (MIT License)
compiled statically into `comma-runner` when built with `--features code-act-qjs` (default off)
for `comma-runner --code-act`.

- Upstream tag: `v0.19.0`
- Upstream tarball SHA-256: `99e20b45dc75293abad3a795957de1a5302e16bdbc707c93550aaf20c9891baf`
- Included C sources (4 files only): `quickjs.c`, `dtoa.c`, `libregexp.c`, `libunicode.c`
- Excluded intentionally: `quickjs-libc.c` and all OS / filesystem / network / CLI modules.
- Integrity manifest: `qjsng/SHA256SUMS` (verified by `tests/code_act.rs`).
- Thin C11 FFI shim: `code_act_shim.c`.
- Shared VM realm setup: `vm_setup.js` (matches `VM_SETUP_SOURCE` in `systems/station/src/connector/code-act.ts`).
