#!/usr/bin/env bash

set -o errexit
set -o pipefail

SHELL="/bin/bash"
PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"

# Required
: "${POOL_ID:?POOL_ID must be set}"

# Tunables
TPS="${TPS:-10}"
NETWORK_MAGIC="${NETWORK_MAGIC:-42}"
FIREHOSE_FEE="${FIREHOSE_FEE:-1000000}"
# Metadata colour tagging every tx (six hex digits), so mempool-monitor can
# attribute mempool contents to this generator. Unset: derived from the key.
FIREHOSE_COLOR="${FIREHOSE_COLOR:-}"
# Metadata padding per tx in bytes, added to the ~250 byte 1-in/1-out tx.
FIREHOSE_PAD_BYTES="${FIREHOSE_PAD_BYTES:-0}"
# Space separated "seconds:tps" phases, repeated forever and aligned to the
# chain's start time so every generator switches phase at the same moment.
# Passed to tx-firehose as a --tps-schedule, so a phase change is a rate
# change, not a restart. Unset: run at TPS continuously.
FIREHOSE_PHASES="${FIREHOSE_PHASES:-}"
# Seconds of schedule given to one tx-firehose run, which then starts over
# with the next stretch: a schedule holds its last rate rather than repeating.
FIREHOSE_HORIZON="${FIREHOSE_HORIZON:-604800}"
# Pause after a run that ended early, against a fast restart loop.
FIREHOSE_RESTART_BACKOFF="${FIREHOSE_RESTART_BACKOFF:-5}"
# Before a (re)start, wait until none of this generator's txs are left in the
# local mempool: a new run takes its UTxO from the ledger, and a pending tx
# would already spend it. Polled this often, for at most this long.
FIREHOSE_SETTLE_POLL="${FIREHOSE_SETTLE_POLL:-5}"
FIREHOSE_SETTLE_TIMEOUT="${FIREHOSE_SETTLE_TIMEOUT:-600}"

# Spends the pool's genesis-UTxO fund (genesis.${POOL_ID}), held at the key's
# enterprise address.
SIG_KEY="/opt/cardano-node/utxos/keys/genesis.${POOL_ID}.skey"
SOCKET="/opt/cardano-node/data/db/node.socket"
START_FILE="/opt/cardano-node/data/start_time.unix_epoch"

if [[ ! -f "${SIG_KEY}" ]]; then
    echo "Error: genesis key not found for pool ${POOL_ID}" >&2
    exit 1
fi

COLOR_ARGS=()
if [[ -n "${FIREHOSE_COLOR}" && "${FIREHOSE_COLOR}" != "auto" ]]; then
    COLOR_ARGS=(--color "${FIREHOSE_COLOR}")
fi

if [[ -z "${FIREHOSE_PHASES}" ]]; then
    FIREHOSE_PHASES="86400:$(printf '%.0f' "${TPS}")"
fi

