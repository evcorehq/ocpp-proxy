# The container image of ocpp-proxy.
#
# The build stage makes a release, which holds Erlang and needs no Elixir. The
# final image has the same Ubuntu version, because Erlang uses its OpenSSL.
FROM hexpm/elixir:1.20.5-erlang-29.2.1-ubuntu-noble-20261214 AS build
WORKDIR /src
ENV MIX_ENV=prod LC_ALL=C.UTF-8
RUN apt-get update && apt-get install --yes --no-install-recommends ca-certificates
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
COPY config config
RUN mix deps.get --only prod --check-locked && mix deps.compile
COPY lib lib
RUN mix compile --warnings-as-errors && mix release --path /out

FROM ubuntu:noble
RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates libncurses6 libsctp1 libssl3t64 libstdc++6 \
    && rm -rf /var/lib/apt/lists/*
# No node name: the proxy runs alone and opens no port for other nodes.
ENV LC_ALL=C.UTF-8 RELEASE_DISTRIBUTION=none
COPY --from=build --chown=65532:65532 /out /opt/ocpp-proxy
USER 65532:65532
# 9000 is for the stations. 9090 is for the operator: publish it only on a
# private address.
EXPOSE 9000 9090
ENTRYPOINT ["/opt/ocpp-proxy/bin/ocpp_proxy"]
CMD ["start"]
