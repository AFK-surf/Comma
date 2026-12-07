---
name: browser-use
description: Do the task on websites in the Comma in-app browser on the user's computer. Use when the user tags /browser-use.
metadata:
  displayName: Browser use
workspace_capability: local_computers
---

# Browser use

Do this task in the Comma in-app browser. It runs in the user's Comma desktop app, from the user's own network and logins.

1. Resolve the initiating Message's client device and its Comma environment with `device.list` and `device.get`. Run commands below with `env.exec`.
2. Skip `comma describe in-app-browser` unless a call fails with a schema error; use the commands below directly:
   - `open-tab`: `{"url":"https://..."}` → returns `{target: {tabId, title, url, visible}}`
   - `close-tab`: `{"tabId":"..."}`
   - `list-targets`: no args → returns `{targets: [{tabId, title, url, visible}, ...]}`
   - `snapshot`: `{"tabId":"...","scope?":"viewport"|"full"|"subtree","ref?":"e12","interactiveOnly?":true,"maxChars?":12000}`
   - `actions` (preferred for multi-step flows, up to 10 steps): `{"tabId":"...","steps":[...]}` where each step has `op`:
     - `navigate`: `{"op":"navigate","url":"https://..."}`
     - `click`: `{"op":"click","ref?":"e12","target?":"text=...","x?":0,"y?":0}`
     - `fill`: `{"op":"fill","ref?":"e12","target?":"...","text":"..."}`
     - `select`: `{"op":"select","ref?":"e12","target?":"...","value":"..."}`
     - `press`: `{"op":"press","ref?":"e12","target?":"...","key":"Enter"}`
     - `scroll`: `{"op":"scroll","ref?":"e12","target?":"...","x?":0,"y?":500}`
     - `wait`: `{"op":"wait","text?":"...","selector?":"...","urlContains?":"...","timeoutMs?":5000}`
   - Single-step forms (`navigate`, `click`, `fill`, `select`, `press`, `scroll`, `wait`) take `tabId` plus the same fields.
   - `dialog`: `{"tabId":"...","action":"accept"|"dismiss","promptText?":"..."}`
   - `capture-screenshot`: `{"tabId":"..."}` (use only when visual layout or canvas cannot be read from `snapshot`)
3. Chain independent setup steps in one `env.exec` command to minimize turns — for example open a tab and capture its first snapshot in a single shell call:
   `TAB=$(comma call in-app-browser open-tab --json '{"url":"https://..."}' | jq -r .target.tabId) && echo "TAB=$TAB" && comma call in-app-browser snapshot --json "{\"tabId\":\"$TAB\"}"`
4. Every action returns a receipt with URL, title and a viewport snapshot with refs such as `[e12]`. Send known steps together in one `actions` call rather than one step per turn.
5. A receipt with `dialog` means a JavaScript dialog is open. Answer it with `dialog`.
6. When the site needs the user (a sign-in, a captcha, a payment confirmation), ask the user to do that step in the Comma browser tab, then continue. If any command returns error `user_took_control`, stop calling browser commands on that tab immediately and wait until the user returns control; once control is returned, call `snapshot` first because the page may have changed.
7. When the task is done, close each tab you opened with `comma call in-app-browser close-tab --json '{"tabId":"..."}'`. Do not close tabs that the user opened.

Use the in-app browser for this task, not the cloud `browser.*` tools or `web.search`.
If Comma reports that permission is required, ask the user to turn on Allow operations in Settings > Devices.
If no Comma desktop environment is available, tell the user to open the Comma desktop app. Do not do the task another way without asking.

## Multi-step scripts (`comma run`)
For workflows with loops, pagination, conditionals, or structured extraction across multiple pages, prefer `comma run --code '...'` (or `comma run - <<'JS'`) to collapse the flow into a single turn:
- Globals: `browser` (`open(url)`, `tabs()`, `tab(tabId)`), `call(module, api, input?)`, `log(...)`, `sleep(ms)`, `help()`.
- Each `tab` exposes `snapshot({ diff? })` (returns `{ snapshot, url, title, diff?, changed? }`), `navigate`, `click`, `fill`, `select`, `press`, `scroll`, `wait`, `actions`, `dialog`, `eval` (runs JS inside the page), `screenshot`, and `close`.
- `return <value>` outputs structured JSON; `user_took_control` immediately stops the script so the user stays in control.
