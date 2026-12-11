ARG BASE_IMAGE=cardano-ignite-base
FROM ${BASE_IMAGE} AS build

ARG CARDANO_CLI_VERSION="11.2.3.0"
# Override both together, e.g. to use a cardano-node release archive
ARG CARDANO_CLI_URL="https://github.com/IntersectMBO/cardano-cli/releases/download/cardano-cli-${CARDANO_CLI_VERSION}/cardano-cli-${CARDANO_CLI_VERSION}-x86_64-linux.tar.gz"
ARG CARDANO_CLI_SHA256_URL="https://github.com/IntersectMBO/cardano-cli/releases/download/cardano-cli-${CARDANO_CLI_VERSION}/cardano-cli-${CARDANO_CLI_VERSION}-sha256sums.txt"

ENV TZ="UTC"
RUN ln -snf /usr/share/zoneinfo/${TZ} /etc/localtime && \
    echo ${TZ} > /etc/timezone

# cardano-cli

RUN install --directory --owner=root --group=root --mode=0755 /usr/local/src/cardano-cli

WORKDIR /usr/local/src/cardano-cli
RUN curl --proto '=https' --tlsv1.3 --fail \
        --location "${CARDANO_CLI_URL}" \
        --output "$(basename "${CARDANO_CLI_URL%%\?*}")"
RUN curl --proto '=https' --tlsv1.3 --fail \
        --location "${CARDANO_CLI_SHA256_URL}" \
        --output "$(basename "${CARDANO_CLI_SHA256_URL%%\?*}")"

RUN sha256sum --ignore-missing --check "$(basename "${CARDANO_CLI_SHA256_URL%%\?*}")"

RUN install --directory --owner=root --group=root --mode=0755 /usr/local/src/cardano-cli/archive && \
    tar --extract --gzip --file="$(basename "${CARDANO_CLI_URL%%\?*}")" --directory=/usr/local/src/cardano-cli/archive
# cardano-cli release: ./cardano-cli-x86_64-linux; cardano-node release: ./bin/cardano-cli
RUN set -- $(find /usr/local/src/cardano-cli/archive -type f \( -name cardano-cli -o -name cardano-cli-x86_64-linux \)) && \
    if [ "$#" -ne 1 ]; then \
      echo "expected one cardano-cli in $(basename "${CARDANO_CLI_URL%%\?*}"), found $#: $*" >&2; \
      exit 1; \
    fi && \
    chmod 0755 "$1" && \
    ln -snf "$1" /usr/local/bin/cardano-cli

#---------------------------------------------------------------------

FROM ${BASE_IMAGE} AS main

ARG GRAPHNODES

ENV TZ="UTC"
RUN ln -snf /usr/share/zoneinfo/${TZ} /etc/localtime && \
    echo ${TZ} > /etc/timezone

RUN apt update && \
    apt install -y --no-install-recommends \
        doas \
        postgresql-client && \
    rm -rf /var/lib/apt/lists/*

# cardano-cli

COPY --from=build --chown=root:root /usr/local/bin/cardano-cli /usr/local/bin/cardano-cli

# user and group

RUN groupadd --gid 10000 cardano && \
    useradd --comment 'cardano' --create-home --gid 10000 --password '!' --shell '/bin/bash' --uid 10000 cardano

RUN install --directory --owner=cardano --group=cardano --mode=0750 /opt/scripts

# Permit cardano user to run commands 'ip' and 'tc' as root
RUN echo 'permit setenv { PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin } :cardano' >> /etc/doas.conf
RUN echo 'permit nopass cardano as root cmd ip' >> /etc/doas.conf
RUN echo 'permit nopass cardano as root cmd tc' >> /etc/doas.conf

COPY sidecar/scripts/* /opt/scripts/
RUN chmod 0755 /opt/scripts/*

# GRAPHNODES is set by 'make build'
RUN test -n "${GRAPHNODES}" || { echo "GRAPHNODES is not set, build with 'make build'" >&2; exit 1; }
COPY ${GRAPHNODES} /

COPY sidecar/cmd.sh /
RUN chmod 0755 /cmd.sh

USER cardano

CMD ["/cmd.sh"]
