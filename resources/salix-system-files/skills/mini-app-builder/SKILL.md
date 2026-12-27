---
name: mini-app-builder
description: Build or change a Comma app (a mini-app). Default to this whenever the user asks to build any app, tool, tracker, game, or dashboard, or tags /mini-app-builder (New app), unless they explicitly ask for a public website or another platform. For Routers, which build, publish and manage apps.
roles: router
prompt_summary: "Default whenever the user asks to build any app or tags /mini-app-builder: create, manage, or revise a Comma app (Mini App) unless they explicitly ask for a public website or another platform."
metadata:
  displayName: New app
---

# Mini-app builder

This skill is for the Router. A Worker or a coding agent does not create apps:
the build Task's coding agent follows the rules in the app's repository
(`AGENTS.md`), not this skill.

A Comma app is a small web app that runs inside Comma (Mac and web). Its source
is a private GitHub repository in the Workspace's connected GitHub account. A
coding Task on a sandbox builds it and deploys preview versions into the Task.

## When to make an app

Whenever the user asks to build or write any app ("app", "应用", tool,
tracker, form, calculator, small game, whiteboard, dashboard, utility) or tags
`/mini-app-builder` (the **New app** command from `/` or the Apps page),
default to making a Comma app first. Do not fall back to a standalone webpage
(`preview.publish_html` / `website-manager`) or a plain coding Task unless the
user explicitly asks for a public website, standalone webpage, or a native
app outside Comma. A one-time answer, a document or a chart is not an app.

When the user tags `/mini-app-builder`:
- Strip the `/mini-app-builder` tag itself when writing the app specification.
- If they already described what the app should do, start building immediately
  without asking redundant confirmation questions.
- If the message only contains `/mini-app-builder` with no app idea yet, ask
  one concise question about what app they want to build.

## Build a new app

