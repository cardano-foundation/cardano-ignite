#!/usr/bin/env bash

set -o errexit
set -o pipefail

SHELL="/bin/bash"
PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"

DB_DBSYNC_DATABASE="${DB_DBSYNC_DATABASE:-dbsync}"
DB_DBSYNC_PASSWORD="${DB_DBSYNC_PASSWORD:-dbsync}"
DB_DBSYNC_USERNAME="${DB_DBSYNC_USERNAME:-dbsync}"
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-5432}"

psql_dbsync() {
    psql \
        --host "${DB_HOST}" \
        --port "${DB_PORT}" \
        --dbname "${DB_DBSYNC_DATABASE}" \
        --user "${DB_DBSYNC_USERNAME}" \
        --set ON_ERROR_STOP=1 \
        "$@"
}

# Initialize array for WHERE clause conditions
conditions=()

# Extract addresses from .addr.info files
for file in /opt/cardano-node/utxos/keys/delegated.*.addr.info; do
    addr=$(jq -r '.address' "$file")
    if [[ -n "$addr" && "$addr" != "null" ]]; then
        conditions+=("tx_out.address = '$addr'")
    fi
done

# Check if any valid addresses were found
if [[ ${#conditions[@]} -eq 0 ]]; then
    echo "Error: No valid addresses found in the .addr.info files." >&2
    exit 1
fi

# Build WHERE clause
where_clause=""
for i in "${!conditions[@]}"; do
    if [[ $i -gt 0 ]]; then
        where_clause+=" OR "
    fi
    where_clause+="${conditions[i]}"
done

# Wait until tx_out relation exists
echo "Waiting for db-sync to create tx_out..."
until [[ "$(psql_dbsync --tuples-only --no-align --command="SELECT to_regclass('tx_out') IS NOT NULL;" 2>/dev/null)" == "t" ]]; do
    sleep 3
done

canary_functions() {
    cat <<EOF
-- One row per canary transaction: one that spends from a canary address and
-- carries the canary metadata under label 1, with a numeric slot and sequence
-- number, so a malformed canary on chain does not break every function
CREATE OR REPLACE FUNCTION get_canary_txs()
RETURNS TABLE(
    tx_id BIGINT,
    address VARCHAR,
    "time" TIMESTAMP,
    slot_no BIGINT,
    submit_slot BIGINT,
    sequence_no BIGINT,
    "json" JSONB
) AS \$\$
    SELECT DISTINCT ON (tx.id)
        tx.id,
        tx_out.address::VARCHAR,
        b."time",
        b.slot_no::BIGINT,
        (tm.json->>'absolute_slot')::BIGINT,
        (tm.json->>'sequence_no')::BIGINT,
        tm."json"
    FROM tx_out
    INNER JOIN tx_in ON tx_in.tx_out_id = tx_out.tx_id AND tx_in.tx_out_index = tx_out.index
    INNER JOIN tx ON tx.id = tx_in.tx_in_id
    INNER JOIN block b ON tx.block_id = b.id
    INNER JOIN tx_metadata tm ON tm.tx_id = tx.id AND tm.key = 1
    WHERE ( $where_clause )
        AND tm.json->>'absolute_slot' ~ '^[0-9]+\$'
        AND tm.json->>'sequence_no' ~ '^[0-9]+\$'
    ORDER BY tx.id
\$\$ LANGUAGE SQL STABLE;
CREATE OR REPLACE FUNCTION get_canary_delay()
RETURNS TABLE(
    "time" TIMESTAMP,
    delay INT,
    "json" JSONB,
    avg_delay NUMERIC
) AS \$\$
    SELECT
        c."time",
        (c.slot_no - c.submit_slot)::INT AS delay,
        c."json",
        ROUND(AVG(c.slot_no - c.submit_slot) OVER (ORDER BY c."time", c.tx_id ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 1) AS avg_delay
    FROM get_canary_txs() c
    ORDER BY c."time", c.tx_id;
\$\$ LANGUAGE SQL;
-- Percentage of canaries included within 2 blocks: the blocks after the submit
-- slot up to and including the one that holds the canary. A block forged in the
-- submit slot cannot hold it. NULL when the range holds no canary.
CREATE OR REPLACE FUNCTION get_canary_percentage(start_time TIMESTAMP, end_time TIMESTAMP)
RETURNS NUMERIC AS \$\$
    SELECT 100.0 * COUNT(*) FILTER (WHERE d.block_delay <= 2) / NULLIF(COUNT(*), 0)
    FROM (
        SELECT
            (SELECT COUNT(*) FROM block b WHERE b.slot_no > c.submit_slot AND b.slot_no <= c.slot_no) AS block_delay
        FROM get_canary_txs() c
        WHERE c."time" >= start_time AND c."time" <= end_time
    ) d;
\$\$ LANGUAGE SQL;
-- Sequence numbers missing below each canary address's highest included one.
-- A canary lost after the last included one is not counted.
CREATE OR REPLACE FUNCTION get_canary_loss()
RETURNS BIGINT AS \$\$
    SELECT SUM((max_seq + 1) - count_seq)::BIGINT AS total_missing
    FROM (
        SELECT
            address,
            MAX(sequence_no) AS max_seq,
            COUNT(DISTINCT sequence_no) AS count_seq
        FROM get_canary_txs()
        GROUP BY address
    ) AS per_address;
\$\$ LANGUAGE SQL;
EOF
}

# Send the SQL functions to PostgreSQL
for attempt in $(seq 1 20); do
    if canary_functions | psql_dbsync --quiet; then
        echo "Canary SQL functions created."
        exit 0
    fi
    echo "Creating the canary SQL functions failed (attempt ${attempt}), retrying in 15 seconds..." >&2
    sleep 15
done

echo "Error: Unable to create the canary SQL functions, giving up." >&2
exit 1
