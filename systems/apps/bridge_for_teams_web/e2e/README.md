# Dashboard end-to-end tests (Playwright)

Drive the real BridgeForTeams dashboard on port 4101 with a real Salix (Postgres and MinIO required).
Auth uses the guarded `GET /dev/login?email=...`, which returns 404 unless `:dev_login` is set; `config/runtime.exs` sets it only for non-prod with `bridge_for_teams.dashboard.dev_login=true`, never in prod. This mode also injects OIDC and Feishu SSO fakes.

## Run locally

From `systems/` with Postgres at `127.0.0.1:5432` (`postgres`/`postgres`) and MinIO at `:19000`:

```sh
jq -n '{
  storage: {
    endpoint: "http://127.0.0.1:19000",
    region: "us-east-1",
    bucket: "salix-dev",
    access_key_id: "minioadmin",
    secret_access_key: "minioadmin",
    conditional_delete: "emulate"
  },
  web: {
    api_token: "e2e-admin-token",
    api_base_url: "http://127.0.0.1:4000",
    sites_domain: "salix.localhost"
  },
  salix_dashboard: {
    secret_key_base: "dev_only_secret_key_base_change_me_222222222222222222222222222222222222"
  },
  bridge_for_teams: {
    database: {
      url: "ecto://postgres:postgres@127.0.0.1:5432/bridge_for_teams_e2e"
    },
    web: {
      public_base_url: "http://127.0.0.1:4101"
    },
    dashboard: {
      server: true,
      dev_login: true,
      secret_key_base: "dev_only_secret_key_base_change_me_333333333333333333333333333333333333"
    }
  }
}' > config.json

MIX_ENV=dev mix ecto.create && MIX_ENV=dev mix ecto.migrate
MIX_ENV=dev mix ecto.create -r BillingCore.Repo -r Comma.Repo -r SalixStore.Repo
MIX_ENV=dev mix ecto.migrate -r BillingCore.Repo -r Comma.Repo -r SalixStore.Repo
# Seed the Salix cutover markers as in ../../salix_web/e2e/README.md.
mix assets.setup && mix assets.build
MIX_ENV=dev mix run apps/bridge_for_teams_web/e2e/seed.exs   # seeds e2e user+org+signup invite codes
MIX_ENV=dev mix run --no-halt &                       # serves :4101
# Set E2E_INVITE_PREFIX to override the default bft_e2e_0..4 signup codes.

cd apps/bridge_for_teams_web/e2e
npm install
npx playwright install chromium
npx playwright test            # E2E_BASE_URL defaults to http://127.0.0.1:4101
```

CI: the `dashboard-e2e` job in `.github/workflows/systems-ci.yml`.

## Meeting preparation preview

From `systems/` after building assets and `pnpm --dir clients --filter @comma/bft build`; uses dedicated `*_meeting_preview` loopback databases on port 4411 and creates no schedules, model runs, or provider messages:

```sh
MIX_ENV=test MEETING_PREVIEW_DB_PORT=<local-postgres-port> \
  mix run --no-start apps/bridge_for_teams_web/e2e/meeting_preparation_preview.exs
# from this directory, with MEETING_PREVIEW_LOCALE=en:
MEETING_PREVIEW_URL="<printed login URL>" npx playwright test tests/meeting-history-preview.spec.ts
```
