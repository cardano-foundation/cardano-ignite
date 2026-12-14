#!/usr/bin/env bash

set -o errexit
set -o pipefail

SHELL="/bin/bash"
PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"

# Environment variables
DB_HOST="${DB_HOST:-db.example}"
DB_PORT="${DB_PORT:-5432}"
DB_SIDECAR_DATABASE="${DB_SIDECAR_DATABASE:-sidecar}"
DB_SIDECAR_PASSWORD="${DB_SIDECAR_PASSWORD:-sidecar}"
DB_SIDECAR_USERNAME="${DB_SIDECAR_USERNAME:-sidecar}"
# dingo by default only uses globally routable peer addresses, so on the
# private testnet networks it would learn no peers from the ledger or from peer
# sharing, and share none
DINGO_PEER_ALLOW_PRIVATE_ADDRESSES="${DINGO_PEER_ALLOW_PRIVATE_ADDRESSES:-true}"
EXTRA_LOCALROOTS="${EXTRA_LOCALROOTS:-}"
NO_INTERPOOL_LOCALROOTS="${NO_INTERPOOL_LOCALROOTS:-false}"
OUROBOROS_GENESIS="${OUROBOROS_GENESIS:-false}"
PEER_SHARING="${PEER_SHARING:-true}"
POOL_ID="${POOL_ID:-}"
PORT="${PORT:-3001}"
STATIC_LOCALROOTS="${STATIC_LOCALROOTS:-false}"
STATIC_LOCALROOTS="${STATIC_LOCALROOTS,,}"
TYPE="${TYPE:-bprelay}"
USE_LEDGER_AFTER_SLOT="${USE_LEDGER_AFTER_SLOT:-0}"

# A static node only talks to its EXTRA_LOCALROOTS: no ledger peers, no peer sharing
if [[ "${STATIC_LOCALROOTS}" == "true" ]]; then
    USE_LEDGER_AFTER_SLOT=-1
    PEER_SHARING=false
fi

# Configuration files
BYRON_GENESIS_JSON="${BYRON_GENESIS_JSON:-/opt/cardano-node/pools/${POOL_ID}/configs/byron-genesis.json}"
CONFIG_JSON="/opt/cardano-node/pools/${POOL_ID}/configs/config.json"
CONFIG_PATH="/opt/cardano-node/config"
DATA_PATH="/opt/cardano-node/data"
DATABASE_PATH="/opt/cardano-node/data/dingo"
KEY_PATH="/opt/cardano-node/pools/${POOL_ID}/keys"
SHELLEY_GENESIS_JSON="${SHELLEY_GENESIS_JSON:-/opt/cardano-node/pools/${POOL_ID}/configs/shelley-genesis.json}"
SOCKET_PATH="/opt/cardano-node/data/node.socket"
PGPASS="$HOME/.pgpass"

# Implement sponge-like command without the need for binary nor TMPDIR environment variable
write_file() {
    # Create temporary file
    local tmp_file="${1}_$(tr </dev/urandom -dc A-Za-z0-9 | head -c16)"

    # Redirect the output to the temporary file
    cat >"${tmp_file}"

    # No output means the command writing to us failed
    if [ ! -s "${tmp_file}" ]; then
        rm -f "${tmp_file}"
        echo "No output for ${1}, leaving it unchanged" >&2
        return 1
    fi

    # Replace the original file
    mv --force "${tmp_file}" "${1}"
}

config_pgpass() {
    # hostname:port:database:username:password
    (
        cat <<EOT
${DB_HOST}:${DB_PORT}:${DB_SIDECAR_DATABASE}:${DB_SIDECAR_USERNAME}:${DB_SIDECAR_PASSWORD}
EOT
    ) >"${PGPASS}"

    chmod 0600 "${PGPASS}"
}

