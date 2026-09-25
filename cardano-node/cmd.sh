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
EGRESS_POLL_INTERVAL="${EGRESS_POLL_INTERVAL:-0}"
EXTRA_LOCALROOTS="${EXTRA_LOCALROOTS:-}"
LEDGER_DB_BACKEND="${LEDGER_DB_BACKEND:-V2InMemory}"
LEDGER_SNAPSHOT_MIN_DELAY="${LEDGER_SNAPSHOT_MIN_DELAY:-300}"
LEDGER_SNAPSHOT_MAX_DELAY="${LEDGER_SNAPSHOT_MAX_DELAY:-600}"
NO_INTERPOOL_LOCALROOTS="${NO_INTERPOOL_LOCALROOTS:-false}"
OUROBOROS_GENESIS="${OUROBOROS_GENESIS:-false}"
PEER_SHARING="${PEER_SHARING:-true}"
POOL_ID="${POOL_ID:-}"
PORT="${PORT:-3001}"
PROFILING="${PROFILING:-}"
CARDANO_NODE_RTS_OPTS="${CARDANO_NODE_RTS_OPTS:-}"
SHUTDOWN_ON_BLOCK="${SHUTDOWN_ON_BLOCK:-}"
SHUTDOWN_ON_SLOT="${SHUTDOWN_ON_SLOT:-}"
STATIC_LOCALROOTS="${STATIC_LOCALROOTS:-false}"
STATIC_LOCALROOTS="${STATIC_LOCALROOTS,,}"
SYSTEM_START="${SYSTEM_START:-$(date -d "@$(( ( $(date +%s) / 180 ) * 180 ))" +%Y-%m-%dT%H:%M:00Z)}"
TYPE="${TYPE:-bprelay}"
USE_LEDGER_AFTER_SLOT="${USE_LEDGER_AFTER_SLOT:-0}"
TX_SUBMISSION_LOGIC_VERSION="${TX_SUBMISSION_LOGIC_VERSION:-1}"
MEMPOOL_MONITOR_INTERVAL="${MEMPOOL_MONITOR_INTERVAL:-}"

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
DATABASE_PATH="/opt/cardano-node/data/db"
KEY_PATH="/opt/cardano-node/pools/${POOL_ID}/keys"
SHELLEY_GENESIS_JSON="${SHELLEY_GENESIS_JSON:-/opt/cardano-node/pools/${POOL_ID}/configs/shelley-genesis.json}"
SOCKET_PATH="/opt/cardano-node/data/db/node.socket"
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
        cat <<EOF
${DB_HOST}:${DB_PORT}:${DB_SIDECAR_DATABASE}:${DB_SIDECAR_USERNAME}:${DB_SIDECAR_PASSWORD}
EOF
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
    if ! [[ "${EGRESS_POLL_INTERVAL}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo "Invalid EGRESS_POLL_INTERVAL: ${EGRESS_POLL_INTERVAL}, expected seconds as a number" >&2
        exit 1
    fi
    if [ -n "${SHUTDOWN_ON_BLOCK}" ] && [ -n "${SHUTDOWN_ON_SLOT}" ]; then
        echo "SHUTDOWN_ON_BLOCK and SHUTDOWN_ON_SLOT are both set, cardano-node accepts only one" >&2
        exit 1
    fi
}

config_config_json() {
    # .AlonzoGenesisHash, .ByronGenesisHash, .ConwayGenesisHash, .DijkstraGenesisHash, .ShelleyGenesisHash
    jq "del(.AlonzoGenesisHash, .ByronGenesisHash, .ConwayGenesisHash, .DijkstraGenesisHash, .ShelleyGenesisHash)" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"

    # .PeerSharing
    if [ "${PEER_SHARING,,}" = "true" ]; then
        jq ".PeerSharing = true" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    else
        jq ".PeerSharing = false" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    fi

    if [ "${OUROBOROS_GENESIS,,}" = "true" ]; then
        jq ".ConsensusMode = \"GenesisMode\"" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    else
        jq ".ConsensusMode = \"PraosMode\"" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    fi

    local ledger_db_json
    case "${LEDGER_DB_BACKEND}" in
        V1LMDB)
            ledger_db_json="{\"Backend\": \"V1LMDB\", \"LiveTablesPath\": \"${DATABASE_PATH}/lmdb\"}"
            ;;
        V2InMemory)
            ledger_db_json="{\"Backend\": \"V2InMemory\"}"
            ;;
        V2LSM)
            ledger_db_json="{\"Backend\": \"V2LSM\", \"LSMDatabasePath\": \"${DATABASE_PATH}/lsm\"}"
            ;;
        *)
            echo "Invalid LEDGER_DB_BACKEND: ${LEDGER_DB_BACKEND}" >&2
            echo "Expected one of: V1LMDB, V2InMemory, V2LSM" >&2
            exit 1
            ;;
    esac
    # Keep the other generated LedgerDB settings, e.g. the snapshot interval
    jq ".LedgerDB = ((.LedgerDB // {}) | del(.Backend, .LiveTablesPath, .LSMDatabasePath)) + ${ledger_db_json}" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"
    # Random delay range (seconds) before a requested ledger snapshot is written
    if ! [[ "${LEDGER_SNAPSHOT_MIN_DELAY}" =~ ^[0-9]+$ && "${LEDGER_SNAPSHOT_MAX_DELAY}" =~ ^[0-9]+$ ]] ||
       [ "${LEDGER_SNAPSHOT_MIN_DELAY}" -gt "${LEDGER_SNAPSHOT_MAX_DELAY}" ]; then
        echo "Invalid LEDGER_SNAPSHOT_MIN_DELAY/MAX_DELAY: ${LEDGER_SNAPSHOT_MIN_DELAY}/${LEDGER_SNAPSHOT_MAX_DELAY}" >&2
        echo "Expected non-negative integer seconds with MIN <= MAX" >&2
        exit 1
    fi
    jq ".LedgerDB.Snapshots += {\"MinDelay\": ${LEDGER_SNAPSHOT_MIN_DELAY}, \"MaxDelay\": ${LEDGER_SNAPSHOT_MAX_DELAY}}" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"

    jq ".EgressPollInterval = ${EGRESS_POLL_INTERVAL}" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"

    local tx_submission_logic_version_json
    case "${TX_SUBMISSION_LOGIC_VERSION}" in
        1|TxSubmissionLogicV1)
            tx_submission_logic_version_json="TxSubmissionLogicV1"
            ;;
        2|TxSubmissionLogicV2)
            tx_submission_logic_version_json="TxSubmissionLogicV2"
            ;;
        *)
            echo "Invalid TX_SUBMISSION_LOGIC_VERSION: ${TX_SUBMISSION_LOGIC_VERSION}" >&2
            echo "Expected one of: 1, 2, TxSubmissionLogicV1, TxSubmissionLogicV2" >&2
            exit 1
            ;;
    esac

    jq ".TxSubmissionLogicVersion = \"${tx_submission_logic_version_json}\"" "${CONFIG_JSON}" | write_file "${CONFIG_JSON}"

}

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

