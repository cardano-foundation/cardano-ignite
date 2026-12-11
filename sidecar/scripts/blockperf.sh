#!/usr/bin/env bash
# ----------------------------------------------------------------------
# block-adoption collector - resolves short host names to IPs,
# determines the region and stores it in the DB.
# ----------------------------------------------------------------------

# ----------------------------------------------------------------------
# Helper: map a /24 network to a human-readable region
# ----------------------------------------------------------------------
get_region() {
    local ip=$1
    # Extract first 3 octets (for /24 network)
    local network_prefix=$(echo "$ip" | cut -d'.' -f1-3)
    case "$network_prefix" in
        "172.16.1")
            echo "North America"
            ;;
        "172.16.3")
            echo "Europe"
            ;;
        "172.16.4")
            echo "Asia"
            ;;
        *)
            echo "Unknown"
            ;;
    esac
}

# ----------------------------------------------------------------------
# Resolve a short host name (e.g. p1r1) to an IP address.
# Returns the IP on success, empty string on failure.
# ----------------------------------------------------------------------
resolve_ip() {
    local short_host=$1
    # Append the domain you use for DNS resolution
    local fqdn="${short_host}.example"

    # getent exits 0 whenever the A lookup succeeds.
    getent hosts "$fqdn" 2>/dev/null |
        awk '{print $1; exit}' || true
}

# ----------------------------------------------------------------------
# Global configuration
# ----------------------------------------------------------------------
set -euo pipefail
set -x

# PostgreSQL config
DB_HOST="${DB_HOST:-db.example}"
DB_SIDECAR_DATABASE="${DB_SIDECAR_DATABASE:-sidecar}"
DB_SIDECAR_USERNAME="${DB_SIDECAR_USERNAME:-sidecar}"

# Loki config
LOKI_URL="${LOKI_URL:-http://loki.example:3100/loki/api/v1/query_range}"
LOKI_LIMIT="${LOKI_LIMIT:-1000}"
LOKI_QUERY='{container_name=~"p[0-9]+(bp|r[0-9])?|(c[0-9]+)"} | json | data_kind=~"(TraceAddBlockEvent\\.)?(AddedToCurrentChain|SwitchedToAFork)"'

# Longest window collected in one cycle, in seconds
MAX_WINDOW="${MAX_WINDOW:-3600}"

# Genesis published by the synth, for the slot length
SHELLEY_GENESIS_JSON="${SHELLEY_GENESIS_JSON:-/opt/synth/pools/1/configs/shelley-genesis.json}"

# Simple logger
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2; }

# ----------------------------------------------------------------------
# Wait for the testnet to be initialized
# ----------------------------------------------------------------------
while [ ! -f /opt/synth/start_time.unix_epoch ]; do
    log "Waiting for initialization to complete..."
    sleep 1
done
SYSTEM_START_UNIX=$(cat /opt/synth/start_time.unix_epoch)

# The synth copies the genesis after it writes the start time
until SLOT_LENGTH=$(jq -er '.slotLength | numbers' "$SHELLEY_GENESIS_JSON" 2>/dev/null); do
    log "Waiting for the genesis..."
    sleep 1
done

# ----------------------------------------------------------------------
# Ensure the target table exists (now with a `region` column)
# ----------------------------------------------------------------------
psql -h "$DB_HOST" -U "$DB_SIDECAR_USERNAME" -d "$DB_SIDECAR_DATABASE" -c "
    CREATE TABLE IF NOT EXISTS block_adoption (
        host        TEXT    NOT NULL,
        region      TEXT    NOT NULL,
        timestamp   TIMESTAMP NOT NULL,
        blockNo     INTEGER NOT NULL,
        slotNo      INTEGER NOT NULL,
        forgedTime  TIMESTAMP NOT NULL,
        hash        TEXT    NOT NULL,
        delay       DOUBLE PRECISION NOT NULL,
        PRIMARY KEY (host, timestamp, hash)
    );
" >/dev/null

LOGS=$(mktemp)
PAGE=$(mktemp)
trap 'rm -f "$LOGS" "$PAGE"' EXIT

# Regions of the hosts resolved so far
declare -A REGIONS=()

