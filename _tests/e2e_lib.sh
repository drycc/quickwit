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

# Fixture images preloaded into the run's kind cluster so no pod ever depends
# on in-cluster registry egress.
#
# POSTGRES_IMAGE pins the upstream manifest-list digest (the index digest, so
# linux/amd64 and linux/arm64 both resolve; verified against the upstream
# index for the postgres:18 tag — the PG major the Database component ships).
# The Deployment references the tag only: podman save rewrites the manifest,
# so a digest-pinned reference can never resolve from a preloaded archive.
# kind_load_image pulls the digest-pinned reference (content verification)
# and re-tags before saving.
POSTGRES_IMAGE=${POSTGRES_IMAGE:-docker.io/library/postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328}
# Loaded by build_and_load in a later task (the chart's netcat init image).
# shellcheck disable=SC2034  # consumed by build_and_load
PYTHON_DEV_IMAGE=registry.drycc.cc/drycc/python-dev:latest

# RustFS object-storage fixture image, pinned by digest (Database/Registry
# E2E precedent): MinIO's former public repositories no longer allow
# anonymous manifest reads, and RustFS provides the S3 core API quickwit's
# storage config needs. The digest was verified against the upstream
# manifest list (linux/amd64 + linux/arm64). The Deployment references the
# tag only: podman save rewrites the manifest, so a digest-pinned reference
# can never resolve from a preloaded archive. kind_load_image pulls the
# digest-pinned reference (content verification) and re-tags before saving.
RUSTFS_IMAGE=${RUSTFS_IMAGE:-docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}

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

# ------------------------------------------------------- install helpers

# kind_load_retry <archive>: kind load image-archive with bounded retries
# (Registry/Controller harness convention).
kind_load_retry() {
  local archive=$1
  local attempt
  for attempt in 1 2 3; do
    if kind load image-archive "$archive" --name "$CLUSTER"; then
      return 0
    fi
    warn "kind load failed, retry $attempt/3"
    sleep 3
  done
  return 1
}

# kind_load_image <image>: pull on the host if absent, then load into this
# run's kind cluster so pods never depend on in-cluster registry egress.
# `kind load docker-image` shells out to the docker CLI for the host-side
# inspect/save even under the podman provider, so save a docker-archive
# with podman and load that instead. A digest-pinned reference is always
# pulled (verifying the pinned content) and re-tagged so the saved archive
# carries the tag the manifests reference (Registry/Database E2E precedent).
kind_load_image() {
  local image=$1
  local tagged=${image%%@*}
  log "preload image $image into kind cluster $CLUSTER"
  case "$image" in
    *@*)
      podman pull "$image" \
        || fail "could not pull the digest-pinned image $image"
      podman tag "$image" "$tagged" \
        || fail "could not re-tag $image as $tagged"
      ;;
    *)
      podman image exists "$image" || podman pull "$image" \
        || fail "could not pull the test image $image"
      ;;
  esac
  local archive
  archive="$E2E_TMP/$(printf '%s' "$tagged" | tr '/:@' '___').tar"
  podman save --format docker-archive -o "$archive" "$tagged" > /dev/null \
    || fail "podman save failed for $tagged"
  kind_load_retry "$archive" || fail "kind load image-archive failed for $tagged"
  rm -f "$archive"
}

