# Runs the pure-Elixir salix_verified_kernel smoke check without Lean.
FROM docker.io/hexpm/elixir:1.20.1-erlang-29.0.2-debian-trixie-20260610-slim AS erlang
RUN mkdir -p /opt/elixir-libs && cp -a "$(elixir -e 'IO.write(Path.dirname(:code.lib_dir(:elixir)))')"/. /opt/elixir-libs/

FROM docker.io/library/debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    libstdc++6 libssl3t64 libncurses6 libncursesw6 libtinfo6 zlib1g \
    && rm -rf /var/lib/apt/lists/*
COPY --from=erlang /usr/local/lib/erlang /usr/local/lib/erlang
COPY --from=erlang /opt/elixir-libs /app/elixir_lib
ENV PATH=/usr/local/lib/erlang/bin:${PATH}
ENV ERL_LIBS=/app/elixir_lib
COPY _build/test/lib/salix_verified_kernel/ebin /app/lib/salix_verified_kernel/ebin
COPY test/runtime_smoke.escript /app/runtime_smoke.escript
ENTRYPOINT ["escript", "/app/runtime_smoke.escript"]
