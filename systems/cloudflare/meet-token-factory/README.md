# Meet token factories

Two Workers from [AFK-surf/meet_tokenfactory](https://github.com/AFK-surf/meet_tokenfactory) supply Meet join credentials: `meet-master-token-factory` (signed-in joins, `ya29` from a stored Android master token) and `meet-guest-factory` (guest joins via headless Chrome). Cue keeps only `source.lock.json` (locked revision, checked out into `.source/`) and `master/wrangler.jsonc`, `guest/wrangler.jsonc`. Security model and first login: the source repository's `DEPLOY.md`.

| Worker | `staging` | `stable` |
|---|---|---|
| `meet-master-token-factory` | `https://meet-mtf-staging.afk.surf` (D1 `meet-mtf-staging`) | `https://meet-mtf-prod.afk.surf` (D1 `meet-mtf-stable`) |
| `meet-guest-factory` | `https://meet-guest-factory-staging.afk.surf/v1/handoff` | `https://meet-guest-factory-prod.afk.surf/v1/handoff` |

Secret `TOKENFACTORY_SECRET` comes from GitHub environment secret `MEET_TOKENFACTORY_SECRET`.

## Release

Only `.github/workflows/meet-token-factory.yml` deploys; never by hand. Set `revision` in `source.lock.json` to the merged source commit and open a PR (CI builds images and dry-runs both environments); merging to `main` deploys `staging` (creates D1 and applies `schema.sql` for master; smoke: `401` without the secret, `200` `GET /v1/accounts`, `405` `GET /v1/handoff`); a push to `prod` deploys `stable`. Each deploy restarts Durable Objects, failing in-progress logins and handoffs.

## Consumer

Salix `config.json` `meetings.master_token_factory` (`base_url`, `secret`, `profile`) and `meetings.guest_factory` (`url` ending `/v1/handoff`, `secret`).