verify_environment_variables() {
    if [ -z "${POOL_ID}" ]; then
        echo "POOL_ID not defined, exiting..."
        sleep 60
        exit 1
    fi
    if [[ "${STATIC_LOCALROOTS}" != "true" && "${STATIC_LOCALROOTS}" != "false" ]]; then
        echo "Invalid STATIC_LOCALROOTS: ${STATIC_LOCALROOTS}, expected true or false" >&2
        exit 1
    fi
    if [ "${TYPE,,}" = "txg" ]; then
        echo "TYPE txg runs the cardano-node tx-generator, which the dingo image does not have" >&2
        sleep 60
        exit 1
    fi
}

# dingo reads the cardano-node config.json and the genesis files it names.
# The settings below are the ones dingo uses; the cardano-node-only settings
# (LedgerDB, EgressPollInterval, TxSubmissionLogicVersion, ...) are left as
# generated.
config_config_json() {
    # .AlonzoGenesisHash, .ByronGenesisHash, .ConwayGenesisHash, .ShelleyGenesisHash
    jq "del(.AlonzoGenesisHash, .ByronGenesisHash, .ConwayGenesisHash, .ShelleyGenesisHash)" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"

    # .hasEKG, .options.mapBackends: legacy tracing settings, which dingo's
    # own DevNet harness also removes
    jq "del(.hasEKG, .options.mapBackends)" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"

    # .PeerSharing
    if [ "${PEER_SHARING,,}" = "true" ]; then
        jq ".PeerSharing = true" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    else
        jq ".PeerSharing = false" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    fi

    # PraosMode also turns off dingo's Genesis bootstrap
    if [ "${OUROBOROS_GENESIS,,}" = "true" ]; then
        jq ".ConsensusMode = \"GenesisMode\"" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    else
        jq ".ConsensusMode = \"PraosMode\"" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    fi
}

# Copied from cardano-node/cmd.sh: keep the two in step
record_edges() {
    local topology_file="${CONFIG_PATH}/topology.json"
    local source_host=$(uname -n | cut -d. -f1)
    local sql_file="${DATA_PATH}/localroot_edges.sql"

    # Initialize SQL file content (overwrite existing)
    cat <<EOF > "${sql_file}"
CREATE TABLE IF NOT EXISTS public.cn_edges (
    id text PRIMARY KEY,
    source text,
    target text
);

DELETE FROM public.cn_edges WHERE source = '${source_host}';

EOF

    # Extract all target addresses from the JSON file
    local targets
    mapfile -t targets < <(jq -r '.localRoots[].accessPoints[].address' "${topology_file}")

    # Append INSERT commands for each target
    for target in "${targets[@]}"; do
        local truncated_target="${target%%.*}"
        local edge_id="${source_host}-${truncated_target}"
        cat <<EOF >> "${sql_file}"
INSERT INTO public.cn_edges (id, source, target)
VALUES ('$edge_id', '$source_host', '$truncated_target')
ON CONFLICT(id) DO UPDATE SET
    source = EXCLUDED.source,
    target = EXCLUDED.target;

EOF
    done
}

bp_config_topology_json() {
    # The BP is only directly connected to its relays

        cat <<EOF > "${CONFIG_PATH}/topology.json"
{
  "localRoots": [
    {
      "accessPoints": [
        {"address": "p${POOL_ID}r1.example", "port": 3001},
        {"address": "p${POOL_ID}r2.example", "port": 3001},
        {"address": "p${POOL_ID}r3.example", "port": 3001}
      ],
    "advertise": false,
    "trustable": true,
    "valency": 3
    }
  ],
    "publicRoots": [],
    "useLedgerAfterSlot": -1
}
EOF

}

