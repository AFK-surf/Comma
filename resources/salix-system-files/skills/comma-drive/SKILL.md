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
  connected desktop computer (`device.list` / `device.get`) with Comma Desktop
  local sync enabled — its default local sync folder is `~/Comma Drive` on
  macOS/Linux (`%USERPROFILE%\Comma Drive` on Windows; older or custom installs
  may use `~/Drive` or the path in `comma-drive-settings.json`) — before
  telling the user their personal Drive is unavailable. Do not fall back to a
  personal computer's `~/Comma Drive` for a Team Workspace or CFT Swarm's
  organization `/org` Drive. If neither cloud mount nor local sync is
  reachable, say so and use the workspace instead. Do not retry in a loop.
- In a Team Workspace or CFT Swarm the organization's shared Drive is `/org`,
  not `/drive`. When `drive.status` lists `organization_drive` as available,
  that is the Drive people mean: use `/org/...` with the same file tools
  (`fs.glob` and `fs.move_file` do not work there) and do not say that no
  Drive is bound.
- `fs.glob` and `fs.grep` over the whole tree do not include the Drive. Name
  `/drive/...` as the prefix to search it. A listing stops at the first 2,000
  files. Ask the user for a folder when the Drive is larger.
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
- A Drive that was never opened in the Comma desktop app has no synced folder
  yet. If every read answers not found and `drive.status` reports no replica
  attached, ask the user to open Comma Drive on their computer once.