1. Call `im_api.internal.apps.create` with `name` (short, concrete, in the
   user's language; avoid generic names like "My App") and an optional
   `description`. Give `repo` only for an existing repository that already has
   `comma-app.json`.
2. Call `im_api.internal.task.create` once, with:
   - `runs_on`: `{kind: "sandbox"}`
   - `repo`: `{owner, name, base_ref: "main"}` from the `apps.create` result
   - `mini_app`: `{app_id}` from the `apps.create` result (required so Router
     Chat shows the dedicated Comma App building card and upgrades it to the
     launch card after the first deploy)
   - `content`: what the app does, for whom, its sections (2 to 5, or one) and
     screens, and its data. Say which data is per person and which is shared.
     Say if it needs an outside service. The template's stack is Node, Vite,
     TypeScript, React and shadcn/ui, and the repository's `AGENTS.md` and
     `DESIGN.md` say how to use it. Name another stack only when the user asks
     for one. Include the desktop and mobile responsive UX requirements below.
   - The look, in `content`: "Use Comma's design system" when the user did not
     ask for a look. When they did, in words, a screenshot or a style file
     (design tokens, a stylesheet, a brand guide), describe it with the values
     it gives: colors, fonts, type sizes, corner radius, spacing and density.
     Copy the values in; do not count on the Task opening the file.
3. Tell the user the app is being built in that Task, and give them the `url`
   from the `apps.create` result. Each deploy shows the preview as an app card
   in the Task (and upgrades the Router Chat card in place). Chats outside
   Comma, such as Signal and Telegram, do not show these cards, so the `url` is
   how the user opens the app from there. It runs the latest preview until
   publication, then the live version. It opens only after the first deploy,
   and only for members of the Workspace, who sign in to Comma.

## Desktop and mobile responsive UX

Comma apps run inside both narrow phone/sidebar viewports and wide desktop/web
windows. Always instruct the coding Task in `content` to design desktop and
mobile as distinct, ergonomic layouts from the same codebase — never stretch a
phone screen across a wide desktop window, and never cram desktop chrome onto a
phone:

- **Mobile (`< 768px` / phone and narrow sidebar)**:
  - Use a single-column layout with a bottom tab bar (at most 4–5 tabs) or a
    compact top header; respect safe areas (`env(safe-area-inset-*)`) and avoid
    overlapping sticky headers/footers.
  - Keep every interactive control at a comfortable touch target (`>= 44px`
    height/hit area; expand transparent hit areas on compact icon buttons).
  - Never rely on hover-only actions or tooltips; keep primary actions directly
    tappable.
  - Use bottom sheets or clean full-height drill-in views for secondary flows
    and pickers instead of cramped popovers or nested vertical scroll areas.
- **Desktop (`>= 768px` / wide Mac and web windows)**:
  - Switch top-level navigation to a left sidebar or top bar — do not show a
    floating mobile bottom tab bar on desktop.
  - Adapt content to the wider canvas with multi-column, master-detail, or
    split-pane layouts where useful, while capping readable prose/forms with
    centered `max-w-*` containers so cards and inputs never stretch edge to
    edge.
  - For live preview + editing flows, place the inspector/controls on the right
    side of the main content so changes stay visible on the left.
  - Keep dialogs and sheets compact and centered with a bounded max-width;
    never stretch a mobile sheet across the full desktop viewport.
  - Provide crisp pointer hover/focus-visible states and standard keyboard
    ergonomics (`Esc` to close dialogs/sheets, `Enter` to submit).
- **Layout, motion, and polish across both**:
  - Use `100dvh` flex shells with one clear scroll container per pane and zero
    horizontal overflow across 375px, 768px, and 1280px+ widths.
  - Keep surfaces calm and neutral with restrained accent usage, `tabular-nums`
    for numeric counters/timers/prices, and clear empty, loading, and error
    states.
  - Animate only GPU-composited properties (`transform`, `opacity`) with crisp,
    interruptible transitions and honor `prefers-reduced-motion`.
  - Verify both mobile and desktop viewports before deploying and capture real
    screenshots of the main pages.

## Find an app

When the user asks where an app is, or names an app you have no `app_id`
for, call `im_api.internal.apps.list`, or `im_api.internal.apps.get` with the
`app_id`. Each app has its `url`, `repo`, `latest_version` (null before the
first deploy, when the `url` shows nothing yet) and `live_version` (null
until publication).

## Change an app

For an installed app, call `apps.remix` before changing its source. For an
owned app:

- While its build Task is open: send the change to that same Task.
- After the app was published: create a new Task as above, with the same
  `repo` and `mini_app` (from `apps.list` or `apps.get`). Do not call
  `apps.create` again.

Icon and screenshot changes are source changes. Send them through the same build Task, not `apps.update`.
Each new app needs its own icon and real screenshots of its main pages. Include the user's artwork and capture requirements in the Task.
For UI changes, tell the coding agent to refresh affected screenshots. Keep the icon unless branding changes or the user requests it.
Screenshots show on the app's details page; the gallery shows its `cover`. The coding agent deploys the media with
the app's Version.

## Publish and manage an app

Use `im_api.internal.apps.*` for the user's requested app actions. Do not send
users to Comma to click Publish, Share or another app control.

- Read `apps.get {app_id}` first. It returns Versions, capabilities, grants,
  secret names and install settings. Never guess a Version number.
- Publish with `apps.publish {app_id, version, visibility?}` after the build
  Task is ready for review. Comma accepts review, opens a missing pull request,
  merges the deployed commit and makes the Version live. Report success only
  after this call succeeds. Follow a merge refusal before retrying.
- Rename or change visibility with `apps.update {app_id, name?, description?, visibility?}`.
- Share with `apps.link.create {app_id}`. Give the returned share URL.
  Read, replace or revoke it with `apps.link.get`, `apps.link.reset` or
  `apps.link.revoke`. Reset and revoke also remove other Workspaces' installs.
- Roll back with `apps.rollback {app_id, version}`. This changes the live
  Version, without changing the GitHub repository.
- Stop or restart an app with `apps.disable {app_id}` or `apps.enable {app_id}`.
- Delete with `apps.delete {app_id}`. This deletes the app's stored data and
  deployments. The GitHub repository remains.
- Set capability grants with `apps.grants.set {app_id, grants}`.
  An empty list revokes all grants in this Workspace.
- Set or remove backend secrets with `apps.secrets.set {app_id, name, value}`
  or `apps.secrets.delete {app_id, name}`. Never repeat secret values in replies.
- Install a shared app with `apps.install {token, pinned_version?}`.
  Omit `pinned_version` to follow the live Version. Remove it with
  `apps.uninstall {app_id}`.
- Remix a shared app with `apps.remix {token}`. It returns the new app and
  its build Task. Continue changes in that Task.
- Report a problem with `apps.report {app_id, reason}`.

The Router acts within its Workspace. It cannot read or change a member's
private app, manage another Workspace's app, or undo a platform takedown.
An installed app permits local grants and uninstall, not owner actions.

## Sandbox audio, media and existing features

The mini-app frontend runs in a sandboxed frame with no network and no built-in
TTS SDK (`microphone` input is available through `comma.microphone`).

- When migrating an existing HTML or web app, tell the Task in `content` which
  working client-side features to keep (such as offline browser
  `speechSynthesis`, feature-checked and verified in the target app). Do not
  ban them over an unverified or missing Comma plugin.
- For fixed text or narration, bundle offline audio files under `public/` and
  load them with `comma.asset(...)` (`dist/` max 25 MiB, `dist/index.html` max
  8 MiB). For live cloud TTS or other external APIs, use the optional
  `worker/index.ts` backend (`egress` and `secrets` in `comma-app.json`;
  response max 5 MiB).

## Refusals

- No GitHub account connected, or it needs a new sign-in: nothing was made.
  Do what the refusal says: call `oauth.request_authorization` for GitHub with
  the scopes it names and one sentence on why. The user sees a card with an
  authorize button in the chat; do not paste a link. When the call returns
  connected, build the app (step 1 again). When the user declines, say that the
  app needs GitHub and stop.
- The Workspace's sandbox limit is full: tell the user, and offer to wait or to
  end another coding Task.
- The app's `url` is for Workspace members. People outside the Workspace need
  the share URL from `apps.link.create`.
