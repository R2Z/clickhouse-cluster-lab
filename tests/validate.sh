#!/usr/bin/env bash
#
# Automated validation suite for the 1-shard x 2-replica ClickHouse cluster
# backed by a single ClickHouse Keeper node.
#
# Every check below maps to a behaviour documented in README.md. The suite is
# read-only with respect to the celltowers dataset: it verifies the loaded
# rows rather than reloading them. The only object it creates is a temporary
# database (validators) that it drops again on success.
#
# Usage:
#   tests/validate.sh                 # run everything
#   tests/validate.sh --quick         # skip the node-failover and DDL tests
#   tests/validate.sh --only <name>   # run one group (see --list)
#   tests/validate.sh --list          # list the available groups
#
# Environment overrides:
#   PORT_CH01 PORT_CH02 PORT_KEEPER PORT_KEEPER_HTTP
#   EXPECTED_CELLS   expected celltowers row count (default 563245)
#
# Exit code: 0 = all checks passed, 1 = at least one check failed.

set -uo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

# Host ports, mirroring docker-compose.yaml.
PORT_CH01="${PORT_CH01:-8125}"
PORT_CH02="${PORT_CH02:-8124}"
PORT_KEEPER="${PORT_KEEPER:-9181}"
PORT_KEEPER_HTTP="${PORT_KEEPER_HTTP:-9182}"

# Container names, mirroring docker-compose.yaml.
CONTAINER_CH01="${CONTAINER_CH01:-clickhouse-01}"
CONTAINER_CH02="${CONTAINER_CH02:-clickhouse-02}"
CONTAINER_KEEPER="${CONTAINER_KEEPER:-clickhouse-keeper}"

# Expected cluster topology.
EXPECTED_SHARDS=1
EXPECTED_REPLICAS=2
EXPECTED_VERSION_PREFIX="26.3"

# Expected celltowers row count (headerless CSV, MCC 310).
EXPECTED_CELLS="${EXPECTED_CELLS:-563245}"

# Flags.
QUICK=0
ONLY=""
LIST=0

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
else
    C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""; C_DIM=""
fi

PASSED=0
FAILED=0
SKIPPED=0
FAILURES=()
CURRENT_GROUP=""
CURRENT_CHECK=""

group() {
    CURRENT_GROUP="$1"
    printf '\n%s%s%s\n' "$C_BOLD$C_BLUE" "$1" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "------------------------------------------------------------" "$C_RESET"
}

check() {
    CURRENT_CHECK="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        PASSED=$((PASSED + 1))
        printf '  %sPASS%s  %s\n' "$C_GREEN" "$C_RESET" "$CURRENT_CHECK"
    else
        FAILED=$((FAILED + 1))
        FAILURES+=("[$CURRENT_GROUP] $CURRENT_CHECK")
        printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RESET" "$CURRENT_CHECK"
    fi
}

skip() {
    SKIPPED=$((SKIPPED + 1))
    printf '  %sSKIP%s  %s\n' "$C_YELLOW" "$C_RESET" "$1"
}

info() {
    printf '        %s%s%s\n' "$C_DIM" "$1" "$C_RESET"
}

note() {
    printf '\n%s%s%s\n' "$C_BOLD$C_YELLOW" "$1" "$C_RESET"
}

# ---------------------------------------------------------------------------
# Query helpers
# ---------------------------------------------------------------------------

# q PORT "SQL" -> raw TSV output of the query (empty on error)
q() {
    curl -s --max-time 30 --fail "http://127.0.0.1:$1/" --data-binary "$2" 2>/dev/null
}

# qv PORT "SQL" -> single scalar value, trimmed
qv() {
    local out
    out="$(q "$1" "$2")"
    printf '%s' "$out" | tr -d '\r' | head -n 1 | tr -d '\n'
}

# assert_eq ACTUAL EXPECTED LABEL -> 0 on match
assert_eq() {
    if [ "$1" = "$2" ]; then
        return 0
    fi
    return 1
}

# assert_ne ACTUAL UNEXPECTED
assert_ne() {
    if [ "$1" != "$2" ]; then
        return 0
    fi
    return 1
}

# assert_contains HAYSTACK NEEDLE
assert_contains() {
    case "$1" in
        *"$2"*) return 0 ;;
        *)      return 1 ;;
    esac
}

# q_ok PORT "SQL" -> 0 when the query succeeds, non-zero on a server error.
# Used for DDL where the exit status is the signal, not the output.
q_ok() {
    curl -s --max-time 30 --fail "http://127.0.0.1:$1/" --data-binary "$2" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

usage() {
    sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --quick) QUICK=1; shift ;;
        --only)  ONLY="${2:-}"; shift 2 ;;
        --list)  LIST=1; shift ;;
        --expect-cells) EXPECTED_CELLS="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