canary_tx() {
    /canary_tx.sh >/dev/null 2>&1
}

tx_generator() {
    # TX_GEN_MODE selects the load generator: "centrifuge" -> tx-centrifuge,
    # "firehose" -> tx-firehose, anything else (default) -> the legacy tx-generator.
    case "${TX_GEN_MODE,,}" in
        centrifuge)
            /tx-centrifuge.sh
            ;;
        firehose)
            /tx-firehose.sh
            ;;
        *)
            /tx-generator.sh >/dev/null 2>&1
            ;;
    esac
}

config_pgpass() {
    # hostname:port:database:username:password
    (
        cat <<EOF
${DB_HOST}:${DB_PORT}:${DB_SIDECAR_DATABASE}:${DB_SIDECAR_USERNAME}:${DB_SIDECAR_PASSWORD}
EOF
    ) >"${PGPASS}"

    chmod 0600 "${PGPASS}"
}

mempool_monitor() {
    /mempool-monitor.sh
}

start_node_exporter() {
    node_exporter >/dev/null 2>&1
}

start_process_exporter() {
    process_exporter -procnames cardano-node,node_exporter,process_exporte
}

localroot_edges() {
    /localroot_edges.sh >/dev/null 2>&1
}


assemble_command() {
    cmd=(/usr/local/bin/cardano-node)
    cmd+=(run)
    cmd+=(--database-path ${DATABASE_PATH})
    cmd+=(--socket-path ${SOCKET_PATH})

    # TYPE
    if [ "${TYPE,,}" = "bp" ] || [ "${TYPE,,}" = "bprelay" ]; then
        cmd+=(--shelley-operational-certificate ${KEY_PATH}/opcert.cert)
        cmd+=(--shelley-kes-key ${KEY_PATH}/kes.skey)
        cmd+=(--shelley-vrf-key ${KEY_PATH}/vrf.skey)
        # Leios voting key; only the Leios testnet builder generates it. Without
        # it the pool holds a keyless committee seat and casts no votes.
        if [ -f "${KEY_PATH}/bls.skey" ]; then
            cmd+=(--shelley-bls-key ${KEY_PATH}/bls.skey)
        fi
    fi

    cmd+=(--config ${CONFIG_JSON})
    cmd+=(--port ${PORT})
    cmd+=(--topology ${CONFIG_PATH}/topology.json)

    local rts_args=()
    if [ -n "${PROFILING}" ]; then
        if /usr/local/bin/cardano-node +RTS -p -RTS --help >/dev/null 2>&1; then
            rts_args+=("-p")
        else
            echo "PROFILING set but cardano-node was not built with profiling; ignoring RTS profiling flags." >&2
        fi
    fi
    # Extra RTS options, e.g. "-hT -i60" for a closure-type heap census
    local extra_rts=()
    read -ra extra_rts <<< "${CARDANO_NODE_RTS_OPTS}"
    rts_args+=("${extra_rts[@]}")
    # Name .prof/.hp and .eventlog after the host unless given -po/-ol
    local want_po=false want_ol=false has_po=false has_ol=false arg
    for arg in "${rts_args[@]}"; do
        case "${arg}" in
            -po*) has_po=true ;;
            -ol*) has_ol=true ;;
            -p*|-P*|-h*) want_po=true ;;
            -l*) want_ol=true ;;
        esac
    done
    local out_stem
    out_stem="/opt/cardano-node/log/cardano-node-$(uname -n | cut -d. -f1)"
    if [ "${want_po}" = true ] && [ "${has_po}" = false ]; then
        rts_args+=("-po${out_stem}")
    fi
    if [ "${want_ol}" = true ] && [ "${has_ol}" = false ]; then
        rts_args+=("-ol${out_stem}.eventlog")
    fi
    if [ ${#rts_args[@]} -gt 0 ]; then
        cmd+=(+RTS "${rts_args[@]}" -RTS)
    fi

    if [ "${TYPE,,}" != "txg" ]; then
        if [ -n "${SHUTDOWN_ON_BLOCK}" ]; then
            cmd+=(--shutdown-on-block-synced ${SHUTDOWN_ON_BLOCK})
        elif [ -n "${SHUTDOWN_ON_SLOT}" ]; then
            cmd+=(--shutdown-on-slot-synced ${SHUTDOWN_ON_SLOT})
        fi
    fi
}

# For the run after the shutdown run: no shutdown flag, no profiling and no
# RTS flags that write output, so the files of the shutdown run are kept.
disable_shutdown_run() {
    SHUTDOWN_ON_BLOCK=""
    SHUTDOWN_ON_SLOT=""
    PROFILING=""
    local arg opts=() kept=()
    read -ra opts <<< "${CARDANO_NODE_RTS_OPTS}"
    for arg in "${opts[@]}"; do
        case "${arg}" in
            -p*|-P*|-h*|-i*|-l*|-ol*) ;;
            *) kept+=("${arg}") ;;
        esac
    done
    CARDANO_NODE_RTS_OPTS="${kept[*]}"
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