# assert_preloaded_images <repository:tag>...: every reference must exist
# in the owned control-plane node's containerd image store, so no pod ever
# needs in-cluster registry egress. Only names are printed, never content.
assert_preloaded_images() {
  local node="$CLUSTER-control-plane"
  local listing ref repo tag
  listing=$(podman exec "$node" crictl images) \
    || fail "crictl images failed in $node"
  for ref in "$@"; do
    repo=${ref%:*}
    tag=${ref##*:}
    if ! printf '%s\n' "$listing" | awk -v r="$repo" -v t="$tag" \
      '$1 == r && $2 == t { found = 1 } END { exit !found }'; then
      fail "preloaded image missing from $node: $ref"
    fi
    log "preloaded image present in $node: $repo:$tag"
  done
}

# install_database_fixture: the PostgreSQL backend the chart's default
# on-cluster database mode expects. The chart helper hardcodes
# postgres://...@drycc-database:5432/quickwit and reads the database-creds
# Secret (user/password), so the fixture Service and Secret names are fixed
# by the chart, not by this harness. The `quickwit` database is created at
# first boot by POSTGRES_DB; the metastore migrations run against it later
# and the install scenario asserts that.
install_database_fixture() {
  log "install PostgreSQL fixture into $QUICKWIT_NAMESPACE"
  kind_load_image "$POSTGRES_IMAGE"
  # The fixture runs before the chart install, so it owns namespace
  # creation; helm --create-namespace later is a no-op on the same name.
  kubectl create namespace "$QUICKWIT_NAMESPACE" --dry-run=client -o yaml \
    | kubectl apply -f -
  kubectl apply -f "$REPO_ROOT/_tests/postgres.yaml"
  kubectl -n "$QUICKWIT_NAMESPACE" rollout status deployment/drycc-database --timeout=300s
  wait_database_ready
}

# wait_database_ready: bounded wait for the fixture's pg_isready.
wait_database_ready() {
  log "wait for the PostgreSQL fixture to accept connections"
  wait_for 120 kubectl -n "$QUICKWIT_NAMESPACE" exec deploy/drycc-database -- \
    pg_isready -U e2e-quickwit -d quickwit \
    || fail "postgres fixture never became ready (pg_isready)"
}

# install_storage_fixture: the RustFS S3 backend the chart's default
# on-cluster storage mode expects. The chart helper hardcodes
# DRYCC_STORAGE_ENDPOINT=http://drycc-storage:9000 and reads the
# storage-creds Secret (accesskey/secretkey), so the fixture Service and
# Secret names are fixed by the chart, not by this harness. The quickwit
# bucket is NOT pre-created here: init-quickwit creates it at startup and
# the install scenario asserts that.
install_storage_fixture() {
  log "install RustFS storage fixture into $QUICKWIT_NAMESPACE"
  kind_load_image "$RUSTFS_IMAGE"
  kubectl create namespace "$QUICKWIT_NAMESPACE" --dry-run=client -o yaml \
    | kubectl apply -f -
  kubectl apply -f "$REPO_ROOT/_tests/rustfs.yaml"
  kubectl -n "$QUICKWIT_NAMESPACE" rollout status deployment/drycc-storage --timeout=300s
}

# QUICKWIT_IMAGE_REPO: the reference the chart renders with its default
# values (imageRegistry: registry.drycc.cc, imageOrg: drycc); build_and_load
# builds exactly this repository so the preloaded reference matches.
QUICKWIT_IMAGE_REPO=registry.drycc.cc/drycc/quickwit

# build_and_load: build the quickwit image with a unique per-run tag and
# preload it, the python-dev init image, and both fixture images into this
# run's kind cluster. VERSION defaults to e2e-<git short sha>-<epoch>
# (unique per run, traceable to the commit) and is exported for
# install_chart's --set imageTag. CODENAME selects the base image tag the
# Dockerfile builds from (the CI build secret's current value is trixie).
build_and_load() {
  require_cmd make git
  VERSION=${VERSION:-e2e-$(git -C "$REPO_ROOT" rev-parse --short HEAD)-$(date +%s)}
  export VERSION
  log "build quickwit image $QUICKWIT_IMAGE_REPO:$VERSION"
  make -C "$REPO_ROOT" podman-build \
    DRYCC_REGISTRY=registry.drycc.cc VERSION="$VERSION" CODENAME="${CODENAME:-trixie}"
  kind_load_image "$QUICKWIT_IMAGE_REPO:$VERSION"
  kind_load_image "$PYTHON_DEV_IMAGE"
  kind_load_image "$RUSTFS_IMAGE"
  kind_load_image "$POSTGRES_IMAGE"
  assert_preloaded_images \
    "$QUICKWIT_IMAGE_REPO:$VERSION" "$PYTHON_DEV_IMAGE" \
    "${RUSTFS_IMAGE%%@*}" "${POSTGRES_IMAGE%%@*}"
}

# install_chart: resolve the common library dependency from the Drycc OCI
# registry, then install the chart in its DEFAULT modes (_tests/values.yaml
# carries no databaseUrl/storageEndpoint overrides — the fixtures provide
# the Services and Secrets the chart hardcodes). Images are preloaded into
# kind, so the pull policy must be IfNotPresent, never Always.
install_chart() {
  local tag=${VERSION:?VERSION is not set; build_and_load must run first}
  log "helm dependency build charts/quickwit (common from oci://registry.drycc.cc)"
  helm dependency build "$REPO_ROOT/charts/quickwit"
  log "install quickwit chart into $QUICKWIT_NAMESPACE with imageTag=$tag"
  helm upgrade --install quickwit "$REPO_ROOT/charts/quickwit" \
    -n "$QUICKWIT_NAMESPACE" --create-namespace \
    -f "$REPO_ROOT/_tests/values.yaml" \
    --set imageTag="$tag" \
    --set imagePullPolicy=IfNotPresent
}

# ensure_base_install: make the default chart install exist before an
# extended scenario runs, so `E2E_ONLY=retention`/`E2E_ONLY=upgrade-idempotency`
# are self-contained on a fresh cluster. When the release is already
# installed (a reused cluster, or an earlier scenario in the same run) it is
# reused as-is; otherwise the full install path runs.
ensure_base_install() {
  if helm status quickwit -n "$QUICKWIT_NAMESPACE" > /dev/null 2>&1; then
    log "base quickwit release already installed in $QUICKWIT_NAMESPACE; reusing it"
    wait_workloads_ready
    return 0
  fi
  log "no base quickwit release in $QUICKWIT_NAMESPACE; running the self-contained install"
  build_and_load
  install_database_fixture
  install_storage_fixture
  install_chart
  wait_workloads_ready
}

# upgrade_chart <values-file>: helm upgrade the existing quickwit release
# with <values-file>, keeping the installed imageTag and the preloaded
# IfNotPresent policy. The tag comes from VERSION when this process built
# the image; on a reused cluster (VERSION unset) it is derived from the live
# metastore Deployment image so the upgrade never resets the tag to the
# chart default. The release must already exist (ensure_base_install
# guarantees it); this is `helm upgrade`, not `--install`. The common
# dependency is (re)built first, matching install_chart.
upgrade_chart() {
  local values=$1 tag image
  tag=${VERSION:-}
  if [ -z "$tag" ]; then
    image=$(kubectl -n "$QUICKWIT_NAMESPACE" get deployment drycc-quickwit-metastore \
      -o jsonpath='{.spec.template.spec.containers[0].image}') \
      || fail "could not read the installed quickwit image to derive imageTag"
    tag=${image##*:}
  fi
  [ -n "$tag" ] || fail "could not determine an imageTag for the chart upgrade"
  log "helm dependency build charts/quickwit (common from oci://registry.drycc.cc)"
  helm dependency build "$REPO_ROOT/charts/quickwit"
  log "helm upgrade quickwit with $(basename "$values") (imageTag=$tag)"
  helm upgrade quickwit "$REPO_ROOT/charts/quickwit" \
    -n "$QUICKWIT_NAMESPACE" \
    -f "$values" \
    --set imageTag="$tag" \
    --set imagePullPolicy=IfNotPresent
}

# wait_workloads_ready: bounded waits for all five workloads. rollout status
# can briefly report the stale pre-deletion status, so each component also
# gets a bounded pod-level Ready wait (persistence-scenario precedent).
wait_workloads_ready() {
  local comp
  for comp in metastore control-plane janitor; do
    kubectl -n "$QUICKWIT_NAMESPACE" rollout status "deployment/drycc-quickwit-$comp" --timeout=300s
  done
  for comp in indexer searcher; do
    kubectl -n "$QUICKWIT_NAMESPACE" rollout status "statefulset/drycc-quickwit-$comp" --timeout=300s
  done
  for comp in metastore control-plane janitor indexer searcher; do
    kubectl -n "$QUICKWIT_NAMESPACE" wait --for=condition=Ready \
      pod -l "component=drycc-quickwit-$comp" --timeout=120s > /dev/null
  done
}

# quickwit_pod_exec <component> <command...>: run a command in the workload
# pod. indexer/searcher are StatefulSets; the rest are Deployments.
quickwit_pod_exec() {
  local component=$1
  shift
  case "$component" in
    indexer | searcher) kubectl -n "$QUICKWIT_NAMESPACE" exec "sts/drycc-quickwit-$component" -- "$@" ;;
    *) kubectl -n "$QUICKWIT_NAMESPACE" exec "deploy/drycc-quickwit-$component" -- "$@" ;;
  esac
}

