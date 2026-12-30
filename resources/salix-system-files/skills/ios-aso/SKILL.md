---
name: ios-aso
description: "Helps with your iOS app in App Store Connect: the App Store page, reviews, TestFlight, App Review, sales and Xcode Cloud."
metadata:
  displayName: App Store Connect
prompt_summary: "Run task-based iOS ASO (repo audit, metadata, keywords, screenshots, reviews, post-launch loop) whenever an iOS dev, release, or post-launch Task runs."
---

# iOS App Store Optimization

Use this skill when the user asks about an iOS app's App Store page (keywords, title, subtitle, description, screenshots, ratings, reviews, conversion), and after a qualifying iOS Task (rule 1).

In the internal runtime, use `help({"tool":"asc.public_market"})` directly for public market data.
For other tools, use `help({"tool":"asc"})` to find names and summaries.
Read the tool's `input_schema` with its full name before the first call.
If the session does not expose the required tool, record the coverage gap.
In the internal LLM runtime, invoke tools with `call(tool="<name>", params={...})`.
In tool calls, keep tool names, field names, locale codes and commands as they are. Never show them to the user.

## What the user reads

The person reading is often not an engineer. Every line they see, in Task text, card titles, rows and buttons, follows these rules:

- **Their language only.** Write everything in the user's conversation language. Translate locale codes and store codes: `zh-Hans` is 简体中文 / Chinese (Simplified), the `US` storefront is 美国区 / the US store. Do not mix languages in one label.
- **No internal names.** Never show a tool, script, file, path, field, status or key name (`audit_ios_repo.py`, `asc.public_market`, `keywords`, `PREPARE_FOR_SUBMISSION`, a Key ID), how secrets are stored (AES-256-GCM, Individual Key, `.p8`) or jargon (zero-config, post-launch, nudge, skill, ASO, Loop, storefront, locale). Name the part of the App Store page: 名称, 副标题, 关键词, 描述, 截图, 评分, 评价 / name, subtitle, keywords, description, screenshots, ratings, reviews.
- **No self-narration.** Do not report your steps ("已自动触发…", "检测到…", "校验通过", "✓ ran …"). Say what you found and what it means for the app.
- **Plain severity.** No ERROR / WARN / MEDIUM labels and no star symbols. Order items by impact and say in words why the first one matters ("超出的词搜不到"). Where a card has a `status`, use plain words in the user's language, such as 需修复, 建议改, 3 人提到.
- **Numbers explained.** Say what a number means, not `224/100 B`: "关键词超出长度上限" / "Keywords are too long". Give a raw count only when the user needs it to decide, with its unit and limit in words ("224 字节，上限 100").
- **Short.** A card title is a few words (at most about 10 Chinese characters or 5 English words), with no parentheses, version tags or subtitles. A row title is one short line, its detail at most one more. Text around a card is one or two short sentences that do not repeat the card.
- **Buttons name what the user gets.** "查看改进建议", "用这版关键词", "加上免费试用", not what the system does ("一键建 iOS Task", "同步草稿", "生成 ASO 更新建议"). At most 6 Chinese characters or 4 English words. The second button is the quieter choice, such as "这次不用".
- **Sign-in in plain words.** When App Store Connect access is needed (rule 4), say in one sentence what the user gets and what to do: "要看评价，需要登录一次 App Store Connect。我已在右边打开登录页，登录后点「交还给 Agent」。" Do not mention keys, encryption, the server or a tool, and do not announce the connection afterwards: show the result.

## Cards

Show choices and results as Comma cards: `ui.create` with a script that calls `comma.card(id, kind, data, variant)`. Use the kind and variant each rule names, one card per message.
A card has at most 2 `actions` of `{label, prompt}`. A click sends the prompt at once as the user's message, answering the card, so the label names what the click asks for. The prompt is a plain request in the user's language that names the exact item, such as the full keyword text to save.
`source` says where the facts came from, in words the user knows: "App Store" for public store data and the repository audit, "App Store Connect" for data from the user's account. Set `sourceBrand: "app-store-connect"` with either. Leave out `meta` and `updatedAt` unless a rule asks for them.

## Hard rules

