---
name: computer-use
description: Do the task in apps on the user's computer with env.computer_use in background mode. Use when the user tags /computer-use.
metadata:
  displayName: Computer use
workspace_capability: local_computers
---

# Computer use

Do this task in **native desktop apps** with `env.computer_use` on the user's computer (background mode). You do **not** need to call `action="help"` first. Never use `env.computer_use` to open URLs, operate websites, drive a web browser, or drive Comma itself — use direct APIs, the cloud browser (`browser.*`), or Comma's in-app browser (`env.exec` with `comma run` / `comma call in-app-browser`) for web tasks, and ask the user if sign-in is required rather than falling back to `env.computer_use`.

## Workflow
1. Select the user's environment with `capabilities.computer_use_tool=true` (reuse known `device_id`/`environment`; with a known `device_id`, omit `environment` and the server uses the device's one such environment; otherwise use `device.list` / `device.get`).
2. Call `action="get_app_state"`, `args={app: "<AppName>", window_title?: "..."}` directly — it automatically starts a background session if none is active and returns authoritative `help` (on auto-start), `snapshot_id`, bounded `<app_state>` (pass `full: true` for full tree on macOS), and initial screenshot. Call `action="start"` explicitly only to pre-launch multiple apps (`args.apps`) or set `args.title` / `args.virtual_desktop`; check `permissions-status` / `open-permission-flow` only if an action reports missing permissions.
   On macOS, default chat sessions run silently in background mode without stealing focus or hijacking the user's cursor; in explicit physical-screen mode (`virtual_desktop: false`), `start` and `get_app_state` launch and bring the target app to the foreground so the user sees it. NEVER activate or foreground target apps via `env.exec` (`open -a` or AppleScript `activate`).
3. **Batch or script multi-step interactions** to minimize LLM turns:
   - Use `action="actions"`, `args={snapshot_id, steps: [{op, ...}, ...]}` for deterministic sequences (up to 20 steps settled once; ops: `click`, `hover`, `type_text`, `set_value`, `press_key`, `scroll`, `perform_secondary_action`, `drag`, `wait` `{ms}`).
   - Use `action="script"`, `args={code: "...", timeout_ms?: 30000}` when you need loops, branching, scrolling until a condition, or collecting structured data across multiple views in one turn (isolated JS runtime with global `cua` auto-tracking `cua.lastSnapshotId`/`cua.lastText`: `getAppState`, `click`, `hover`, `typeText`, `setValue`, `pressKey`, `scroll`, `secondaryAction`, `drag`, `actions`, plus `log`, `sleep`, `help()`; `return <value>` returns JSON).
   - Single-step actions (`click` [optional `button`, `clicks`, `modifiers`], `hover`, `type_text`, `set_value`, `press_key`, `scroll` [`element_index` or `x`/`y`], `perform_secondary_action`, `drag`) also take `args.snapshot_id` and return a fresh `snapshot_id` plus compact `<app_state_diff>` (use it directly; do NOT call `get_app_state` again after every action). `hover`, the `click` options and `scroll` at `x`/`y` are macOS only; on Windows, use what the returned `help` lists.
   - `press_global_key` (`args.key`, macOS only, no `snapshot_id`) presses a chord with a modifier for the whole system, as the keyboard does, so another app's global shortcut fires. Without such a shortcut, the user's front app gets the keys.
   - `point_to_ask` (`args.op`: `open` | `hover` | `select` | `select_region` | `submit` | `state` | `cancel`, macOS physical-screen mode `virtual_desktop: false` only) drives Comma's real Point to Ask overlay directly without guessing shortcuts: `open` → `hover` (renders the blue AX highlight) → `select` → `submit`. Accepts `snapshot_id` + `element_index` or `x`/`y` (plus `w`/`h` for `select_region`) and `text` for `submit`.
   - Element actions skip screenshots by default for speed (auto-captured on sparse/canvas trees and coordinate actions). Pass `screenshot: true` only when you need visual inspection, or `full: true` to force a full tree dump.
4. If any call or script fails with `user_took_control` (the user took control in Comma), stop calling Computer Use actions immediately, tell the user you paused for them, and wait until they return control before calling `get_app_state` to refresh state and continue.
5. Call `action="end"` when the task is done.

If no environment has `computer_use_tool`, tell the user to open the Comma app on their Mac or Windows computer. On a Mac, they also allow Computer use. Do not do the task another way without asking.
