ARG ELIXIR_VERSION=1.20.5
ARG OTP_VERSION=29.1.3
# trixie ships OpenSSL 3.5+, which OTP needs for ML-KEM (post-quantum) TLS key
# exchange (x25519mlkem768 & co). bookworm's OpenSSL 3.0 has no ML-KEM.
ARG DEBIAN_VERSION=trixie-20261123-slim

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} as builder

# install build dependencies
RUN apt-get update -y && apt-get install -y \
  build-essential \
  cmake \
  make \
  g++ \
  git \
  nodejs \
  npm \
  openssl \
  wget \
  ca-certificates \
  gcc \
  libc6-dev \
  curl \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

# Fail the build if OTP was not linked against an OpenSSL with ML-KEM, so the
# release can negotiate post-quantum hybrid TLS key exchange. The runner stage
# uses the same Debian snapshot, so it links the same libcrypto.
RUN erl -noshell -eval 'true = lists:member(x25519mlkem768, ssl:groups()), true = lists:member(mlkem768, proplists:get_value(kems, crypto:supports(), [])), io:format("PQC TLS OK: ~s~n", [element(3, hd(crypto:info_lib()))]), halt().'

# prepare build dir
RUN mkdir /app
WORKDIR /app

# Pinned Rust toolchain for NIFs built from source. Builder and runner share
# the same Debian snapshot, so the glibc the NIFs link against matches.
RUN curl https://sh.rustup.rs -sSf | sh -s -- --default-toolchain=1.100.0 -y

# The --allow-multiple-definition linker flag is required here to work around
# duplicate symbol errors that occur when statically linking certain Rust crates
# with Erlang NIFs or C dependencies. This flag prevents linker failures due to
# multiple definitions, which can happen in this build context. See:
# https://github.com/rust-lang/rust/issues/38281 for more details.
ENV RUSTFLAGS="-C target-feature=-crt-static -C link-arg=-Wl,--allow-multiple-definition"

ENV PATH=/root/.cargo/bin:$PATH

# install hex + rebar
RUN mix local.hex --force && \
  mix local.rebar --force

# set build ENV
ENV MIX_ENV="prod"

# install mix dependencies
COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV

RUN mkdir config
# copy compile-time config files before we compile dependencies
# to ensure any relevant config change will trigger the dependencies
# to be re-compiled.
COPY config/config.exs \
  config/ueberauth_config.exs \
  config/notifications_config.exs \
  config/scheduler_config.exs \
  config/scrapers_config.exs \
  config/stripe_config.exs \
  config/${MIX_ENV}.exs \
  config/

RUN mix deps.compile

COPY priv priv

COPY lib lib

COPY src src

# install npm dependencies first (cached unless package.json/lock changes)
ENV NODE_ENV=production
COPY assets/package.json assets/package-lock.json assets/
COPY assets/graphiql/patch-monaco.sh assets/graphiql/patch-monaco.sh
RUN cd assets && npm install

# MCP widgets use pnpm (not npm) — san-webkit-next declares ~30 peerDeps
# that only pnpm's auto-install-peers resolves transitively.
RUN corepack enable && corepack prepare pnpm@8.15.9 --activate
COPY assets/mcp_widgets/package.json assets/mcp_widgets/pnpm-lock.yaml assets/mcp_widgets/
COPY assets/mcp_widgets/.npmrc assets/mcp_widgets/.npmrc
RUN cd assets/mcp_widgets && pnpm install --frozen-lockfile

COPY assets assets

# check that the code is formatted
COPY .formatter.exs ./
RUN mix format --check-formatted

# compile assets
RUN mix assets.setup
RUN mix assets.deploy

# Allow sentry to package source code when it reports errors
RUN mix sentry.package_source_code

# Compile the release
RUN mix compile

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

COPY rel rel
RUN mix release

# start a new build stage so that the final image will only contain
# the compiled release and other runtime necessities
FROM ${RUNNER_IMAGE}

# --no-install-recommends keeps imagemagick's optional extras out of the image
# (ghostscript, pango/cairo, fonts, X11, extra codecs): about half of /usr.
# The resize path (PNG/JPEG/GIF/WEBP) only needs the hard dependencies.
# libsctp1 is loaded by OTP's socket NIF at boot; without it every start logs
# "Failed open sctp dynamic library: libsctp.so.1".
RUN apt-get update -y && apt-get install -y --no-install-recommends \
  libstdc++6 openssl libncurses6 libsctp1 locales imagemagick ca-certificates \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

# Restrict ImageMagick to the image formats we resize. The config dir is
# versioned (/etc/ImageMagick-6 or -7), so install into whichever one exists
# and fail the build if the policy is not the one ImageMagick actually loads.
COPY rel/imagemagick-policy.xml /tmp/imagemagick-policy.xml
COPY rel/install-imagemagick-policy.sh /tmp/install-imagemagick-policy.sh
RUN sh /tmp/install-imagemagick-policy.sh /tmp/imagemagick-policy.xml \
  && rm /tmp/imagemagick-policy.xml /tmp/install-imagemagick-policy.sh

# Set the locale
RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"

# Necessary as k8s sets it to /root and this causes permission issues when
# storing the cookie file during booting
ENV HOME=/app

RUN chown nobody /app

# expect a build-time argument
ARG GIT_COMMIT

# set runner ENV vars
ENV MIX_ENV="prod"
ENV GIT_COMMIT=$GIT_COMMIT

# Only copy the final release from the build stage
COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/sanbase ./

USER nobody

CMD ["/bin/bash", "-c", "/app/bin/migrate && /app/bin/server"]
