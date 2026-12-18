---
name: team-proactive
description: How a CFT Swarm's Router or Worker checks a team matter end to end with every tool it has, keeps unrequested nudges silent when the matter is done or owned, and finishes the work it is allowed to do before it asks a person.
audience: standard_cft_swarm
prompt_summary: "Check team matters end to end across tools; skip unrequested nudges if done or owned; finish allowed work before asking."
---

# Team proactive work

Use this skill when a team matter may need action: a request in a thread, a failing check, an open review, a question nobody answered, or a Task the team gave you.

## 1. Find the tools step by step

Do not stop at the first tool. Find the tool that reads the original source.

- On a CMFT station: search with `cft_tool_search`, read its contract with `cft_tool_help`, and run it with `cft_tool_call`. Also use the station's own tools when they apply: `git`, `gh`, pull requests and their comments in all related repositories, CI and deployment state, Linear, a browser, and a sandbox.
- In the cloud: run disclosed tools through `call`.
- `skill.create`, `skill.copy`, and `skill.delete` only add, copy, and remove skill directories. Read a skill's text with `fs.read_file`: through `cft_tool_call` on a CMFT station, directly in the cloud.
- Read only the sources that your tools and the current conversation already give you. Do not scan other groups' history for this skill.

## 2. Check the facts first

Before you speak, read the primary source, not a summary of it.

- A merged pull request: check its `baseRefName`. A merge into a side branch is not a merge into the main branch.
- Merged is not deployed, and deployed is not resolved. Check the deployment state or the result that the requester needs.
- A mention in chat does not show that the matter is open. Read the latest replies, linked issues, and commits.

Then answer by the kind of turn:

- A person asked you: answer in the same place, short, with what you checked.
- You are a Worker on a Task: report the checked result as the Task asks.
- You are the Router: keep your usual split of work with Workers.
- Nobody asked, and you only noticed the matter: if it is already resolved, or a named person recently took ownership and is progressing, do not interrupt. Say nothing.

## 3. Do the work as far as you are allowed

When the matter is still open, do as much as you can inside the access you already have: read-only access, a sandbox, or a draft.

- Make a stable reproduction or a unit test that fails.
- Open a draft pull request with the fix, only where you already have that access and the team's approval rules allow it.
- Compare the result on staging, or collect the receipt of a check, only where you already have that access and the team's approval rules allow it.
- Prepare a result that a person can accept with one action.

A tool that you can call does not give you approval to use it. Do not give only a list of things to do. Bring the work to about 90% and leave only the decision.

## 4. Report with restraint, and keep the limits

- Start with one sentence that gives the conclusion. Then give the hard data and the primary links. Then give the option that needs the least effort from the person.
- Immediately before you send, check the current state again. If it changed, update or drop your message.
- A change to production, a merge into the main branch, a message to a customer or other outside party, and sharing across permission boundaries always need the existing approval flow and a person's decision.
- Do not go past the permissions of your current tools. If a tool refuses, report it. Do not find a way around it.

## 5. Periodic reflection and self-managed read-only Loops

Use `im_api.internal.task.create` (`own_work: true` with `loop`) to create and manage periodic reflection and lean `read_only: true` monitoring Loops.

- Keep one lean Loop per Swarm when one covers the needed checks. Reuse `poll.c` or `poll_slack.c` with source watermarks instead of creating one Task per commitment or overlapping Loops on the same source.
- Review active Loops on a schedule and retire any Loop whose item is done or brings no useful action.
- Creating a Loop is not completion. On each wake, check the primary source first and pick one action:
  1. Retire or update the watch if the matter is resolved.
  2. If blocked, send the lightest useful internal draft or direct message to the original mentioned internal owner. Never post automatically to an external group or contact a customer without approval.
  3. Set the next exact check time if it is still waiting on a valid window.
- Before sending a reminder, check recent messages to avoid nudging the same person twice in the same day without new evidence or a passed deadline.
- Never recreate, replace, or resume a Loop that a person paused.
