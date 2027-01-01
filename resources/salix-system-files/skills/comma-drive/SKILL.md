---
name: comma-drive
description: Read and write files in the user's Comma Drive, mounted at /drive/... for the fs.* tools. Use when the user asks to look at, search, save to, or organize files in their Drive, or when a deliverable should land in their Drive rather than only in the workspace.
metadata:
  displayName: Comma Drive
  icon: externaldrive
  color: blue
  visibility: toggled
prompt_summary: "Read, search, save deliverables to, or organize files in Comma Drive (shared workspace files and mounts)."
---

# Comma Drive

The mount `/drive/...` is the user's Comma Drive. The ordinary file tools work
on it. `fs.list_files` with prefix `/drive` or `/drive/<folder>` browses it.
`fs.read_file` reads. `fs.write_file` and `fs.edit_file` publish. `fs.copy_file`
and `fs.move_file` move files between the Drive and the workspace.
`fs.delete_file` withdraws. `drive.status` says whether the Drive is reachable
right now and whether it accepts writes.

Writes go through the Drive's hosted copy in the cloud, not through the user's
computer. Reads return the newest version from the user's computer, when it is
online, or the hosted copy. That has consequences worth knowing before you
promise anything.

## Rules

- Call `drive.status` first when a task depends on the Drive. If the personal
  cloud `/drive` mount is not available, check whether the user has an online
  connected desktop computer (`device.list` / `device.get`) before telling the
  user their personal Drive is unavailable. **Only when the desktop command
  environment has `SYNCH_DATA_DIR` set** (which means Comma Desktop verified
  that this machine's Drive node belongs to the current Workspace and granted
  access) may you access local Drive files via `synch` CLI (`synch source ls`,
  `synch ls comma-drive`) to locate the active or added shared spaces and sync
  roots for that `SYNCH_DATA_DIR`. If `SYNCH_DATA_DIR` is **not** set on the
  desktop machine — even when the machine is online, it may be bound to another
  Workspace or account and intentionally isolated, or Drive sync may not be
  enabled for this Workspace — **never guess or read default disk folders such
  as `~/Comma Drive`, `~/Drive`, or `%USERPROFILE%\Comma Drive`**. Never fall
  back to a personal computer's local directory for a Team Workspace or CFT
  Swarm's organization `/org` Drive. If neither cloud mount nor an authorized
  `SYNCH_DATA_DIR` desktop sync is reachable, say so plainly (noting that the
  user can confirm the active Workspace or sign in and enable Drive sync in
  Comma Desktop for this Workspace) and use the workspace instead. Do not retry
  in a loop.
- In a Team Workspace or CFT Swarm the organization's shared Drive is `/org`,
  not `/drive`. When `drive.status` lists `organization_drive` as available,
  that is the Drive people mean: use `/org/...` with the same file tools
  (`fs.move_file` does not work there; for `fs.glob` pass a `/org/...` pattern
  or `prefix: "/org"`, and for `fs.grep` pass `prefix: "/org"` because its
  `pattern` searches file contents) and do not say that no Drive is bound.
- `fs.glob` and `fs.grep` over the whole tree do not include the Drive. For
  `fs.glob`, pass a `/drive/...` pattern (or `prefix: "/drive"`). For `fs.grep`,
  pass `prefix: "/drive"` because `pattern` matches file contents. A listing
  stops at the first 2,000 entries. Ask the user for a folder when the Drive is
  larger.
- A file the user just saved on a computer that is now offline may not be in
  the hosted copy yet. If a read misses a file they say exists, tell them it has
  not synced yet rather than that it does not exist.
- A write publishes the hosted copy's version of the path. If the user's
  computer already has its own version of that path, their Drive keeps both
  versions and shows them side by side. The write never overwrites theirs.
  Prefer a new path or a folder such as `/drive/Comma/...` unless the user asked
  you to replace a specific file.
- The user's computer sees a write at its next sync, usually within a minute.
  Say "saved to your Drive" and, if they cannot find it yet, that it is on its
  way.
- `fs.delete_file` withdraws the hosted copy's version only. When the tool
  reports that one of the user's devices still publishes the file, only that
  device can remove it. Say so and stop. This is not an error.
- A full read stops at 10 MB, and the tool says when it cut a file short. Use
  `start_line` and `num_lines` for long text files.
- Comma Desktop automatically publishes the default sync folder and enrolls the
  device while signed in. If every cloud read answers not found and
  `drive.status` reports no replica attached, first check an online connected
  desktop computer as described above (only when `SYNCH_DATA_DIR` is injected,
  using `synch source ls` / `synch ls comma-drive`; never guess `~/Comma Drive`
  or `%USERPROFILE%\Comma Drive` when `SYNCH_DATA_DIR` is unset); if no
  authorized desktop replica is online, ask the user to confirm the active
  Workspace or open and sign in to Comma Desktop so it can stay online and sync.
