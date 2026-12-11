#!/usr/bin/env bash
# Checks for mistakes that still parse: image tags that differ from
# VERSION.md, CPU limits that never reach a service and downloads without
# curl --fail.
# Usage: check_testnets.sh [docker-compose.yaml...]   (default: every testnet)

set -euo pipefail

cd "$(dirname "$0")/.."

failed=0
fail() {
    echo "FAIL ($1): $2"
    failed=1
}

if [ "$#" -gt 0 ]; then
    compose_files=("$@")
else
    mapfile -t compose_files < <(git ls-files 'testnets/*/docker-compose.yaml')
fi

# Image repository -> its name in VERSION.md
declare -A pinned_images=(
    [coredns/coredns]="CoreDNS"
    [grafana/grafana]="Grafana"
    [grafana/loki]="Loki"
    [jaegertracing/jaeger]="Jaeger"
    [prom/prometheus]="Prometheus"
    [quay.io/prometheus/blackbox-exporter]="Blackbox Exporter"
)

# Version of a VERSION.md row, the text of its first link
version_of() {
    awk -F'|' -v name="$1" '
        { n = $2; sub(/ +$/, "", n) }
        n == name && match($4, /\[[^]]*\]/) { print substr($4, RSTART + 1, RLENGTH - 2) }
    ' VERSION.md
}

check_image_tags() {
    local f="$1" repo want tag
    for repo in "${!pinned_images[@]}"; do
        want=$(version_of "${pinned_images[$repo]}")
        if [ -z "$want" ]; then
            fail version "VERSION.md has no row '${pinned_images[$repo]}'"
            continue
        fi
        while read -r tag; do
            [ "$tag" = "$want" ] || fail image "$f: $repo:$tag, VERSION.md has $want"
        done < <(sed -n "s|^ *image: *${repo}:\([^ ]*\).*|\1|p" "$f" | sort -u)
    done
}

# Give every *_CPUS variable of a cpus: line its own value and expect each
# value on at least one rendered service.
check_cpu_limits() {
    local f="$1" t p var value rendered i=100
    local -a vars env=()
    local -A sentinel=()
    mapfile -t vars < <(grep -E '^ *cpus:' "$f" | grep -oE '\$\{[A-Z0-9_]+_CPUS' | cut -c3- | sort -u)
    [ "${#vars[@]}" -gt 0 ] || return 0
    for var in "${vars[@]}"; do
        i=$((i + 1))
        if [ $((i % 10)) -eq 0 ]; then i=$((i + 1)); fi
        sentinel[$var]="0.$i"
        env+=("$var=0.$i")
    done
    t=$(basename "$(dirname "$f")")
    p=$(yq -r '[.services[].profiles // [] | .[]] | unique | join(",")' "$f" 2>/dev/null)
    if ! rendered=$(env "${env[@]}" testnet="$t" HOST_INTERFACE=lo \
            TESTNET_BUILDER_IMAGE="$t-testnet_builder" HASKELL_BUILDER_IMAGE="$t-haskell_builder" \
            COMPOSE_PROFILES="$p" docker compose -f "$f" config --format json 2>/dev/null |
            yq -p json -o json -r '[.services[].cpus] | unique | .[]' 2>/dev/null); then
        echo "NOTE: cannot render $f, skipping its CPU limit check"
        return 0
    fi
    for var in "${vars[@]}"; do
        value="${sentinel[$var]}"
        grep -qxF "$value" <<< "$rendered" || fail cpus "$f: $var reaches no service, check the order of its merge list"
    done
}

# Dockerfiles and CI workflows: without --fail an HTTP error page is saved as
# the download
check_curl_fail() {
    local f
    while read -r f; do
        awk -v f="$f" '
            /(^|[ ;&|(])curl +(-|"|\$|http)/ {
                cmd = $0; line = NR
                while (cmd ~ /\\$/ && (getline more) > 0) cmd = cmd more
                if (cmd !~ / (--fail|-[a-zA-Z]*f[a-zA-Z]*) /) print "FAIL (curl): " f ":" line ": curl without --fail"
            }
        ' "$f"
    done < <(git ls-files '*Dockerfile*' '.github/workflows/*')
}

for f in "${compose_files[@]}"; do
    check_image_tags "$f"
    check_cpu_limits "$f"
done

curl_failures=$(check_curl_fail)
if [ -n "$curl_failures" ]; then
    echo "$curl_failures"
    failed=1
fi

exit "$failed"
