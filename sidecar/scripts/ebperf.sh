#!/usr/bin/env bash
# ----------------------------------------------------------------------
# Endorser-block (Leios EB) performance collector - the EB analogue of
# blockperf.sh. Reads node traces from Loki (ns=Forge.Loop.*,
# LeiosFetch.Client.* and LeiosNotify.Remote.Receive.BlockAnnouncement) and
# stores four metrics:
#
#   eb_adoption      per-node EB propagation delay.
#                    Forge.Loop.ForgedEndorserBlock on the producer,
#                    LeiosFetch.Client.BlockAcquired on every other node;
#                    delay = seen_at - (SYSTEM_START + ebSlot). Stored with the
#                    kinds LeiosBlockForged and LeiosBlockAcquired, as the
#                    node named them before rc-2026w50.
#                    (An EB's slot IS its production slot, so forge time is
#                    deterministic from the slot - same trick as blockperf.)
#
#   eb_certification forge->quorum latency, from Forge.Loop.ForgedBlock with a
#                    certifiedEndorserBlock: latency_slots = atSlot - ebSlot,
#                    the EB's slot taken from eb_adoption.
#
#   eb_body_hits     per-node EB tx availability, from
#                    LeiosFetch.Client.BlockTxSources: of the
#                    EB's txs, how many were already in the local mempool and
#                    how many had to be fetched. The forger logs one too
#                    (always a full hit); join eb_adoption to exclude it.
#
#   eb_announcement  per-node EB announcement delay: the first
#                    MsgLeiosBlockAnnouncement (the announcing RB header) a node
#                    receives; delay = seen_at - (SYSTEM_START + ebSlot). Needs
#                    LeiosNotify.Remote at Debug. The forger receives none.
#
# On non-Leios testnets no Leios EB traces exist, so this idles harmlessly.
# ----------------------------------------------------------------------

# Map a /24 network to a region (same scheme as blockperf.sh).
get_region() {
    local ip=$1
    local network_prefix
    network_prefix=$(echo "$ip" | cut -d'.' -f1-3)
    case "$network_prefix" in
        "172.16.1") echo "North America" ;;
        "172.16.3") echo "Europe" ;;
        "172.16.4") echo "Asia" ;;
        *)          echo "Unknown" ;;
    esac
}

# Resolve a short host name (e.g. p1bp) to an IP. getent exits 0 whenever
# the A lookup succeeds, unlike `host` (see blockperf.sh).
resolve_ip() {
    local short_host=$1
    getent hosts "${short_host}.example" 2>/dev/null | awk '{print $1; exit}' || true
}

# NOTE: deliberately no `errexit` - this is a long-running collector and a
# transient Loki/psql failure must not kill it.
set -uo pipefail

DB_HOST="${DB_HOST:-db.example}"
DB_SIDECAR_DATABASE="${DB_SIDECAR_DATABASE:-sidecar}"
DB_SIDECAR_USERNAME="${DB_SIDECAR_USERNAME:-sidecar}"

LOKI_URL="${LOKI_URL:-http://loki.example:3100/loki/api/v1/query_range}"
# bp + relays + clients. `| json` exposes nested data.kind as label data_kind
# (same mechanism blockperf.sh relies on).
# The `|~` line filter lets Loki drop non-matching lines before the expensive
# `| json` parse stage.
LOKI_QUERY='{container_name=~"p[0-9]+(bp|r[0-9])?|(c[0-9]+)"} |~ "TraceForgedEndorserBlock|certifiedEndorserBlock|BlockAcquired|BlockTxSources|MsgLeiosBlockAnnouncement" | json | data_kind=~"TraceForgedEndorserBlock|BlockAcquired|BlockTxSources" or (data_kind="TraceForgedBlock" and data_certifiedEndorserBlock!="") or (data_kind="Recv" and data_msg_kind="MsgLeiosBlockAnnouncement")'
# Lines per query. Loki fails a result over its 4 MiB gRPC message limit (a
# 504 after 60s), and these lines are ~1.1 KB, so keep this well below 3500.
LOKI_LIMIT="${LOKI_LIMIT:-2000}"
# How far back collection reaches, in seconds: the first window after a
# (re)start begins this far back, and a window that cannot be collected is cut
# to this length. Raise it for a one-off backfill.
MAX_WINDOW="${MAX_WINDOW:-3600}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2; }

