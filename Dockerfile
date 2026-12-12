# syntax=docker/dockerfile:1
FROM hexpm/elixir:1.19.7-erlang-28.5.0.10-debian-bookworm-20261123-slim AS build

RUN apt-get update -y && \
    apt-get install -y build-essential git curl ca-certificates sqlite3 && \
    apt-get clean && rm -f /var/lib/apt/lists/*_*

WORKDIR /app

RUN mix local.hex --force && \
    mix local.rebar --force

ENV MIX_ENV="prod"

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY priv priv
COPY lib lib
COPY assets assets

RUN mix assets.setup
RUN mix assets.deploy
RUN mix compile

COPY config/runtime.exs config/
RUN mix release

FROM debian:bookworm-20261123-slim AS runtime

RUN apt-get update -y && \
    apt-get install -y libstdc++6 openssl libncurses6 sqlite3 curl locales ca-certificates && \
    apt-get clean && rm -f /var/lib/apt/lists/*_* && \
    sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8
ENV MIX_ENV=prod
ENV PHX_SERVER=true

WORKDIR /app
RUN mkdir -p /var/lib/freechat /var/lib/freechat/ssh

COPY --from=build /app/_build/prod/rel/freechat ./

EXPOSE 4000 2222

HEALTHCHECK --interval=10s --timeout=3s --start-period=15s --retries=5 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-4000}/healthz" || exit 1

CMD ["/app/bin/freechat", "start"]
