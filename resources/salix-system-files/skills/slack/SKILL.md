---
name: slack
description: "Slack only (do not use for unspecified-platform messaging, DMs, or other platforms such as Feishu or Lark): channel and thread messaging, decision cards, and in-place status updates through an active Slack connect."
activation: per-message
requires_capability: im_connect:slack
---

## Messaging

- Lead with the conclusion. Use standard Markdown with `<@USER_ID>` and `<#CHANNEL_ID>` mentions. Never send raw Block Kit JSON.
- Use plain `text` alone for short replies and routine updates. For structured briefings, metric comparisons and tables, prefer a declarative `view` with short notification `text`.
- Reserve `question` for a blocking human decision or missing value. Never ask to start work you can already do. Never use `button.action.request` for decisions.
  - Use `type: "options"` for choices and `type: "text"` for a value only the person can supply.
  - For one-click buttons, use 1 to 3 single-select options without `detail` (put option trade-offs in `view` or `text`; setting `detail` switches Slack to radio buttons). Keep each label self-contained and at most 24 characters.
  - Ask one question per message. If one person owns the decision, set `assignee` to that person alone.
  - Send `view` and `question` together in the same `slack.post_channel_message` or `slack.reply_message` call when the decision needs context. Example message fields:
    `{"text":"Choose a release window","view":{"type":"kv","items":[{"label":"Checks","value":"Passed"}]},"question":{"type":"options","options":[{"label":"Today"},{"label":"Tomorrow"}]}}`
- When the same item progresses, runs, or closes, update its ordinary status or progress top-level message in place with `slack.update_message` instead of posting follow-up noise (do not overwrite a message carrying an unanswered `question` card). Send a thread reply only when you need to notify someone again.
