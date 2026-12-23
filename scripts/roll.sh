#!/usr/bin/env bash
# ----------------------------------------------------------------------
# roll - recreate a running testnet's cardano-node containers one at a
# time, so each picks up a rebuilt image (for example a new
# CARDANO_NODE_REF after 'make build') or changed compose/env settings,
# while the rest of the testnet keeps running.
#
# A recreated node keeps its data volume (chain database, start time,
# genesis) and its address, and resumes from its own database. Before the
# next node, the script waits until the recreated node has adopted a block
# beyond the tip it had before the restart, i.e. it follows the live
# chain again. Compose leaves a node with an unchanged image and config
# alone, so an interrupted roll can simply be re-run.
#
# Usage: roll.sh <testnet> [node ...]
#   Without nodes: every running node, relays first, then clients and tx
#   generators, then block producers (they miss their slots while down).
#   ROLL_PAUSE    seconds between nodes (default 30)
#   ROLL_TIMEOUT  seconds a node may take to adopt a new block (default 300)
# ----------------------------------------------------------------------

set -euo pipefail

TESTNET="${1:?Usage: $0 <testnet> [node ...]}"
shift
ROLL_PAUSE="${ROLL_PAUSE:-30}"
ROLL_TIMEOUT="${ROLL_TIMEOUT:-300}"
NETWORK_MAGIC=42

for v in ROLL_PAUSE ROLL_TIMEOUT; do
    if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then
        echo "Invalid ${v}: ${!v}, expected seconds as a number" >&2
        exit 1
    fi
done

cd "$(dirname "$0")/../testnets/${TESTNET}"
if [ ! -f .env.tmp ]; then
    echo "Testnet '${TESTNET}' is not running (no .env.tmp found)." >&2
    exit 1
fi

export testnet="${TESTNET}"
# As the Makefile sets it for 'make up': compose counts the platform as part
# of a container's config, so without it every node would look changed.
export DOCKER_DEFAULT_PLATFORM="${DOCKER_DEFAULT_PLATFORM:-linux/amd64}"
compose() {
    docker compose --env-file .env.tmp "$@"
}

now() {
    date -u +%H:%M:%S
}

# Node services (cardano-node via cmd.sh, which requires POOL_ID) and their
# TYPE; cmd.sh defaults TYPE to bprelay.
declare -A node_type
while read -r service type; do
    node_type["${service}"]="${type}"
done < <(compose --profile '*' config --format json 2>/dev/null |
    jq -r '.services | to_entries[] | select(.value.environment.POOL_ID != null)
           | "\(.key) \(.value.environment.TYPE // "bprelay")"')

declare -A running
while read -r service; do
    running["${service}"]=1
done < <(compose ps --services --status running)

if [ $# -gt 0 ]; then
    nodes=("$@")
    for n in "${nodes[@]}"; do
        if [ -z "${node_type[${n}]+set}" ]; then
            echo "'${n}' is not a cardano-node service of ${TESTNET}." >&2
            exit 1
        fi
        if [ -z "${running[${n}]+set}" ]; then
            echo "'${n}' is not running; roll only updates running nodes." >&2
            exit 1
        fi
    done
else
    nodes=()
    for rank in 1 2 3; do
        for n in $(printf '%s\n' "${!node_type[@]}" | sort -V); do
            [ -n "${running[${n}]+set}" ] || continue
            case "${node_type[${n}],,}" in
                relay|privaterelay) r=1 ;;
                bp|bprelay) r=3 ;;
                *) r=2 ;;
            esac
            [ "${r}" -eq "${rank}" ] && nodes+=("${n}")
        done
    done
fi
if [ ${#nodes[@]} -eq 0 ]; then
    echo "No running nodes to roll in ${TESTNET}." >&2
    exit 1
fi

tip() {
    docker exec "$1" cardano-cli ping -m "${NETWORK_MAGIC}" -j -q --mode tip 127.0.0.1:3001 2>/dev/null |
        jq -er '.blockNo' 2>/dev/null
}

# The image a container runs. Identical rebuilds can get a new image ID, so
# the summary also checksums the binary, once per image (it can be >1 GB).
image() {
    docker inspect -f '{{.Image}}' "$1" 2>/dev/null | sed 's/^sha256://' | cut -c1-12
}

echo "$(now) Rolling ${#nodes[@]} node(s) of ${TESTNET}: ${nodes[*]}"
echo "  pause ${ROLL_PAUSE}s between nodes, timeout ${ROLL_TIMEOUT}s per node"

rolled=0
for i in "${!nodes[@]}"; do
    n="${nodes[$i]}"
    before_id="$(compose ps -q "${n}")"
    before_image="$(image "${n}" || true)"
    ref="$(tip "${n}" || true)"

    if ! out="$(compose up --detach --no-deps --no-build "${n}" 2>&1)"; then
        echo "$(now) ${n}: docker compose up failed; stopping the roll." >&2
        printf '    %s\n' "${out//$'\n'/$'\n'    }" >&2
        exit 1
    fi
    if [ "$(compose ps -q "${n}")" = "${before_id}" ]; then
        echo "$(now) ${n}: unchanged, skipped"
        continue
    fi
    echo "$(now) ${n}: recreated (tip before: block ${ref:-unknown})"

    deadline=$(( $(date +%s) + ROLL_TIMEOUT ))
    while :; do
        t="$(tip "${n}" || true)"
        if [ -n "${t}" ] && [ "${t}" -gt "${ref:-0}" ]; then
            break
        fi
        if [ "$(date +%s)" -ge "${deadline}" ]; then
            echo "$(now) ${n}: no new block within ${ROLL_TIMEOUT}s (tip: ${t:-none}); stopping the roll." >&2
            echo "  Not rolled: ${nodes[*]:$((i + 1))}" >&2
            echo "  Last log lines of ${n}:" >&2
            docker logs --tail 20 "${n}" 2>&1 | sed 's/^/    /' >&2 || true
            exit 1
        fi
        sleep 5
    done
    echo "$(now) ${n}: following the chain (block ${t}), image ${before_image:-?} -> $(image "${n}" || echo '?')"
    rolled=$((rolled + 1))

    if [ $((i + 1)) -lt ${#nodes[@]} ] && [ "${ROLL_PAUSE}" -gt 0 ]; then
        sleep "${ROLL_PAUSE}"
    fi
done

echo "$(now) Done: ${rolled} of ${#nodes[@]} node(s) recreated."

# cardano-node built from source reports git rev 0000..., so the rev comes
# from the image's git-rev file. Clients and tx generators keep the first
# one on their volume (it covers /opt/cardano-node), so it is read elsewhere.
echo "Images now running:"
declare -A group rev member
for n in $(printf '%s\n' "${!node_type[@]}" | sort -V); do
    [ -n "${running[${n}]+set}" ] || continue
    img="$(image "${n}" || echo '?')"
    group["${img}"]+=" ${n}"
    [ -n "${member[${img}]:-}" ] || member["${img}"]="${n}"
    case "${node_type[${n}],,}" in
        client|txg) ;;
        *) [ -n "${rev[${img}]:-}" ] ||
               rev["${img}"]="$(docker exec "${n}" cat /opt/cardano-node/git-rev 2>/dev/null | cut -c1-12 || true)" ;;
    esac
done
for img in "${!group[@]}"; do
    sum="$(docker exec "${member[${img}]}" sha256sum /usr/local/bin/cardano-node 2>/dev/null | cut -c1-12 || true)"
    echo "  ${img} (rev ${rev[${img}]:-?}, cardano-node ${sum:-?}):${group[${img}]}"
done
