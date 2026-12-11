# Salix contracts

Index: [documentation](../README.md).

## Context handover

A handover starts a new context generation of the same `session_id` without a model call; the transcript stays and the agent reads back with `history.list`, `history.search`, `history.get`. The trigger policy is the Lean kernel's `VerifiedKernel.Session.HandoverHost` and `HandoverPolicy` (host facts in `SalixAgent.Handover`; defaults: 90% of the window, soft `context_cap` 300,000 tokens, model switch after ≥ 50,000 tokens, cold cache worth $1). Controls: `handover`, `clear`, `compact`, `handover auto on|off|default`, `status`; a hard reset is a new Session from the dashboard.
