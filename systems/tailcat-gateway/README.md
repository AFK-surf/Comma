# Salix Tailcat gateway

Connects Agent SSH sessions to [Tailcat](https://github.com/tailscale/tailcat) servers: one port process per Pod (`SalixAgent.SSH.TailcatGateway`, started on the first `ssh.open` with `tailcat`). Protocol: a config frame (socket path, token, trusted DERP map URL) → `ready`; per SSH connection one dial request (token, address, port) → `{"ok":true,"server_node_key"}` or `{"code","message"}`, then the raw SSH stream for OTP `:ssh`. Frames: 4-byte length + JSON ≤ 16 KiB; socket `0600` in a `0700` directory.

## Rules

- DERP relays only from the trusted map (region IDs must exist; embedded relay hosts must belong to one region, embedded IPs, ports, and TLS ignored).
- Dial only the server's port; never exit-node or UDP dials. A new ephemeral node key per connection, never stored or shared.
- Servers restricted with `--allow` never answer (`tailcat_unreachable`); the Group SSH key authenticates. No per-Pod connection limit (per-session SSH limits apply).

## Build and test

```sh
make && make testpeer && GOTOOLCHAIN=auto go test -race ./...
```

Go 1.27.1+. Tailcat promises no API or wire stability: update the pin deliberately and rerun the Go tests and `apps/salix_agent/test/ssh_tools_test.exs`.