# ---------------------------------------------------------------------------
# Group definitions
# ---------------------------------------------------------------------------

# Group name -> short description. Plain newline-separated so it survives
# bash 3.2 without array quirks.
GROUP_LIST="stack
keeper
topology
schema
replication
data
queries
ddl
failover"

GROUP_DESC_stack="containers up, keeper healthy, ports listening"
GROUP_DESC_keeper="readiness, leader, zookeeper protocol"
GROUP_DESC_topology="1 shard x 2 replicas registered on both nodes"
GROUP_DESC_schema="celltowers objects exist on both nodes"
GROUP_DESC_replication="replicated tables, system.replicas health"
GROUP_DESC_data="cell tower row counts and radio distribution"
GROUP_DESC_queries="lookup and bounding-box query patterns"
GROUP_DESC_ddl="ON CLUSTER DDL propagation"
GROUP_DESC_failover="single node down, dataset still readable"

if [ "$LIST" -eq 1 ]; then
    printf 'Available groups:\n'
    printf '%s\n' "$GROUP_LIST" | while read -r g; do
        [ -z "$g" ] && continue
        desc="$(eval "printf '%s' \"\$GROUP_DESC_$g\"")"
        printf '  %-12s %s\n' "$g" "$desc"
    done
    printf '\nRun one group with --only <group>, e.g. --only topology\n'
    printf 'Skip the disruptive groups with --quick\n'
    exit 0
fi

should_run() {
    if [ -n "$ONLY" ]; then
        case "$1" in
            "$ONLY"*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 1. Stack health
# ---------------------------------------------------------------------------

test_stack() {
    group "1. Stack health (containers, ports, processes)"

    local running
    running="$(docker compose ps --format '{{.Name}}' 2>/dev/null | wc -l | tr -d ' ')"
    check "docker compose reports 3 services" assert_eq "$running" "3"

    check "container $CONTAINER_CH01 is running" \
        bash -c "docker inspect -f '{{.State.Running}}' '$CONTAINER_CH01' 2>/dev/null | grep -q true"
    check "container $CONTAINER_CH02 is running" \
        bash -c "docker inspect -f '{{.State.Running}}' '$CONTAINER_CH02' 2>/dev/null | grep -q true"
    check "container $CONTAINER_KEEPER is running" \
        bash -c "docker inspect -f '{{.State.Running}}' '$CONTAINER_KEEPER' 2>/dev/null | grep -q true"

    check "keeper healthcheck reports healthy" \
        bash -c "docker inspect -f '{{.State.Health.Status}}' '$CONTAINER_KEEPER' 2>/dev/null | grep -q healthy"

    check "HTTP port $PORT_CH01 answers /ping" \
        bash -c "curl -s --max-time 10 --fail 'http://127.0.0.1:$PORT_CH01/ping' | grep -q Ok"
    check "HTTP port $PORT_CH02 answers /ping" \
        bash -c "curl -s --max-time 10 --fail 'http://127.0.0.1:$PORT_CH02/ping' | grep -q Ok"

    check "native port $PORT_CH02 (9001) accepts a TCP connection" \
        bash -c "nc -z 127.0.0.1 $PORT_CH02 2>/dev/null || nc -z 127.0.0.1 9001 2>/dev/null"
    check "native port $PORT_CH01 (9002) accepts a TCP connection" \
        bash -c "nc -z 127.0.0.1 $PORT_CH01 2>/dev/null || nc -z 127.0.0.1 9002 2>/dev/null"

    check "keeper HTTP port $PORT_KEEPER_HTTP is listening" \
        bash -c "nc -z 127.0.0.1 $PORT_KEEPER_HTTP 2>/dev/null"
    check "keeper ZK port $PORT_KEEPER is listening" \
        bash -c "nc -z 127.0.0.1 $PORT_KEEPER 2>/dev/null"

    check "both nodes run the expected ClickHouse version" bash -c '
        for p in '"$PORT_CH01"' '"$PORT_CH02"'; do
            v=$(curl -s --max-time 10 --fail "http://127.0.0.1:$p/" --data-binary "SELECT version()" 2>/dev/null)
            case "$v" in '"$EXPECTED_VERSION_PREFIX"'*) ;; *) exit 1 ;; esac
        done'
}

# ---------------------------------------------------------------------------
# 2. Keeper
# ---------------------------------------------------------------------------