# Wait for the testnet to be initialized
while [ ! -f /opt/synth/start_time.unix_epoch ]; do
    log "Waiting for initialization to complete..."
    sleep 1
done
SYSTEM_START_UNIX=$(cat /opt/synth/start_time.unix_epoch)

# ISO-8601 (Loki) timestamp -> float unix epoch with ms precision, empty when
# it does not parse. date reads the fraction, so .25 is 250 ms.
ts_to_epoch() {
    date -u -d "$1" +%s.%3N 2>/dev/null || true
}

# Cache host->region so we DNS-resolve each host only once. Returns via the
# REGION variable (a command substitution would run in a subshell and lose
# the cache writes). Failed lookups are not cached and retry on the next row.
declare -A REGION_CACHE
region_for() {
    local h="$1"
    if [[ -z "${REGION_CACHE[$h]:-}" ]]; then
        local ip
        ip=$(resolve_ip "$h")
        if [[ -z "$ip" ]]; then REGION="Unknown"; return; fi
        REGION_CACHE[$h]=$(get_region "$ip")
    fi
    REGION="${REGION_CACHE[$h]}"
}

# A row is stored only with a plain host name, a hex hash and unsigned
# numbers, so that one odd line cannot break the batch insert.
row_ok() {
    local host=$1 hash=$2 n
    shift 2
    [[ "$host" =~ ^[A-Za-z0-9_.-]+$ && "$hash" =~ ^[0-9a-fA-F]+$ ]] || return 1
    for n in "$@"; do
        [[ "$n" =~ ^[0-9]+$ ]] || return 1
    done
}

# Run one batch INSERT. A batch the database rejects for its data (SQLSTATE
# class 22 or 23) is logged and dropped, as retrying would not help. Fails
# when the database cannot be used, so that the window is collected again.
# The SQL goes in on stdin: a full batch is larger than the 128 KiB the
# kernel allows a single argument.
insert_batch() {
    local table=$1 rows=$2 sql=$3 status=0 error
    error=$(psql -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -h "$DB_HOST" -U "$DB_SIDECAR_USERNAME" \
        -d "$DB_SIDECAR_DATABASE" 2>&1 >/dev/null <<< "$sql") || status=$?
    if (( status == 0 )); then
        return 0
    elif (( status == 3 )) && [[ "$error" =~ ^ERROR:\ +2[23] ]]; then
        log "WARN: $table: skipping $rows rows the database rejected ($error)"
        return 0
    fi
    log "WARN: $table: insert of $rows rows failed: $error"
    return 1
}

# ----------------------------------------------------------------------
# Tables
# ----------------------------------------------------------------------
until psql -h "$DB_HOST" -U "$DB_SIDECAR_USERNAME" -d "$DB_SIDECAR_DATABASE" -c "
    CREATE TABLE IF NOT EXISTS eb_adoption (
        host        TEXT NOT NULL,
        region      TEXT NOT NULL,
        ts          TIMESTAMP NOT NULL,
        eb_slot     BIGINT NOT NULL,
        eb_hash     TEXT NOT NULL,
        kind        TEXT NOT NULL,
        forged_time TIMESTAMP NOT NULL,
        delay       DOUBLE PRECISION NOT NULL,
        PRIMARY KEY (host, eb_hash)
    );
    CREATE TABLE IF NOT EXISTS eb_certification (
        host          TEXT NOT NULL,
        region        TEXT NOT NULL,
        ts            TIMESTAMP NOT NULL,
        eb_slot       BIGINT NOT NULL,
        at_slot       BIGINT NOT NULL,
        eb_hash       TEXT NOT NULL,
        latency_slots BIGINT NOT NULL,
        PRIMARY KEY (host, eb_hash)
    );
    CREATE TABLE IF NOT EXISTS eb_body_hits (
        host         TEXT NOT NULL,
        region       TEXT NOT NULL,
        ts           TIMESTAMP NOT NULL,
        eb_slot      BIGINT NOT NULL,
        eb_hash      TEXT NOT NULL,
        txs_in_eb    INTEGER NOT NULL,
        mempool_hits INTEGER NOT NULL,
        missed_both  INTEGER NOT NULL,
        PRIMARY KEY (host, eb_hash)
    );
    CREATE TABLE IF NOT EXISTS eb_announcement (
        host        TEXT NOT NULL,
        region      TEXT NOT NULL,
        ts          TIMESTAMP NOT NULL,
        eb_slot     BIGINT NOT NULL,
        eb_hash     TEXT NOT NULL,
        delay       DOUBLE PRECISION NOT NULL,
        PRIMARY KEY (host, eb_hash)
    );
