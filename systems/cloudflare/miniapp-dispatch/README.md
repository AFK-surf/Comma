# Mini App dispatch Workers

Cloudflare side of Mini App backends (AFK-surf/Cue#4070 §6.3, §8). App scripts live in Workers for Platforms namespaces `comma-miniapps-staging` / `comma-miniapps-stable`, uploaded by the Comma server; CI deploys only these two Workers.

| Part | Source | Worker name (staging / stable) |
| --- | --- | --- |
| Dispatch Worker | `src/index.ts`, `wrangler.jsonc` | `miniapp-dispatch-staging` / `miniapp-dispatch-stable` |
| Outbound Worker | `src/outbound.ts`, `outbound/wrangler.jsonc` | `miniapp-outbound-staging` / `miniapp-outbound-stable` |
| App storage module | `src/app-storage.ts` → `systems/apps/comma_core/priv/mini_apps/app-storage.js` | uploaded by the Comma server as `app-<slug>-data` |

## Dispatch Worker

The only entry to app scripts: `GET /healthz` and `<METHOD> /internal/v1/apps/<script>/<path>` (Version scripts `app-<slug>-v<n>` only); everything else 404. Requests carry `x-salix-signature: sha256=<hex HMAC-SHA256 of [METHOD, pathname+search, timestamp, nonce, sha256hex(body)].join("\n")>` with `MINIAPP_DISPATCH_SECRET`, `x-salix-timestamp` (≤ 300 s skew), single-use `x-salix-nonce`, `x-salix-request-id`; any failure returns 404 `{"error": "not_found"}` and logs `miniapp_dispatch_refused`.

| Header | Use |
| --- | --- |
| `x-comma-app-method` | Method of the app request: `GET`, `POST`, `PUT`, `PATCH` or `DELETE`. |
| `x-comma-app-version` | Version number. The app receives it. |
| `x-comma-viewer` | Pairwise viewer ID. The app receives it. |
| `x-comma-app-egress` | Comma-separated egress hosts of the Version manifest (at most 20). |

Limits `{cpuMs: 50, subRequests: 50}`. The app never receives `x-salix-*`, other `x-comma-*`, `cf-*`, `host`, `authorization`, or `cookie`; its URL is `https://app.invalid/<path>?<query>`.

| Result | Response |
| --- | --- |
| App response | Passes through unchanged. |
| The script throws, or exceeds a limit | 502 `{"error": "app_error", "message"}` |
| The script does not exist, or is not a Version script | 404 `{"error": "not_found"}` |
| Body over `MINIAPP_DISPATCH_MAX_BODY_BYTES` (default 1 MiB) | 413 `{"error": "body_too_large"}` |
| Bad method or egress header | 400 `{"error": "invalid"}` |

## Outbound Worker

Every app `fetch` leaves only if it is `https://` on the default port without credentials, its host is in the Version's `egress`, is not an IP literal and has a dot, and is not a Comma host (`comma.surf`, `afk.surf`), a local name, or in `MINIAPP_BLOCKED_HOSTS`; otherwise 403 `egress_blocked`. Redirects return to the app and are rechecked. Rate: 600 requests per app per 60 s per Cloudflare location (`EGRESS_LIMITER`, approximate globally), 50 subrequests per request; over it 429 `rate_limited`.

## App storage (`env.STORAGE`)

`npm run build:storage` writes `systems/apps/comma_core/priv/mini_apps/app-storage.js` (commit it; CI fails on drift). Uploaded as `app-<slug>-data` with migration `new_sqlite_classes: ["AppStorage"]`; every Version binds `STORAGE` to it, so data survives deploys.

| Request | Body | Result |
| --- | --- | --- |
| `GET /kv/<key>` | | `{key, value}`, or 404 `not_found` |
| `PUT /kv/<key>` | JSON value, at most 1 MiB | `{key}` |
| `DELETE /kv/<key>` | | `{deleted: boolean}` |
| `GET /kv?prefix=&after=&limit=` | | `{items: [{key, value}], has_more}`; `limit` 1 to 1000, default 100 |
| `POST /sql` | `{query, params?}`, at most 100 KiB | `{rows, truncated, rows_read, rows_written}` |

Keys `^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,255}$`; SQL ≤ 100 params, ≤ 1000 rows (`truncated`); errors `{"error", "message"}` with 400, 404, 405, 413.

## Development

```sh
npm ci && npm test && npm run typecheck && npm run build:storage
```

## Deployment

`.github/workflows/miniapp-dispatch.yml` deploys `main` (staging) and `prod` (stable): outbound Worker first, then dispatch with `MINIAPP_DISPATCH_SECRET`. One-time per environment: `npx wrangler dispatch-namespace create comma-miniapps-<env>`; the API token must edit Workers, Workers for Platforms, and zone `afk.surf`. GitHub environments `staging`/`prod`: secrets `CLOUDFLARE_API_TOKEN`, `MINIAPP_DISPATCH_SECRET`; `CLOUDFLARE_ACCOUNT_ID`. Server config: `mini_apps.dispatch_base_url` (`https://miniapp-dispatch-staging.afk.surf` or `-prod`), `mini_apps.dispatch_secret`, `mini_apps.dispatch_namespace`.