# Run cardano-node as a child so that a stop signal can be passed on to it
run_node() {
    "${cmd[@]}" &
    node_pid=$!
    # wait also returns when a signal arrives
    while kill -0 "${node_pid}" 2>/dev/null; do
        wait "${node_pid}" && node_exit_code=0 || node_exit_code=$?
    done
}

stop_node() {
    stopping=true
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

    # If we don't have a db copy it from synth
    if [ ! -f "${DATA_PATH}/start_time.unix_epoch" ]; then
        while [ ! -f /opt/synth/start_time.unix_epoch ]; do
            # echo "Waiting for initialization to complete..."
            sleep 1
        done

        cp -r /opt/synth/db "${DATA_PATH}"
        cp /opt/synth/start_time.unix_epoch "${DATA_PATH}"
    fi

    # Overwrite baked-in genesis with the synth copy so all node variants
    # (e.g. A/B test) use a single authoritative source of truth.
    if [ -d /opt/synth/pools ]; then
        cp /opt/synth/pools/${POOL_ID}/configs/shelley-genesis.json "${SHELLEY_GENESIS_JSON}"
        cp /opt/synth/pools/${POOL_ID}/configs/byron-genesis.json "${BYRON_GENESIS_JSON}"
    fi
    verify_pool_registered

    set_start_time
    # A socket left by an earlier run would let the helpers start too early
    rm -f "${SOCKET_PATH}"
    if ( [ "${TYPE,,}" = "relay" ] && [ "${RELAY_ID,,}" -eq 1 ] ) || [ "${TYPE,,}" = "bprelay" ]; then
        canary_tx &
    fi
    if [ "${TYPE,,}" = "txg" ]; then
	tx_generator &
    fi
    if [ -n "${MEMPOOL_MONITOR_INTERVAL}" ] && [ "${MEMPOOL_MONITOR_INTERVAL}" != "0" ]; then
        mempool_monitor &
    fi
    /node_routes.sh
    start_node_exporter &
    start_process_exporter &
    localroot_edges &

    # The shutdown run happens once per data volume
    local shutdown_marker="${DATA_PATH}/shutdown_run_done"
    local shutdown_run=false
    if [ -f "${shutdown_marker}" ]; then
        disable_shutdown_run
    elif [ "${TYPE,,}" != "txg" ] && [ -n "${SHUTDOWN_ON_BLOCK}${SHUTDOWN_ON_SLOT}" ]; then
        shutdown_run=true
    fi

    stopping=false
    node_pid=""
    node_exit_code=0
    trap stop_node TERM INT
    assemble_command
    run_node

    if [ "${shutdown_run}" = true ] && [ "${stopping}" = false ] && [ "${node_exit_code}" -eq 0 ]; then
        echo "cardano-node reached its shutdown block or slot, restarting without the shutdown flag."
        touch "${shutdown_marker}"
        disable_shutdown_run
        assemble_command
        run_node
    fi
    exit ${node_exit_code}
}

main
