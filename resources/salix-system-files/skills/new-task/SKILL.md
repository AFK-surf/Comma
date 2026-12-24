---
name: new-task
description: Create a new Task by showing a parameter selection card (machine or recipient, task kind, and model). Use when the user tags /new-task.
metadata:
  displayName: New task
---

# New task

The user wants to start a new Task and choose its parameters (where it runs or who receives it, whether it is a New task, New request, or Task together, and which model to use) on an interactive card in this chat.

## Workflow
1. Read `task.request_create` with `help` (`cft_tool_help` on CMFT) before its first call, then call it with `prompt` set to the user's task instructions (without the `/new-task` tag itself) and an optional short `title`.
2. Do **not** call `im_api.internal.task.create`, `task_request.send`, or ask follow-up questions in prose before calling `task.request_create`. The card lets the user select the target, kind, and model and submits the task directly.
3. Wait for `task.request_create` to settle:
   - If it returns `status: "created"`, briefly confirm that the Task (or request / collaborative Task) was started. Do not create a duplicate Task.
   - If it returns `status: "declined"` or `"expired"`, acknowledge briefly and do not create a Task.
