# SalixLlm

The [Lean provider kernel](../../native/verified_kernel/README.md#provider-domain) owns provider codecs and stream state.
Elixir owns credentials, network I/O, timeouts, and callback delivery. Site and media APIs have separate contracts.

Run the provider regression suite from `systems`:

```sh
mix test apps/salix_llm/test
```
