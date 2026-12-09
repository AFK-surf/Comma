# The :multinode tests require BEAM distribution (epmd + a peer node) plus a
# real connector subprocess; exclude them from the default run and opt in with
# `mix test --include multinode`. The :comma_voice_cli test builds the Go
# `comma-voice` CLI; opt in with `mix test --include comma_voice_cli`. The
# :station_release tests run a station release (`STATION_E2E_APP`); opt in with
# `mix test --include station_release`.
ExUnit.start(exclude: [:multinode, :comma_voice_cli, :voice_swift_http, :station_release])

# Tenant API keys are Postgres-backed (docs/storage-search.md);
# bring up the shared test repo before the suite boots the apps.
SalixStore.RepoTestSetup.ensure!()
