#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ─── Colors ───
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
fail()  { echo -e "${RED}[FAIL]${NC}  $*"; }

get_job_env_value() {
    local job_name="$1"
    local env_name="$2"
    local env_lines value

    env_lines=$(kubectl get job "$job_name" -o go-template='{{range .spec.template.spec.containers}}{{if eq .name "client"}}{{range .env}}{{printf "%s=%s\n" .name .value}}{{end}}{{end}}{{end}}' 2>/dev/null || true)
    value=$(echo "$env_lines" | awk -F= -v key="$env_name" '$1 == key { print substr($0, index($0, "=") + 1); exit }')

    if [[ -z "$value" ]]; then
        echo "N/A"
    else
        echo "$value"
    fi
}

print_client_config_summary() {
    local job_name="$1"
    local num_requests concurrency h1_keepalive h1_max_idle

    num_requests=$(get_job_env_value "$job_name" "NUM_REQUESTS")
    concurrency=$(get_job_env_value "$job_name" "CONCURRENCY")
    h1_keepalive=$(get_job_env_value "$job_name" "H1_KEEPALIVE")
    h1_max_idle=$(get_job_env_value "$job_name" "H1_MAX_IDLE_CONNS_PER_HOST")

    echo "▶ Client Config:"
    printf "    %-30s %s\n" "NUM_REQUESTS" "$num_requests"
    printf "    %-30s %s\n" "CONCURRENCY" "$concurrency"
    printf "    %-30s %s\n" "H1_KEEPALIVE" "$h1_keepalive"
    printf "    %-30s %s\n" "H1_MAX_IDLE_CONNS_PER_HOST" "$h1_max_idle"
    echo ""
}

calculate_fairness_metrics() {
    local counts_str="$1"
    awk '
    BEGIN {
        n = 0
        sum = 0
        sumsq = 0
    }
    {
        for (i = 1; i <= NF; i++) {
            x = $i + 0
            n++
            sum += x
            sumsq += x * x
        }
    }
    END {
        if (n == 0 || sum == 0 || sumsq == 0) {
            print "N/A N/A"
            exit
        }

        mean = sum / n
        jfi = (sum * sum) / (n * sumsq)
        variance = (sumsq / n) - (mean * mean)
        if (variance < 0) {
            variance = 0
        }
        cv = sqrt(variance) / mean

        printf "%.4f %.4f\n", jfi, cv
    }
    ' <<<"$counts_str"
}

print_fairness_metrics() {
    local protocol_label="$1"
    shift
    local counts=("$@")
    local metrics jfi cv

    metrics=$(calculate_fairness_metrics "${counts[*]}")
    jfi=$(echo "$metrics" | awk '{print $1}')
    cv=$(echo "$metrics" | awk '{print $2}')

    echo ""
    echo "    Fairness Metrics (${protocol_label})"
    printf "      %-28s %s\n" "Jain's Fairness Index" "$jfi"
    printf "      %-28s %s\n" "CV (coefficient variation)" "$cv"
}

# ─── Prerequisite checks ───
check_prerequisites() {
    local missing=()
    for cmd in kubectl docker; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        fail "Missing required tools: ${missing[*]}"
        echo ""
        echo "Install them first:"
        echo "  kubectl: https://kubernetes.io/docs/tasks/tools/"
        echo "  docker:  https://docs.docker.com/get-docker/"
        exit 1
    fi
    ok "All prerequisites found"
}

# ─── Build images ───
build_images() {
    info "Building server image..."
    docker build -t http2-lb-test-server:local -f "${SCRIPT_DIR}/server/Dockerfile" "${SCRIPT_DIR}/server"
    ok "Server image built"

    info "Building client image..."
    docker build -t http2-lb-test-client:local -f "${SCRIPT_DIR}/client/Dockerfile" "${SCRIPT_DIR}/client"
    ok "Client image built"
}

