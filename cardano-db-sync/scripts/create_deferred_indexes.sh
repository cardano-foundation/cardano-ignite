#!/usr/bin/env bash

# Create the indexes on reward, epoch_stake and tx_in that the image build moves
# out of db-sync's migration-4-0003. Near the tip db-sync adds unique constraints
# to reward and epoch_stake, and on a fresh testnet it holds their locks in an
# open transaction while it waits for that script, so the script would hang it.
# Here they wait until db-sync has committed the constraints.

set -o errexit
set -o pipefail

SHELL="/bin/bash"
PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"

DB_DBSYNC_DATABASE="${DB_DBSYNC_DATABASE:-dbsync}"
DB_DBSYNC_USERNAME="${DB_DBSYNC_USERNAME:-dbsync}"
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-5432}"
INDEXES_SQL="/usr/local/src/cardano-db-sync/deferred-indexes.sql"

psql_dbsync() {
    psql \
        --host "${DB_HOST}" \
        --port "${DB_PORT}" \
        --dbname "${DB_DBSYNC_DATABASE}" \
        --user "${DB_DBSYNC_USERNAME}" \
        --set ON_ERROR_STOP=1 \
        "$@"
}

INDEXES="$(grep -oE 'idx_[a-z_]+' "${INDEXES_SQL}" | paste -sd ' ')"

# Print the indexes that do not exist yet. to_regclass takes no lock, unlike
# CREATE INDEX IF NOT EXISTS, which locks the table before it looks.
missing_indexes() {
    psql_dbsync --tuples-only --no-align --command="SELECT name FROM unnest(string_to_array('${INDEXES}', ' ')) AS name WHERE to_regclass(name) IS NULL;"
}

if missing=$(missing_indexes 2>/dev/null) && [[ -z "${missing}" ]]; then
    echo "Indexes in place: ${INDEXES}."
    exit 0
fi

echo "Waiting for db-sync to add its unique constraints to reward and epoch_stake..."
until [[ "$(psql_dbsync --tuples-only --no-align --command="SELECT COUNT(*) FROM pg_constraint WHERE conname IN ('unique_reward', 'unique_epoch_stake');" 2>/dev/null)" == "2" ]]; do
    sleep 10
done

# Retry until they exist: db-sync can hold its locks for long while it catches up
attempt=0
while true; do
    attempt=$((attempt + 1))
    if missing=$(missing_indexes 2>/dev/null); then
        if [[ -z "${missing}" ]]; then
            echo "Indexes in place: ${INDEXES}."
            exit 0
        fi
        # Give way to db-sync's inserts rather than wait in front of them
        if error=$({
            echo "SET lock_timeout = '10s'; SET client_min_messages = warning;"
            for index in ${missing}; do
                grep "^CREATE INDEX IF NOT EXISTS ${index} " "${INDEXES_SQL}"
            done
        } | psql_dbsync --quiet 2>&1 >/dev/null); then
            continue
        fi
    else
        error="the database did not answer"
    fi
    # Log the first failure and then every 20th, about every 8 minutes
    if ((attempt == 1 || attempt % 20 == 0)); then
        echo "Creating the indexes failed (attempt ${attempt}): ${error##*$'\n'}" >&2
    fi
    sleep 15
done
