#!/usr/bin/env bash

set -Eeuo pipefail

ENGINE="docker"
CONNECTIONS=256
THREADS=0
DURATION="30s"
WARMUP_DURATION="10s"
SKIP_WARMUP=false
NO_LATENCY=false
SERVER_CPU_PERCENT=60
SERVER_CPUS=""
WRK_CPUS=""
REQUEST_PATH="/plaintext"
MACHINE_NAME="podman-machine-default"
TUNE_MACHINE=false
MACHINE_MEMORY_MB=0
NO_BUILD=false
KEEP_CONTAINERS=false

usage() {
    cat <<'EOF'
Usage: ./bench.sh [options]

Options:
  --engine docker|podman       Container engine (default: docker)
  --connections N             Total wrk connections (default: 256)
  --threads N                 wrk threads; 0 selects one per wrk CPU (default: 0)
  --duration 30s              Measured run duration (default: 30s)
  --warmup-duration 10s       Warmup duration (default: 10s)
  --skip-warmup               Start measurement after the readiness request
  --no-latency                Disable wrk latency distribution collection
  --server-cpu-percent N      Physical-core share for Volga, 20-80 (default: 60)
  --server-cpus LIST          Explicit Volga CPU set, for example 0-7
  --wrk-cpus LIST             Explicit wrk CPU set, for example 8-11
  --path PATH                 HTTP path (default: /plaintext)
  --no-build                  Reuse images from the selected engine
  --keep-containers           Do not remove the server and network

Podman machine options (macOS or another machine-based installation):
  --tune-machine              Restart the machine with all host logical CPUs
  --machine-name NAME         Podman machine name
  --machine-memory-mb N       Set machine memory while tuning; 0 keeps current

  -h, --help                  Show this help
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

require_value() {
    [ -n "${2-}" ] || die "$1 requires a value."
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --engine)
            require_value "$1" "${2-}"; ENGINE="$2"; shift 2 ;;
        --connections)
            require_value "$1" "${2-}"; CONNECTIONS="$2"; shift 2 ;;
        --threads)
            require_value "$1" "${2-}"; THREADS="$2"; shift 2 ;;
        --duration)
            require_value "$1" "${2-}"; DURATION="$2"; shift 2 ;;
        --warmup-duration)
            require_value "$1" "${2-}"; WARMUP_DURATION="$2"; shift 2 ;;
        --skip-warmup)
            SKIP_WARMUP=true; shift ;;
        --no-latency)
            NO_LATENCY=true; shift ;;
        --server-cpu-percent)
            require_value "$1" "${2-}"; SERVER_CPU_PERCENT="$2"; shift 2 ;;
        --server-cpus)
            require_value "$1" "${2-}"; SERVER_CPUS="$2"; shift 2 ;;
        --wrk-cpus)
            require_value "$1" "${2-}"; WRK_CPUS="$2"; shift 2 ;;
        --path)
            require_value "$1" "${2-}"; REQUEST_PATH="$2"; shift 2 ;;
        --machine-name)
            require_value "$1" "${2-}"; MACHINE_NAME="$2"; shift 2 ;;
        --tune-machine)
            TUNE_MACHINE=true; shift ;;
        --machine-memory-mb)
            require_value "$1" "${2-}"; MACHINE_MEMORY_MB="$2"; shift 2 ;;
        --no-build)
            NO_BUILD=true; shift ;;
        --keep-containers)
            KEEP_CONTAINERS=true; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            die "Unknown option '$1'. Run ./bench.sh --help." ;;
    esac
done

[[ "$ENGINE" == "docker" || "$ENGINE" == "podman" ]] || \
    die "--engine must be docker or podman."
[[ "$CONNECTIONS" =~ ^[0-9]+$ ]] || die "--connections must be an integer."
[ "$CONNECTIONS" -ge 1 ] && [ "$CONNECTIONS" -le 4096 ] || \
    die "--connections must be between 1 and 4096."
[[ "$THREADS" =~ ^[0-9]+$ ]] || die "--threads must be an integer."
[ "$THREADS" -le 256 ] || die "--threads must be between 0 and 256."
[[ "$DURATION" =~ ^[0-9]+[smh]$ ]] || die "--duration must look like 30s, 2m, or 1h."
[[ "$WARMUP_DURATION" =~ ^[0-9]+[smh]$ ]] || \
    die "--warmup-duration must look like 10s, 1m, or 1h."
[[ "$SERVER_CPU_PERCENT" =~ ^[0-9]+$ ]] || \
    die "--server-cpu-percent must be an integer."
[ "$SERVER_CPU_PERCENT" -ge 20 ] && [ "$SERVER_CPU_PERCENT" -le 80 ] || \
    die "--server-cpu-percent must be between 20 and 80."
