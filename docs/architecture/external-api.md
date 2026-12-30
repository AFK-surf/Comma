# External model API

A program outside Comma can call the platform's models with an API key of a Workspace. The routes have OpenAI and Anthropic shapes. The Workspace's billing account pays.
Code: [ExternalAPI](../../systems/apps/salix_web/lib/salix_web/external_api.ex).

## Keys

An external API key is the `api` kind of the [Agent Group API Key](DOMAIN_CONCEPTS.md). It starts with `salix_ak_`.
PostgreSQL keeps only the SHA-256 of the key. The create response shows the key once.
A Workspace has at most 20 `api` keys. A key has no credit limit and no rate limit of its own. An Agent cannot create one.

A signed-in user manages the keys of a Workspace on the Comma API. A restricted session is refused.

| Request | Body | Response |
| --- | --- | --- |
| `GET /v1/comma/workspaces/:workspace_id/api-keys` | none | `200`, a list of keys, newest first |
| `POST /v1/comma/workspaces/:workspace_id/api-keys` | `name` (required, at most 80 characters), `expires_at` (optional, ISO 8601 or epoch seconds) | `201`, the key record with `key` |
| `DELETE /v1/comma/workspaces/:workspace_id/api-keys/:key_id` | none | `200`, `{"deleted": true}` |

A key record has `key_id`, `name`, `prefix`, `kind`, `status`, `created_by`, `created_at`, `updated_at`, `expires_at`, `last_used_at`, and `base_url`. The times are epoch seconds or null.
To revoke a key, delete it. The next request with that key gets `401`. Suspension of a Team Workspace deletes its keys.

## Requests

Send the key as `Authorization: Bearer <key>` or `x-api-key: <key>` to the Salix host. The key opens only the routes on this page.

| Route | Result |
| --- | --- |
| `GET /v1/models`, `GET /v1/models/:id` | The catalog models that a platform key serves and the [hosted model allowance](../billing-models.md#hosted-model-allowance) permits. `supported_endpoints` names the routes of each model. |
| `POST /v1/chat/completions` | OpenAI Chat Completions |
| `POST /v1/messages` | Anthropic Messages |
| `POST /v1/responses` | OpenAI Responses, with no state kept at the provider |
| `/v1/images/*`, `/v1/videos*`, `/v1/audio/*`, `/v1/3d*`, `/v1/embeddings`, `/v1/messages/count_tokens` | `501` with code `not_implemented` |

A request passes through to a route of the same protocol. If a model has no Chat Completions route, a chat request that contains only text is translated. Other content gets `400`.
A request body has at most 32 MiB.

A request that sets no output limit gets 32,000 tokens. `/v1/messages` requires `max_tokens`, as the Anthropic API does. The model's own limit caps every request. The fee check uses the same limit.

The meter prices tokens. Therefore a field or tool that adds another charge, or that keeps state at the provider, gets `400`: provider-run tools, paid service tiers, background work, and stored responses are examples. Tools that the client runs are accepted.
[Request](../../systems/apps/salix_web/lib/salix_web/external_api/request.ex) lists the fields of each protocol.

## Billing

- Only platform credentials serve a request. The Workspace's own provider keys and subscriptions never do.
- The fee check and the charge carry the real resource kind (`llm`) and the channel `external_api`. The [channel rules](../billing-models.md#credit-multipliers) select the Grants and the multipliers.
- A stream continues to its end after the client disconnects, and the full usage is charged.
- An answer that fails or breaks is charged for the usage that the provider reported. No other route then serves the request. If the provider reported no usage, there is no charge.
- If the charge queue is full or stopped, the gateway makes the charge before it ends the call. The request id makes a second charge impossible.

## Limits of a node

[Calls](../../systems/apps/salix_web/lib/salix_web/external_api/calls.ex) bounds the calls of each node. These limits protect the node. They are not limits of a key.

- A node runs at most 32 calls at the same time (`external_api_max_in_flight`). More calls get `503` with code `overloaded`.
- A call runs at most 30 minutes (`external_api_deadline_ms`), in addition to the idle limits of a stream.
- A node that stops refuses new calls and ends its streams. It waits at most 5 seconds for their charges.

A stream that a limit ends is charged for the reported usage and ends with an error event. An answer that is not a stream reports usage only at its end. If a limit ends it, there is no charge.

## Errors

Errors have the OpenAI shape, or the Anthropic shape on `/v1/messages`. Each has a `type`, a `message`, and a `code`. The `x-request-id` header identifies the request in the meter.

| Status | Cause |
| --- | --- |
| `400`, `413`, `422` | The request is not valid, or it is not supported. |
| `401` | The key is missing, revoked, expired, or of another kind. |
| `402` | The credits do not cover the request, or the plan does not include the model. |
| `404` | The model does not exist, or no platform key serves it. |
| `429` | The provider limits the rate. |
| `501` | The route has no metered implementation. |
| `502`, `503` | The provider or the fee check did not answer. |

A stream is complete only if the provider said so. If not, it ends with an error event, and never with `[DONE]`.
The gateway does not repeat the provider's error text. It can name the request field that the provider refused.

After a stream starts, an error is an event in the stream. A response never contains the platform's provider account, its route, or its cost.
