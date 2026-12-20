---
name: lark
description: "Lark (larksuite.com) only (do not use for unspecified-platform messaging, DMs, or other platforms such as Slack): groups, members, cloud documents, wiki pages, Base and spreadsheet reads, and Minutes through an active Lark connect; writes to sheets and Base, calendar, tasks, approvals, and mail through the official Lark CLI."
activation: per-message
requires_capability: im_connect:lark
---

Shared procedure: `/.runtime/skills/service-access/SKILL.md`.

## Groups through the Lark connect

Use `im_api.lark.create_chat` to create a private group and
`im_api.lark.add_chat_members` to add people to a group.
Use `im_api.lark.search_chats` to find groups, and `im_api.lark.join_chat` to join
a public group a person asked for. A private group needs a member to add the bot.
Read their parameters with `im.provider_apis_list`.
Resolve each person to an open_id with `lark.list_chat_members` or `lark.get_user`.
Do not use display names as IDs.
The app needs published `im:chat:create` and `im:chat.members:write_only` permissions.
Each invited person must be in the app's availability range.
After creation, check `lark.list_chat_members` before reporting that everyone joined.
An unknown result does not prove that creation failed. Do not create a duplicate group.

## Scheduled message watches

Use `compact: true` with `im_api.lark.get_thread_replies`,
`im_api.lark.get_chat_history`, or `im_api.lark.get_message`.
Compare `(message_id, update_time, deleted)`. Read list pages newest first.
If the latest page has no saved anchor, read older pages until you find it.
A missing anchor or an incomplete response leaves the previous watermark intact.
Edit detection covers only the latest page of at most 30 messages.
`source: "local_index"` does not prove edits or deletions.
Use the [Loop Tasks skill](/.runtime/skills/loop-tasks/SKILL.md) to configure the watch.

## Message formatting

Pass ordinary Markdown in `lark.send_message.text`. Omit `format`, or use
`format: "markdown"`. Use `format: "text"` only for literal text.
Separate paragraphs with a blank line. Use bold labels, short lists, links,
and fenced code blocks when they help the reader.
Pass real mentions through `mentions: [{user_id, name}]`, using verified open_ids.
An `@name` string does not notify anyone. Do not embed raw `<at>` or `<font>` tags.

