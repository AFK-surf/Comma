# Systems observability guide

`systems_observability` is the single VM-local reporter, `/metrics` endpoint, OTel SDK, and trace propagation kernel. Metric semantics stay in `SystemsObservability.Telemetry`, `BridgeForTeams.Telemetry`, `CommaProduct.Telemetry`, `Salix.Telemetry`, and `BillingTelemetry`; shared bounds are in [`docs/observability.md`](../../../docs/observability.md).

## Metrics

- Define metrics with `Telemetry.Metrics` in the owning module's `metrics/0`. One total counter per finite `outcome` (no second error counter); histograms in seconds or bytes with explicit buckets; never Summary for cross-Pod percentiles. Record each metric's operational question and keep PromQL with its consumer.
- Every label goes through a finite classifier (`other`, `unmatched` for unknown HTTP routes via `RouteCatalog`). Never label identifiers, raw URLs, queries, paths, commands, prompts, completions, tool data, dynamic model names, secrets, or exception text.
- `workload` (Kubernetes runtime), `component` (executing subsystem), and `surface` (`bft`, `comma`, `salix`, or `schedule`, `timer`, `auto_title`; `system` only as fallback) are independent; never infer one from another.
- Compute control-plane transitions use `salix_operations_total` / `salix_operations_duration_seconds` with `component="salix_store"` and `operation` `compute_mutation`, `compute_migration`, or `service_route`.

## Context, traces, and logs

Entrypoints set `surface`. Task and GenServer work uses `Context.capture/0` + `Context.run/2`; ERPC carries only `traceparent`, `tracestate`, `surface`, and a safe correlation ID (`Context.inject/1`, `extract/1`); persisted async work uses `Trace.link_from/2`. Span names and attributes are finite. Production Phoenix parameter logging stays keep-none.
**Telemetry is not a control plane**: handler failure, scraping, queue pressure, Collector outage, or export failure must never change request results, retries, pagination, scheduling, persistence, CAS, fencing, or readiness, and no request path may wait on telemetry.

## Tests and review

Test real risks: scrape after a real event; hostile identifiers converge or are rejected; propagation across Task, GenServer, ERPC, and persisted links; business results unchanged without handlers or reporters. Validate manifests with `kubectl --dry-run`, never string assertions.