" >/dev/null 2>&1; do
    log "Waiting for postgres to create EB tables..."
    sleep 5
done

# ----------------------------------------------------------------------
# Main collection loop. Each window starts where the previous one left off
# (with a 30s lap for late log shipping) instead of a fixed 2 minutes back.
# Results are fetched oldest-first; when a burst saturates LOKI_LIMIT the
# window is advanced only to the last fetched event, and the remainder is
# drained in back-to-back cycles instead of silently dropped. A window whose
# Loki query or inserts fail is collected again in the next cycle, up to
# MAX_WINDOW back. Rows already stored are skipped, so the first window can
# reach MAX_WINDOW back and fill the gap left by a restart.
# ----------------------------------------------------------------------
RAW=$(mktemp)
ADOPT=$(mktemp)
CERT=$(mktemp)
HITS=$(mktemp)
ANN=$(mktemp)
trap 'rm -f "$RAW" "$ADOPT" "$CERT" "$HITS" "$ANN"' EXIT

WINDOW_START=$(( $(date +%s) - MAX_WINDOW ))
while true; do
    log "Starting EB perf cycle..."
    NOW=$(date +%s)
    if (( NOW - WINDOW_START > MAX_WINDOW )); then
        WINDOW_START=$(( NOW - MAX_WINDOW ))
        log "WARN: Window limited to $MAX_WINDOW s, older EB events are dropped"
    fi
    START="${WINDOW_START}000000000"
    END="${NOW}000000000"

    if ! curl -s --fail --connect-timeout 5 --max-time 60 -G "$LOKI_URL" \
        --data-urlencode "query=$LOKI_QUERY" \
        --data-urlencode "start=$START" \
        --data-urlencode "end=$END" \
        --data-urlencode "direction=forward" \
        --data-urlencode "limit=$LOKI_LIMIT" > "$RAW" ||
        ! FETCHED=$(jq '[.data.result[]?.values[]?] | length' "$RAW" 2>/dev/null); then
        log "WARN: Loki query failed; retrying this window next cycle"
        sleep 60; continue
    fi

    NEXT_START=$(( NOW - 30 ))
    DRAINING=0
    if [[ "$FETCHED" -ge "$LOKI_LIMIT" ]]; then
        LAST_SEC=$(jq -r '[.data.result[]?.values[]?[0]] | max | .[0:10]' "$RAW" 2>/dev/null)
        NEXT_START=$WINDOW_START
        [[ "$LAST_SEC" =~ ^[0-9]+$ ]] && NEXT_START="$LAST_SEC"
        (( NEXT_START > WINDOW_START )) && DRAINING=1
        log "WARN: Loki result hit limit=$LOKI_LIMIT; draining backlog from $NEXT_START"
    fi
    STORED=1

    # ---- eb_adoption : ForgedEndorserBlock (producer) + BlockAcquired (others) ----
    jq -r '
        .data.result[]?.values[]? | try (
            (.[1] | fromjson) as $log |
            ({"TraceForgedEndorserBlock": "LeiosBlockForged",
              "BlockAcquired": "LeiosBlockAcquired"}[$log.data.kind]) as $kind |
            ($log.data.ebHash // $log.data.endorserBlock.hash) as $ebHash |
            select(
                ($kind != null) and
                ($log.host != null) and ($log.at != null) and
                ($ebHash != null) and ($log.data.slot != null)
            ) |
            [ $log.host, $log.at, ($log.data.slot|tostring), $ebHash, $kind ] | @tsv
        ) catch empty
    ' "$RAW" 2>/dev/null > "$ADOPT" || true

    ADOPT_ROWS=()
    while IFS=$'\t' read -r host at eb_slot eb_hash kind; do
        row_ok "$host" "$eb_hash" "$eb_slot" || continue
        seen=$(ts_to_epoch "$at"); [[ -z "$seen" ]] && continue
        region_for "$host"
        forged=$(( SYSTEM_START_UNIX + eb_slot ))
        delay=$(awk -v a="$seen" -v f="$forged" 'BEGIN { printf "%.3f\n", a - f }')
        ts_norm="${at%Z}+00"
        ADOPT_ROWS+=("('$host', '$REGION', '$ts_norm', $eb_slot, '$eb_hash', '$kind', to_timestamp($forged), $delay)")
    done < "$ADOPT"

    if [[ ${#ADOPT_ROWS[@]} -gt 0 ]]; then
        printf -v ADOPT_SQL '%s,' "${ADOPT_ROWS[@]}"
        insert_batch eb_adoption "${#ADOPT_ROWS[@]}" "
            INSERT INTO eb_adoption (host, region, ts, eb_slot, eb_hash, kind, forged_time, delay)
            VALUES ${ADOPT_SQL%,}
            ON CONFLICT (host, eb_hash) DO NOTHING;
        " || STORED=0
    fi

    # ---- eb_certification : ForgedBlock certifying an EB (atSlot - ebSlot) ----
    jq -r '
        .data.result[]?.values[]? | try (
            (.[1] | fromjson) as $log |
            select(
                ($log.data.kind) == "TraceForgedBlock" and
                ($log.host != null) and ($log.at != null) and
                ($log.data.certifiedEndorserBlock != null) and ($log.data.slot != null)
            ) |
            [ $log.host, $log.at, ($log.data.slot|tostring), $log.data.certifiedEndorserBlock ] | @tsv
        ) catch empty
    ' "$RAW" 2>/dev/null > "$CERT" || true

    CERT_ROWS=()
    while IFS=$'\t' read -r host at at_slot eb_hash; do
        row_ok "$host" "$eb_hash" "$at_slot" || continue
        [[ -n "$(ts_to_epoch "$at")" ]] || continue
        region_for "$host"
        ts_norm="${at%Z}+00"
        CERT_ROWS+=("('$host', '$REGION', '$ts_norm'::timestamp, $at_slot, '$eb_hash')")
    done < "$CERT"

    # The trace names only the EB's hash: its slot comes from eb_adoption, which
    # holds the EB from its forging, slots before any certificate, and is
    # stored first. A certificate whose EB is not there is dropped.
    if [[ ${#CERT_ROWS[@]} -gt 0 ]]; then
        printf -v CERT_SQL '%s,' "${CERT_ROWS[@]}"
        insert_batch eb_certification "${#CERT_ROWS[@]}" "
            INSERT INTO eb_certification (host, region, ts, eb_slot, at_slot, eb_hash, latency_slots)
            SELECT v.host, v.region, v.ts, a.eb_slot, v.at_slot, v.eb_hash, v.at_slot - a.eb_slot
            FROM (VALUES ${CERT_SQL%,}) AS v(host, region, ts, at_slot, eb_hash)
            CROSS JOIN LATERAL (
                SELECT eb_slot FROM eb_adoption WHERE eb_hash = v.eb_hash LIMIT 1
            ) AS a
            ON CONFLICT (host, eb_hash) DO NOTHING;
        " || STORED=0
    fi

    # ---- eb_body_hits : BlockTxSources (mempool hits / fetched txs per EB) ----
    jq -r '
        .data.result[]?.values[]? | try (
            (.[1] | fromjson) as $log |
            select(
                ($log.data.kind) == "BlockTxSources" and
                ($log.host != null) and ($log.at != null) and
                ($log.data.ebHash != null) and ($log.data.slot != null) and
                ($log.data.txCache.txsInEb != null) and ($log.data.mempool != null) and
                ($log.data.remaining != null)
            ) |
            [ $log.host, $log.at, ($log.data.slot|tostring), $log.data.ebHash,
              ($log.data.txCache.txsInEb|tostring), ($log.data.mempool|tostring),
              ($log.data.remaining|tostring) ] | @tsv
        ) catch empty
    ' "$RAW" 2>/dev/null > "$HITS" || true

    HITS_ROWS=()
    while IFS=$'\t' read -r host at eb_slot eb_hash txs_in_eb mempool_hits missed_both; do
        row_ok "$host" "$eb_hash" "$eb_slot" "$txs_in_eb" "$mempool_hits" "$missed_both" || continue
        [[ -n "$(ts_to_epoch "$at")" ]] || continue
        region_for "$host"
        ts_norm="${at%Z}+00"
        HITS_ROWS+=("('$host', '$REGION', '$ts_norm', $eb_slot, '$eb_hash', $txs_in_eb, $mempool_hits, $missed_both)")
    done < "$HITS"

    if [[ ${#HITS_ROWS[@]} -gt 0 ]]; then
        printf -v HITS_SQL '%s,' "${HITS_ROWS[@]}"
        insert_batch eb_body_hits "${#HITS_ROWS[@]}" "
            INSERT INTO eb_body_hits (host, region, ts, eb_slot, eb_hash, txs_in_eb, mempool_hits, missed_both)
            VALUES ${HITS_SQL%,}
            ON CONFLICT (host, eb_hash) DO NOTHING;
        " || STORED=0
    fi

    # ---- eb_announcement : first MsgLeiosBlockAnnouncement received per node ----
    jq -r '
        .data.result[]?.values[]? | try (
            (.[1] | fromjson) as $log |
            select(
                ($log.data.kind) == "Recv" and
                ($log.data.msg.kind) == "MsgLeiosBlockAnnouncement" and
                ($log.host != null) and ($log.at != null) and
                ($log.data.msg.ebHash != null) and ($log.data.msg.ebSlot != null)
            ) |
            [ $log.host, $log.at, ($log.data.msg.ebSlot|tostring), $log.data.msg.ebHash ] | @tsv
        ) catch empty
    ' "$RAW" 2>/dev/null > "$ANN" || true

    ANN_ROWS=()
    while IFS=$'\t' read -r host at eb_slot eb_hash; do
        row_ok "$host" "$eb_hash" "$eb_slot" || continue
        seen=$(ts_to_epoch "$at"); [[ -z "$seen" ]] && continue
        region_for "$host"
        delay=$(awk -v a="$seen" -v f="$(( SYSTEM_START_UNIX + eb_slot ))" 'BEGIN { printf "%.3f\n", a - f }')
        ts_norm="${at%Z}+00"
        ANN_ROWS+=("('$host', '$REGION', '$ts_norm'::timestamp, $eb_slot, '$eb_hash', $delay)")
    done < "$ANN"

    # A node hears each announcement from every upstream peer: keep the first,
    # within this batch (DISTINCT ON) and across cycles (LEAST on conflict).
    if [[ ${#ANN_ROWS[@]} -gt 0 ]]; then
        printf -v ANN_SQL '%s,' "${ANN_ROWS[@]}"
        insert_batch eb_announcement "${#ANN_ROWS[@]}" "
            INSERT INTO eb_announcement (host, region, ts, eb_slot, eb_hash, delay)
            SELECT DISTINCT ON (host, eb_hash) host, region, ts, eb_slot, eb_hash, delay
            FROM (VALUES ${ANN_SQL%,}) AS v(host, region, ts, eb_slot, eb_hash, delay)
            ORDER BY host, eb_hash, delay
            ON CONFLICT (host, eb_hash) DO UPDATE
                SET ts = LEAST(eb_announcement.ts, EXCLUDED.ts),
                    delay = LEAST(eb_announcement.delay, EXCLUDED.delay);
        " || STORED=0
    fi

    if (( STORED )); then
        WINDOW_START=$NEXT_START
        if (( DRAINING )); then
            log "EB perf cycle done; backlog left, continuing"
            continue
        fi
    else
        log "WARN: Not every batch was stored; retrying this window next cycle"
    fi
    log "EB perf cycle done; sleeping 60s..."
    sleep 60
done