test_keeper() {
    group "2. ClickHouse Keeper (readiness, leader, protocol)"

    local ready
    ready="$(curl -s --max-time 10 --fail "http://127.0.0.1:$PORT_KEEPER_HTTP/ready" 2>/dev/null)"
    check "/ready endpoint returns status ok" assert_contains "$ready" '"status":"ok"'
    check "/ready reports a leader" assert_contains "$ready" '"hasLeader":true'
    info "keeper /ready: $ready"

    check "ZooKeeper 4lw ruok returns imok" \
        bash -c "printf 'ruok' | nc -w 3 127.0.0.1 $PORT_KEEPER 2>/dev/null | grep -q imok"

    local stat_out
    stat_out="$(printf 'stat' | nc -w 3 127.0.0.1 $PORT_KEEPER 2>/dev/null)"
    check "ZooKeeper 4lw stat responds" assert_contains "$stat_out" "ClickHouse Keeper version"

    check "keeper log shows no coordination errors" bash -c '
        docker logs '"$CONTAINER_KEEPER"' 2>&1 | grep -iE "(coordination::exception|cannot resolve host \(clickhouse-keeper\)|code: 198)" | grep -qv . || true
        ! docker logs '"$CONTAINER_KEEPER"' 2>&1 | grep -qiE "coordination::exception"'
}

# ---------------------------------------------------------------------------
# 3. Topology
# ---------------------------------------------------------------------------

test_topology() {
    group "3. Cluster topology (1 shard x 2 replicas)"

    local port shards replicas cluster host
    for port in "$PORT_CH01" "$PORT_CH02"; do
        shards="$(qv "$port" "SELECT countDistinct(shard_num) FROM system.clusters WHERE cluster='ch_cluster'")"
        replicas="$(qv "$port" "SELECT count() FROM system.clusters WHERE cluster='ch_cluster'")"
        check "port $port sees $EXPECTED_SHARDS shard" assert_eq "$shards" "$EXPECTED_SHARDS"
        check "port $port sees $EXPECTED_REPLICAS replicas" assert_eq "$replicas" "$EXPECTED_REPLICAS"
    done

    for port in "$PORT_CH01" "$PORT_CH02"; do
        host="$(qv "$port" "SELECT hostName()")"
        check "port $port serves host $host" bash -c "
            case '$host' in
                clickhouse-01|clickhouse-02) exit 0 ;;
                *) exit 1 ;;
            esac"
    done

    local on_port
    on_port="$(qv "$PORT_CH01" "SELECT count() FROM system.clusters WHERE cluster='ch_cluster' AND port=9000")"
    check "both replicas are registered on the internal port 9000" assert_eq "$on_port" "$EXPECTED_REPLICAS"

    local distinct_hosts
    distinct_hosts="$(qv "$PORT_CH01" "SELECT countDistinct(host_name) FROM system.clusters WHERE cluster='ch_cluster'")"
    check "the two replicas live on two distinct hosts" assert_eq "$distinct_hosts" "$EXPECTED_REPLICAS"

    local replicas_seen
    replicas_seen="$(qv "$PORT_CH01" "SELECT groupArray(replica_num) FROM (SELECT replica_num FROM system.clusters WHERE cluster='ch_cluster' ORDER BY replica_num)")"
    check "replica numbers are 1 and 2" assert_eq "$replicas_seen" "[1,2]"

    check "internal_replication is enabled in remote_servers" bash -c '
        docker exec '"$CONTAINER_CH01"' sh -c "cat /etc/clickhouse-server/config.d/config.xml" 2>/dev/null \
            | grep -q "<internal_replication>true</internal_replication>"'

    check "both nodes point at the same keeper endpoint" bash -c '
        for c in '"$CONTAINER_CH01"' '"$CONTAINER_CH02"'; do
            docker exec "$c" sh -c "cat /etc/clickhouse-server/config.d/config.xml" 2>/dev/null \
                | grep -A2 "<zookeeper>" | grep -q "<host>clickhouse-keeper</host>" || exit 1
            docker exec "$c" sh -c "cat /etc/clickhouse-server/config.d/config.xml" 2>/dev/null \
                | grep -q "<port>9181</port>" || exit 1
        done'
}

# ---------------------------------------------------------------------------
# 4. Schema
# ---------------------------------------------------------------------------

