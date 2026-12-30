# syntax=docker/dockerfile:1
# check=error=true

# This Dockerfile is designed for production, not development. Use with Kamal or build'n'run by hand:
# docker build -t paid .
# docker run -d -p 80:80 -e RAILS_MASTER_KEY=<value from config/master.key> --name paid paid

# For a containerized dev environment, see Dev Containers: https://guides.rubyonrails.org/getting_started_with_devcontainer.html

# Make sure RUBY_VERSION matches the Ruby version in .tool-versions
ARG RUBY_VERSION=3.4.13
FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base

# Rails app lives here
WORKDIR /rails

ARG PGDG_POSTGRESQL_CLIENT_16_PACKAGE=postgresql-client-16=16.15-1.pgdg13+2
ARG RATHOLE_VERSION=0.5.0

# Install base packages
# Keep client tools on the exact Postgres version shipped by the pinned server image.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y ca-certificates curl gnupg libjemalloc2 && \
    install -d /usr/share/postgresql-common/pgdg && \
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc && \
    . /etc/os-release && \
    printf 'Types: deb\nURIs: https://apt.postgresql.org/pub/repos/apt\nSuites: %s-pgdg\nArchitectures: %s\nComponents: main\nSigned-By: /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc\n' "$VERSION_CODENAME" "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/pgdg.sources && \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y "${PGDG_POSTGRESQL_CLIENT_16_PACKAGE}" unzip && \
    arch="$(dpkg --print-architecture)" && \
    case "$arch" in \
      amd64) rathole_asset="rathole-x86_64-unknown-linux-gnu.zip"; rathole_checksum="3e7d0d0f365120cd3cd351d147d1a12ee960c8068b464d4dd533a3821873b80e" ;; \
      arm64) rathole_asset="rathole-aarch64-unknown-linux-musl.zip"; rathole_checksum="fa4a6fc63d86f8f1faa7c103a845e4715ce79a048455c0eec897b27237576564" ;; \
      *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac && \
    curl -fsSL -o "/tmp/${rathole_asset}" "https://github.com/rathole-org/rathole/releases/download/v${RATHOLE_VERSION}/${rathole_asset}" && \
    echo "${rathole_checksum}  /tmp/${rathole_asset}" | sha256sum -c - && \
    unzip -j -o "/tmp/${rathole_asset}" rathole -d /usr/local/bin && \
    chmod +x /usr/local/bin/rathole && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /tmp/${rathole_asset} /var/lib/apt/lists /var/cache/apt/archives

# Set production environment variables and enable jemalloc for reduced memory usage and latency.
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so"

# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems and node modules
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libpq-dev libyaml-dev node-gyp pkg-config python-is-python3 && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install JavaScript dependencies
ARG NODE_VERSION=24.18.0
ARG YARN_VERSION=1.22.22
ENV PATH=/usr/local/node/bin:$PATH
# Pin node-build to a specific release for supply chain security
ARG NODE_BUILD_VERSION=v5.4.64
RUN curl -sL https://github.com/nodenv/node-build/archive/refs/tags/${NODE_BUILD_VERSION}.tar.gz | tar xz -C /tmp/ && \
    /tmp/node-build-${NODE_BUILD_VERSION#v}/bin/node-build "${NODE_VERSION}" /usr/local/node && \
    npm install -g yarn@$YARN_VERSION && \
    rm -rf /tmp/node-build-${NODE_BUILD_VERSION#v}

# Install the Bundler version pinned in Gemfile.lock.
COPY Gemfile.lock ./Gemfile.lock
RUN BUNDLER_VERSION="$(awk '/^BUNDLED WITH$/{getline; gsub(/^ +/, "", $0); print $0}' Gemfile.lock)" && \
    test -n "${BUNDLER_VERSION}" && \
    gem install --no-document "bundler:${BUNDLER_VERSION}"

# The temporary Temporal SDK source pin needs a native bridge build.
ENV CARGO_BUILD_JOBS=2 \
    PAID_TEMPORAL_BUILD_TOOLS=/opt/paid-temporal-build \
    CARGO_HOME=/opt/paid-temporal-build/cargo \
    RUSTUP_HOME=/opt/paid-temporal-build/rustup \
    PROTOC=/opt/paid-temporal-build/protoc/bin/protoc \
    PROTOC_INCLUDE=/opt/paid-temporal-build/protoc/include
ENV PATH="/opt/paid-temporal-build/cargo/bin:/opt/paid-temporal-build/protoc/bin:${PATH}"
COPY bin/install-temporal-build-tools bin/install-temporal-build-tools
RUN bin/install-temporal-build-tools

# Install application gems
COPY Gemfile Gemfile.lock ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    # -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
    bundle exec bootsnap precompile -j 1 --gemfile

# Install node modules (scripts disabled via .yarnrc for supply-chain security)
COPY package.json yarn.lock .yarnrc ./
COPY bin/yarn-postinstall bin/yarn-postinstall
RUN yarn install --frozen-lockfile \
    && bin/yarn-postinstall

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times.
# -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
RUN bundle exec bootsnap precompile -j 1 app/ lib/

# @spec PROD-CONFIG-007
# Empty directories can be absent from the build context. Avo opens its log at boot.
RUN mkdir -p log tmp/pids tmp/cache storage && \
    SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile


RUN rm -rf node_modules


# Final stage for app image
FROM base

# @spec PROD-CONFIG-008
# Rails knowledge jobs use host-side Git even with a remote agent daemon.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y git && \
    rm -rf /var/lib/apt/lists/*

# Run and own only the runtime files as a non-root user for security
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash && \
    install -d -m 0700 -o rails -g rails /var/paid/workspaces
USER 1000:1000
RUN git --version && test -w /var/paid/workspaces

# Copy built artifacts: gems, application
COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

# @spec PROD-CONFIG-007
RUN bundle exec ruby -rredis -e 'Redis.new'

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
EXPOSE 80
CMD ["./bin/thrust", "./bin/rails", "server"]
