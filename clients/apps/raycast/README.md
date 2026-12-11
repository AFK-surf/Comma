# Comma for Raycast

Ask Comma, find your Tasks, and open Comma from Raycast.

## Commands

| Command          | What it does                                                                                             |
| ---------------- | -------------------------------------------------------------------------------------------------------- |
| Ask Comma        | Sends your words to Comma's Home chat. Comma decides whether to answer or to start a Task.               |
| Search Tasks     | Lists your Tasks one page at a time. Type to search titles and messages. Return opens the Task in Comma. |
| Comma Menu Bar   | Shows your active Tasks in the menu bar (macOS only). It reads one page every 5 minutes.                 |
| Switch Workspace | Selects the Workspace that the other commands use.                                                       |
| Connect Comma    | Connects the extension to your Comma account.                                                            |

**Disconnect Comma** signs only the extension out.

## Connect

With the Comma desktop app signed in: run **Connect Comma**, select **Connect** in Comma's dialog (it names your account), and confirm Raycast's command. The extension's own session ends after 30 days, on Disconnect, or when the desktop app signs out.

## How it works

The desktop app owns these links (`clients/apps/electron/src/main/launcher-link.ts`); a link never sends a message.

| Link                                              | Result                                                        |
| ------------------------------------------------- | ------------------------------------------------------------- |
| `comma://home`                                    | Shows the window.                                             |
| `comma://home/compose?text=…&entry=raycast`       | Puts the text in Home's draft. The limit is 8,000 characters. |
| `comma://task/<workspace>/<group>/<conversation>` | Opens the Task.                                               |
| `comma://connect/raycast?challenge=…`             | Asks you to connect the extension.                            |

The extension keeps a random verifier and sends only its SHA-256; Comma returns a one-time pairing to `raycast://extensions/afk-inc/comma/connect`, and the server issues a session only for the matching verifier. Unrequested pairing links are ignored. Messages carry `client_kind: raycast` (or `client_entry: raycast` from a filled draft).

## Develop

A standalone npm project (`@raycast/api` pins a React the pnpm workspace must not take).

```sh
npm install && npm run dev
npm run build                                               # CI: Raycast Extension Build (npx ray build -e dist)
pnpm --dir clients exec vitest run apps/raycast/src/lib/test
```

Remove the **Comma Environment** preference from public Store builds. `RAYCAST_EXTENSION` in `clients/apps/electron/src/main/raycast-connect.ts` must equal `owner` and `name` in `package.json`.
