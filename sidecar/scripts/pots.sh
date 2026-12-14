#!/usr/bin/env bash

set -o errexit
set -o pipefail

SHELL="/bin/bash"
PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"

# Set default environment variables
DB_HOST="${DB_HOST:-db.example}"
DB_SIDECAR_DATABASE="${DB_SIDECAR_DATABASE:-sidecar}"
DB_SIDECAR_USERNAME="${DB_SIDECAR_USERNAME:-sidecar}"
DB_YACI_DATABASE="${DB_YACI_DATABASE:-yaci}"
DB_YACI_USERNAME="${DB_YACI_USERNAME:-yaci}"
DB_DBSYNC_DATABASE="${DB_DBSYNC_DATABASE:-dbsync}"
DB_DBSYNC_USERNAME="${DB_DBSYNC_USERNAME:-dbsync}"

# Build command aliases for PostgreSQL connections
SIDECAR_CMD="/usr/bin/psql --host ${DB_HOST} --dbname ${DB_SIDECAR_DATABASE} --user ${DB_SIDECAR_USERNAME}"
DBSYNC_CMD="/usr/bin/psql --host ${DB_HOST} --dbname ${DB_DBSYNC_DATABASE} --user ${DB_DBSYNC_USERNAME}"
YACI_CMD="/usr/bin/psql --host ${DB_HOST} --dbname ${DB_YACI_DATABASE} --user ${DB_YACI_USERNAME}"

# Check that a table exists in a PostgreSQL database
table_exists() {
    local db_cmd="$1"
    local table_name="$2"
    local exists

    exists=$($db_cmd -t -A -c "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = '$table_name');" 2>/dev/null || echo "")
    [[ "$exists" == "t" ]]
}

# Ensure the table exists in the sidecar database
create_table_sql="CREATE TABLE IF NOT EXISTS ada_pots (
    epoch_no integer,
    source text,
    fees numeric(38,0),
    treasury numeric(38,0),
    reserves numeric(38,0),
    PRIMARY KEY (epoch_no, source)
);"

${SIDECAR_CMD} -c "${create_table_sql}"

# Function to fetch and upsert data from a source
insert_data_from_source() {
    local source_name="$1"
    local query="$2"
    local db_cmd="$3"

    echo "[$(date)] Fetching data from $source_name..."
    set +e
    $db_cmd -t -A -F '|' -c "$query" | while IFS='|' read -r epoch fees treasury reserves; do
        # Skip empty or malformed lines
        if [[ -z "$epoch" || -z "$fees" ]]; then
            continue
        fi

        # Upsert into sidecar database
        $SIDECAR_CMD -c "INSERT INTO ada_pots (epoch_no, source, fees, treasury, reserves)
                         VALUES ($epoch, '$source_name', $fees, $treasury, $reserves)
                         ON CONFLICT (epoch_no, source) DO UPDATE SET
                             fees = EXCLUDED.fees,
                             treasury = EXCLUDED.treasury,
                             reserves = EXCLUDED.reserves;"
    done
    set -e
}

# Main loop: run every 60 seconds
while true; do
    echo "[$(date)] Starting import cycle..."

    # Insert data from DBSync, when it is running
    if table_exists "${DBSYNC_CMD}" "ada_pots"; then
        insert_data_from_source "dbsync" \
            "SELECT epoch_no, fees, treasury, reserves FROM ada_pots WHERE epoch_no > 0;" \
            "${DBSYNC_CMD}"
    fi

    # Insert data from Yaci, when it is running
    if table_exists "${YACI_CMD}" "adapot"; then
        insert_data_from_source "yaci" \
            "SELECT epoch, fees, treasury, reserves FROM adapot WHERE epoch > 0;" \
            "${YACI_CMD}"
    fi

    echo "[$(date)] Import cycle completed."

    # Wait for 60 seconds before next run
    sleep 60
done