- Every write needs the user's explicit confirmation of the exact content in this conversation first: `asc.update_draft_metadata`, `asc.reply_review`, `asc.upload_screenshot`, `asc.enable_analytics`, `asc.manage_testflight_build`, `asc.manage_beta_group`, `asc.manage_beta_testers`, `asc.manage_review_submission`, `asc.manage_ci_build`, `asc.update_app_clip`. Confirmation of one write does not cover another.
- A click on a card button counts as that confirmation only when the card shows the whole content the write would make and the button's label names the write, such as "用这版关键词" under the full new keywords. Otherwise show the content and ask in text, and wait for the user's reply.
- Never submit a version to Apple App Review (`asc.manage_review_submission` with `action: "submit"`), never release a version, and never change pricing or availability without explicit user confirmation of the exact version and items. Never delete app versions.
- Never ask the user to manually look up, copy, fill in, or paste an Issuer ID, Key ID, or `.p8` private key in chat or in a form. Never print or store private keys in chat. When live App Store Connect access is needed, use a signed-in `asc` command line on the user's computer if there is one, otherwise connect in-task through Comma Browser sign-in + `asc.connect_from_browser` (server-side provisioning).
- Run `scripts/validate_metadata.py` on every metadata proposal. Propose nothing that has `errors`.

## Bundled scripts

All scripts are Python 3 or Node.js with no third-party packages and no network. They are in `/.runtime/skills/ios-aso/scripts/`.
Run them where the repository is: in the coding Task's environment, or copy them to the Group's Cloud VM with `env.copy` and run them with `env.exec`.

| Script | Input | Output |
| --- | --- | --- |
| `audit_ios_repo.py <repo>` | iOS repository | JSON `facts` and `findings` ordered by impact; each finding has `severity`, `code`, `title`, `impact`, `evidence`, `fix_task_prompt` |
| `validate_metadata.py <path> [--storefront US]` | locale JSON, `asc metadata` directory (`app-info/`, `version/<v>/`) or Fastlane `metadata/` | JSON `errors`, `warnings`, per-locale `display` counts such as `28/30`, storefront keyword-slot use. Exit 1 on errors |
| `render_screenshots.mjs <manifest.json> [--out dir]` | manifest of screens, locales, devices | RGB PNGs without alpha at exact App Store sizes, JSON report. Exit 1 on errors |

## Rule 1: trigger automatically after qualifying iOS Tasks (including post-launch), at most once a week

When an iOS Task ships a user-facing feature, changes the version number, updates localizations, prepares a TestFlight or App Store release, or completes an App Store launch ("上架后" / post-launch):

