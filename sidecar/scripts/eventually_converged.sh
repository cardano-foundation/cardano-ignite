#!/usr/bin/env bash

set -o errexit
set -o pipefail

SHELL="/bin/bash"
PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"

# Environment variables
POOLS="${POOLS:-}"
PORT="${PORT:-3001}"
PING_TIMEOUT="${PING_TIMEOUT:-10}"

verify_environment_variables() {
    if [ -z "${POOLS}" ]; then
        echo "POOLS not defined, exiting..."
        sleep 60
        exit 1
    fi
}

pool_host() {
    if [ "${TOPOLOGY,,}" = "fancy" ]; then
        echo "p${1}bp.example"
    else
        echo "p${1}.example"
    fi
}

# Query the tip of every pool. Sets state and message.
validate_block_hash() {
    local i hash block slot hashes
    local pids=() failed=() entries=()

    rm -f "${temp_dir}"/hash_*

    # Fetch hashes in parallel
    for i in $(seq 1 "${POOLS}"); do
        (
            timeout "${PING_TIMEOUT}" cardano-cli ping -j --network-magic 42 --mode tip --quiet -c1 "$(pool_host "${i}"):${PORT}" |
                jq -er 'select(.hash != null and .blockNo != null and .slotNo != null) | "\(.hash) \(.blockNo) \(.slotNo)"' >"${temp_dir}/hash_${i}"
        ) &
        pids+=($!)
    done

    # Wait for all processes
    for i in $(seq 1 "${POOLS}"); do
        if ! wait "${pids[$((i - 1))]}"; then
            failed+=("${i}")
        fi
    done

    if [ "${#failed[@]}" -gt 0 ]; then
        state="unreachable"
        for i in "${failed[@]}"; do
            entries+=("{\"status\":\"unreachable\",\"pool_id\":\"${i}\"}")
        done
    else
        for i in $(seq 1 "${POOLS}"); do
            read -r hash block slot <"${temp_dir}/hash_${i}"
            entries+=("{\"status\":\"diverged\",\"hash\":\"${hash}\",\"block\":\"${block}\",\"slot\":\"${slot}\",\"pool_id\":\"${i}\"}")
        done
        hashes=$(cut -d' ' -f1 "${temp_dir}"/hash_* | sort -u)

        # The pools must agree on a tip that none had in the first complete sample
        if [ -z "${first_hashes}" ]; then
            first_hashes="${hashes}"
        fi

        if [ "$(wc -l <<<"${hashes}")" -ne 1 ]; then
            state="diverged"
        elif grep -qxF "${hash}" <<<"${first_hashes}"; then
            state="stalled"
            entries=("{\"status\":\"stalled\",\"hash\":\"${hash}\",\"block\":\"${block}\",\"slot\":\"${slot}\"}")
        else
            state="synced"
            entries=("{\"status\":\"synced\",\"hash\":\"${hash}\",\"block\":\"${block}\",\"slot\":\"${slot}\"}")
        fi
    fi

    message="[$(IFS=,; echo "${entries[*]}")]"
}

# Establish run order
main() {
    local attempt=0 sampled

    verify_environment_variables
    temp_dir=$(mktemp -d)
    trap 'rm -rf "${temp_dir}"' EXIT
    first_hashes=""

    # 100 attempts for every pool to answer, then 100 more for a new tip
    while [ "${attempt}" -lt 100 ]; do
        attempt=$((attempt + 1))
        sampled="${first_hashes}"
        validate_block_hash
        if [ "${state}" = "synced" ]; then
            echo "${message}"
            exit 0
        fi
        if [ -z "${sampled}" ] && [ -n "${first_hashes}" ]; then
            attempt=0
        fi
        sleep 2
    done

    echo "${message}"
    exit 1
}

main