# ----------------------------------------------------------------------
# Collect the block adoptions of one time window (nanoseconds).
# Fails when Loki or the database cannot be used.
# ----------------------------------------------------------------------
collect_window() {
    local start=$1
    local end=$2
    local page_start count last line host timestamp blockNo hash slotNo
    local ip region added_time_float forged_time delay_float status error

    # ------------------------------------------------------------------
    # Pull matching logs from Loki. Loki returns at most LOKI_LIMIT lines
    # per query and with many nodes one window can hold more, so page
    # forward through it. A page starts at the previous page's last
    # timestamp; the lines repeated there are dropped by ON CONFLICT below.
    # ------------------------------------------------------------------
    log "Querying Loki..."
    : > "$LOGS"
    page_start=$start
    while true; do
        curl -s --fail --connect-timeout 5 --max-time 60 -G \
            "$LOKI_URL" \
            --data-urlencode "query=$LOKI_QUERY" \
            --data-urlencode "start=$page_start" \
            --data-urlencode "end=$end" \
            --data-urlencode "limit=$LOKI_LIMIT" \
            --data-urlencode "direction=forward" > "$PAGE" || return 1
        # A line that does not have the expected shape is skipped
        jq -r '
                .data.result[]?.values[]? | try (
                    (.[1] | fromjson) as $log |
                    ($log.data.newSuffixSelectView // $log.data.newTipSelectView // {}) as $selectView |
                    ($log.data.newtip // "") as $newtip |
                    ($selectView.blockNo // $selectView.chainLength) as $blockNo |
                    ($selectView.slotNo // ($newtip | split("@")[1]? | tonumber?)) as $slotNo |
                    ($newtip | split("@")) as $tipParts |
                    ($tipParts[0] // null) as $hash |
                    select(
                        ($log.host != null) and
                        ($log.at != null) and
                        ($blockNo != null) and
                        ($slotNo != null) and
                        ($hash != null) and
                        ($hash != "")
                    ) |
                    [
                        $log.host,                   # short host name (e.g. p1r1)
                        $log.at,                     # timestamp string
                        ($blockNo | tostring),
                        $hash,
                        ($slotNo | tostring)
                    ] | @tsv
                ) catch empty
            ' "$PAGE" >> "$LOGS" || return 1

        count=$(jq '[.data.result[]?.values[]?] | length' "$PAGE") || return 1
        if (( count < LOKI_LIMIT )); then
            break
        fi
        # Nanosecond timestamps all have 19 digits, so the string max is the latest
        last=$(jq -r '[.data.result[]?.values[]?[0]] | max' "$PAGE") || return 1
        if (( last > page_start )); then
            page_start=$last
        else
            page_start=$(( page_start + 1 ))
        fi
        log "Page full ($count lines), continuing from $page_start"
    done

    # ------------------------------------------------------------------
    # Process each CSV line and insert into PostgreSQL
    # ------------------------------------------------------------------
    log "Processing $(wc -l < "$LOGS") records..."
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue   # skip empty lines

        # ------------------------------------------------------------------
        # Parse the CSV line produced by jq. The timestamp is ISO-8601.
        # ------------------------------------------------------------------
        IFS=$'\t' read -r host timestamp blockNo hash slotNo <<< "$line"

        if [[ -z "$host" || -z "$timestamp" || -z "$hash" || ! "$blockNo" =~ ^[0-9]+$ || ! "$slotNo" =~ ^[0-9]+$ ]] ||
            ! added_time_float=$(date -u -d "$timestamp" +%s.%3N 2>/dev/null); then
            log "WARN: Skipping malformed block adoption row: $line"
            continue
        fi
        timestamp="${timestamp%Z}+00"   # ensure UTC offset

        # ------------------------------------------------------------------
        # Resolve short host name to an IP address, once per host
        # ------------------------------------------------------------------
        region="${REGIONS[$host]:-}"
        if [[ -z "$region" ]]; then
            ip=$(resolve_ip "$host")
            if [[ -z "$ip" ]]; then
                log "WARN: Could not resolve IP for host '$host' - region set to 'Unknown'"
                region="Unknown"
            else
                region=$(get_region "$ip")
                REGIONS[$host]="$region"
            fi
        fi

        # ------------------------------------------------------------------
        # Compute forged time and delay
        # ------------------------------------------------------------------
        read -r forged_time delay_float < <(awk -v added="$added_time_float" -v start="$SYSTEM_START_UNIX" \
            -v slot="$slotNo" -v len="$SLOT_LENGTH" '
            BEGIN { forged = start + slot * len; printf "%.3f %.3f\n", forged, added - forged }
        ')

        # ------------------------------------------------------------------
        # Insert (or ignore on conflict)
        # ------------------------------------------------------------------
        status=0
        error=$(psql -v VERBOSITY=sqlstate -h "$DB_HOST" -U "$DB_SIDECAR_USERNAME" -d "$DB_SIDECAR_DATABASE" -c "
            INSERT INTO block_adoption
                (host, region, timestamp, blockNo, slotNo, forgedTime, hash, delay)
            VALUES
                ('$host', '$region', '$timestamp', $blockNo, $slotNo,
                 to_timestamp($forged_time), '$hash', $delay_float)
            ON CONFLICT (host, timestamp, hash) DO NOTHING;
        " 2>&1 >/dev/null) || status=$?
        if (( status == 1 )) && [[ "$error" =~ ^ERROR:\ +2[23] ]]; then
            # SQLSTATE class 22 and 23, the row itself is bad
            log "WARN: Skipping rejected block adoption row ($error): $line"
        elif (( status != 0 )); then
            log "WARN: Insert failed: $error"
            return 1
        fi
    done < "$LOGS"
}

# ----------------------------------------------------------------------
# Main collection loop
# ----------------------------------------------------------------------
# The first window starts 2 minutes back
PREV_END=$(date -d '1 minute ago' +%s)000000000
while true; do
    log "Starting data extraction cycle..."

    # ------------------------------------------------------------------
    # Time window in nanoseconds, up to now. It starts 60 s before the
    # previous window's end, as lines can reach Loki late, so a slow cycle
    # leaves no gap. A failed window is collected again in the next cycle,
    # up to MAX_WINDOW back.
    # ------------------------------------------------------------------
    END=$(date +%s)000000000
    START=$(( PREV_END - 60000000000 ))
    if (( END - START > MAX_WINDOW * 1000000000 )); then
        START=$(( END - MAX_WINDOW * 1000000000 ))
        log "WARN: Window limited to $MAX_WINDOW s, older block adoptions are dropped"
    fi

    if collect_window "$START" "$END"; then
        PREV_END=$END
    else
        log "WARN: Collection failed, retrying this window in the next cycle"
    fi

    log "Sleeping for 60 seconds..."
    sleep 60
done
