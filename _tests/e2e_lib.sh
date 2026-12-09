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
# The chart's netcat init-container image, set by set_registry_globals from
# the Woodpecker-injected DEV_REGISTRY; never hardcoded.
PYTHON_DEV_IMAGE=

# RustFS object-storage fixture image, pinned by digest (Database/Registry
# E2E precedent): MinIO's former public repositories no longer allow
# anonymous manifest reads, and RustFS provides the S3 core API quickwit's
# storage config needs. The digest was verified against the upstream
# manifest list (linux/amd64 + linux/arm64). The Deployment references the
# tag only: podman save rewrites the manifest, so a digest-pinned reference
# can never resolve from a preloaded archive. kind_load_image pulls the
# digest-pinned reference (content verification) and re-tags before saving.
RUSTFS_IMAGE=${RUSTFS_IMAGE:-docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}

# Test document batch for the ingest/search scenarios. The marker is unique
# per process (PID + epoch), so an E2E_ONLY re-run on a reused cluster
# creates a fresh index instead of racing a previous batch. The index id
# matches the `logs` template's index_id_patterns (logs-*), so the ingest
# exercises the production path: fluent-bit ships container logs to indexes
# auto-created from this template.
# Live verification (0.9.3): POST .../ingest?commit=force into a
# non-existent logs-* index AUTO-CREATES it from the template — no explicit
# index creation is needed. If a future quickwit bump drops auto-create,
# add a POST /api/v1/indexes bootstrap here before qw_ingest.
E2E_DOC_MARKER=$$-$(date +%s)
# shellcheck disable=SC2034  # consumed by the scenarios in quickwit-e2e.sh
E2E_TEST_INDEX=logs-e2e-$E2E_DOC_MARKER
# shellcheck disable=SC2034  # consumed by the scenarios in quickwit-e2e.sh
E2E_MARKER_POD=quickwit-e2e-$E2E_DOC_MARKER
E2E_DOC_COUNT=5
# shellcheck disable=SC2034  # consumed by the scenarios in quickwit-e2e.sh
INGESTED_DOCS_FILE=$E2E_TMP/ingest-docs.ndjson

# Host endpoints the REST scenarios reach the cluster through. Both
# per-role Services declare port 7280, so service-forwards resolve
# (registry's headless Service could not). Ingest goes to the indexer and
# search to the searcher — the production route.
INDEXER_LOCAL_PORT=17280
SEARCHER_LOCAL_PORT=17281
INDEXER_FORWARD_URL=http://127.0.0.1:$INDEXER_LOCAL_PORT
SEARCHER_FORWARD_URL=http://127.0.0.1:$SEARCHER_LOCAL_PORT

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

# Ownership gate for cleanup: 1 only after THIS run attempted to create the
# cluster (the name was verified absent first, so partial creation is still
# this run's to clean). Any pre-existing cluster is never deleted.
RUN_CREATED_CLUSTER=0

# Background kubectl port-forwards register their PID here; cleanup stops
# every recorded forward. Helpers in later scenarios append to this list.
E2E_PORT_FORWARD_PIDS=()

# One owned PID per role: a live, healthy forward is reused, never
# duplicated (a second bind on the fixed local port would die with
# "address already in use" while readiness blindly accepted the old
# listener).
INDEXER_FORWARD_PID=
SEARCHER_FORWARD_PID=

record_port_forward_pid() {
  E2E_PORT_FORWARD_PIDS+=("$1")
}

stop_forward_pid() {
  local pid=$1
  [ -n "$pid" ] || return 0
  kill "$pid" 2> /dev/null || true
  wait "$pid" 2> /dev/null || true
}

stop_port_forwards() {
  local pid
  for pid in "${E2E_PORT_FORWARD_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2> /dev/null || true
    wait "$pid" 2> /dev/null || true
  done
  E2E_PORT_FORWARD_PIDS=()
  INDEXER_FORWARD_PID=
  SEARCHER_FORWARD_PID=
}

# child_alive <pid>: kill -0 also succeeds on an exited-but-unreaped
# zombie, which would let a dead port-forward pass liveness forever. Only a
# definitive Z state counts as dead; a failed or racy /proc read falls back
# to the kill -0 verdict (never a false "exited immediately").
child_alive() {
  local pid=$1 state
  kill -0 "$pid" 2> /dev/null || return 1
  if [ -r "/proc/$pid/stat" ]; then
    state=$(awk '{print $3}' "/proc/$pid/stat" 2> /dev/null) || return 0
    [ "$state" != "Z" ]
  else
    # The /proc entry is unreadable (raced): fall back to the kill -0
    # verdict rather than reading it as "exited".
    return 0
  fi
}

# forward_healthy <pid> <base-url>: the tunnel counts only when the child
# is alive AND its own /health/livez answers 200 — any HTTP response from
# an unrelated listener on the port is not proof.
forward_healthy() {
  local pid=$1 base=$2
  child_alive "$pid" || return 1
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$base/health/livez")" = "200" ]
}