read -r -a PHASES <<< "${FIREHOSE_PHASES}"
CYCLE=0
for phase in "${PHASES[@]}"; do
    if [[ ! "${phase}" =~ ^[0-9]+:[0-9]+$ ]] || (( ${phase%%:*} < 2 || ${phase##*:} < 1 )); then
        echo "Error: FIREHOSE_PHASES entry '${phase}' is not seconds:tps (seconds >= 2, tps >= 1)" >&2
        exit 1
    fi
    CYCLE=$((CYCLE + ${phase%%:*}))
done

TMP_DIR="$(mktemp -d)"
cd "${TMP_DIR}"
# The colour that tags this generator's txs: FIREHOSE_COLOR, else the one
# tx-firehose announces.
COLOR_FILE="${TMP_DIR}/color"
if [[ "${FIREHOSE_COLOR,,}" =~ ^[0-9a-f]{6}$ ]]; then
    echo "${FIREHOSE_COLOR,,}" > "${COLOR_FILE}"
fi

while [[ ! -S "${SOCKET}" ]]; do
    echo "node.socket not found. Waiting 3 seconds..."
    sleep 3
done

sleep 60

START="$(cat "${START_FILE}")"

# Prints "<index> <tps> <seconds left>" for the phase active now.
current_phase() {
    local now offset i duration
    now="$(date +%s)"
    offset=$(( (now - START) % CYCLE ))
    (( offset < 0 )) && offset=$(( offset + CYCLE ))
    for i in "${!PHASES[@]}"; do
        duration="${PHASES[$i]%%:*}"
        if (( offset < duration )); then
            echo "${i} ${PHASES[$i]##*:} $(( duration - offset ))"
            return
        fi
        offset=$(( offset - duration ))
    done
}

# Prints a --tps-schedule, in seconds since the chain start, for the cycles
# from the current one to past FIREHOSE_HORIZON from now. Each phase holds its
# rate; the step to the next is a 1s ramp, as the times must increase.
build_schedule() {
    local k t phase first last
    local -a points=()
    first=$(( ($(date +%s) - START) / CYCLE ))
    (( first < 0 )) && first=0
    last=$(( first + FIREHOSE_HORIZON / CYCLE + 1 ))
    for (( k = first; k <= last; k++ )); do
        t=$(( k * CYCLE ))
        for phase in "${PHASES[@]}"; do
            points+=("${t}:${phase##*:}" "$(( t + ${phase%%:*} - 1 )):${phase##*:}")
            t=$(( t + ${phase%%:*} ))
        done
    done
    local IFS=,
    echo "${points[*]}"
}

# Passes tx-firehose's output on, saving the colour it announces first. One
# trace line per accepted tx is too much for the container log; keep the rest
# (startup, rejects, build failures, exit).
filter_output() {
    local line
    # Line by line only up to the colour: read takes no more than one line.
    while IFS= read -r line; do
        printf '%s\n' "${line}"
        if [[ "${line}" == "tx-firehose colour: "* ]]; then
            line="${line#tx-firehose colour: }"
            [[ "${line%% *}" =~ ^[0-9a-f]{6}$ ]] && printf '%s\n' "${line%% *}" > "${COLOR_FILE}"
            break
        fi
    done
    grep --line-buffered -v '"ns":"TxFirehose.Submit.Success"'
}

# Prints how many txs of colour $1 the local mempool holds, from one
# mempool-monitor snapshot. Fails when no snapshot could be taken.
own_mempool_txs() {
    local color=$1 tsv="${TMP_DIR}/mempool.tsv" pid row="" entry n=0 i
    local -a entries
    rm -f "${tsv}"
    mempool-monitor --socket-path "${SOCKET}" --testnet-magic "${NETWORK_MAGIC}" \
        --interval 3600 --tsv "${tsv}" >/dev/null 2>&1 &
    pid=$!
    # The header, then one row once the snapshot has drained the mempool.
    for (( i = 0; i < 120; i++ )); do
        if [[ -f "${tsv}" ]] && (( $(wc -l < "${tsv}") >= 2 )); then
            row="$(sed -n 2p "${tsv}")"
            break
        fi
        kill -0 "${pid}" 2>/dev/null || break
        sleep 0.5
    done
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
    [[ -n "${row}" ]] || return 1
    # The last column is the composition, e.g. "ff0000:296,0060ff:295,(none):1".
    IFS=, read -r -a entries <<< "${row##*$'\t'}"
    for entry in "${entries[@]}"; do
        [[ "${entry%%:*}" == "${color}" ]] && n="${entry##*:}"
    done
    [[ "${n}" =~ ^[0-9]+$ ]] || return 1
    echo "${n}"
}

# Waits until the local mempool holds none of this generator's txs. Without a
# mempool snapshot it does not wait.
wait_for_settle() {
    local color n started
    color="$(cat "${COLOR_FILE}")"
    started="$(date +%s)"
    while true; do
        if ! n="$(own_mempool_txs "${color}")"; then
            echo "tx-firehose: no mempool snapshot, not waiting for ${color} txs" >&2
            return 0
        fi
        if (( n == 0 )); then
            break
        fi
        if (( $(date +%s) - started >= FIREHOSE_SETTLE_TIMEOUT )); then
            echo "tx-firehose: ${n} ${color} txs still pending after ${FIREHOSE_SETTLE_TIMEOUT}s, starting anyway" >&2
            return 0
        fi
        echo "tx-firehose: waiting for ${n} pending ${color} txs"
        sleep "${FIREHOSE_SETTLE_POLL}"
    done
    echo "tx-firehose: no ${color} txs pending, waited $(( $(date +%s) - started ))s"
}

while true; do
    # Known from FIREHOSE_COLOR or once a run has announced it.
    if [[ -s "${COLOR_FILE}" ]]; then
        wait_for_settle
    fi
    read -r index tps left <<< "$(current_phase)"
    echo "tx-firehose phases '${FIREHOSE_PHASES}' every ${CYCLE}s; now phase ${index}: ${tps} tps for ${left}s"

    # --tps is required, but the schedule sets the rate.
    set +e
    timeout "${FIREHOSE_HORIZON}" tx-firehose \
        --socket-path "${SOCKET}" \
        --testnet-magic "${NETWORK_MAGIC}" \
        --signing-key-file "${SIG_KEY}" \
        --tps "${PHASES[0]##*:}" \
        --tps-schedule "$(build_schedule)" \
        --schedule-start "${START}" \
        --fee "${FIREHOSE_FEE}" \
        --pad-bytes "${FIREHOSE_PAD_BYTES}" \
        "${COLOR_ARGS[@]}" \
        2>&1 | filter_output
    rc=${PIPESTATUS[0]}
    set -e

    # 124: the schedule ran out; start over with the next stretch. Anything
    # else: tx-firehose gave up early, typically because a rollback dropped its
    # pending txs and with them its UTxO.
    if (( rc != 124 )); then
        echo "tx-firehose exited (${rc}), restarting in ${FIREHOSE_RESTART_BACKOFF}s" >&2
        sleep "${FIREHOSE_RESTART_BACKOFF}"
    fi
done