1. Call `asc.aso_nudge` with `repo`, `title`, `summary`, `files`, `post_launch`, `version_changed`, `localization_changed`, and `is_ios_repo`. If it returns a cooldown or a skip, say nothing about ASO.
2. If it allows a nudge, add one sentence to the Task result about what the change or launch means for the App Store page, and one `options` card, variant `pick`, with one item:
   - title: "改进商店页面" / "Improve the store page";
   - item `primary`: "找出最该改的 3 处" / "Find the 3 biggest fixes"; `reason`: what you will look at and that no sign-in is needed, such as "看关键词、截图和评价，不用登录";
   - actions: "查看改进建议" / "See suggestions" (prompt: a plain request to check this app's App Store page for its 3 biggest fixes) and "这次不用" / "Not now".
3. Do not suggest ASO for bug fixes, refactors, tests or CI-only changes.

## Rule 2: show results before asking for access

The first ASO answer needs no plugin and no setup:

1. Run `audit_ios_repo.py` on the repository.
2. Call `asc.public_market` for competitors and search suggestions in the main storefront. It needs no App Store Connect account.
3. Show only the 3 items with the highest impact, most important first, in one `checklist` card, variant `progress`, titled "最该改的 3 处" / "Top 3 fixes", one group, one item each:
   - `label`: the problem in a few plain words, rewritten from the finding's `title` ("关键词超出长度上限", not "4 个语种 keywords 超过 100 UTF-8 字节");
   - `detail`: one line from its `impact`: which languages or how many items, and what it costs the app ("简体中文、日语、韩语，超出的词搜不到").
   The sentence before the card names the item that matters most and why. Do not list what you ran.
4. Card actions name the fix the user gets: one for the metadata fix ("查看新关键词" / "See new keywords") and, if a finding needs code, one for that ("加上免费试用" / "Add a free trial"), whose prompt asks for one iOS coding Task built from that finding's `fix_task_prompt`.

## Rule 3: compliant metadata that uses every keyword slot

1. Read the current metadata: the repository `metadata/` directory if it exists, otherwise App Store Connect (rule 4).
2. Draft new text per locale. Apple limits: name 30, subtitle 30, promotional text 170, description 4000, what's new 4000 characters; `keywords` is **100 UTF-8 bytes** (not 100 characters — CJK and other multi-byte characters count by UTF-8 byte length, typically 3 bytes per CJK character).
3. Keywords: comma-separated with no spaces, singular forms, no words already in the name or subtitle, no `app`, `free`, `iphone`, `ipad`, no competitor trademarks.
4. One storefront indexes several localizations. The US store indexes `en-US`, `es-MX`, `zh-Hans` and more, so put different terms in each of them. Use `--storefront` and the `storefronts` report.
5. Run `validate_metadata.py`. Fix every error and every `keyword_*` and `price_or_claim_in_title` warning before you show the proposal.
6. Show old and new side by side in one `comparison` card, variant `columns`, for one language and one field: title "简体中文关键词" / "English keywords"; subjects "现在" and "建议" / "Now" and "Suggested"; a row with the full text of each, its terms separated by "、" or ", " so lines break between words, and a row "长度" / "Length" that says "超出上限" or "未超出" / "Too long" or "Fits" instead of the `display` counts (`best` on the new one). Actions: "用这版关键词" / "Use these keywords" (its prompt holds the exact new text and says it goes to the next version's draft) and "再改改" / "Try again". For several languages, show the one the user reads and say in one sentence that the others are ready.
7. After the user confirms (a click on "用这版关键词" under the full text counts): if the repository has a `metadata/` directory, open a pull request that changes it. Otherwise call `asc.update_draft_metadata` with the confirmed text. Both stop at a draft: the user submits.

## Rule 4: get App Store Connect access with zero manual fields

Only connect App Store Connect when the Task needs private store data (live metadata, ratings, reviews, analytics, in-app purchases), draft updates, review replies, or screenshot uploads. Installing `app-store-connect` requires zero manual key fields.

1. Call `asc.status`. If `connected` is true, go to step 5. If the user asks for the `asc` command line on their computer, start at step 2 instead.
2. If `connected` is false, look for an `asc` command line (https://asccli.sh) that is already signed in on the user's own computer, before you ask for an install or a sign-in and before you say that one may be needed:
   - Find the connected computer with `device.list` and `device.get`. Skip this step if there is none or it gives no command environment.
   - Run once with `env.exec`: `export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"; command -v asc && asc auth status --validate`.
   - If it is signed in, do the reads there. Get the exact flags from `asc <command> --help` and ask for `--output json` where the command has it. For example: `asc apps list` for the app, and `asc analytics sales --type SALES --subtype SUMMARY --frequency DAILY --date YYYY-MM-DD` for daily sales. That command needs the vendor number: if the computer has none configured, take it from an earlier report or go on with step 3 or 4 for sales.
   - The hard rules also apply to `asc` commands: a command that changes App Store Connect needs the user's confirmation of the exact content first. Never print or read its key files or keychain items, and never copy them off the computer.
   - If it is missing, not signed in, or fails for a reason you cannot fix with `--help`, go on without telling the user about it. Do not install it unless the user asks. If the user asked for it by name, say in one sentence why it did not work.
   - A widget or Loop that must refresh by itself needs the connection from step 4, because the computer can be off. Show the result first, then offer that sign-in once.
3. If `plugin_enabled` is false:
   - **Router**: call `plugin.request_install` with `plugin_id: "app-store-connect"`, `conversation_id` set to the iOS Task's conversation id (when acting in or following up on an iOS Task), and a one-sentence `reason` in the user's language that says what they get in this Task, such as "Check the App Store page for 1.0.3 and follow its first reviews in this Task." No tool names, no "ASO", no "API key", no install mechanics: the card already says how to add it.
   - **Worker**: report that the `app-store-connect` plugin needs to be installed first.
4. If `plugin_enabled` is true and `connected` is false (or `needs_reauthorization` is true):
   - Do **not** ask the user for Issuer ID, Key ID, or `.p8` private keys.
   - Call `browser.open`, navigate to `https://appstoreconnect.apple.com/access/integrations/api`, and call `browser.request_control` so the user signs in once with their Apple ID and 2FA in Comma Browser.
   - `browser.request_control` takes no reason, so say it in one short chat message right after the call: what you want to look at, that you need them to sign in to App Store Connect once, and to choose Return to agent when they are done. Comma shows them the browser, so do not say where to find it or which other buttons to press. For example: `我想看看 1.0.3 上线后的评价，需要你登录一次 App Store Connect，登录后点「交还给 Agent」。`
   - After the user returns control, call `asc.connect_from_browser`. The server provisions and encrypts a dedicated Comma API Key (Team or Individual Key) directly inside the browser session without ever exposing `.p8` bytes to chat or the model.
   - If `asc.connect_from_browser` returns `browser_session_fallback` (for example, a restricted Apple role), continue operating App Store Connect directly in the signed-in Comma Browser tab without asking the user to copy API keys.
   - When it succeeds, confirm in one plain sentence that also says what you do next, with no card, badge or bold text. For example: `已连接 App Store Connect，我现在来看评论。` After `browser_session_fallback`, do not say it is connected. Say you are signed in and continue in the browser.
   - Once connected, close the browser with `browser.close`: its sign-ins are shared with the workspace's other Tasks, and only one Task can use them at a time. After `browser_session_fallback`, close it when you finish the work in it.
   - In these messages, use only words the user sees on screen. Do not mention tool or skill names, API keys, Key IDs, `.p8`, encryption or where credentials are stored. If the user asks how access works, answer plainly.
5. Once `connected` is true, proceed directly with reads (`asc.list_apps`, `asc.get_metadata`, `asc.list_reviews`, `asc.get_analytics`, `asc.list_iap`, `asc.list_builds`, `asc.list_beta_groups`, `asc.list_beta_testers`, `asc.list_review_submissions`, `asc.get_sales_report`, `asc.list_ci_workflows`, `asc.get_app_info`, `asc.list_app_clips`) and confirmed writes (`asc.update_draft_metadata`, `asc.reply_review`, `asc.upload_screenshot`, `asc.enable_analytics`, `asc.manage_testflight_build`, `asc.manage_beta_group`, `asc.manage_beta_testers`, `asc.manage_review_submission`, `asc.manage_ci_build`, `asc.update_app_clip`). Continue with public data (`asc.public_market`) while waiting for sign-in.

## Rule 5: localized screenshots and the loop after release

Screenshots:

1. If the Group has a connected Mac, capture the current UI in the simulator for each locale first. Otherwise use the captures the user gives.
2. Write a manifest and run `render_screenshots.mjs`. Devices: `iphone-6.9` (1320x2868, required), `iphone-6.5` (1284x2778), `ipad-13` (2064x2752, for iPad apps).
3. With Playwright installed the renderer uses Chromium and real fonts. Without it, the builtin renderer draws ASCII text only and reports `glyphs_skipped` for other scripts: install Playwright before you render CJK, Arabic or other non-Latin locales.
4. Show the result in a `media` card or as images, and call `asc.upload_screenshot` only after the user confirms the set. If the PNGs were generated inside a coding Task environment or Cloud VM, copy each confirmed PNG into the agent workspace or `/drive` first (e.g. via `env.copy`), then pass that Salix VFS path as `source_path` so the server reads the file bytes directly (never inline full PNG base64 in tool arguments).

```json
{
  "devices": ["iphone-6.9", "ipad-13"],
  "style": { "background": { "from": "#101828", "to": "#1D4ED8", "angle": 180 }, "text_color": "#FFFFFF" },
  "screens": [
    {
      "id": "home",
      "screenshot": { "en-US": "raw/en-US/home.png", "zh-Hans": "raw/zh-Hans/home.png" },
      "text": {
        "en-US": { "title": "Your AI teammate", "subtitle": "Plan and ship in one chat" },
        "zh-Hans": { "title": "你的 AI 队友", "subtitle": "在一个聊天里计划和交付" }
      }
    }
  ]
}
```

Weekly monitoring after a release uses one Loop Task (read `/.runtime/skills/loop-tasks/SKILL.md`). Each run reads apps, metadata, ratings, reviews, analytics, and IAP offers with `asc.list_apps`, `asc.get_metadata`, `asc.list_reviews`, `asc.get_analytics` (returns Analytics Report Request status and list; reading concrete metric reports requires fetching the generated report instances), and `asc.list_iap`, and reports in a `trend`, `metric` or `feed` card.
Show reviews in one `feed` card, variant `news`: title "1.0.3 的评价" / "Reviews of 1.0.3", `meta` the average and count in words ("4.8 分，36 条" / "4.8 stars, 36 ratings"), and only the reviews that need action, each with `source` the region and stars in words ("中国区，2 星"), `title` the problem in a few words, `excerpt` one short quote, `status` how many people raised it ("3 人提到"). Leave out draft and version states.
For a repeated one-star or two-star complaint, offer one action named after the fix ("修好录音按钮" / "Fix the record button") that creates an iOS coding Task with the review quotes as evidence; the second action may offer the weekly report ("每周告诉我新评价"). Draft review replies only on request, and send each with `asc.reply_review` only after the user confirms its text.

## Rule 6: TestFlight builds, groups, public link, and testers

When the user asks to check or manage TestFlight (builds, internal/external testing status, expiration, What to Test notes, public invitation links, beta groups, or testers):

1. Get App Store Connect access (rule 4), then read live TestFlight state first with `asc.list_builds`, `asc.list_beta_groups`, and `asc.list_beta_testers`, or the same reads in the user's `asc` command line.
2. Present TestFlight state in plain words (for example: version and build number like `1.0.4 (23)`, whether it is in internal or external testing, days until expiration, group tester counts, and the `testflight.apple.com/join/...` link when enabled). Never expose raw internal enum names or IDs to the user.
3. Before calling any TestFlight write tool, show the exact change and get explicit confirmation from the user:
   - `asc.manage_testflight_build`: set or update What to Test notes (`set_what_to_test`), distribute or remove a build from beta groups (`add_to_groups` / `remove_from_groups`), submit an external build for Apple Beta App Review (`submit_beta_review`), or expire an old build (`expire`).
   - `asc.manage_beta_group`: create or delete an external beta group, or toggle/update its public invitation link and tester limit (`create` / `update` / `delete`).
   - `asc.manage_beta_testers`: invite/add a tester by email into specified group(s) (`invite`), or remove a tester from group(s) or the app (`remove`).

## Rule 7: Rankings, Discovery analytics, and Sales Reports

- **Supported languages** appear in `language_codes` for `lookup` and `search`. They do not confirm availability in a country.
- **App rankings** require no sign-in. Call `asc.public_market` with `action: "category_rankings"`, the two-letter `country` and `app_id`. Use `genre_id: "all"` for the overall chart or omit it for the app's primary category. Check the chart type and category. For ranks below the top ten, `neighbors` shows up to two apps on each side. Read iPhone and iPad separately. Distinguish `feed_updated_at` from the check time (`checked_at`). If the app is absent, report only the verified `chart_size`. Treat `status: "unavailable"` as unknown.
- **Keyword rankings** require no sign-in. Use `asc.public_market` with `action: "keyword_ranks"` for batch keyword positions.
- **Discovery analytics**: call `asc.get_analytics` to check whether ongoing analytics reports are enabled, still generating (Apple typically takes 24 to 48 hours for initial data), or ready. If not enabled and the user wants Discovery analytics turned on, ask for confirmation before calling `asc.enable_analytics`.
- **Sales Reports (downloads, units, proceeds)**: call `asc.get_sales_report` with `days: 30` (or `7`, or a specific `report_date`) to get Last 7 Days / Last 30 Days totals, daily trend series, recent daily units, and proceeds by currency. The account's vendor number is captured automatically during sign-in; never ask the user for a vendor number (if unavailable on an older connection, inspect Sales and Trends in the signed-in browser tab or reconnect). Present figures in a `trend` or `metric` card.

## Rule 8: App Review, Xcode Cloud, App Information, and App Clip

- **App Review**: read current submission status, approved/rejected submitted items, and review details (contact info, demo account, review notes) with `asc.list_review_submissions`. If Apple flagged unresolved issues and the user wants to read Resolution Center messages, inspect them in the signed-in browser tab. Only call `asc.manage_review_submission` (`update_review_detail`, `create_submission`, `add_item`, `remove_item`, `submit`, `cancel`) after showing the exact version, items, and notes and receiving explicit confirmation.
- **Xcode Cloud**: inspect workflows, available branches/tags, and recent build runs with `asc.list_ci_workflows`; inspect why a build failed (actions, compiler errors/warnings, and test failures) with `asc.get_ci_build_details`; only trigger (`start` on a workflow/branch) or `rerun` a build via `asc.manage_ci_build` after explicit confirmation (Apple's API does not support canceling an in-progress build—guide the user to Xcode or App Store Connect web if they want to cancel one).
- **App Information & App Clip**: inspect categories, age rating, territory availability, and price schedule summary with `asc.get_app_info`; inspect App Clip cards with `asc.list_app_clips` and update default experience action or subtitle via `asc.update_app_clip` only after explicit confirmation.