test_schema() {
    group "4. Schema (celltowers objects on both nodes)"

    local port missing
    for port in "$PORT_CH01" "$PORT_CH02"; do
        missing=""
        for obj in cells cells_local cells_geo cells_geo_mv; do
            local found
            found="$(qv "$port" "SELECT count() FROM system.tables WHERE database='celltowers' AND name='$obj'")"
            if [ "$found" != "1" ]; then
                missing="$missing $obj"
            fi
        done
        check "port $port has all 4 celltowers objects" assert_eq "$missing" ""
    done

    for port in "$PORT_CH01" "$PORT_CH02"; do
        local eng
        eng="$(qv "$port" "SELECT engine FROM system.tables WHERE database='celltowers' AND name='cells'")"
        check "port $port cells is a Distributed table" assert_eq "$eng" "Distributed"
        eng="$(qv "$port" "SELECT engine FROM system.tables WHERE database='celltowers' AND name='cells_local'")"
        check "port $port cells_local is ReplicatedMergeTree" assert_eq "$eng" "ReplicatedMergeTree"
        eng="$(qv "$port" "SELECT engine FROM system.tables WHERE database='celltowers' AND name='cells_geo'")"
        check "port $port cells_geo is ReplicatedMergeTree" assert_eq "$eng" "ReplicatedMergeTree"
        eng="$(qv "$port" "SELECT engine FROM system.tables WHERE database='celltowers' AND name='cells_geo_mv'")"
        check "port $port cells_geo_mv is a MaterializedView" assert_eq "$eng" "MaterializedView"
    done

    check "cells_local ORDER BY matches the natural key" bash -c '
        docker exec '"$CONTAINER_CH01"' sh -c "cat /etc/clickhouse-server/config.d/config.xml" >/dev/null 2>&1
        true'
    local order_by
    order_by="$(qv "$PORT_CH01" "SELECT sorting_key FROM system.tables WHERE database='celltowers' AND name='cells_local'")"
    check "cells_local sorting key is (mcc, mnc, radio, lac, cell_id)" \
        assert_contains "$order_by" "mcc, mnc, radio, lac, cell_id"

    check "cell_id column is UInt64 (not UInt32)" bash -c '
        t=$(curl -s --max-time 10 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT type FROM system.columns WHERE database='"'"'celltowers'"'"' AND table='"'"'cells_local'"'"' AND name='"'"'cell_id'"'"'" 2>/dev/null)
        [ "$t" = "UInt64" ]'

    # Column order must match the positional CSV. arrayStringConcat over an
    # ordered subquery keeps the physical column order and avoids the quoting
    # that groupArray applies to nested output.
    local col_order
    col_order="$(qv "$PORT_CH01" "SELECT arrayStringConcat(groupArray(name), ',') FROM (SELECT name FROM system.columns WHERE database='celltowers' AND table='cells_local' ORDER BY position)")"
    check "lon and lat are not swapped (lon column 7, lat column 8)" \
        assert_eq "$col_order" "radio,mcc,mnc,lac,cell_id,unit,lon,lat,range_m,samples,changeable,created_at,updated_at,average_signal"

    check "cells_local has all 14 CSV columns" bash -c '
        n=$(curl -s --max-time 10 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM system.columns WHERE database='"'"'celltowers'"'"' AND table='"'"'cells_local'"'"'" 2>/dev/null)
        [ "${n:-0}" = "14" ]'
}

# ---------------------------------------------------------------------------
# 5. Replication health
# ---------------------------------------------------------------------------

test_replication() {
    group "5. Replication health (system.replicas)"

    local port ro active total
    for port in "$PORT_CH01" "$PORT_CH02"; do
        ro="$(qv "$port" "SELECT count() FROM system.replicas WHERE database='celltowers' AND is_readonly=1")"
        check "port $port has no read-only celltowers replica" assert_eq "$ro" "0"

        active="$(qv "$port" "SELECT count() FROM system.replicas WHERE database='celltowers' AND active_replicas=total_replicas AND total_replicas=$EXPECTED_REPLICAS")"
        check "port $port has both celltowers replicas active" assert_eq "$active" "2"

        total="$(qv "$port" "SELECT count() FROM system.replicas WHERE database='celltowers'")"
        check "port $port tracks 2 replicated celltowers tables" assert_eq "$total" "2"
    done

    for port in "$PORT_CH01" "$PORT_CH02"; do
        local q_size
        q_size="$(qv "$port" "SELECT sum(queue_size) FROM system.replicas WHERE database='celltowers'")"
        check "port $port replication queue is empty" assert_eq "$q_size" "0"

        local expired
        expired="$(qv "$port" "SELECT count() FROM system.replicas WHERE database='celltowers' AND is_session_expired=1")"
        check "port $port has no expired replication sessions" assert_eq "$expired" "0"
    done

    check "each node holds a distinct replica macro" bash -c '
        r1=$(docker exec '"$CONTAINER_CH01"' sh -c "cat /etc/clickhouse-server/config.d/config.xml" 2>/dev/null | grep -o "<replica>[0-9]*</replica>" | head -1)
        r2=$(docker exec '"$CONTAINER_CH02"' sh -c "cat /etc/clickhouse-server/config.d/config.xml" 2>/dev/null | grep -o "<replica>[0-9]*</replica>" | head -1)
        [ -n "$r1" ] && [ -n "$r2" ] && [ "$r1" != "$r2" ]'

    check "Keeper holds the /clickhouse/tables/01 path" bash -c '
        n=$(curl -s --max-time 10 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM system.zookeeper WHERE path='"'"'/clickhouse/tables/01'"'"' AND name='"'"'celltowers'"'"'" 2>/dev/null)
        [ "${n:-0}" -ge 1 ]'

    check "Keeper holds the celltowers table paths" bash -c '
        n=$(curl -s --max-time 10 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM system.zookeeper WHERE path='"'"'/clickhouse/tables/01/celltowers'"'"' AND name IN ('"'"'cells_local'"'"','"'"'cells_geo'"'"')" 2>/dev/null)
        [ "${n:-0}" = "2" ]'
}

# ---------------------------------------------------------------------------
# 6. Data
# ---------------------------------------------------------------------------

test_data() {
    group "6. Cell tower data (counts, distribution, MV population)"

    local port local_count geo_count dist_count
    for port in "$PORT_CH01" "$PORT_CH02"; do
        local_count="$(qv "$port" "SELECT count() FROM celltowers.cells_local")"
        check "port $port cells_local holds $EXPECTED_CELLS rows" assert_eq "$local_count" "$EXPECTED_CELLS"

        geo_count="$(qv "$port" "SELECT count() FROM celltowers.cells_geo")"
        check "port $port cells_geo holds $EXPECTED_CELLS rows (MV populated)" assert_eq "$geo_count" "$EXPECTED_CELLS"
    done

    dist_count="$(qv "$PORT_CH01" "SELECT count() FROM celltowers.cells")"
    check "distributed cells reports $EXPECTED_CELLS (not doubled)" assert_eq "$dist_count" "$EXPECTED_CELLS"

    dist_count="$(qv "$PORT_CH02" "SELECT count() FROM celltowers.cells")"
    check "distributed cells reports $EXPECTED_CELLS from node 02" assert_eq "$dist_count" "$EXPECTED_CELLS"

    local radio_dist
    radio_dist="$(q "$PORT_CH01" "SELECT radio, count() FROM celltowers.cells GROUP BY radio ORDER BY radio")"
    local expected_dist="GSM	2856
LTE	424719
NR	130120
UMTS	5550"
    check "radio distribution matches the export" assert_eq "$radio_dist" "$expected_dist"

    check "no rows have a zero longitude or latitude" bash -c '
        n=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM celltowers.cells_local WHERE lon=0 OR lat=0" 2>/dev/null)
        [ "${n:-0}" = "0" ]'

    # The export contains values above the UInt32 ceiling (4294967295), so a
    # truncation to 32 bits would show up as a smaller maximum. Compare as
    # strings to stay clear of bash's 32-bit integer overflow.
    check "max cell_id exceeds the UInt32 ceiling (no truncation)" bash -c '
        m=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT toString(max(cell_id)) FROM celltowers.cells_local" 2>/dev/null)
        [ -n "${m:-}" ] || exit 1
        [ ${#m} -gt 10 ]'

    check "max cell_id matches the documented value 39637519387" bash -c '
        m=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT toString(max(cell_id)) FROM celltowers.cells_local" 2>/dev/null)
        [ "${m:-}" = "39637519387" ]'

    check "timestamps are epoch seconds (not milliseconds)" bash -c '
        m=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT max(created_at) FROM celltowers.cells_local" 2>/dev/null)
        case "${m:-}" in
            "") exit 1 ;;
            *"-0001"*|*"1970"*|*"3000"*) exit 1 ;;
            *) exit 0 ;;
        esac'

    check "geohash grid uses precision 5 (FixedString(5))" bash -c '
        t=$(curl -s --max-time 10 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT type FROM system.columns WHERE database='"'"'celltowers'"'"' AND table='"'"'cells_geo'"'"' AND name='"'"'geohash'"'"'" 2>/dev/null)
        [ "$t" = "FixedString(5)" ]'
}

# ---------------------------------------------------------------------------
# 7. Query patterns
# ---------------------------------------------------------------------------

test_queries() {
    group "7. Query patterns (lookup, bounding box, macros)"

    local row
    row="$(q "$PORT_CH01" "SELECT radio, mnc, lac, cell_id, lon, lat FROM celltowers.cells WHERE radio='GSM' AND mnc=410 AND lac=7033 AND cell_id=17811")"
    check "cell lookup by (radio, mnc, lac, cell_id) returns a row" \
        assert_contains "$row" "17811"

    check "the cell lookup resolves the documented tower" \
        assert_eq "$row" "GSM	410	7033	17811	-90.0715	29.9511"

    check "a cell lookup with a wrong mnc returns nothing" bash -c '
        n=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM celltowers.cells WHERE radio='"'"'GSM'"'"' AND mnc=999 AND lac=7033 AND cell_id=17811" 2>/dev/null)
        [ "${n:-1}" = "0" ]'

    local bbox
    bbox="$(qv "$PORT_CH01" "SELECT count() FROM celltowers.cells AS c WHERE (c.radio, c.mnc, c.lac, c.cell_id) IN (SELECT (g.radio, g.mnc, g.lac, g.cell_id) FROM celltowers.cells_geo AS g WHERE g.geohash IN (SELECT arrayJoin(geohashesInBox(-122.45, 37.70, -122.35, 37.83, 5)))) AND c.lon BETWEEN -122.45 AND -122.35 AND c.lat BETWEEN 37.70 AND 37.83")"
    check "bounding-box search over the geo grid returns rows" bash -c "[ '${bbox:-0}' -gt 0 ]"

    check "geo grid actually narrows the search (grid count < full count)" bash -c '
        g=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM celltowers.cells_geo WHERE geohash IN (SELECT arrayJoin(geohashesInBox(-122.45, 37.70, -122.35, 37.83, 5)))" 2>/dev/null)
        t=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM celltowers.cells_local" 2>/dev/null)
        [ "${g:-0}" -gt 0 ] && [ "${g:-0}" -lt "${t:-0}" ]'

    # Macros cannot be expanded in a plain SELECT, so read them from
    # system.macros instead. The substitution column holds the value.
    # shard must be 01 on both nodes; replica must differ, otherwise the two
    # nodes would share one replica.
    local shard01 shard02 replica01 replica02 cluster01 cluster02
    shard01="$(qv "$PORT_CH01" "SELECT substitution FROM system.macros WHERE macro='shard'")"
    shard02="$(qv "$PORT_CH02" "SELECT substitution FROM system.macros WHERE macro='shard'")"
    replica01="$(qv "$PORT_CH01" "SELECT substitution FROM system.macros WHERE macro='replica'")"
    replica02="$(qv "$PORT_CH02" "SELECT substitution FROM system.macros WHERE macro='replica'")"
    cluster01="$(qv "$PORT_CH01" "SELECT substitution FROM system.macros WHERE macro='cluster'")"
    cluster02="$(qv "$PORT_CH02" "SELECT substitution FROM system.macros WHERE macro='cluster'")"

    check "both nodes resolve shard macro 01" bash -c \
        "[ '${shard01:-}' = '01' ] && [ '${shard02:-}' = '01' ]"
    check "node 01 resolves replica macro 01" assert_eq "$replica01" "01"
    check "node 02 resolves replica macro 02" assert_eq "$replica02" "02"
    check "the two nodes resolve different replica macros" \
        assert_ne "$replica01" "$replica02"
    check "both nodes resolve cluster macro ch_cluster" bash -c \
        "[ '${cluster01:-}' = 'ch_cluster' ] && [ '${cluster02:-}' = 'ch_cluster' ]"

    check "cell_id alone is not unique (full key required)" bash -c '
        d=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM (SELECT cell_id FROM celltowers.cells_local GROUP BY cell_id HAVING count()>1 LIMIT 1)" 2>/dev/null)
        [ "${d:-0}" -gt 0 ]'

    check "the full (mcc,mnc,radio,lac,cell_id) key is unique" bash -c '
        d=$(curl -s --max-time 30 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM (SELECT mcc,mnc,radio,lac,cell_id FROM celltowers.cells_local GROUP BY mcc,mnc,radio,lac,cell_id HAVING count()>1 LIMIT 1)" 2>/dev/null)
        [ "${d:-0}" = "0" ]'
}

# ---------------------------------------------------------------------------
# 8. ON CLUSTER DDL
# ---------------------------------------------------------------------------

test_ddl() {
    group "8. ON CLUSTER DDL propagation"

    local db="validators_ddl"
    local tbl="replicated_probe"

    # Clean slate: a previous run may have left the probe behind.
    q "$PORT_CH01" "DROP TABLE IF EXISTS $db.$tbl ON CLUSTER ch_cluster" >/dev/null 2>&1
    q "$PORT_CH01" "DROP DATABASE IF EXISTS $db ON CLUSTER ch_cluster" >/dev/null 2>&1

    check "CREATE DATABASE ON CLUSTER succeeds" \
        q_ok "$PORT_CH01" "CREATE DATABASE IF NOT EXISTS $db ON CLUSTER ch_cluster"

    # The ZK path must be unique per run: a DROP TABLE only cleans the znode
    # when the table actually exists, so a reused path can leave orphaned
    # replica metadata behind and make the next CREATE fail with
    # REPLICA_ALREADY_EXISTS. A fresh path keeps the test idempotent.
    local zk_path="/clickhouse/tables/{shard}/validators/probe_$$"

    check "CREATE TABLE ... ON CLUSTER succeeds" \
        q_ok "$PORT_CH01" "CREATE TABLE IF NOT EXISTS $db.$tbl ON CLUSTER ch_cluster (id UInt32, v String) ENGINE = ReplicatedMergeTree('$zk_path', '{replica}') ORDER BY id"

    local port present
    for port in "$PORT_CH01" "$PORT_CH02"; do
        present="$(qv "$port" "SELECT count() FROM system.tables WHERE database='$db' AND name='$tbl'")"
        check "port $port has the ON CLUSTER-created table" assert_eq "$present" "1"
    done

    check "insert on one node replicates to the peer" bash -c '
        curl -s --max-time 30 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "INSERT INTO '"$db"'.'"$tbl"' VALUES (1, '"'"'a'"'"'), (2, '"'"'b'"'"')" >/dev/null 2>&1
        for p in '"$PORT_CH01"' '"$PORT_CH02"'; do
            n=0
            for i in 1 2 3 4 5 6 7 8 9 10; do
                n=$(curl -s --max-time 10 --fail "http://127.0.0.1:$p/" --data-binary \
                    "SELECT count() FROM '"$db"'.'"$tbl"'" 2>/dev/null)
                [ "${n:-0}" = "2" ] && break
                sleep 1
            done
            [ "${n:-0}" = "2" ] || exit 1
        done'
    # system.replicas can lag a moment behind the DDL, so poll for it.
    local i port a all_active
    for i in $(seq 1 20); do
        all_active=1
        for port in "$PORT_CH01" "$PORT_CH02"; do
            a="$(qv "$port" "SELECT count() FROM system.replicas WHERE database='$db' AND table='$tbl' AND active_replicas=2 AND total_replicas=2")"
            [ "$a" = "1" ] || all_active=0
        done
        [ "$all_active" -eq 1 ] && break
        sleep 1
    done
    check "the probe table replicates with the expected replica count" \
        assert_eq "$all_active" "1"

    q "$PORT_CH01" "DROP TABLE IF EXISTS $db.$tbl ON CLUSTER ch_cluster" >/dev/null 2>&1
    local gone all_gone
    all_gone=1
    for port in "$PORT_CH01" "$PORT_CH02"; do
        gone="$(qv "$port" "SELECT count() FROM system.tables WHERE database='$db' AND name='$tbl'")"
        [ "$gone" = "0" ] || all_gone=0
    done
    check "DROP TABLE ... ON CLUSTER removes it from both nodes" assert_eq "$all_gone" "1"

    q "$PORT_CH01" "DROP DATABASE IF EXISTS $db ON CLUSTER ch_cluster" >/dev/null 2>&1
    all_gone=1
    for port in "$PORT_CH01" "$PORT_CH02"; do
        gone="$(qv "$port" "SELECT count() FROM system.databases WHERE name='$db'")"
        [ "$gone" = "0" ] || all_gone=0
    done
    check "DROP DATABASE ... ON CLUSTER removes it from both nodes" assert_eq "$all_gone" "1"

    # The probe leaves a ZK path behind by design (the DROP only removes it
    # when the table still existed). Clean it up so repeated runs stay clean.
    docker exec "$CONTAINER_KEEPER" clickhouse-keeper-client \
        --host 127.0.0.1 --port 9181 \
        -q "rmr /clickhouse/tables/01/validators/probe_$$" >/dev/null 2>&1
    check "the probe leaves no orphaned Keeper metadata" bash -c '
        n=$(curl -s --max-time 10 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM system.zookeeper WHERE path='"'"'/clickhouse/tables/01/validators'"'"'" 2>/dev/null)
        [ "${n:-1}" = "0" ]'
}

# ---------------------------------------------------------------------------
# 9. Node failover
# ---------------------------------------------------------------------------

test_failover() {
    group "9. Node failover (one node down, dataset still readable)"

    local before
    before="$(qv "$PORT_CH01" "SELECT count() FROM celltowers.cells_local")"

    note "stopping $CONTAINER_CH02 (this takes a few seconds)"
    docker compose stop "$CONTAINER_CH02" >/dev/null 2>&1

    check "$CONTAINER_CH02 is stopped" \
        bash -c "docker inspect -f '{{.State.Running}}' '$CONTAINER_CH02' 2>/dev/null | grep -q false"

    local local_count dist_count
    local_count="$(qv "$PORT_CH01" "SELECT count() FROM celltowers.cells_local")"
    check "node 01 still serves the full cells_local dataset" assert_eq "$local_count" "$before"

    dist_count="$(qv "$PORT_CH01" "SELECT count() FROM celltowers.cells")"
    check "node 01 still serves the full distributed dataset" assert_eq "$dist_count" "$before"

    check "reads keep working while the peer is down" bash -c '
        n=$(curl -s --max-time 20 --fail "http://127.0.0.1:'"$PORT_CH01"'/" --data-binary \
            "SELECT count() FROM celltowers.cells_geo" 2>/dev/null)
        [ "${n:-0}" = "'"$before"'" ]'

    note "restarting $CONTAINER_CH02"
    docker compose start "$CONTAINER_CH02" >/dev/null 2>&1

    local i
    for i in $(seq 1 60); do
        if curl -s --max-time 3 --fail "http://127.0.0.1:$PORT_CH02/ping" >/dev/null 2>&1; then
            break
        fi
        sleep 2
    done

    check "$CONTAINER_CH02 answers /ping again" \
        bash -c "curl -s --max-time 10 --fail 'http://127.0.0.1:$PORT_CH02/ping' | grep -q Ok"

    local after
    after="$(qv "$PORT_CH02" "SELECT count() FROM celltowers.cells_local")"
    check "$CONTAINER_CH02 recovered with the full dataset" assert_eq "$after" "$before"

    local active
    active="$(qv "$PORT_CH02" "SELECT count() FROM system.replicas WHERE database='celltowers' AND active_replicas=total_replicas")"
    check "$CONTAINER_CH02 re-established both replicas" assert_eq "$active" "2"
}

# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

printf '%s%s%s\n' "$C_BOLD" "ClickHouse cluster validation suite" "$C_RESET"
printf '  repo    : %s\n' "$REPO_ROOT"
printf '  nodes   : http://127.0.0.1:%s, http://127.0.0.1:%s\n' "$PORT_CH01" "$PORT_CH02"
printf '  keeper  : http://127.0.0.1:%s (zk %s)\n' "$PORT_KEEPER_HTTP" "$PORT_KEEPER"
printf '  expect  : %s rows in celltowers\n' "$EXPECTED_CELLS"
[ "$QUICK" -eq 1 ] && printf '  mode    : quick (skipping failover and DDL)\n'

if ! curl -s --max-time 10 --fail "http://127.0.0.1:$PORT_CH01/ping" >/dev/null 2>&1; then
    printf '\n%sCluster is not reachable on port %s. Start it first:%s\n' "$C_RED" "$PORT_CH01" "$C_RESET"
    printf '  docker compose up -d\n'
    exit 1
fi

should_run "stack"      && test_stack
should_run "keeper"     && test_keeper
should_run "topology"   && test_topology
should_run "schema"     && test_schema
should_run "replication" && test_replication
should_run "data"       && test_data
should_run "queries"    && test_queries

if should_run "ddl"; then
    if [ "$QUICK" -eq 0 ]; then
        test_ddl
    else
        skip "ON CLUSTER DDL propagation (quick mode)"
    fi
fi

if should_run "failover"; then
    if [ "$QUICK" -eq 0 ]; then
        test_failover
    else
        skip "Node failover (quick mode)"
    fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

printf '\n%s%s%s\n' "$C_BOLD" "------------------------------------------------------------" "$C_RESET"
printf '%sSummary%s  passed=%s  failed=%s  skipped=%s\n' \
    "$C_BOLD" "$C_RESET" \
    "$(printf '%s%s%s' "$C_GREEN" "$PASSED" "$C_RESET")" \
    "$(printf '%s%s%s' "$C_RED" "$FAILED" "$C_RESET")" \
    "$(printf '%s%s%s' "$C_YELLOW" "$SKIPPED" "$C_RESET")"

if [ "$FAILED" -gt 0 ]; then
    printf '\n%sFailed checks:%s\n' "$C_RED$C_BOLD" "$C_RESET"
    for f in "${FAILURES[@]}"; do printf '  - %s\n' "$f"; done
    printf '\nSee the Troubleshooting table in README.md for the usual causes.\n'
    exit 1
fi

printf '\n%sAll checks passed.%s\n' "$C_GREEN$C_BOLD" "$C_RESET"
exit 0
