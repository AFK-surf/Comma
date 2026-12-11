# Testing

A fix needs the smallest regression that reproduces the failure. Client E2E placement: [clients/AGENTS.md](../clients/AGENTS.md#end-to-end-tests).

## Deterministic runtime

Enforced by `lint/rules/direct-clock-call.yml`, `direct-randomness.yml`, and `direct-application-env.yml`: use `SystemsClock` and `SystemsRuntime.Test.put_env/3`. Application processes need `SystemsRuntime.Test.shared/0` in an `async: false` setup.

## Deterministic tests

Enforced by `scripts/determinism.sh` and `lint/determinism/rules`. A result depends only on code and seed; no real-time threshold, retry, longer timeout, or skip. Do not loosen an assertion to pass.

## No real network

Enforced by `scripts/test-network-guard.mjs`, `scripts/test-network-browser.mjs`, and offline CI jobs. `COMMA_TEST_NETWORK_ALLOW` admits local container services; `COMMA_TEST_NETWORK=report` with `COMMA_TEST_NETWORK_REPORT` collects violations. Live tags skip PR CI.

## App registration abuse checks

```sh
pnpm --dir clients --filter @comma/i18n compile
MIX_ENV=test MIX_TEST_PARTITION=57 pnpm --dir clients smoke:auth:abuse:local
```

Needs local PostgreSQL (`postgres`/`postgres`) and Redis. `SYSTEMS_TEST_DB_HOST`, `COMMA_TEST_REDIS_URL`, and the `*_TEST_DB_PORT` variables (`ALERT_ROUTER`, `SALIX`, `COMMA`, `BILLING`, `BRIDGE`) override the defaults. Real-device App Attest, Play Integrity, and live Turnstile stay post-merge acceptance checks.

## Browser Run

`systems/apps/salix_agent/test/browser_live_test.exs`, tag `browser_live`.

## Computer Use permission identity

Tests do not grant TCC permissions. Before a release that changes the helper, on a fresh macOS account: authorize Computer Use from packaged Comma, grant Accessibility and Screen Recording, confirm System Settings names Computer Use, use the system restart action and confirm Comma's PID does not change, then take a screenshot through the Connector.
