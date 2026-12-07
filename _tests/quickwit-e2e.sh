#!/usr/bin/env bash
# Quickwit component E2E orchestrator (kind).
#
# Usage:
#   _tests/quickwit-e2e.sh --list
#   _tests/quickwit-e2e.sh [--only <scenario>]
#
# Environment:
#   PROFILE=core|extended  scenario profile (default: core)
#   E2E_REUSE=1            reuse a fixed kind cluster for development
#   E2E_KEEP=1             keep the cluster and artifacts when the run fails
#   E2E_ONLY=<scenario>    run one scenario
#   VERSION                quickwit image tag built and installed
#                          (default: e2e-<git short sha>-<epoch>)
#   CODENAME               base image codename for make podman-build
#                          (default: trixie)
#   RUSTFS_IMAGE           digest-pinned RustFS storage fixture image
#                          preloaded into kind (see _tests/README.md)
#   POSTGRES_IMAGE         digest-pinned postgres:18 metastore fixture image
#                          preloaded into kind (see _tests/README.md)
#
# Scenario names use hyphens everywhere the user sees them; they map to
# scenario_<underscored> shell functions below.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/e2e_lib.sh"

PROFILE=${PROFILE:-core}
E2E_REUSE=${E2E_REUSE:-0}
E2E_KEEP=${E2E_KEEP:-0}
E2E_ONLY=${E2E_ONLY:-}
export REPO_ROOT
export PROFILE E2E_REUSE E2E_KEEP E2E_ONLY

CLUSTER=${CLUSTER:-$(e2e_cluster_name)}
if [ "$E2E_REUSE" = "1" ]; then
  mkdir -p "$HOME/.cache/drycc-quickwit-e2e"
  export KUBECONFIG=${KUBECONFIG:-$HOME/.cache/drycc-quickwit-e2e/kubeconfig-$CLUSTER}
else
  export KUBECONFIG=${KUBECONFIG:-$E2E_TMP/kubeconfig}
fi
export CLUSTER KUBECONFIG
export PATH="$E2E_TMP/bin:$PATH"

usage() {
  cat << 'EOF'
Usage: _tests/quickwit-e2e.sh [--list] [--only <scenario>] [--help]

Runs the Quickwit component E2E suite against a disposable kind cluster.

  --list              print the scenario names for the selected profile
  --only <scenario>   run one scenario by its hyphenated name
  --help              print this usage

Environment:
  PROFILE=core|extended  scenario profile (default: core)
  E2E_REUSE=1            reuse the fixed drycc-quickwit-e2e-dev cluster
  E2E_KEEP=1             keep the cluster and artifacts after the run
  E2E_ONLY=<scenario>    same as --only

Core scenarios:     install, template, ingest-search, persistence
Extended scenarios: retention, upgrade-idempotency (appended to core)
EOF
}

# Scenario registry (filled in by the scenario tasks):
#   install          build and preload the images, install the PostgreSQL and
#                    RustFS fixtures and the quickwit chart in its default
#                    on-cluster modes, and assert the install contract: all
#                    five workloads Ready, the init-created bucket, the
#                    metastore tables, and the hook Job's `logs` template.
#   template         assert the chart-rendered index template through the
#                    indexer REST API (exact JSON: id, patterns, retention).
#   ingest-search    ingest an NDJSON batch with commit=wait through the
#                    indexer Service, search it back through the searcher
#                    Service, and assert the split objects in RustFS.
#   persistence      replace every quickwit pod and prove the hit set is
#                    unchanged (metadata from PostgreSQL, splits from RustFS).
#   retention        (extended) create an index with a 1-second retention,
#                    and prove the janitor removes the expired data while the
#                    `logs` template retention is untouched.
#   upgrade-idempotency
#                    (extended) re-run helm upgrade with the same values, let
#                    the hook Job take its update branch, and prove the
#                    release, workloads, template, and data all survive.
CORE_SCENARIOS=(install template ingest-search persistence)
EXTENDED_SCENARIOS=(retention upgrade-idempotency)

selected_scenarios() {
  local all=("${CORE_SCENARIOS[@]+"${CORE_SCENARIOS[@]}"}")
  if [ "$PROFILE" = "extended" ]; then
    all+=("${EXTENDED_SCENARIOS[@]+"${EXTENDED_SCENARIOS[@]}"}")
  fi
  if [ -n "$E2E_ONLY" ]; then
    printf '%s\n' "$E2E_ONLY"
    return
  fi
  printf '%s\n' "${all[@]+"${all[@]}"}"
}

run_scenario() {
  local name=$1
  local function_name="scenario_${name//-/_}"
  log "scenario $name"
  "$function_name"
  log "PASS $name"
}

scenario_unknown() {
  printf 'unknown scenario: %s\n' "$1" >&2
  usage >&2
  exit 2
}

main() {
  case "$PROFILE" in
    core | extended) ;;
    *)
      printf 'invalid PROFILE: %s (expected core or extended)\n' "$PROFILE" >&2
      usage >&2
      exit 2
      ;;
  esac

  if [ "${1:-}" = "--help" ]; then
    usage
    return
  fi

  if [ "${1:-}" = "--list" ]; then
    selected_scenarios
    # --list never creates a cluster; drop only a temp dir this run owns.
    if [ "${E2E_TMP_OWNED:-0}" = "1" ]; then
      rm -rf "$E2E_TMP"
    fi
    return
  fi

  if [ "${1:-}" = "--only" ]; then
    if [ $# -lt 2 ]; then
      printf -- '--only requires a scenario name\n' >&2
      usage >&2
      exit 2
    fi
    E2E_ONLY=$2
    export E2E_ONLY
  fi

  # Validate the full scenario list before any cluster work, so an unknown
  # name fails fast with usage and exit 2 instead of mid-run.
  local scenario
  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    if ! declare -F "scenario_${scenario//-/_}" > /dev/null; then
      scenario_unknown "$scenario"
    fi
  done < <(selected_scenarios)

  trap cleanup EXIT
  # dump_diagnostics disables errexit while collecting; exit immediately so
  # a failing command cannot let the run continue past the first failure.
  trap 'dump_diagnostics; exit 1' ERR

  prepare_environment

  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    run_scenario "$scenario"
  done < <(selected_scenarios)
}

main "$@"
