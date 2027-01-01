# ControlKeel Dockerfile — assemble-only release for Docker / Glama / mcp-proxy
#
# Build:  docker build -t controlkeel .
# Run:    docker run -it --rm controlkeel
# MCP:    docker run -i --rm controlkeel  (stdio mode via CK_MCP_MODE=1)
#
# This uses kerl to build OTP 27 and installs Elixir 1.19.5 — matching CI
# (release-smoke.yml uses erlef/setup-beam with otp-version: "27.3.4.3"
# and elixir-version: "1.19.5").  hexpm images no longer carry OTP 27 stable.
#
FROM debian:trixie-slim AS build

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl git wget unzip \
      libssl-dev libncurses-dev \
    && rm -rf /var/lib/apt/lists/*

# Install Erlang/OTP 27.3.4.3 via kerl (matches CI).
ENV OTP_VERSION=27.3.4.3
RUN curl -fsSL https://raw.githubusercontent.com/kerl/kerl/master/kerl -o /usr/local/bin/kerl \
    && chmod +x /usr/local/bin/kerl \
    && kerl update releases \
    && kerl build ${OTP_VERSION} ${OTP_VERSION} \
    && kerl install ${OTP_VERSION} /usr/local/erlang-${OTP_VERSION} \
    && ln -sf /usr/local/erlang-${OTP_VERSION}/bin/erl /usr/local/bin/erl \
    && ln -sf /usr/local/erlang-${OTP_VERSION}/bin/erlc /usr/local/bin/erlc \
    && ln -sf /usr/local/erlang-${OTP_VERSION}/bin/mix /usr/local/bin/mix \
    && erl -version

# Install Elixir 1.19.5 (matches CI) - OTP 27 build.
ENV ELIXIR_VERSION=1.19.5
RUN curl -fsSL -o /tmp/elixir.zip https://github.com/elixir-lang/elixir/releases/download/v${ELIXIR_VERSION}/elixir-otp-27.zip \
    && mkdir -p /usr/local/elixir-${ELIXIR_VERSION} \
    && unzip -q /tmp/elixir.zip -d /usr/local/elixir-${ELIXIR_VERSION} \
    && ln -sf /usr/local/elixir-${ELIXIR_VERSION}/bin/elixir /usr/local/bin/elixir \
    && ln -sf /usr/local/elixir-${ELIXIR_VERSION}/bin/mix /usr/local/bin/mix \
    && ln -sf /usr/local/elixir-${ELIXIR_VERSION}/bin/iex /usr/local/bin/iex \
    && ln -sf /usr/local/elixir-${ELIXIR_VERSION}/bin/elixirc /usr/local/bin/elixirc \
    && rm -f /tmp/elixir.zip

ENV LANG=C.UTF-8

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV=prod

COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
RUN mkdir config
COPY config/config.exs config/prod.exs config/
RUN mix deps.compile

COPY lib lib
COPY priv priv
COPY assets assets
RUN mix compile
RUN arch=$(uname -m) && \
    if [ "$arch" = "aarch64" ] || [ "$arch" = "arm64" ]; then tw_target=linux-arm64; else tw_target=linux-x64; fi && \
    mkdir -p _build && \
    curl -fsSL -o "_build/tailwind-${tw_target}" "https://github.com/tailwindlabs/tailwindcss/releases/download/v4.1.12/tailwindcss-${tw_target}" && \
    chmod +x "_build/tailwind-${tw_target}" && \
    mix assets.setup && mix assets.deploy

COPY config/runtime.exs config/
COPY rel rel
RUN mix release

# ---- Runtime Stage ----
FROM debian:trixie-slim AS app

RUN apt-get update && apt-get install -y --no-install-recommends \
      libstdc++6 libssl3t64 ca-certificates libncurses6 git \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
RUN mkdir -p /data && chown nobody:root /app /data
# `nobody` has no usable home, so state needs a writable place.
# Published ports reach the container's own interface, not its loopback, so
# listen on all of them. Publish to 127.0.0.1 on the host: local mode has no login.
ENV MIX_ENV=prod \
    CONTROLKEEL_LISTEN_ALL=true \
    CONTROLKEEL_HOME=/data \
    DATABASE_PATH=/data/controlkeel.db

COPY --from=build --chown=nobody:root /app/_build/prod/rel/controlkeel ./

USER nobody

# For stdio MCP mode (Glama, mcp-proxy, etc.)
ENV CK_MCP_MODE=1
ENV LANG=C.UTF-8

CMD ["/app/bin/controlkeel", "start"]
