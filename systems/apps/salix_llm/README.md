# SalixLlm

The [Lean provider kernel](../../native/verified_kernel/README.md#provider-domain) owns provider codecs and stream state.
Elixir owns credentials, network I/O, timeouts, and callback delivery. Site and media APIs have separate contracts.

The Anthropic Messages encoder accepts `low`, `medium`, `high`, `xhigh`, and `max` in `output_config.effort`.
Streaming requests also require a declaration from the Claude catalog or the selected Claude subscription or Custom Profile.
The encoder omits `output_config` when the request has no permitted effort.

Run the provider regression suite from `systems`:

```sh
mix test apps/salix_llm/test
```