# wait_for_forward <pid> <base-url> <what>: bounded wait that fails fast the
# moment the child exits (bind conflict) instead of polling the full
# deadline against a stale listener.
wait_for_forward() {
  local pid=$1 base=$2 what=$3 timeout=$4
  local deadline=$((SECONDS + timeout))
  until forward_healthy "$pid" "$base"; do
    if ! child_alive "$pid"; then
      fail "the $what port-forward exited immediately (pid $pid: kill-0=$(kill -0 "$pid" 2>/dev/null && echo alive || echo dead), stat=$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || echo gone), log: $E2E_TMP)"
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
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
  # The name must be free before this run attempts creation: a cluster that
  # already exists belongs to someone else and is never deleted, so a
  # collision fails loudly instead of adopt-then-cleanup.
  if kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    fail "kind cluster already exists: $CLUSTER (this run did not create it)"
  fi
  log "create kind cluster $CLUSTER"
  # From here the cluster (even a partial one) is this run's to clean up.
  RUN_CREATED_CLUSTER=1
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
      # Pull by digest to verify the pinned content. When the registry (or a
      # host-side mirror) is unreachable but the exact digest ref already
      # exists in the local store, proceed with that content — the store is
      # content-addressed, so the digest ref IS the pinned content — and
      # warn so the degraded path is visible.
      if ! podman pull "$image"; then
        if podman image exists "$image"; then
          warn "could not pull $image; using the local digest-pinned content"
        else
          fail "could not pull the digest-pinned image $image"
        fi
      fi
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
# and the install scenario asserts that. The manifest is rendered with the
# POSTGRES_IMAGE tag actually preloaded, so an override reaches the pod (a
# node without registry egress can never pull a replaced default).
install_database_fixture() {
  log "install PostgreSQL fixture into $QUICKWIT_NAMESPACE"
  kind_load_image "$POSTGRES_IMAGE"
  # The fixture runs before the chart install, so it owns namespace
  # creation; helm --create-namespace later is a no-op on the same name.
  kubectl create namespace "$QUICKWIT_NAMESPACE" --dry-run=client -o yaml \
    | kubectl apply -f -
  sed -e "s|image: docker.io/library/postgres:18\$|image: ${POSTGRES_IMAGE%%@*}|" \
    "$REPO_ROOT/_tests/postgres.yaml" \
    | kubectl apply -f -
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
  sed -e "s|image: docker.io/rustfs/rustfs:1.0.7\$|image: ${RUSTFS_IMAGE%%@*}|" \
    "$REPO_ROOT/_tests/rustfs.yaml" \
    | kubectl apply -f -
  kubectl -n "$QUICKWIT_NAMESPACE" rollout status deployment/drycc-storage --timeout=300s
}

# QUICKWIT_IMAGE_REPO: the repository the image is built into and preloaded
# from, set by set_registry_globals from the Woodpecker-injected
# DEV_REGISTRY. The chart install/upgrade renders the same reference through
# --set imageRegistry, so the preloaded image is exactly what the pods run.
QUICKWIT_IMAGE_REPO=

# set_registry_globals: derive the image references from the injected
# DEV_REGISTRY. No registry is hardcoded and no registry/CODENAME default is
# applied; both must come from the pipeline environment.
set_registry_globals() {
  : "${DEV_REGISTRY:?DEV_REGISTRY is not set: it is injected by Woodpecker and must be passed (no default)}"
  DEV_REGISTRY=${DEV_REGISTRY%/}
  export DEV_REGISTRY
  QUICKWIT_IMAGE_REPO="$DEV_REGISTRY/drycc/quickwit"
  PYTHON_DEV_IMAGE="$DEV_REGISTRY/drycc/python-dev:latest"
}

# build_and_load: build the quickwit image with a unique per-run tag and
# preload it, the python-dev init image, and both fixture images into this
# run's kind cluster. VERSION defaults to e2e-<git short sha>-<epoch>
# (unique per run, traceable to the commit) and is exported for
# install_chart's --set imageTag. CODENAME selects the base image tag and
# DEV_REGISTRY the registry the Dockerfile builds from: both are injected by
# Woodpecker (from_secret) and MUST be provided by the caller — they are
# never defaulted, so a run without the CI secrets fails loudly here instead
# of building against an uncontrolled base image or registry.
build_and_load() {
  require_cmd make git
  : "${CODENAME:?CODENAME is not set: it is injected by Woodpecker and must be passed (no default)}"
  set_registry_globals
  VERSION=${VERSION:-e2e-$(git -C "$REPO_ROOT" rev-parse --short HEAD)-$(date +%s)}
  export VERSION
  log "build quickwit image $QUICKWIT_IMAGE_REPO:$VERSION (CODENAME=$CODENAME)"
  make -C "$REPO_ROOT" podman-build \
    DRYCC_REGISTRY="$DEV_REGISTRY" VERSION="$VERSION" CODENAME="$CODENAME"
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
  set_registry_globals
  log "helm dependency build charts/quickwit (the common library dependency)"
  helm dependency build "$REPO_ROOT/charts/quickwit"
  log "install quickwit chart into $QUICKWIT_NAMESPACE with imageRegistry=$DEV_REGISTRY imageTag=$tag"
  helm upgrade --install quickwit "$REPO_ROOT/charts/quickwit" \
    -n "$QUICKWIT_NAMESPACE" --create-namespace \
    -f "$REPO_ROOT/_tests/values.yaml" \
    --set imageRegistry="$DEV_REGISTRY" \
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
  set_registry_globals
  tag=${VERSION:-}
  if [ -z "$tag" ]; then
    image=$(kubectl -n "$QUICKWIT_NAMESPACE" get deployment drycc-quickwit-metastore \
      -o jsonpath='{.spec.template.spec.containers[0].image}') \
      || fail "could not read the installed quickwit image to derive imageTag"
    tag=${image##*:}
  fi
  [ -n "$tag" ] || fail "could not determine an imageTag for the chart upgrade"
  log "helm dependency build charts/quickwit (the common library dependency)"
  helm dependency build "$REPO_ROOT/charts/quickwit"
  log "helm upgrade quickwit with $(basename "$values") (imageRegistry=$DEV_REGISTRY imageTag=$tag)"
  helm upgrade quickwit "$REPO_ROOT/charts/quickwit" \
    -n "$QUICKWIT_NAMESPACE" \
    -f "$values" \
    --set imageRegistry="$DEV_REGISTRY" \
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

# ---------------------------------------------------- REST scenario helpers

# port_forward_indexer: forward the indexer Service to the host loopback in
# the background and wait until the tunnel answers. Reuses the role's live
# forward; records the PID so cleanup and stop_port_forwards can stop it.
port_forward_indexer() {
  if [ -n "${INDEXER_FORWARD_PID:-}" ] \
    && forward_healthy "$INDEXER_FORWARD_PID" "$INDEXER_FORWARD_URL"; then
    log "reuse indexer forward 127.0.0.1:$INDEXER_LOCAL_PORT -> 7280"
    return 0
  fi
  stop_forward_pid "${INDEXER_FORWARD_PID:-}"
  log "port-forward indexer 127.0.0.1:$INDEXER_LOCAL_PORT -> 7280"
  kubectl -n "$QUICKWIT_NAMESPACE" port-forward svc/drycc-quickwit-indexer \
    "$INDEXER_LOCAL_PORT:7280" > "$E2E_TMP/port-forward-indexer.log" 2>&1 &
  INDEXER_FORWARD_PID=$!
  record_port_forward_pid "$INDEXER_FORWARD_PID"
  wait_for_forward "$INDEXER_FORWARD_PID" "$INDEXER_FORWARD_URL" indexer 60 \
    || fail "indexer did not become reachable at $INDEXER_FORWARD_URL (port-forward log: $E2E_TMP/port-forward-indexer.log)"
}

# port_forward_searcher: forward the searcher Service to the host loopback.
port_forward_searcher() {
  if [ -n "${SEARCHER_FORWARD_PID:-}" ] \
    && forward_healthy "$SEARCHER_FORWARD_PID" "$SEARCHER_FORWARD_URL"; then
    log "reuse searcher forward 127.0.0.1:$SEARCHER_LOCAL_PORT -> 7280"
    return 0
  fi
  stop_forward_pid "${SEARCHER_FORWARD_PID:-}"
  log "port-forward searcher 127.0.0.1:$SEARCHER_LOCAL_PORT -> 7280"
  kubectl -n "$QUICKWIT_NAMESPACE" port-forward svc/drycc-quickwit-searcher \
    "$SEARCHER_LOCAL_PORT:7280" > "$E2E_TMP/port-forward-searcher.log" 2>&1 &
  SEARCHER_FORWARD_PID=$!
  record_port_forward_pid "$SEARCHER_FORWARD_PID"
  wait_for_forward "$SEARCHER_FORWARD_PID" "$SEARCHER_FORWARD_URL" searcher 60 \
    || fail "searcher did not become reachable at $SEARCHER_FORWARD_URL (port-forward log: $E2E_TMP/port-forward-searcher.log)"
}

restart_port_forwards() {
  stop_port_forwards
  port_forward_indexer
  port_forward_searcher
}

# qw_template_get: print the stored `logs` index template JSON through the
# indexer forward.
qw_template_get() {
  curl -sS --max-time 10 "$INDEXER_FORWARD_URL/api/v1/templates/logs"
}

# qw_ingest <index-id> <ndjson-file>: POST the NDJSON batch with
# commit=force, which commits immediately and answers after the commit —
# the docs are searchable when the call returns, with no commit-timeout
# sleep. (0.9.3 accepts `commit=force` and rejects `commit=wait` with
# "Invalid query string"; verified live against the pinned image.)
# Accepts only 200 AND a response with zero rejected documents: a strict
# schema silently drops malformed docs while the endpoint answers 200
# (verified live). The response body lands in $E2E_TMP for diagnostics,
# the status code on stdout.
qw_ingest() {
  local index_id=$1 ndjson=$2 status
  status=$(curl -sS -o "$E2E_TMP/ingest-response.json" -w '%{http_code}' \
    --max-time 120 -X POST -H 'Content-Type: application/json' \
    --data-binary "@$ndjson" \
    "$INDEXER_FORWARD_URL/api/v1/$index_id/ingest?commit=force") || return 1
  if [ "$status" != "200" ]; then
    printf 'ingest %s: expected HTTP 200, got %s\n' "$index_id" "${status:-none}" >&2
    return 1
  fi
  if ! python3 -c '
import json, sys
response = json.load(open(sys.argv[1]))
rejected = response.get("num_rejected_docs") or 0
sys.exit("the ingest response reports %s rejected documents" % rejected) if rejected > 0 else None
' "$E2E_TMP/ingest-response.json"; then
    printf 'ingest %s: the response reports rejected documents\n' "$index_id" >&2
    return 1
  fi
}

# qw_search <index-id> <query>: POST the query to the SEARCHER Service and
# print the search response JSON.
qw_search() {
  local index_id=$1 query=$2
  curl -sS --max-time 30 -X POST -H 'Content-Type: application/json' \
    -d "{\"query\":\"$query\",\"max_hits\":50}" \
    "$SEARCHER_FORWARD_URL/api/v1/$index_id/search"
}

# quickwit_path_exists <prefix>: the storage bucket must hold objects under
# the prefix, listed with the rclone binary's absolute install-stack path
# (kubectl exec sees the image ENV PATH, not install-stack's PATH). rclone
# lsf exits 0 with empty output for an absent prefix, so existence means a
# non-empty listing.
quickwit_path_exists() {
  local listing
  listing=$(quickwit_pod_exec indexer /opt/drycc/rclone/bin/rclone lsf "storage:quickwit/$1") \
    || return 1
  [ -n "$listing" ]
}

# write_ingest_docs <file> [count]: generate the NDJSON batch. Every doc
# carries the run marker in kubernetes.pod_name and a distinct log line, so
# the search assertion can compare exact sets both ways.
write_ingest_docs() {
  local file=$1 count=${2:-$E2E_DOC_COUNT} i ts base
  base=$(date +%s)
  : > "$file"
  for i in $(seq 1 "$count"); do
    ts=$((base - count + i))
    printf '{"log":"e2e ingest line %s %s","timestamp":%s,"kubernetes":{"namespace_name":"e2e","pod_name":"%s","docker_id":"docker-%s-%s","container_name":"e2e"}}\n' \
      "$i" "$E2E_DOC_MARKER" "$ts" "$E2E_MARKER_POD" "$E2E_DOC_MARKER" "$i" >> "$file"
  done
}

# assert_hits_match <hits-json> <ndjson-file> <marker-pod>: the search
# response must report num_hits equal to the batch size, every hit must
# carry the marker pod, and the log->pod pairs must equal the ingested batch
# exactly — a 200 with wrong or partial hits is a failure, not a pass.
assert_hits_match() {
  local hits=$1 ndjson=$2 marker=$3
  printf '%s' "$hits" | MARKER="$marker" NDJSON="$ndjson" python3 -c '
import json, os, sys
data = json.load(sys.stdin)
marker = os.environ["MARKER"]
expected = {}
with open(os.environ["NDJSON"], encoding="utf-8") as stream:
    for line in stream:
        line = line.strip()
        if not line:
            continue
        doc = json.loads(line)
        expected[doc["log"]] = doc["kubernetes"]["pod_name"]
hits = data.get("hits") or []
if data.get("num_hits") != len(expected):
    sys.exit("num_hits %r != batch size %d" % (data.get("num_hits"), len(expected)))
if len(hits) != len(expected):
    sys.exit("hit list length %d != batch size %d" % (len(hits), len(expected)))
seen = {}
for hit in hits:
    log = hit.get("log")
    pod = (hit.get("kubernetes") or {}).get("pod_name")
    if pod != marker:
        sys.exit("hit pod_name %r != marker %r" % (pod, marker))
    seen[log] = pod
if seen != expected:
    sys.exit("hit log set differs from the ingested batch: %r vs %r" % (sorted(seen), sorted(expected)))
'
}

# ---------------------------------------------------- retention helpers

# write_retention_index_config <file> <index-id>: the minimal strict index
# config with a 1-minute retention and an every-minute evaluation schedule —
# expired within a janitor cycle. The
# index_uri is PINNED to the same S3 root the auto-created indexes get
# (s3://quickwit/indexes, the chart's default_index_root_uri): API-created
# indexes do NOT inherit that default (verified live — without an explicit
# index_uri the splits land on the pod's local disk and never reach the
# bucket), and the whole scenario is meaningless unless the expired splits
# are S3 objects the janitor has to remove.
write_retention_index_config() {
  local file=$1 index_id=$2
  cat > "$file" << EOF
{
  "version": "0.9",
  "index_id": "$index_id",
  "index_uri": "s3://quickwit/indexes/$index_id",
  "doc_mapping": {
    "mode": "strict",
    "field_mappings": [
      {"name": "log", "type": "text", "tokenizer": "default"},
      {"name": "timestamp", "type": "datetime", "input_formats": ["unix_timestamp"], "output_format": "unix_timestamp_secs", "stored": true, "fast": true}
    ],
    "timestamp_field": "timestamp"
  },
  "retention": {
    "period": "1 minute",
    "schedule": "0 * * * * *"
  }
}
EOF
}

# qw_index_create <index-id> <config-file>: POST the index config; accepts
# only 200, the response body lands in $E2E_TMP for diagnostics.
qw_index_create() {
  local index_id=$1 config=$2 status
  status=$(curl -sS -o "$E2E_TMP/index-create-response.json" -w '%{http_code}' \
    --max-time 30 -X POST -H 'Content-Type: application/json' \
    --data-binary "@$config" \
    "$INDEXER_FORWARD_URL/api/v1/indexes") || return 1
  if [ "$status" != "200" ]; then
    printf 'index create %s: expected HTTP 200, got %s\n' "$index_id" "${status:-none}" >&2
    # The response body carries quickwit's validation message (no
    # credentials); show it so the failure is diagnosable without a rerun.
    cat "$E2E_TMP/index-create-response.json" > /dev/null 2>&1 \
      && printf 'create response: ' >&2 && cat "$E2E_TMP/index-create-response.json" >&2 \
      && printf '\n' >&2
    return 1
  fi
}


# quickwit_path_listing <prefix>: sorted listing under the prefix, for
# before/after comparison across the janitor cycle (Registry precedent).
quickwit_path_listing() {
  local listing
  listing=$(quickwit_pod_exec indexer /opt/drycc/rclone/bin/rclone lsf "storage:quickwit/$1") \
    || return 1
  printf '%s\n' "$listing" | sort
}

# retention_split_gone_or_marked <index-id>: the OBSERVABLE retention
# contract in quickwit 0.9.3. The janitor's retention executor evaluates an
# expired split in ONE pass: it marks the split MarkedForDeletion and
# removes the metastore record (the physical S3 object follows after the
# deletion grace, QW_SPLIT_DELETION_GRACE_PERIOD_SECS = 1920s — verified
# live). For an already-expired split the whole sequence fits inside one
# minute, so enforcement shows as EITHER a split still marked for deletion
# (observed mid-grace) OR zero remaining splits. An ingest that committed
# at least one document (num_rejected_docs=0 is asserted by qw_ingest)
# always creates a split first, so an empty list can only mean the
# retention policy removed it.
retention_split_gone_or_marked() {
  local body
  body=$(curl -sS --max-time 10 "$INDEXER_FORWARD_URL/api/v1/$1/splits") || return 1
  printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
splits = data.get("splits") or []
if not splits:
    sys.exit(0)
states = [s.get("split_state") or "" for s in splits]
if any(state == "MarkedForDeletion" for state in states):
    sys.exit(0)
sys.exit("splits are neither marked for deletion nor removed (states: %r)" % states)
'
}

# template_retention_period: print the stored logs template's retention
# period (the retention scenario asserts it is untouched).
template_retention_period() {
  qw_template_get | python3 -c '
import json, sys
template = json.load(sys.stdin)
sys.stdout.write((template.get("retention") or {}).get("period") or "")
'
}

# assert_template_shape <body>: the chart-rendered `logs` template asserted
# as exact JSON — template_id, the index id patterns fluent-bit relies on,
# and the retention period from logIndexRetention (chart default "30 days";
# _tests/values.yaml does not override it). Shared by the template scenario
# and the upgrade-idempotency scenario.
assert_template_shape() {
  printf '%s' "$1" | python3 -c '
import json, sys
template = json.load(sys.stdin)
if template.get("template_id") != "logs":
    sys.exit("template_id is %r, expected logs" % template.get("template_id"))
if template.get("index_id_patterns") != ["logs-*"]:
    sys.exit("index_id_patterns is %r, expected [logs-*]" % template.get("index_id_patterns"))
retention = template.get("retention") or {}
if retention.get("period") != "30 days":
    sys.exit("retention period is %r, expected 30 days" % retention.get("period"))
'
}

# release_deployed: the helm release must answer with a deployed status
# after the upgrade (the hook Job is hook-deleted on success, so the
# release status is the upgrade evidence alongside the template content).
# On a mismatch the actual status block is printed (no credentials in it)
# so the failure is diagnosable without a rerun.
release_deployed() {
  local status_output
  if ! status_output=$(helm status quickwit -n "$QUICKWIT_NAMESPACE"); then
    printf 'helm status failed:\n%s\n' "$status_output" >&2
    return 1
  fi
  if printf '%s' "$status_output" | grep -qi 'status: deployed'; then
    return 0
  fi
  printf 'helm status did not report deployed:\n%s\n' "$status_output" >&2
  return 1
}

# ------------------------------------------- fluent-bit / grafana contracts

# FLUENTBIT_DOCS_FILE / GRAFANA_DOCS_FILE: per-scenario document batches
# (consumed by the scenarios in quickwit-e2e.sh).
# shellcheck disable=SC2034  # consumed by the scenarios in quickwit-e2e.sh
FLUENTBIT_DOCS_FILE=$E2E_TMP/fluentbit-docs.ndjson
# shellcheck disable=SC2034  # consumed by the scenarios in quickwit-e2e.sh
GRAFANA_DOCS_FILE=$E2E_TMP/grafana-docs.ndjson
# The grafana scenario ships into its own index: within one full run,
# ingest-search has already filled logs-e2e-<marker> with its own batch
# under the same marker pod, and the msearch assertion pins hits.total
# to exactly its batch.
# shellcheck disable=SC2034  # consumed by the scenarios in quickwit-e2e.sh
GRAFANA_INDEX=logs-grafana-$E2E_DOC_MARKER

# write_fluentbit_docs <file> [count]: the document shape fluent-bit ships
# (the chart's quickwit output: kubernetes metadata from the kubernetes
# filter, Json_Date_Key timestamp, log message). The index is the production
# naming logs-<namespace_name> — logs-e2e here — shared by every pod in the
# namespace across runs, so the run marker in kubernetes.pod_name keeps the
# assertions isolated.
write_fluentbit_docs() {
  local file=$1 count=${2:-$E2E_DOC_COUNT} i ts base
  base=$(date +%s)
  : > "$file"
  for i in $(seq 1 "$count"); do
    ts=$((base - count + i))
    printf '{"log":"fluent-bit e2e line %s %s","timestamp":%s,"kubernetes":{"namespace_name":"e2e","pod_name":"%s","docker_id":"docker-fb-%s-%s","container_name":"e2e"}}\n' \
      "$i" "$E2E_DOC_MARKER" "$ts" "$E2E_MARKER_POD" "$E2E_DOC_MARKER" "$i" >> "$file"
  done
}

# qw_ingest_gzip <index-id> <ndjson-file>: the fluent-bit output ships with
# Compress true — the same NDJSON body, gzipped, with Content-Encoding:
# gzip. commit=force answers after the commit, so the docs are searchable
# on return (0.9.3 rejects commit=wait; see qw_ingest).
qw_ingest_gzip() {
  local index_id=$1 ndjson=$2 status
  local gzipped="$ndjson.gz"
  gzip -c "$ndjson" > "$gzipped"
  status=$(curl -sS -o "$E2E_TMP/ingest-response.json" -w '%{http_code}' \
    --max-time 120 -X POST \
    -H 'Content-Type: application/json' -H 'Content-Encoding: gzip' \
    --data-binary "@$gzipped" \
    "$INDEXER_FORWARD_URL/api/v1/$index_id/ingest?commit=force") || return 1
  if [ "$status" != "200" ]; then
    printf 'gzip ingest %s: expected HTTP 200, got %s\n' "$index_id" "${status:-none}" >&2
    return 1
  fi
}

# write_msearch_request <file> <index-id> <query>: the exact msearch NDJSON
# grafana sends through the controller — a header line carrying the concrete
# index ids (the controller rewrites them per workspace) and a body line
# with the query_string query.
write_msearch_request() {
  local file=$1 index_id=$2 query=$3
  printf '{"index":["%s"]}\n{"query":{"query_string":{"query":"%s"}},"size":50}\n' \
    "$index_id" "$query" > "$file"
}

# qw_msearch <request-file>: POST the msearch NDJSON to the searcher's
# ES-compatible endpoint — the upstream the controller's QuickwitProxyView
# forwards to — and print the ES response.
qw_msearch() {
  curl -sS --max-time 30 -X POST -H 'Content-Type: application/json' \
    --data-binary "@$1" \
    "$SEARCHER_FORWARD_URL/api/v1/_elastic/_msearch"
}

# assert_msearch_hits <response-json> <ndjson-file>: the ES response must
# carry the batch back — responses[0] status 200, hits.total equal to the
# batch size, and the _source.log set equal to the shipped logs exactly.
assert_msearch_hits() {
  local response=$1 ndjson=$2
  printf '%s' "$response" | NDJSON="$ndjson" python3 -c '
import json, os, sys
data = json.load(sys.stdin)
responses = data.get("responses") or []
if not responses:
    sys.exit("msearch response carries no responses")
first = responses[0]
if first.get("status") != 200:
    sys.exit("msearch response status %r != 200" % first.get("status"))
expected = []
with open(os.environ["NDJSON"], encoding="utf-8") as stream:
    for line in stream:
        line = line.strip()
        if not line:
            continue
        expected.append(json.loads(line)["log"])
hits = (first.get("hits") or {})
total = (hits.get("total") or {})
if total.get("value") != len(expected):
    sys.exit("hits.total.value %r != batch size %d" % (total.get("value"), len(expected)))
returned = [hit.get("_source", {}).get("log") for hit in hits.get("hits") or []]
if sorted(returned) != sorted(expected):
    sys.exit("_source.log set differs from the shipped batch: %r vs %r" % (sorted(returned), sorted(expected)))
'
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
  # Only a cluster THIS run created is deleted; a pre-existing cluster named
  # by the environment is never touched.
  if [ "$RUN_CREATED_CLUSTER" = "1" ] && [ "${E2E_KEEP:-0}" != "1" ] \
    && [ "${E2E_REUSE:-0}" != "1" ] && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  # Only a temporary directory the harness created is removed; an externally
  # supplied E2E_TMP belongs to the caller.
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_TMP_OWNED:-0}" = "1" ] \
    && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}

# -------------------------------------------------------------------
# Scenario implementations (sourced by quickwit-e2e.sh and by the
# unit tests directly — no subprocess orchestration).
# -------------------------------------------------------------------

scenario_install() {
  build_and_load
  install_database_fixture
  install_storage_fixture
  install_chart
  wait_workloads_ready

  log "assert the quickwit bucket exists (created by init-quickwit)"
  wait_for 60 bucket_exists \
    || fail "bucket quickwit not found (rclone lsd storage:quickwit)"

  log "assert the metastore schema exists (migrations ran)"
  wait_for 60 metastore_tables_exist \
    || fail "no tables in the quickwit database (metastore migrations missing)"

  log "assert every workload answers /health/readyz with 200"
  local component
  for component in metastore control-plane janitor indexer searcher; do
    readyz_ok "$component" || fail "$component did not answer /health/readyz with 200"
  done

  log "assert the hook Job installed the logs index template"
  wait_for 60 template_api_ok \
    || fail "GET /api/v1/templates/logs did not answer 200 (hook Job evidence)"
}

scenario_template() {
  port_forward_indexer
  local body
  body=$(qw_template_get) || fail "GET /api/v1/templates/logs failed"
  assert_template_shape "$body" \
    || fail "the stored logs template does not match the chart's rendered values"
}

scenario_ingest_search() {
  port_forward_indexer
  port_forward_searcher
  write_ingest_docs "$INGESTED_DOCS_FILE"

  log "ingest $E2E_DOC_COUNT docs into $E2E_TEST_INDEX (commit=force)"
  qw_ingest "$E2E_TEST_INDEX" "$INGESTED_DOCS_FILE" \
    || fail "ingest into $E2E_TEST_INDEX failed"

  log "search the batch back through the searcher"
  local hits
  hits=$(qw_search "$E2E_TEST_INDEX" "kubernetes.pod_name:$E2E_MARKER_POD") \
    || fail "search on $E2E_TEST_INDEX failed"
  assert_hits_match "$hits" "$INGESTED_DOCS_FILE" "$E2E_MARKER_POD" \
    || { printf 'search response: %s\n' "$hits" >&2 \
        ; fail "search results do not match the ingested batch"; }

  log "assert split objects exist in the storage bucket"
  # commit=force publishes the split, but the upload to the bucket is
  # asynchronous — bounded-wait instead of asserting immediately.
  wait_for 120 quickwit_path_exists indexes \
    || fail "no split objects under storage:quickwit/indexes"
}

scenario_fluent_bit() {
  port_forward_indexer
  port_forward_searcher
  write_fluentbit_docs "$FLUENTBIT_DOCS_FILE"

  log "ship $E2E_DOC_COUNT fluent-bit docs into logs-e2e (gzip, commit=force)"
  qw_ingest_gzip "logs-e2e" "$FLUENTBIT_DOCS_FILE" \
    || fail "fluent-bit ingest into logs-e2e failed"

  log "search the shipped batch back through the quickwit API"
  local hits
  hits=$(qw_search "logs-e2e" "kubernetes.pod_name:$E2E_MARKER_POD") \
    || fail "search on logs-e2e failed"
  assert_hits_match "$hits" "$FLUENTBIT_DOCS_FILE" "$E2E_MARKER_POD" \
    || fail "search results do not match the shipped fluent-bit batch"
}

scenario_grafana() {
  port_forward_indexer
  port_forward_searcher
  write_ingest_docs "$GRAFANA_DOCS_FILE"

  log "ship $E2E_DOC_COUNT docs into $GRAFANA_INDEX"
  qw_ingest "$GRAFANA_INDEX" "$GRAFANA_DOCS_FILE" \
    || fail "ingest into $GRAFANA_INDEX failed"

  local request="$E2E_TMP/msearch-request.ndjson"
  write_msearch_request "$request" "$GRAFANA_INDEX" \
    "kubernetes.pod_name:$E2E_MARKER_POD"
  log "query the batch through the ES-compatible _msearch endpoint"
  local response
  response=$(qw_msearch "$request") || fail "msearch on $GRAFANA_INDEX failed"
  assert_msearch_hits "$response" "$GRAFANA_DOCS_FILE" \
    || fail "the _msearch response does not carry the shipped batch in _source"
}

scenario_persistence() {
  if [ ! -s "$INGESTED_DOCS_FILE" ]; then
    port_forward_indexer
    port_forward_searcher
    write_ingest_docs "$INGESTED_DOCS_FILE"
    log "ingest $E2E_DOC_COUNT docs into $E2E_TEST_INDEX (commit=force)"
    qw_ingest "$E2E_TEST_INDEX" "$INGESTED_DOCS_FILE" \
      || fail "ingest into $E2E_TEST_INDEX failed"
  fi

  log "capture the hit set before the replacement"
  local hits_before
  hits_before=$(qw_search "$E2E_TEST_INDEX" "kubernetes.pod_name:$E2E_MARKER_POD") \
    || fail "pre-replacement search on $E2E_TEST_INDEX failed"
  assert_hits_match "$hits_before" "$INGESTED_DOCS_FILE" "$E2E_MARKER_POD" \
    || fail "pre-replacement search results do not match the ingested batch"

  log "delete every quickwit pod (all five services)"
  kubectl -n "$QUICKWIT_NAMESPACE" delete pod -l app=drycc-quickwit
  wait_workloads_ready
  restart_port_forwards

  log "search the same batch after the replacement"
  local hits_after
  hits_after=$(qw_search "$E2E_TEST_INDEX" "kubernetes.pod_name:$E2E_MARKER_POD") \
    || fail "post-replacement search on $E2E_TEST_INDEX failed"
  assert_hits_match "$hits_after" "$INGESTED_DOCS_FILE" "$E2E_MARKER_POD" \
    || fail "hit set changed across the pod replacement"

  template_api_ok || fail "the logs template did not survive the pod replacement"
}

scenario_retention() {
  ensure_base_install
  port_forward_indexer
  port_forward_searcher

  local index_id=logs-retention-$E2E_DOC_MARKER
  local config="$E2E_TMP/retention-index.json"
  write_retention_index_config "$config" "$index_id"
  log "create $index_id with a 1-minute retention"
  qw_index_create "$index_id" "$config" || fail "index creation failed"

  log "ingest one doc (commit=force)"
  local ndjson="$E2E_TMP/retention-doc.ndjson"
  # The doc must match the retention index's strict schema exactly (log +
  # timestamp): a field the mapping does not declare is silently REJECTED
  # while the ingest still answers 200 (verified live).
  printf '{"log":"e2e retention line %s","timestamp":%s}\n' \
    "$E2E_DOC_MARKER" "$(date +%s)" > "$ndjson"
  qw_ingest "$index_id" "$ndjson" || fail "retention doc ingest failed"

  log "restart the janitor so its retention executor loads the new index"
  # quickwit 0.9.3: the retention executor loads its index list at janitor
  # STARTUP (verified live — "loaded 0 indexes" on a fresh cluster, and no
  # rescan after indexes are created later). Restarting the janitor makes
  # the executor load the index and schedule its every-minute evaluation.
  kubectl -n "$QUICKWIT_NAMESPACE" rollout restart deployment/drycc-quickwit-janitor

  log "wait for the expired split to be marked or removed (bounded 180s)"
  if ! wait_for 180 retention_split_gone_or_marked "$index_id"; then
    fail "the expired split was neither marked for deletion nor removed after 180s (janitor did not enforce the retention)"
  fi

  log "assert the logs template retention is untouched"
  [ "$(template_retention_period)" = "30 days" ] \
    || fail "the logs template retention changed"
}

scenario_upgrade_idempotency() {
  ensure_base_install

  if [ ! -s "$INGESTED_DOCS_FILE" ]; then
    port_forward_indexer
    port_forward_searcher
    write_ingest_docs "$INGESTED_DOCS_FILE"
    log "ingest $E2E_DOC_COUNT docs into $E2E_TEST_INDEX (commit=force)"
    qw_ingest "$E2E_TEST_INDEX" "$INGESTED_DOCS_FILE" \
      || fail "ingest into $E2E_TEST_INDEX failed"
  fi

  log "helm upgrade with the same values (imageTag kept)"
  upgrade_chart "$REPO_ROOT/_tests/values.yaml"
  wait_workloads_ready

  log "assert the release is deployed"
  release_deployed || fail "the quickwit release is not STATUS: deployed"

  log "assert the template survived the upgrade (hook Job update branch)"
  port_forward_indexer
  local body
  body=$(qw_template_get) || fail "GET /api/v1/templates/logs failed after the upgrade"
  assert_template_shape "$body" \
    || fail "the logs template changed across the upgrade"

  log "assert the ingested batch still searches in full"
  port_forward_searcher
  local hits
  hits=$(qw_search "$E2E_TEST_INDEX" "kubernetes.pod_name:$E2E_MARKER_POD") \
    || fail "search on $E2E_TEST_INDEX failed after the upgrade"
  assert_hits_match "$hits" "$INGESTED_DOCS_FILE" "$E2E_MARKER_POD" \
    || fail "the hit set changed across the upgrade"
}
