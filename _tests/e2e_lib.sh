#!/usr/bin/env bash
# Shared helpers for the Quickwit E2E suite.
#
# This file is sourced by quickwit-e2e.sh. It intentionally does not enable
# `set -e`; the orchestrator owns shell options.

if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drycc-quickwit-e2e.XXXXXX")
  # shellcheck disable=SC2034  # read by quickwit-e2e.sh --list
  E2E_TMP_OWNED=1
fi
mkdir -p "$E2E_TMP/bin"

# Fixed namespace the quickwit chart and both fixtures are installed in; the
# _tests manifests hardcode it and the chart's on-cluster modes resolve
# drycc-database and drycc-storage namespace-locally. Not configurable
# (Registry/Storage fixed-NAMESPACE convention).
QUICKWIT_NAMESPACE=drycc-quickwit

log() { printf '\033[32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN: %s\033[0m\n' "$*" >&2; }
fail() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  dump_diagnostics
  exit 1
}

require_cmd() {
  local name
  for name in "$@"; do
    if ! command -v "$name" > /dev/null 2>&1; then
      fail "required command not found: $name"
    fi
  done
}

# wait_for <timeout-seconds> <command...>
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

# e2e_cluster_name: fixed name for reuse runs, unique per-invocation otherwise.
e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-quickwit-e2e-dev\n'
  else
    printf 'drycc-quickwit-e2e-%s-%s\n' "$$" "$(date +%s)"
  fi
}

# Background kubectl port-forwards register their PID here; cleanup stops
# every recorded forward. Helpers in later scenarios append to this list.
E2E_PORT_FORWARD_PIDS=()

record_port_forward_pid() {
  E2E_PORT_FORWARD_PIDS+=("$1")
}

stop_port_forwards() {
  local pid
  for pid in "${E2E_PORT_FORWARD_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2> /dev/null || true
    wait "$pid" 2> /dev/null || true
  done
  E2E_PORT_FORWARD_PIDS=()
}

# Rootless podman needs cgroup v2 (with user delegation) for kind nodes;
# fail loudly here instead of deep inside `kind create cluster`.
check_podman_prerequisites() {
  local rootless cgroup_version
  rootless=$(podman info --format '{{.Host.Security.Rootless}}' 2> /dev/null) \
    || fail "podman info failed; check that podman is usable for this user (rootless socket/service)"
  cgroup_version=$(podman info --format '{{.Host.CgroupsVersion}}' 2> /dev/null) || cgroup_version=
  if [ -z "$cgroup_version" ]; then
    # Older podman releases spell the template field without the "s".
    cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2> /dev/null) || cgroup_version=
  fi
  [ -n "$cgroup_version" ] || fail "could not determine the podman cgroup version"
  log "podman: rootless=$rootless cgroup=$cgroup_version"
  if [ "$rootless" = "true" ] && [ "$cgroup_version" != "v2" ]; then
    fail "rootless podman requires cgroup v2 for kind (found $cgroup_version); enable the unified cgroup hierarchy and user delegation"
  fi
}

setup_kind() {
  require_cmd podman kind kubectl helm curl python3
  # This harness always runs kind on podman, even on hosts that have the
  # docker CLI (a shared agent may have no Docker daemon); never override
  # an inherited provider choice.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  # Preflight: record tool versions. The host kind is authoritative
  # (Registry/Database convention): any valid version is used as-is and
  # recorded, not pinned. Helm v3 and v4 both run this chart's commands.
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  case "$helm_actual" in
    v3.* | v4.*) ;;
    *) fail "helm v3 or v4 required, found ${helm_actual:-unknown}" ;;
  esac
  check_podman_prerequisites
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  local config="$E2E_TMP/kind-$CLUSTER.yaml"
  cat > "$config" << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
EOF
  kind create cluster --name "$CLUSTER" --config "$config" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
}

# prepare_environment: cluster preflight only. The fixtures and chart install
# live in the `install` scenario so later scenarios can run against an
# uninstalled cluster or a reused one.
prepare_environment() {
  setup_kind
}

# dump_diagnostics: bounded failure diagnostics. The orchestrator's ERR
# trap (`dump_diagnostics; exit 1`) exits immediately afterwards, so
# disabling errexit here never lets a failing run continue.
dump_diagnostics() {
  trap - ERR
  set +e
  local dir="$E2E_TMP/diagnostics"
  mkdir -p "$dir"
  printf '\n===== diagnostics (%s) =====\n' "$dir" >&2
  if [ -n "${CLUSTER:-}" ] && command -v kubectl > /dev/null 2>&1 \
    && [ -f "${KUBECONFIG:-}" ]; then
    kubectl get nodes -o wide > "$dir/nodes.txt" 2>&1
    tail -n 20 "$dir/nodes.txt" >&2
    kubectl -n "$QUICKWIT_NAMESPACE" get pods,deploy,sts,svc,endpoints -o wide \
      > "$dir/namespace-resources.txt" 2>&1
    # Per-workload logs; every call is tolerant — the run already failed.
    local target
    for target in deploy/drycc-quickwit-metastore deploy/drycc-quickwit-control-plane \
      deploy/drycc-quickwit-janitor sts/drycc-quickwit-indexer sts/drycc-quickwit-searcher \
      deploy/drycc-database deploy/drycc-storage; do
      kubectl -n "$QUICKWIT_NAMESPACE" logs "$target" --tail=100 \
        > "$dir/logs-$(printf '%s' "$target" | tr '/' '-').txt" 2>&1
    done
    kubectl -n "$QUICKWIT_NAMESPACE" get events --sort-by=.lastTimestamp \
      > "$dir/events.txt" 2>&1
    tail -n 20 "$dir/namespace-resources.txt" >&2
    tail -n 20 "$dir/events.txt" >&2
    # Any client-side logs written under $E2E_TMP are collected here; without
    # them a CI failure whose detail never reached stdout is undiagnosable.
    local log_file
    for log_file in "$E2E_TMP"/*.log; do
      [ -f "$log_file" ] || continue
      cp "$log_file" "$dir/" 2> /dev/null
      echo "--- $(basename "$log_file") (tail) ---" >&2
      tail -n 40 "$log_file" >&2
    done
  fi
}

cleanup() {
  set +e
  stop_port_forwards
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_REUSE:-0}" != "1" ] && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}