Use the `question` parameter for choices or a form. The runtime renders it
as a JSON 2.0 card. A question needs the app's card callback configuration.
Ordinary Markdown needs no separate permission or callback.
For card components, use the [JSON 2.0 Markdown reference](https://open.larksuite.com/document/uAjLw4CM/ukzMukzMukzM/feishu-cards/card-json-v2-components/content-components/rich-text).

## Cloud documents and Minutes through the Lark connect

When `im.connects_list` shows a Lark connect, use its document operations
first: `im_api.lark.fetch_doc`, `update_doc`, `create_doc`, and the other
`*doc*` operations listed by `im.provider_apis_list`. The bot opens only
documents shared with a chat it is in, shared with the app, or open by link
inside the company.

A Team Workspace whose member signed in with the organization's app has the
connect `lark-member` (`member_only`), which also coexists alongside any
personal bot connect. It reads and writes only as that member, for that
member's own requests: there is no app step, and `account` is always the
member. It natively supports the member's documents, wiki, tables, Minutes,
cloud space, meetings, and personal IM reads (`list_chats`, `search_chats`,
`get_chat`, `list_chat_members`, `get_chat_history`, `get_thread_replies`,
`get_message`, `list_chat_files`, `fetch_message_resource`,
`read_message_link`, `list_reactions`, `list_pins`, and
`search_user_messages` via OpenAPI) — use these native `im_api.lark.*`
operations instead of hand-writing `curl` calls for personal chat reads. Bot local-mirror search (`search_messages`), directory lookups, and IM send/write
operations stay outside `lark-member`. To send or reply to a Lark message as
the signed-in sole Workspace owner, use `personal_im.send_message`
(`provider: "lark"`). In a personal sole-owner Workspace (`standard`/`guest`),
it sends directly without confirmation cards, allowlists, or attribution
suffixes — including from Comma App, WeChat, Telegram, schedules/loops, and
allowed owner Workers — while still refusing foreign users, passive proactive
handoffs, triage/meeting/collaboration/task-request turns, and `privacy` Groups.
In a Team Workspace, it is Router-only: by default it shows a pre-send
confirmation card in the owner's Comma home chat bound to the content SHA-256
digest (targets in the owner's trusted allowlist send directly, including in
unattended owner schedules/loops; Workers, creator-less schedules/loops,
colleague task requests, external-user turns and external/collaboration/triage
task reports, passive proactive handoffs, and `privacy` Groups are refused;
every attempt is recorded in immutable send audits, with optional personal or
org-enforced attribution suffix). If `im_speak` (`im:message` + `im:message.send_as_user`) is
missing, call `oauth.request_authorization(provider: "lark", capabilities:
["im_speak"])` first. If the member's sign-in expired or lacks a scope, ask them
to reconnect the Lark plugin in Comma (or call `oauth.request_authorization`
with `provider: "lark"` and the required `capabilities`).

Read a document, spreadsheet or Base in this order:

1. Read it as the app (no `account`).
2. If the app is denied, read it again with `account` set to the signed-in
   account of the person who asked (`lark.list_accounts`). Never use the
   account of another person.
3. If that person has no signed-in account, or it is expired or needs
   authorization again, call `oauth.request_authorization` with provider
   `lark`, send its `authorization_url` in the chat the request came from,
   and read with their account when it completes. The default sign-in reads
   documents only. For a spreadsheet or Base, pass `capabilities: ["tables_read"]`
   (or `scopes` `["sheets:spreadsheet:readonly", "bitable:app:readonly"]`), also when
   their account exists but lacks them. Such a sign-in keeps the default
   scopes.
4. If their account is denied too, offer to ask the owner for access as them
   with `lark.request_doc_access`. Call it only after they agree.

The person may prefer to share the document with the chat. That is their
choice, not your first answer. A missing app scope (error 99991672) is not a
sharing problem: a tenant admin must enable the scope in the Lark developer
console and publish a new app version. If a sign-in lacks a scope (error
99991679), prefer passing `capabilities` (e.g. `["im_speak"]`, `["im_read"]`,
`["tables_read"]`, `["docs_write"]`) to `oauth.request_authorization` rather
than copying app-only scopes such as `im:message:send` or `im:message:send_as_bot`
from the error text. If the app does not enable the required user scopes, a
tenant admin must enable them as user scopes and publish a new app version.

Write in the same order. If the app may not edit the document, ask the
person who asked if you may write as them, because the edit history shows
them as the author. Only after they agree, pass their `account` to
`update_doc`, `insert_doc_media` or the comment operations. If they have no
account, or their sign-in lacks the write scopes, call
`oauth.request_authorization` with `scopes` `["docx:document",
"docx:document:write_only", "docs:document.comment:create",
"docs:document.comment:write_only", "docs:document.media:upload"]`. If their
account may not edit either, offer `lark.request_doc_access` with `perm`
`edit`.
`create_doc`, sharing, link settings and `delete_doc` run as the app only.

Minutes recordings work the same way through `get_minute`, `list_minutes`,
and `fetch_minute_media`. Use the CLI below only for work these operations
do not do, such as editing Minutes or writing to a Base or spreadsheet, or a
document type these operations do not support.

## Base and spreadsheets through the Lark connect

A `/base/` link (多维表格) or a `/sheets/` link is read in the same order
as a document, and every table read takes `account`. Do not ask a person to
export it to Excel or CSV. Read a Base with `im_api.lark.get_base` (its tables),
`lark.list_base_fields` (the columns and views of one table) and
`lark.list_base_records` (one page of rows at a time, until `has_more` is
false). Pass the link as `base`: its `?table=` and `?view=` are the defaults,
and the view keeps the person's filter. Read a spreadsheet with
`lark.get_sheet` (its sheets and row counts) and `lark.get_sheet_range`
(at most 500 rows per call; follow `next_range` until `has_more` is false).
A wiki page that holds a Base or spreadsheet reads the same way. A Base
with advanced permissions (`is_advanced`) stays private to you, because
each collaborator sees its own rows. These operations are read-only. Writes
to a Base or spreadsheet need the CLI below with the person's own identity.

A Lark connect takes `larksuite.com` links only. A `feishu.cn` link belongs
to a Feishu connect: use the `feishu` skill for it.

## In a sandbox

A sandbox's disk can be lost whenever it stops, and a login kept on it is lost
with it. Do not run `lark-cli auth login` or `lark-cli config init` there.
Connect the person's account once and let Comma keep it:

1. Check `oauth.list_credentials` for a `lark` entry with `usable: true`.
2. If there is none, call `oauth.request_authorization` with provider `lark`,
   an alias such as `lark-<their name>`, and a reason. In Comma, also from a
   sandbox, a card asks the person; the call returns when they answer. Do not
   ask them for a secret in the chat. For a customer's own app, pass
   `own_app: true`: the card asks a Workspace owner for its App ID and App
   Secret first. For work the default scopes do not cover, such as sending as
   the person, pass `capabilities: ["im_speak"]` (never app-only scopes like
   `im:message:send` or `im:message:send_as_bot`). The app must offer
   each one as a user scope, have the redirect URL the card shows, and have
   "Refresh user_access_token" on.
3. In a Team Workspace, when a `lark-member` credential holds IM send scopes
   (`im:message` or `im:message.send_as_user`), `comma exec` / `compute.exec`
   never injects the raw `u-...` token into the sandbox. Instead, Comma
   automatically mints a short-lived controlled egress proxy token (`cpx1....`)
   and injects `LARK_API_BASE_URL`.
   - For Base, spreadsheet, document, wiki, calendar, or Drive API calls from
     scripts (`curl`, Python, Node), send `Authorization: Bearer "$TOKEN"` to
     `"$LARK_API_BASE_URL/open-apis/..."` (never hardcode
     `https://open.larksuite.com`).
   - Do not pass `cpx1.` proxy tokens to `lark-cli`; when the injected token
     starts with `cpx1.`, call `$LARK_API_BASE_URL/open-apis/...` directly
     from HTTP scripts. The proxy blocks IM write endpoints — use
     `personal_im.send_message` to send IM messages as the user.
   - In an active sole-owner personal Workspace, for read-only `lark-member`
     grants (without IM send scopes), or for personal custom aliases, Comma
     injects the user's token directly and you may also run `lark-cli`:

   ```sh
   comma exec \
     --credential lark/<alias>=LARKSUITE_CLI_USER_ACCESS_TOKEN \
     --credential lark/<alias>:client_id=LARKSUITE_CLI_APP_ID \
     --env LARKSUITE_CLI_BRAND=lark \
     -- lark-cli <domain> <command> --as user
   ```

The credential belongs to the person who connected it: only work done for them
can use it. Comma renews it, so it survives a lost disk. Use the Lark connect for
bot actions.

Lark recommends its official CLI `@larksuite/cli` (github.com/larksuite/cli)
for agents. On the user's own Mac it stores tokens in the OS keychain: run it
there with `env.exec`.

## Setup

1. `npm i -g @larksuite/cli` (or `npx @larksuite/cli@latest install`).
2. On the user's own Mac, `lark-cli config init --app-id <id> --app-secret-stdin`
   sets up a custom app. Never send a person to a terminal in a sandbox.
3. User identity: `lark-cli auth login --domain <calendar|docs|im|...> --no-wait`
   returns a verification URL. Give it to the user, then resume with
   `lark-cli auth login --device-code <code>`. Use `--as bot` for bot actions.

## Use

- Discover commands with `lark-cli --help` and `lark-cli <domain> --help`. Do
  not guess flags.
- Output is a JSON envelope. Check `ok == true` before you report success, and
  report the outcome in plain words without echoing raw JSON or status flags
  unless asked.
- Pass `--domain https://open.larksuite.com` where the command asks for a
  domain, so the CLI talks to Lark and not to Feishu.

Sending messages, calendar invites, approvals, and deletes affect other people
or are permanent. Confirm the recipients and content first.
