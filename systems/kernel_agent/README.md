# Kernel agent

A single-tenant agent runtime (one session, many conversations, local filesystem state) whose only dependency is the verified kernel. It tests two claims: the kernel decides every branch of the agent loop (**completeness**), and it works without `salix_agent` (**independence**).

## Run

```sh
cd systems/kernel_agent
mix test
KERNEL_AGENT_API_KEY=... mix kernel_agent.chat --root ./agent-data   # lines: "conversation> text"; --protocol chat --base-url for OpenAI-compatible
```

## What the kernel decides

Admission, activation, provider requests and parsing, tool-round order, reply admission, settlement, retry, round budget, compaction, context overflow, and crash repair, through the same host queries and `session_step` driver as production ([verified kernel README](../native/verified_kernel/README.md)). The store writes kernel-encoded snapshots with SHA-256 ETag CAS. Workspace paths must stay inside the workspace and not cross a symbolic link. The loop proofs cover `loop_step`; no theorem covers the driver, only both runtimes' tests.

## Host facts

The host owns the canonical Router fact (its one session), delegate busy state (none), role, prompt, context window, the command effects `authorize`, `random`, `draft_clear`, `notify`, `workspace`, entropy, the provider, and the tool catalog.

## Known defects

- `Loop.outputCommitted` can emit `{:notify, :effect, _}`, which `SalixAgent.Round` has no clause for (today only report and activity effects are emitted there).
- The kernel reads caps from `:salix_agent` and tags state `SalixAgent.InternalSession.State`, so a standalone host must configure `:salix_agent`.

## Not covered

Explicit and provider compaction, waits, background tools, speculative dispatch, streaming, attachments, Task workers, provider IM, the fast and overlapped activation paths, and ownership fences (a CAS conflict is a crash). The store does not fsync the directory after rename, so a send can repeat after a crash. The symlink check is not atomic with the file operation.
