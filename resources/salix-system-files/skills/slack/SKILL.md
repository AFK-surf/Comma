---
name: slack
description: "Slack only (do not use for unspecified-platform messaging, DMs, or other platforms such as Feishu or Lark): channel and thread messaging, decision cards, and in-place status updates through an active Slack connect."
activation: per-message
requires_capability: im_connect:slack
---

## Messaging

- Lead with the conclusion. Write normal messages in standard Markdown with `<@USER_ID>` and `<#CHANNEL_ID>` mentions; never send raw Block Kit JSON.
- For structured briefings, alert summaries, multi-metric or status lists, and comparison tables, prefer the declarative `view` parameter paired with a short `text` summary (keep short replies in plain Markdown; keep decisions on `question` and never use `button.action.request`). Example `view`: `{"type":"surface","title":"Summary","children":[{"type":"kv","items":[{"label":"Status","value":"OK"}]},{"type":"table","columns":["Item","State"],"rows":[["api","healthy"]]}]}`
- When a person must choose or supply a value, attach the `question` parameter on `slack.post_channel_message` or `slack.reply_message`:
  - At most one decision per message.
  - Keep option labels short and self-contained (1–3 short options without `detail` render as one-click buttons).
  - When one person owns the decision, set `assignee` to that person alone.
- When the same item progresses, runs, or closes, update its ordinary status or progress top-level message in place with `slack.update_message` instead of posting follow-up noise (do not overwrite a message carrying an unanswered `question` card). Send a thread reply only when you need to notify someone again.
