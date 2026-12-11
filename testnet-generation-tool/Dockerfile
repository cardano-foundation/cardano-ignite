ARG BASE_IMAGE=cardano-ignite-base
FROM ${BASE_IMAGE} AS testnet_builder

# A testnet overrides these in x-testnet_builder.args of its docker-compose.yaml.
ARG UV_VERSION="0.13.9"
ARG TESTNET_GENERATION_TOOL_VERSION="0.3.0"
# Must match the cardano-node binary version pinned in the
# testnet-generation-tool release (libs/mainnet_env.py)
ARG GENESIS_CARDANO_NODE_VERSION="11.1.3"
# Release archive the pre-fetch below downloads. Override both together with the
# tool version when a testnet needs a different genesis cardano-cli, e.g. Leios.
ARG GENESIS_CARDANO_NODE_URL="https://github.com/IntersectMBO/cardano-node/releases/download/${GENESIS_CARDANO_NODE_VERSION}/cardano-node-${GENESIS_CARDANO_NODE_VERSION}-linux-amd64.tar.gz"
ARG GENESIS_CARDANO_NODE_SHA256_URL="https://github.com/IntersectMBO/cardano-node/releases/download/${GENESIS_CARDANO_NODE_VERSION}/cardano-node-${GENESIS_CARDANO_NODE_VERSION}-sha256sums.txt"

ENV TZ="UTC"
RUN ln -snf /usr/share/zoneinfo/${TZ} /etc/localtime && \
    echo ${TZ} > /etc/timezone

RUN apt update && \
    apt install -y --no-install-recommends \
        binutils \
        git && \
    rm -rf /var/lib/apt/lists/*
# uv

RUN install --directory --owner=root --group=root --mode=0755 /usr/local/src/uv

RUN curl --proto '=https' --tlsv1.3 --fail \
        --location https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz \
        --output /usr/local/src/uv/uv-x86_64-unknown-linux-gnu.tar.gz
RUN curl --proto '=https' --tlsv1.3 --fail \
        --location https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz.sha256 \
        --output /usr/local/src/uv/uv-x86_64-unknown-linux-gnu.tar.gz.sha256

WORKDIR /usr/local/src/uv
RUN sha256sum --ignore-missing --check uv-x86_64-unknown-linux-gnu.tar.gz.sha256

RUN tar --extract --gzip --file=/usr/local/src/uv/uv-x86_64-unknown-linux-gnu.tar.gz --directory=/usr/local/src/uv
RUN chmod 0755 /usr/local/src/uv/uv-x86_64-unknown-linux-gnu/uv
RUN ln -snf /usr/local/src/uv/uv-x86_64-unknown-linux-gnu/uv /usr/local/bin/uv

# testnet-generation-tool

WORKDIR /usr/local/src
# A release version (0.3.0) fetches tag v0.3.0. Anything else must be a full
# commit SHA: a branch name would be fetched once and then served from the
# layer cache after the branch moves. git has no retry.
RUN v="${TESTNET_GENERATION_TOOL_VERSION}" && \
    if echo "${v}" | grep -Eqx '[0-9a-f]{40}'; then \
      ref="${v}"; \
    elif echo "${v}" | grep -Eqx '[0-9]+(\.[0-9]+)+'; then \
      ref="v${v}"; \
    else \
      echo "TESTNET_GENERATION_TOOL_VERSION must be a release (0.3.0) or a full commit SHA, not '${v}'" >&2; \
      exit 1; \
    fi && \
    git init -q testnet-generation-tool && \
    for i in 1 2 3 4 5; do \
      git -C testnet-generation-tool fetch -q --depth 1 https://github.com/cardano-foundation/testnet-generation-tool.git "${ref}" && break; \
      sleep $((i * 10)); \
    done && \
    git -C testnet-generation-tool checkout -q FETCH_HEAD && \
    echo "testnet-generation-tool ${ref}: $(git -C testnet-generation-tool rev-parse HEAD)"

WORKDIR /usr/local/src/testnet-generation-tool
RUN uv sync

# Pre-fetch the cardano-node binary that genesis-cli.py would otherwise
# download itself using urllib without a timeout, which can hang
# indefinitely on unreliable networks. genesis-cli.py skips its download
# when cardano-node/bin already exists. Placed before the per-testnet
# COPY below so the download layer is cached across testnets.
RUN set -eu && \
    tarball="$(basename "${GENESIS_CARDANO_NODE_URL%%\?*}")" && \
    sums="$(basename "${GENESIS_CARDANO_NODE_SHA256_URL%%\?*}")" && \
    cd /tmp && \
    curl --proto '=https' --tlsv1.3 --fail \
        --location "${GENESIS_CARDANO_NODE_URL}" \
        --output "${tarball}" && \
    curl --proto '=https' --tlsv1.3 --fail \
        --location "${GENESIS_CARDANO_NODE_SHA256_URL}" \
        --output "${sums}" && \
    sha256sum --ignore-missing --check "${sums}" && \
    mkdir -p /usr/local/src/testnet-generation-tool/cardano-node && \
    tar --extract --gzip --wildcards --file="${tarball}" --directory=/usr/local/src/testnet-generation-tool/cardano-node '*bin/cardano-cli' '*bin/cardano-node' && \
    rm -f "${tarball}" "${sums}" && \
    strip --strip-unneeded /usr/local/src/testnet-generation-tool/cardano-node/bin/cardano-cli \
        /usr/local/src/testnet-generation-tool/cardano-node/bin/cardano-node

COPY --chown=root:root .testnet.yaml /usr/local/src/testnet-generation-tool/testnet.yaml

# genesis-cli.py can exit 0 after a failed step (e.g. key-gen-BLS)
RUN uv run python3 genesis-cli.py testnet.yaml -o /tmp/testnet -c generate && \
    if [ ! -d /tmp/testnet/utxos ]; then \
      echo "genesis-cli.py generated no /tmp/testnet/utxos, see its output above" >&2; \
      exit 1; \
    fi

# Remove dynamic topology.json
RUN find /tmp/testnet -type f -name 'topology.json' -exec rm -f '{}' ';'
