# Salix tailnet gateway

Connects Agent Groups to their own tailnets: one gateway process per Pod (an Erlang port started by `SalixAgent.Tailnet.Gateway`), one `tsnet` node per Group whose lease the Pod holds. Port close stops nodes without logging them out.

## Identity

One non-ephemeral node per Group, approved once by a tailnet admin. Its keys live sealed in the lease record `ctl/tailnet/groups/<group_id>/node.json`; every state change is a `persist` frame and `WriteState` returns only after the owner saves it (else the node stops). The next owner restarts with the same identity.

## Protocol

4-byte big-endian length + JSON (≤ 256 KiB): config (socket path, token, scratch dir) → `ready`; owner `start` (Group, lease epoch, host name, tags, `accept_routes`, state), `stop`, `persisted`; gateway `status`, `persist`, `activity`, `stopped`. Socket requests (≤ 16 KiB, token + Group + epoch; wrong epoch refused): `dial` (reply then raw TCP) and `peers` (≤ 200).

## Rules

- Tailnet destinations only: MagicDNS names or peer addresses, or approved subnet routes with `accept_routes`; exit-node `/0` routes never count.
- Netstack only, never `tsnet`'s `Dial` (it can reach the host network).
- Client only: shields up, no listeners, Tailscale SSH, Serve, or Funnel. `TS_NO_LOGS_NO_SUPPORT` set. At most 4 concurrent node starts.

## Build and test

```sh
make                 # ../apps/salix_agent/priv/tailnet_gateway
GOTOOLCHAIN=auto go test -race ./...
```

Go 1.27.1; pin the same `tailscale.com` version as `systems/tailcat-gateway`.
