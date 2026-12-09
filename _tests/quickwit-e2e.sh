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
#                          (REQUIRED: injected by Woodpecker, no default)
#   DEV_REGISTRY           image registry the image is built into and the
#                          chart is installed from (REQUIRED: injected by
#                          Woodpecker, no default)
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

CLUSTER=$(e2e_cluster_name)
if [ "$E2E_REUSE" = "1" ]; then
  mkdir -p "$HOME/.cache/drycc-quickwit-e2e"
fi
# The cluster name is always harness-generated: an inherited CLUSTER names a
# resource this run did not create, and cleanup only ever deletes run-owned
# resources (RUN_CREATED_CLUSTER in e2e_lib.sh). Fresh runs keep their
# kubeconfig under the owned $E2E_TMP; reuse runs keep it outside, in the
# dev cache, so it survives the tmp cleanup between runs.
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
#   ingest-search    ingest an NDJSON batch with commit=force through the
#                    indexer Service, search it back through the searcher
#                    Service, and assert the split objects in RustFS.
#   fluent-bit       the production write path: fluent-bit's quickwit output
#                    ships gzip NDJSON into logs-<namespace>; assert the
#                    shipped batch searches back through the quickwit API.
#   grafana          the production read path: grafana queries the
#                    controller's _elastic/_msearch proxy; assert quickwit
#                    serves the same NDJSON msearch request with an ES-
#                    shaped response carrying the batch in _source.
#   persistence      replace every quickwit pod and prove the hit set is
#                    unchanged (metadata from PostgreSQL, splits from RustFS).
#   retention        (extended) create an index with a 1-minute retention
#                    and an every-minute evaluation schedule, and prove the
#                    janitor marks the expired split MarkedForDeletion while
#                    the `logs` template retention is untouched.
#   upgrade-idempotency
#                    (extended) re-run helm upgrade with the same values, let
#                    the hook Job take its update branch, and prove the
#                    release, workloads, template, and data all survive.
CORE_SCENARIOS=(install template ingest-search fluent-bit grafana persistence)
EXTENDED_SCENARIOS=(retention upgrade-idempotency)

# scenario_install: build and preload the images, install both fixtures and
# the chart in its default on-cluster modes, then assert the install contract
# with bounded waits: all five workloads Ready, the quickwit bucket created
# by init-quickwit, the metastore migrations applied, every /health/readyz
# answering 200, and the hook Job's `logs` index template present.

# scenario_template: the chart-rendered `logs` index template, asserted as
# exact JSON through the indexer forward — template_id, the index id
# patterns fluent-bit relies on, and the retention period from
# logIndexRetention (chart default "30 days"; _tests/values.yaml does not
# override it).

# scenario_ingest_search: the production log path end to end — an NDJSON
# batch into a logs-* index through the indexer (commit=force), the same
# docs back through a searcher field query, and the split objects in RustFS.
# The index auto-creates from the template on first ingest (verified live
# against 0.9.3; see the note on E2E_TEST_INDEX in e2e_lib.sh).

# scenario_fluent_bit: the production WRITE path. fluent-bit's quickwit
# output (charts/fluentbit: Name quickwit, Base_URL drycc-quickwit-indexer:
# 7280, Compress true, Index_Name logs-<namespace_name>) ships the same
# gzip NDJSON body this scenario posts into logs-e2e — the index every pod
# in the namespace shares, filtered per run by the marker pod.

# scenario_grafana: the production READ path. grafana queries the
# controller's /v2/quickwit/<workspace>/_elastic/_msearch; the controller
# isolates the workspace by rewriting the header indexes to the app's
# indexes and forwards the same NDJSON to the searcher's ES-compatible
# endpoint. This scenario ships a batch and serves that exact request,
# asserting the ES-shaped response carries the batch back in _source.

# scenario_persistence: replace every quickwit pod and prove nothing was
# local-only — metadata from PostgreSQL, splits from RustFS. The hit set is
# compared exactly against the ingested batch both before and after the
# replacement (a 200 with fewer or different hits is a failure), and the
# hook Job's template must survive too. Self-contained: an E2E_ONLY run on
# a reused cluster ingests its own batch first (a fresh index per run
# marker).

# scenario_retention: the janitor enforces retention end to end. A dedicated
# index with a 1-minute retention expires within one janitor cycle; the
# strong contract (verified live against 0.9.3) is that the janitor removes
# BOTH the index metadata and its split objects, so the poll requires index
# 404 AND an empty indexes/<uid> listing. Self-contained: ensure_base_install
# runs the full install on a fresh cluster.

# scenario_upgrade_idempotency: re-run helm upgrade with the same values and
# the kept image tag — the hook Job takes its update branch (template exists
# → 200 → PUT) — and nothing may move: the release stays deployed, all five
# workloads roll out, the template still matches the chart's rendered
# values, and the ingested batch still searches in full. Self-contained via
# ensure_base_install; an E2E_ONLY run ingests its own batch first.

selected_scenarios() {
  local all=("${CORE_SCENARIOS[@]+"${CORE_SCENARIOS[@]}"}")
  if [ "$PROFILE" = "extended" ]; then
    all+=("${EXTENDED_SCENARIOS[@]+"${EXTENDED_SCENARIOS[@]}"}")
  fi
  if [ -n "$E2E_ONLY" ]; then
    # Comma-separated scenarios run in one process: they share the run
    # marker, which is exactly what the ingest-search → grafana sequence
    # regression needs.
    printf '%s\n' "$E2E_ONLY" | tr ',' '\n'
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
