# LAN script runtime

Fetched by `fetch.sh` from `AFK-surf/Hardware` (`firmware/components/lan_script`, without its PSA
crypto, which is `src/lan_script.rs` here) at the commit pinned in `HARDWARE_COMMIT` and verified
against `SHA256SUMS` during `cargo build` (`build.rs`). The runtime uses Micro QuickJS
(`mquickjs/`, MIT, bellard/mquickjs 6d4d7eb); `tests/lan_script_selftest.js` is the same file as
Hardware's `firmware/tools/lan_script_test/selftest.js`.