# ─── Deploy to cluster ───
deploy() {
    info "Deploying backend and ClusterIP service..."
    kubectl apply -f "${SCRIPT_DIR}/manifest.yaml"

    info "Waiting for backend pods to be ready..."
    if ! kubectl rollout status deployment/backend --timeout=120s; then
        warn "rollout status timed out, checking pod readiness directly..."
        kubectl wait --for=condition=ready pod -l app=backend --timeout=60s
    fi
    local desired_replicas ready_replicas
    desired_replicas=$(kubectl get deployment/backend -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "?")
    ready_replicas=$(kubectl get deployment/backend -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    [[ -z "$ready_replicas" ]] && ready_replicas="0"
    ok "Backend pods ready (${ready_replicas}/${desired_replicas})"

    echo ""
    info "Backend pods:"
    kubectl get pods -l app=backend -o wide
    echo ""
}

# ─── Run test ───
run_test() {
    # Delete previous job if exists
    kubectl delete job lb-test-client --ignore-not-found >/dev/null 2>&1
    sleep 2

    # Reset backend server logs (restart pods to zero the request counters)
    info "Restarting backend pods to reset request counters..."
    kubectl rollout restart deployment/backend
    kubectl rollout status deployment/backend --timeout=120s
    sleep 3

    info "Starting test client job..."
    kubectl apply -f "${SCRIPT_DIR}/manifest.yaml"

    info "Waiting for test to complete..."
    kubectl wait --for=condition=complete job/lb-test-client --timeout=120s 2>/dev/null || true
    sleep 2

    echo ""
    echo "============================================================"
    echo "  TEST RESULTS (Single Client)"
    echo "============================================================"
    echo ""

    print_client_config_summary "lb-test-client"

    # List client pods
    echo "▶ Client Pods:"
    kubectl get pods -l job-name=lb-test-client --no-headers \
        -o custom-columns='NAME:.metadata.name,STATUS:.status.phase' | \
    while read -r name phase; do
        printf "    %-50s %s\n" "$name" "$phase"
    done
    echo ""

    # Aggregate per-backend counts from server logs
    local backend_pods
    backend_pods=$(kubectl get pods -l app=backend -o jsonpath='{.items[*].metadata.name}')

    local tmpdir
    tmpdir=$(mktemp -d)

    for pod in $backend_pods; do
        local logs
        logs=$(kubectl logs "$pod" 2>/dev/null || echo "")
        local h1 h2
        h1=$(echo "$logs" | grep -c "proto=HTTP/1.1" || true)
        h2=$(echo "$logs" | grep -c "proto=HTTP/2.0" || true)
        echo "$h1" > "${tmpdir}/${pod}.h1"
        echo "$h2" > "${tmpdir}/${pod}.h2"
    done

    echo "▶ HTTP/1.1 — Backend pod distribution"
    echo ""

    local h1_total=0
    local h1_max=0
    for pod in $backend_pods; do
        local h1
        h1=$(cat "${tmpdir}/${pod}.h1")
        h1_total=$((h1_total + h1))
        if [[ $h1 -gt $h1_max ]]; then h1_max=$h1; fi
    done

    for pod in $(echo "$backend_pods" | tr ' ' '\n' | sort); do
        local h1
        h1=$(cat "${tmpdir}/${pod}.h1")
        local pct=0
        if [[ $h1_total -gt 0 ]]; then pct=$((h1 * 100 / h1_total)); fi
        local bar=""
        if [[ $h1_max -gt 0 && $h1 -gt 0 ]]; then
            local barlen=$((h1 * 50 / h1_max))
            [[ $barlen -eq 0 ]] && barlen=1
            bar=$(printf '%0.s█' $(seq 1 "$barlen"))
        fi
        printf "    %-40s %s %d (%d%%)\n" "$pod" "$bar" "$h1" "$pct"
    done

    local h1_counts=()
    for pod in $backend_pods; do
        h1_counts+=("$(cat "${tmpdir}/${pod}.h1")")
    done
    print_fairness_metrics "HTTP/1.1" "${h1_counts[@]}"

    echo ""
    echo "▶ HTTP/2 — Backend pod distribution"
    echo ""

    local h2_total=0
    local h2_max=0
    for pod in $backend_pods; do
        local h2
        h2=$(cat "${tmpdir}/${pod}.h2")
        h2_total=$((h2_total + h2))
        if [[ $h2 -gt $h2_max ]]; then h2_max=$h2; fi
    done

    for pod in $(echo "$backend_pods" | tr ' ' '\n' | sort); do
        local h2
        h2=$(cat "${tmpdir}/${pod}.h2")
        local pct=0
        if [[ $h2_total -gt 0 ]]; then pct=$((h2 * 100 / h2_total)); fi
        local bar=""
        if [[ $h2_max -gt 0 && $h2 -gt 0 ]]; then
            local barlen=$((h2 * 50 / h2_max))
            [[ $barlen -eq 0 ]] && barlen=1
            bar=$(printf '%0.s█' $(seq 1 "$barlen"))
        fi
        printf "    %-40s %s %d (%d%%)\n" "$pod" "$bar" "$h2" "$pct"
    done

    local h2_counts=()
    for pod in $backend_pods; do
        h2_counts+=("$(cat "${tmpdir}/${pod}.h2")")
    done
    print_fairness_metrics "HTTP/2" "${h2_counts[@]}"

    rm -rf "$tmpdir"

    echo ""
    echo "============================================================"
}

# ─── Run multi-client test ───
run_multi_test() {
    # Delete previous multi-client job if exists
    kubectl delete job lb-test-multi-client --ignore-not-found >/dev/null 2>&1
    sleep 2

    # Reset backend server logs (restart pods to zero the request counters)
    info "Restarting backend pods to reset request counters..."
    kubectl rollout restart deployment/backend
    kubectl rollout status deployment/backend --timeout=120s
    sleep 3

    info "Starting multi-client test job..."
    kubectl apply -f "${SCRIPT_DIR}/manifest-multi.yaml"

    local desired_completions desired_parallelism
    desired_completions=$(kubectl get job lb-test-multi-client -o jsonpath='{.spec.completions}' 2>/dev/null || echo "?")
    desired_parallelism=$(kubectl get job lb-test-multi-client -o jsonpath='{.spec.parallelism}' 2>/dev/null || echo "?")
    info "Multi-client config: completions=${desired_completions}, parallelism=${desired_parallelism}"

    info "Waiting for all client pods to complete..."
    kubectl wait --for=condition=complete job/lb-test-multi-client --timeout=300s 2>/dev/null || true
    sleep 2

    echo ""
    echo "============================================================"
    echo "  MULTI-CLIENT TEST RESULTS"
    echo "============================================================"
    echo ""

    print_client_config_summary "lb-test-multi-client"

    # List client pods
    echo "▶ Client Pods:"
    kubectl get pods -l job-name=lb-test-multi-client --no-headers \
        -o custom-columns='NAME:.metadata.name,STATUS:.status.phase' | \
    while read -r name phase; do
        printf "    %-50s %s\n" "$name" "$phase"
    done
    echo ""

    # List backend pods after rollout restart (pod names may change)
    local backend_pods
    backend_pods=$(kubectl get pods -l app=backend -o jsonpath='{.items[*].metadata.name}')

    # Aggregate protocol counts from server logs.
    # Log format: ... (proto=HTTP/1.1, count=N) or (proto=HTTP/2.0, count=N)

    # Store temporary counters in files (portable across older bash versions)
    local tmpdir
    tmpdir=$(mktemp -d)

    for pod in $backend_pods; do
        local logs
        logs=$(kubectl logs "$pod" 2>/dev/null || echo "")
        local h1 h2
        h1=$(echo "$logs" | grep -c "proto=HTTP/1.1" || true)
        h2=$(echo "$logs" | grep -c "proto=HTTP/2.0" || true)
        echo "$h1" > "${tmpdir}/${pod}.h1"
        echo "$h2" > "${tmpdir}/${pod}.h2"
    done

    echo "▶ HTTP/1.1 — Backend pod distribution"
    echo ""

    local h1_total=0
    local h1_max=0
    for pod in $backend_pods; do
        local h1
        h1=$(cat "${tmpdir}/${pod}.h1")
        h1_total=$((h1_total + h1))
        if [[ $h1 -gt $h1_max ]]; then h1_max=$h1; fi
    done

    for pod in $(echo "$backend_pods" | tr ' ' '\n' | sort); do
        local h1
        h1=$(cat "${tmpdir}/${pod}.h1")
        local pct=0
        if [[ $h1_total -gt 0 ]]; then pct=$((h1 * 100 / h1_total)); fi
        local bar=""
        if [[ $h1_max -gt 0 && $h1 -gt 0 ]]; then
            local barlen=$((h1 * 50 / h1_max))
            [[ $barlen -eq 0 ]] && barlen=1
            bar=$(printf '%0.s█' $(seq 1 "$barlen"))
        fi
        printf "    %-40s %s %d (%d%%)\n" "$pod" "$bar" "$h1" "$pct"
    done

    local h1_counts=()
    for pod in $backend_pods; do
        h1_counts+=("$(cat "${tmpdir}/${pod}.h1")")
    done
    print_fairness_metrics "HTTP/1.1" "${h1_counts[@]}"

    echo ""

    echo "▶ HTTP/2 — Backend pod distribution"
    echo ""

    local h2_total=0
    local h2_max=0
    for pod in $backend_pods; do
        local h2
        h2=$(cat "${tmpdir}/${pod}.h2")
        h2_total=$((h2_total + h2))
        if [[ $h2 -gt $h2_max ]]; then
            h2_max=$h2
        fi
    done

    for pod in $(echo "$backend_pods" | tr ' ' '\n' | sort); do
        local h2
        h2=$(cat "${tmpdir}/${pod}.h2")
        local pct=0
        if [[ $h2_total -gt 0 ]]; then
            pct=$((h2 * 100 / h2_total))
        fi
        local bar=""
        if [[ $h2_max -gt 0 && $h2 -gt 0 ]]; then
            local barlen=$((h2 * 50 / h2_max))
            [[ $barlen -eq 0 ]] && barlen=1
            bar=$(printf '%0.s█' $(seq 1 "$barlen"))
        fi
        printf "    %-40s %s %d (%d%%)\n" "$pod" "$bar" "$h2" "$pct"
    done

    local h2_counts=()
    for pod in $backend_pods; do
        h2_counts+=("$(cat "${tmpdir}/${pod}.h2")")
    done
    print_fairness_metrics "HTTP/2" "${h2_counts[@]}"

    rm -rf "$tmpdir"

    echo ""
    echo "============================================================"
}

# ─── Cleanup ───
cleanup() {
    info "Cleaning up..."
    kubectl delete -f "${SCRIPT_DIR}/manifest-multi.yaml" --ignore-not-found 2>/dev/null
    kubectl delete -f "${SCRIPT_DIR}/manifest.yaml" --ignore-not-found
    ok "Resources deleted"
}

# ─── Main ───
main() {
    echo "============================================================"
    echo "  HTTP/2 + ClusterIP Load Balancing Test"
    echo "============================================================"
    echo ""

    case "${1:-run}" in
        run|single)
            trap cleanup EXIT
            check_prerequisites
            build_images
            deploy
            run_test
            ;;
        multi)
            trap cleanup EXIT
            check_prerequisites
            build_images
            deploy
            run_multi_test
            ;;
        cleanup)
            cleanup
            ;;
        *)
            echo "Usage: $0 <command>"
            echo ""
            echo "Commands:"
            echo "  run, single   Run single-client test (HTTP/1.1 & HTTP/2)"
            echo "  multi         Run multi-client test (parallelism from manifest-multi.yaml)"
            echo "  cleanup       Delete all test resources from the cluster"
            exit 1
            ;;
    esac
}

main "$@"