bprelay_config_topology_json() {
    # Generate a ring topology, where pool_n relays are connected to pool_{n-1} and pool_{n+1}

    # Count number of pools
    POOLS=$(ls -d /opt/cardano-node/pools/* | wc -l)

    local num_pools=$POOLS
    local prev next

    prev=$((POOL_ID - 1))
    if [ $prev -eq 0 ]; then
        prev=$num_pools
    fi

    next=$((POOL_ID + 1))
    if [ $next -gt $num_pools ]; then
        next=1
    fi

        cat <<EOF > "${CONFIG_PATH}/topology.json"
{
  "localRoots": [
    {
      "accessPoints": [
        {"address": "p${prev}.example", "port": 3001}
      ],
    "advertise": false,
    "trustable": false,
    "valency": 1
    },
    {
      "accessPoints": [
        {"address": "p${next}.example", "port": 3001}
      ],
    "advertise": false,
    "trustable": false,
    "valency": 1
    }
  ],
    "publicRoots": [],
    "useLedgerAfterSlot": ${USE_LEDGER_AFTER_SLOT}
}
EOF

}

relay_config_topology_json() {
    # Count number of pools
    local num_pools=$(ls -d /opt/cardano-node/pools/* | wc -l)
    local prev=$((POOL_ID - 1))
    local next=$((POOL_ID + 1))

    # Wrap around pool numbers
    if [ $prev -eq 0 ]; then
        prev=$num_pools
    fi
    if [ $next -gt $num_pools ]; then
        next=1
    fi

    # Determine peer address based on RELAY_ID
    local peer_address
    if [ "$RELAY_ID" -eq 1 ]; then
        base_address="p${prev}r2"
        sibling_base_address="p${POOL_ID}r2"
    elif [ "$RELAY_ID" -eq 2 ]; then
        base_address="p${next}r1"
        sibling_base_address="p${POOL_ID}r1"
    else
        echo "Invalid RELAY_ID: must be 1 or 2" >&2
        return 1
    fi
    peer_address="${base_address}.example"
    sibling_address="${sibling_base_address}.example"

    # Generate the JSON topology file
    if [[ "${NO_INTERPOOL_LOCALROOTS}" == "true" ]]; then
        cat <<EOF > "${CONFIG_PATH}/topology.json"
{
  "localRoots": [
    {
      "accessPoints": [
        {"address": "p${POOL_ID}bp.example", "port": 3001}
      ],
      "advertise": false,
      "trustable": true,
      "valency": 1
    },
    {
      "accessPoints": [
        {"address": "${sibling_address}", "port": 3001}
      ],
      "advertise": false,
      "trustable": true,
      "valency": 1
    }
  ],
  "publicRoots": [],
  "useLedgerAfterSlot": ${USE_LEDGER_AFTER_SLOT}
}
EOF

    else
        cat <<EOF > "${CONFIG_PATH}/topology.json"
{
  "localRoots": [
    {
      "accessPoints": [
        {"address": "${peer_address}", "port": 3001}
      ],
      "advertise": false,
      "trustable": false,
      "valency": 1
    },
    {
      "accessPoints": [
        {"address": "p${POOL_ID}bp.example", "port": 3001}
      ],
      "advertise": false,
      "trustable": true,
      "valency": 1
    },
    {
      "accessPoints": [
        {"address": "${sibling_address}", "port": 3001}
      ],
      "advertise": false,
      "trustable": true,
      "valency": 1
    }
  ],
  "publicRoots": [],
  "useLedgerAfterSlot": ${USE_LEDGER_AFTER_SLOT}
}
EOF

    fi
}

privaterelay_config_topology_json() {
    # A private relay is only connected to its BP

    # Generate the JSON topology file
    cat <<EOF > "${CONFIG_PATH}/topology.json"
{
  "localRoots": [
    {
      "accessPoints": [
        {"address": "p${POOL_ID}bp.example", "port": 3001}
      ],
      "advertise": false,
      "trustable": true,
      "valency": 1
    }
  ],
  "publicRoots": [],
  "useLedgerAfterSlot": ${USE_LEDGER_AFTER_SLOT}
}
EOF

}

client_config_topology_json() {
    # A client doesn't have any localroots

        cat <<EOF > "${CONFIG_PATH}/topology.json"
{
  "localRoots": [
  ],
    "publicRoots": [],
    "useLedgerAfterSlot": ${USE_LEDGER_AFTER_SLOT}
}
EOF
}


config_topology() {
    case $TYPE in
    "bp")
      bp_config_topology_json
      ;;
    "bprelay")
      bprelay_config_topology_json
      ;;
    "client" | "txg")
      client_config_topology_json
      ;;
    "relay")
      relay_config_topology_json
      ;;
    "privaterelay")
      privaterelay_config_topology_json
      ;;
    *)
      echo "Invalid TYPE: ${TYPE}" >&2
      exit 1
      ;;
    esac

    # Only EXTRA_LOCALROOTS, for testnets that list every edge. The per-type
    # topology above still checks TYPE and RELAY_ID.
    if [[ "${STATIC_LOCALROOTS}" == "true" ]]; then
        client_config_topology_json
    fi

    local extra_localroots="${EXTRA_LOCALROOTS//[[:space:]]/}"
    local entry entries=()
    IFS=',' read -ra entries <<< "${extra_localroots}"
    extra_localroots=""
    for entry in "${entries[@]}"; do
        [ -n "${entry}" ] || continue
        if ! [[ "${entry}" =~ ^[^:]+:[0-9]+$ ]]; then
            echo "Invalid EXTRA_LOCALROOTS entry '${entry}', expected host:port" >&2
            exit 1
        fi
        extra_localroots+="${entry},"
    done
    if [[ "${STATIC_LOCALROOTS}" == "true" && -z "${extra_localroots}" ]]; then
        echo "STATIC_LOCALROOTS is true but EXTRA_LOCALROOTS lists no peers" >&2
        exit 1
    fi

    if [[ -n "${extra_localroots}" ]]; then
        jq --arg hosts "${extra_localroots}" '
          .localRoots += (
            $hosts |
            split(",") |
            map(select(length > 0)) |
            map(
              split(":") as [$addr, $port] |
              {
                accessPoints: [ { address: $addr, port: ($port | tonumber) } ],
                advertise: true,
                trustable: true,
                valency: 1
              }
            )
          )
        ' "${CONFIG_PATH}/topology.json" | write_file "${CONFIG_PATH}/topology.json"
    fi
    record_edges
}

set_start_time() {
    SYSTEM_START_UNIX="$(cat "${DATA_PATH}/start_time.unix_epoch")"

    update_start_time
}

update_start_time() {
    # Convert unix epoch to ISO time
    SYSTEM_START_ISO="$(date -d @${SYSTEM_START_UNIX} '+%Y-%m-%dT%H:%M:%SZ')"

    # .systemStart
    jq ".systemStart = \"${SYSTEM_START_ISO}\"" "${SHELLEY_GENESIS_JSON}" | write_file "${SHELLEY_GENESIS_JSON}"

    # .startTime
    jq ".startTime = ${SYSTEM_START_UNIX}" "${BYRON_GENESIS_JSON}" | write_file "${BYRON_GENESIS_JSON}"
}

start_node_exporter() {
    node_exporter >/dev/null 2>&1
}

start_process_exporter() {
    process_exporter -procnames dingo,node_exporter,process_exporte
}

localroot_edges() {
    /localroot_edges.sh >/dev/null 2>&1
}

# dingo syncs from genesis. The db-synthesizer writes a cardano-node
# ImmutableDB, which dingo does not read in place, so pre-built epochs would
# leave the dingo nodes behind the cardano-node nodes.
verify_no_pre_epochs() {
    if [ -n "$(find /opt/synth/db -name '*.chunk' -print -quit 2>/dev/null)" ]; then
        echo "The db-synthesizer pre-built epochs (PRE_EPOCHS > 0), which dingo nodes do not support." >&2
        sleep 60
        exit 1
    fi
}

assemble_command() {
    local network_magic
    network_magic="$(jq -r '.networkMagic' "${SHELLEY_GENESIS_JSON}")"

    cmd=(env)
    cmd+=(CARDANO_NETWORK=ignite)
    cmd+=(CARDANO_NETWORK_MAGIC="${network_magic}")
    cmd+=(CARDANO_CONFIG="${CONFIG_JSON}")
    cmd+=(CARDANO_TOPOLOGY="${CONFIG_PATH}/topology.json")
    cmd+=(CARDANO_DATABASE_PATH="${DATABASE_PATH}")
    cmd+=(CARDANO_SOCKET_PATH="${SOCKET_PATH}")
    cmd+=(CARDANO_PORT="${PORT}")
    cmd+=(DINGO_METRICS_BIND_ADDR=0.0.0.0)
    cmd+=(DINGO_LOGGING_FORMAT=json)
    cmd+=(DINGO_PEER_SHARING="${PEER_SHARING,,}")
    cmd+=(DINGO_PEER_ALLOW_PRIVATE_ADDRESSES="${DINGO_PEER_ALLOW_PRIVATE_ADDRESSES,,}")

    # TYPE
    if [ "${TYPE,,}" = "bp" ] || [ "${TYPE,,}" = "bprelay" ]; then
        cmd+=(CARDANO_BLOCK_PRODUCER=true)
        cmd+=(CARDANO_SHELLEY_OPERATIONAL_CERTIFICATE="${KEY_PATH}/opcert.cert")
        cmd+=(CARDANO_SHELLEY_KES_KEY="${KEY_PATH}/kes.skey")
        cmd+=(CARDANO_SHELLEY_VRF_KEY="${KEY_PATH}/vrf.skey")
    fi

    cmd+=(/usr/local/bin/dingo serve)
}

# The genesis registers the pools of the build the db-synthesizer came from
verify_pool_registered() {
    local pool_id_file="${KEY_PATH}/pool_id.hex"
    if [ ! -f "${pool_id_file}" ]; then
        return 0
    fi
    if ! jq -e --arg id "$(cat "${pool_id_file}")" '.staking.pools | has($id)' "${SHELLEY_GENESIS_JSON}" >/dev/null; then
        echo "Pool ${POOL_ID} of this image is not registered in the genesis of the db-synthesizer." >&2
        echo "The images come from different builds: run make build with the same PROFILING and DEBUG_INFO as make up." >&2
        sleep 60
        exit 1
    fi
}

# Run dingo as a child so that a stop signal can be passed on to it
run_node() {
    "${cmd[@]}" &
    node_pid=$!
    # wait also returns when a signal arrives
    while kill -0 "${node_pid}" 2>/dev/null; do
        wait "${node_pid}" && node_exit_code=0 || node_exit_code=$?
    done
}

stop_node() {
    if [ -n "${node_pid}" ]; then
        kill -TERM "${node_pid}" 2>/dev/null || true
    fi
}

# Establish run order
main() {
    verify_environment_variables
    config_config_json
    config_pgpass
    config_topology

    if [ ! -f "${DATA_PATH}/start_time.unix_epoch" ]; then
        while [ ! -f /opt/synth/start_time.unix_epoch ]; do
            # echo "Waiting for initialization to complete..."
            sleep 1
        done
        verify_no_pre_epochs

        cp /opt/synth/start_time.unix_epoch "${DATA_PATH}"
    fi

    # Overwrite baked-in genesis with the synth copy so all node variants
    # use a single authoritative source of truth.
    if [ -d /opt/synth/pools ]; then
        cp /opt/synth/pools/${POOL_ID}/configs/shelley-genesis.json "${SHELLEY_GENESIS_JSON}"
        cp /opt/synth/pools/${POOL_ID}/configs/byron-genesis.json "${BYRON_GENESIS_JSON}"
    fi
    verify_pool_registered

    # dingo requires Byron startTime and Shelley systemStart to agree, which
    # set_start_time writes together
    set_start_time
    # A socket left by an earlier run would let the helpers start too early
    rm -f "${SOCKET_PATH}"
    /node_routes.sh
    start_node_exporter &
    start_process_exporter &
    localroot_edges &

    node_pid=""
    node_exit_code=0
    trap stop_node TERM INT
    assemble_command
    run_node
    exit ${node_exit_code}
}

main