[[ "$MACHINE_MEMORY_MB" =~ ^[0-9]+$ ]] || \
    die "--machine-memory-mb must be an integer."
[ -n "$REQUEST_PATH" ] || die "--path cannot be empty."
[[ "$REQUEST_PATH" == /* ]] || REQUEST_PATH="/$REQUEST_PATH"

if { [ -n "$SERVER_CPUS" ] && [ -z "$WRK_CPUS" ]; } || \
   { [ -z "$SERVER_CPUS" ] && [ -n "$WRK_CPUS" ]; }; then
    die "Specify both --server-cpus and --wrk-cpus, or omit both."
fi

command -v "$ENGINE" >/dev/null 2>&1 || \
    die "$ENGINE is not available on PATH. Install/start it or use --engine podman."

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_IMAGE="localhost/volga-bench:latest"
WRK_IMAGE="localhost/volga-wrk:latest"
RUN_ID="volga-bench-$$"
NETWORK_NAME="$RUN_ID"
SERVICE_NAME="${RUN_ID}-server"
RUN_TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
RUN_DIRECTORY="$SCRIPT_DIR/bench-results/$RUN_TIMESTAMP"
NETWORK_CREATED=false
SERVICE_CREATED=false

cleanup() {
    local exit_code=$?
    set +e
    if [ "$KEEP_CONTAINERS" = false ]; then
        if [ "$SERVICE_CREATED" = true ]; then
            "$ENGINE" rm --force "$SERVICE_NAME" >/dev/null 2>&1
        fi
        if [ "$NETWORK_CREATED" = true ]; then
            "$ENGINE" network rm "$NETWORK_NAME" >/dev/null 2>&1
        fi
    else
        printf "Kept container '%s' and network '%s'.\n" "$SERVICE_NAME" "$NETWORK_NAME"
    fi
    return "$exit_code"
}
trap cleanup EXIT

host_cpu_count() {
    case "$(uname -s)" in
        Darwin) sysctl -n hw.logicalcpu ;;
        Linux)
            if command -v nproc >/dev/null 2>&1; then
                nproc
            else
                getconf _NPROCESSORS_ONLN
            fi
            ;;
        MINGW*|MSYS*|CYGWIN*) getconf _NPROCESSORS_ONLN ;;
        *) die "Unsupported host OS: $(uname -s)." ;;
    esac
}

expand_cpu_set() {
    local cpu_set="$1"
    local token first last cpu
    local IFS=','

    for token in $cpu_set; do
        token="${token//[[:space:]]/}"
        if [[ "$token" =~ ^([0-9]+)$ ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
        elif [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            first="${BASH_REMATCH[1]}"
            last="${BASH_REMATCH[2]}"
            [ "$last" -ge "$first" ] || die "Invalid CPU range '$token'."
            cpu="$first"
            while [ "$cpu" -le "$last" ]; do
                printf '%s\n' "$cpu"
                cpu=$((cpu + 1))
            done
        else
            die "Invalid CPU set '$cpu_set'. Expected a list such as '0-3,8,9'."
        fi
    done | sort -n -u
}

AUTO_SERVER_CPUS=""
AUTO_WRK_CPUS=""
TOPOLOGY_AWARE=false

get_automatic_cpu_sets() {
    local topology_output=""
    local cpu_groups=""
    local topology_cpu_count=0
    local group_count server_group_count cpu

    if topology_output=$("$ENGINE" run --rm --entrypoint lscpu "$WRK_IMAGE" \
        -p=CPU,CORE,SOCKET 2>/dev/null); then
        topology_cpu_count=$(printf '%s\n' "$topology_output" | \
            awk -F, '/^[0-9]+,[0-9]+,[0-9]+$/ { count++ } END { print count + 0 }')
        cpu_groups=$(printf '%s\n' "$topology_output" | awk -F, '
            /^[0-9]+,[0-9]+,[0-9]+$/ {
                key = $3 ":" $2
                if (!(key in seen)) {
                    order[++count] = key
                    seen[key] = 1
                    cpus[key] = $1
                } else {
                    cpus[key] = cpus[key] "," $1
                }
            }
            END {
                for (i = 1; i <= count; i++) print cpus[order[i]]
            }')
    fi

    group_count=$(printf '%s\n' "$cpu_groups" | awk 'NF { count++ } END { print count + 0 }')
    if [ "$group_count" -lt 2 ] || [ "$topology_cpu_count" -ne "$ENGINE_CPU_COUNT" ]; then
        printf 'Warning: could not read complete CPU topology; using logical CPU split.\n' >&2
        cpu_groups=""
        cpu=0
        while [ "$cpu" -lt "$ENGINE_CPU_COUNT" ]; do
            cpu_groups="${cpu_groups}${cpu}"$'\n'
            cpu=$((cpu + 1))
        done
        cpu_groups="${cpu_groups%$'\n'}"
        group_count="$ENGINE_CPU_COUNT"
    else
        TOPOLOGY_AWARE=true
    fi

    server_group_count=$((group_count * SERVER_CPU_PERCENT / 100))
    [ "$server_group_count" -ge 1 ] || server_group_count=1
    [ "$server_group_count" -lt "$group_count" ] || server_group_count=$((group_count - 1))

    AUTO_SERVER_CPUS=$(printf '%s\n' "$cpu_groups" | awk -v limit="$server_group_count" '
        NR <= limit { if (result != "") result = result ","; result = result $0 }
        END { print result }')
    AUTO_WRK_CPUS=$(printf '%s\n' "$cpu_groups" | awk -v limit="$server_group_count" '
        NR > limit { if (result != "") result = result ","; result = result $0 }
        END { print result }')
}

wait_for_service() {
    local url="$1"
    local deadline=$(( $(date +%s) + 30 ))

    while [ "$(date +%s)" -lt "$deadline" ]; do
        if "$ENGINE" run --rm --network "$NETWORK_NAME" \
            --entrypoint /bin/busybox "$WRK_IMAGE" \
            wget -q -T 1 -O /dev/null "$url" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done

    printf 'Server logs:\n'
    "$ENGINE" logs "$SERVICE_NAME" || true
    die "Volga did not become ready within 30 seconds."
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

HOST_LOGICAL_CPUS="$(host_cpu_count)"

if [ "$TUNE_MACHINE" = true ]; then
    [ "$ENGINE" = "podman" ] || \
        die "--tune-machine is only available with --engine podman. Configure Docker Desktop resources in its settings."
    "$ENGINE" machine inspect "$MACHINE_NAME" >/dev/null 2>&1 || \
        die "Podman machine '$MACHINE_NAME' was not found. Native Linux Podman does not need machine tuning."

    printf "Restarting '%s' with %s host logical CPUs...\n" "$MACHINE_NAME" "$HOST_LOGICAL_CPUS"
    "$ENGINE" machine stop "$MACHINE_NAME" >/dev/null 2>&1 || true
    machine_set_args=(machine set --cpus "$HOST_LOGICAL_CPUS")
    if [ "$MACHINE_MEMORY_MB" -gt 0 ]; then
        machine_set_args+=(--memory "$MACHINE_MEMORY_MB")
    fi
    machine_set_args+=("$MACHINE_NAME")
    "$ENGINE" "${machine_set_args[@]}"
    "$ENGINE" machine start "$MACHINE_NAME"
fi

if [ "$ENGINE" = "podman" ]; then
    ENGINE_CPU_COUNT=$("$ENGINE" info --format '{{.Host.CPUs}}')
else
    ENGINE_CPU_COUNT=$("$ENGINE" info --format '{{.NCPU}}')
fi
ENGINE_CPU_COUNT=$(printf '%s' "$ENGINE_CPU_COUNT" | tr -d '[:space:]')
[[ "$ENGINE_CPU_COUNT" =~ ^[0-9]+$ ]] || die "Could not determine CPUs exposed by $ENGINE."
[ "$ENGINE_CPU_COUNT" -ge 2 ] || die "$ENGINE exposes fewer than two CPUs."

if [ "$NO_BUILD" = false ]; then
    printf 'Building Volga image...\n'
    "$ENGINE" build --tag "$SERVICE_IMAGE" --file "$SCRIPT_DIR/Dockerfile" "$SCRIPT_DIR"
    printf 'Building wrk image...\n'
    "$ENGINE" build --tag "$WRK_IMAGE" --file "$SCRIPT_DIR/bench/wrk.Dockerfile" "$SCRIPT_DIR"
else
    "$ENGINE" image inspect "$SERVICE_IMAGE" >/dev/null 2>&1 || \
        die "$SERVICE_IMAGE is not present in $ENGINE; run once without --no-build."
    "$ENGINE" image inspect "$WRK_IMAGE" >/dev/null 2>&1 || \
        die "$WRK_IMAGE is not present in $ENGINE; run once without --no-build."
fi

if [ -z "$SERVER_CPUS" ]; then
    get_automatic_cpu_sets
    SERVER_CPUS="$AUTO_SERVER_CPUS"
    WRK_CPUS="$AUTO_WRK_CPUS"
fi

server_cpu_list=$(expand_cpu_set "$SERVER_CPUS")
wrk_cpu_list=$(expand_cpu_set "$WRK_CPUS")
overlap=$(printf '%s\n%s\n' "$server_cpu_list" "$wrk_cpu_list" | \
    sort -n | uniq -d | paste -sd, -)
[ -z "$overlap" ] || die "Server and wrk CPU sets overlap: $overlap."

for cpu in $server_cpu_list $wrk_cpu_list; do
    [ "$cpu" -lt "$ENGINE_CPU_COUNT" ] || \
        die "CPU $cpu is unavailable; $ENGINE exposes CPUs 0-$((ENGINE_CPU_COUNT - 1))."
done

wrk_cpu_count=$(printf '%s\n' "$wrk_cpu_list" | awk 'NF { count++ } END { print count + 0 }')
if [ "$THREADS" -eq 0 ]; then
    THREADS="$wrk_cpu_count"
fi
[ "$CONNECTIONS" -ge "$THREADS" ] || \
    die "Connections ($CONNECTIONS) must be greater than or equal to wrk threads ($THREADS)."

latency_args=()
LATENCY_ENABLED=true
if [ "$NO_LATENCY" = true ]; then
    LATENCY_ENABLED=false
else
    latency_args+=(--latency)
fi

printf '%s CPUs:    %s\n' "$ENGINE" "$ENGINE_CPU_COUNT"
printf 'Volga CPUs:    %s\n' "$SERVER_CPUS"
printf 'wrk CPUs:      %s (%s threads)\n' "$WRK_CPUS" "$THREADS"

"$ENGINE" network create "$NETWORK_NAME"
NETWORK_CREATED=true

service_id=$("$ENGINE" run --detach --name "$SERVICE_NAME" \
    --network "$NETWORK_NAME" --network-alias volga \
    --cpuset-cpus "$SERVER_CPUS" \
    --ulimit nofile=1048576:1048576 \
    --pids-limit -1 \
    "$SERVICE_IMAGE")
SERVICE_CREATED=true
printf 'Volga container: %s\n' "$service_id"

url="http://volga:7878${REQUEST_PATH}"
printf 'Waiting for Volga...\n'
wait_for_service "$url"

if [ "$SKIP_WARMUP" = true ]; then
    printf 'Skipping warmup.\n'
else
    printf 'Warming up for %s...\n' "$WARMUP_DURATION"
    "$ENGINE" run --rm --network "$NETWORK_NAME" \
        --cpuset-cpus "$WRK_CPUS" \
        --ulimit nofile=1048576:1048576 \
        --pids-limit -1 \
        "$WRK_IMAGE" -t "$THREADS" -c "$CONNECTIONS" \
        -d "$WARMUP_DURATION" --timeout 2s "${latency_args[@]}" "$url"
fi

mkdir -p "$RUN_DIRECTORY"
report_path="$RUN_DIRECTORY/wrk.txt"
metadata_path="$RUN_DIRECTORY/metadata.json"
engine_version=$("$ENGINE" --version)

{
    printf '{\n'
    printf '  "timestamp": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '  "platform": "%s",\n' "$(json_escape "$(uname -s)")"
    printf '  "architecture": "%s",\n' "$(json_escape "$(uname -m)")"
    printf '  "engine": "%s",\n' "$(json_escape "$ENGINE")"
    printf '  "engineVersion": "%s",\n' "$(json_escape "$engine_version")"
    printf '  "hostLogicalCpus": %s,\n' "$HOST_LOGICAL_CPUS"
    printf '  "vmLogicalCpus": %s,\n' "$ENGINE_CPU_COUNT"
    printf '  "topologyAwareAllocation": %s,\n' "$TOPOLOGY_AWARE"
    printf '  "serverCpus": "%s",\n' "$SERVER_CPUS"
    printf '  "wrkCpus": "%s",\n' "$WRK_CPUS"
    printf '  "wrkThreads": %s,\n' "$THREADS"
    printf '  "connections": %s,\n' "$CONNECTIONS"
    printf '  "latencyEnabled": %s,\n' "$LATENCY_ENABLED"
    printf '  "warmupSkipped": %s,\n' "$SKIP_WARMUP"
    if [ "$SKIP_WARMUP" = true ]; then
        printf '  "warmupDuration": null,\n'
    else
        printf '  "warmupDuration": "%s",\n' "$WARMUP_DURATION"
    fi
    printf '  "duration": "%s",\n' "$DURATION"
    printf '  "url": "%s",\n' "$(json_escape "$url")"
    printf '  "serviceImage": "%s",\n' "$SERVICE_IMAGE"
    printf '  "wrkImage": "%s"\n' "$WRK_IMAGE"
    printf '}\n'
} > "$metadata_path"

printf 'Running benchmark for %s...\n' "$DURATION"
"$ENGINE" run --rm --network "$NETWORK_NAME" \
    --cpuset-cpus "$WRK_CPUS" \
    --ulimit nofile=1048576:1048576 \
    --pids-limit -1 \
    "$WRK_IMAGE" -t "$THREADS" -c "$CONNECTIONS" \
    -d "$DURATION" --timeout 2s "${latency_args[@]}" "$url" 2>&1 | tee "$report_path"

printf 'Results: %s\n' "$RUN_DIRECTORY"