# bucket_exists: the storage bucket must be listable with the rclone binary's
# absolute install-stack path (kubectl exec sees the image ENV PATH, not
# install-stack's PATH). rclone lsd exits 0 for an existing bucket.
bucket_exists() {
  quickwit_pod_exec indexer /opt/drycc/rclone/bin/rclone lsd storage:quickwit > /dev/null
}

# metastore_tables_exist: the quickwit database schema must be non-empty,
# proving the metastore migrations ran against the fixture database. psql
# rides the pod's local trust socket, so the password is never sent; the
# login comes from the pod env via printenv and is never printed.
metastore_tables_exist() {
  local user count
  user=$(kubectl -n "$QUICKWIT_NAMESPACE" exec deploy/drycc-database -- printenv POSTGRES_USER) \
    || fail "could not read POSTGRES_USER from the postgres fixture"
  count=$(kubectl -n "$QUICKWIT_NAMESPACE" exec deploy/drycc-database -- \
    psql -U "$user" -d quickwit -tAc \
    "SELECT count(*) FROM pg_tables WHERE schemaname='public'") \
    || fail "could not query pg_tables in the quickwit database"
  [ "${count:-0}" -gt 0 ]
}

# readyz_ok <component>: the workload's own /health/readyz answers 200.
readyz_ok() {
  [ "$(quickwit_pod_exec "$1" curl -s -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:7280/health/readyz)" = "200" ]
}

# template_api_ok: GET /api/v1/templates/logs answers 200 from the indexer —
# the evidence the post-install hook Job ran (it is hook-deleted on success,
# so the API is the only observable contract).
template_api_ok() {
  [ "$(quickwit_pod_exec indexer curl -s -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:7280/api/v1/templates/logs)" = "200" ]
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
