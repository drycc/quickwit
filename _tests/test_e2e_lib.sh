#!/usr/bin/env bash
# Unit tests for _tests/e2e_lib.sh and the quickwit-e2e.sh orchestrator.
#
# Runs with host bash only. It must not create a kind cluster or call real
# cluster tools: fake executables live in a temporary PATH directory and
# record their arguments for assertions.
#
# Asserts:
#   - require_cmd fails (non-zero, clear message) for a missing tool and
#     succeeds for present tools; wait_for bounds its poll.
#   - e2e_cluster_name honors E2E_REUSE: prints the fixed dev name when
#     E2E_REUSE=1, otherwise drycc-quickwit-e2e-<pid>-<epoch>.
#   - cleanup deletes only the named cluster (never a blanket
#     `kind delete clusters`) and only $E2E_TMP; a KUBECONFIG inherited
#     from outside $E2E_TMP is never deleted; E2E_KEEP/E2E_REUSE
#     suppress the deletions they must suppress; recorded port-forward
#     PIDs are stopped.
#   - check_podman_prerequisites accepts rootful podman and rootless
#     cgroup v2, rejects rootless cgroup v1 and an unknown cgroup version.
#   - setup_kind asserts podman/kind/kubectl/helm/curl/python3, records
#     versions, accepts the host kind/helm versions (kind v0.33.0 and
#     helm v3.22.1 as on the CI e2e agent, and helm v4), rejects helm v2,
#     selects the podman provider unless one is inherited, creates or
#     reuses the named cluster, and waits for node Ready on both paths.
#   - dump_diagnostics writes into $E2E_TMP/diagnostics and tolerates
#     failing kubectl calls; fail prints FAIL and exits 1 after dumping.
#   - quickwit-e2e.sh --list matches the scenario registry for both
#     PROFILE=core and PROFILE=extended, never touches kind; unknown
#     scenarios and bogus profiles exit 2 with usage; --help exits 0.

# The tests deliberately set CLUSTER/KUBECONFIG/E2E_*/PATH/FAKE_* inside
# subshells for isolation; the sourced library (cleanup/setup_kind) reads
# them. Suppress the resulting unused-variable and subshell-modification
# notices file-wide rather than annotating every assignment.
# shellcheck disable=SC2030,SC2031,SC2034
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$SCRIPT_DIR/e2e_lib.sh"
ORCHESTRATOR="$SCRIPT_DIR/quickwit-e2e.sh"

PASS=0
FAILED=0

check() {
  local desc=$1
  shift
  if "$@"; then
    printf 'ok - %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf 'not ok - %s\n' "$desc" >&2
    FAILED=$((FAILED + 1))
  fi
}

TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/quickwit-e2e-lib-test.XXXXXX")
# Only the main shell may run the EXIT-trap cleanup: bash subshells inherit
# the EXIT trap, and a subshell exiting mid-suite must never delete the
# shared fixture tree.
MAIN_SHELL_PID=$BASHPID
cleanup_test_tmp() {
  [ "$BASHPID" = "$MAIN_SHELL_PID" ] || return 0
  rm -rf "$TEST_TMP"
}
trap cleanup_test_tmp EXIT

# Fake tools record every invocation so assertions stay observable without
# a real cluster. Their behavior is steered through FAKE_* env variables.
FAKE_BIN="$TEST_TMP/fakebin"
KIND_LOG="$TEST_TMP/kind.log"
KUBECTL_LOG="$TEST_TMP/kubectl.log"
PODMAN_LOG="$TEST_TMP/podman.log"
HELM_LOG="$TEST_TMP/helm.log"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$KIND_LOG"
case "\$1" in
  version) printf '%s\n' "\${FAKE_KIND_VERSION:-kind v0.33.0 go1.26.7 linux/amd64}" ;;
  get) printf '%s\n' "\${FAKE_KIND_CLUSTERS:-}" ;;
  load) [ "\${FAKE_KIND_LOAD_FAIL:-0}" = "1" ] && exit 1 ;;
esac
exit 0
EOF
# The fake kubectl records stdin for `apply -f -` (rendered manifests).
KUBECTL_STDIN_LOG="$TEST_TMP/kubectl-stdin.log"
cat > "$FAKE_BIN/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$KUBECTL_LOG"
[ "\${FAKE_KUBECTL_FAIL:-0}" = "1" ] && exit 1
case "\$*" in
  *"apply -f -"*) cat >> "$KUBECTL_STDIN_LOG" ;;
esac
case "\$*" in
  *"delete pod"*)
    # The data-loss simulation: once the pods are deleted, the stateful
    # fake curl serves the shrunk hit set (see FAKE_LOSS_TRIGGER).
    [ -n "\${FAKE_LOSS_TRIGGER:-}" ] && : > "\$FAKE_LOSS_TRIGGER" ;;
esac
case "\$1" in
  version) printf 'Client Version: v1.36.1\n' ;;
esac
exit 0
EOF
cat > "$FAKE_BIN/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$HELM_LOG"
case "\$1" in
  version)
    [ "\$2" = "--short" ] && printf '%s\n' "\${FAKE_HELM_VERSION:-v3.22.1+g0646808}" ;;
  status)
    printf '%s\n' "\${FAKE_HELM_STATUS_OUTPUT:-STATUS: deployed}"
    exit "\${FAKE_HELM_STATUS:-0}" ;;
esac
exit 0
EOF
cat > "$FAKE_BIN/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$PODMAN_LOG"
case "\$1:\$2" in
  info:--format)
    case "\$3" in
      *Security.Rootless*) printf '%s\n' "\${FAKE_PODMAN_ROOTLESS:-false}" ;;
      *CgroupsVersion*|*CgroupVersion*) printf '%s\n' "\${FAKE_PODMAN_CGROUPS:-v2}" ;;
      *) exit 1 ;;
    esac ;;
  --version) printf 'podman version 5.8.1\n' ;;
esac
exit 0
EOF
cat > "$FAKE_BIN/curl" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
# No fake python3: the hit-assertion helper runs real stdlib python, and
# require_cmd python3 resolves the host interpreter.
chmod +x "$FAKE_BIN/kind" "$FAKE_BIN/kubectl" "$FAKE_BIN/helm" "$FAKE_BIN/podman" "$FAKE_BIN/curl" "$FAKE_BIN/python3"
export PATH="$FAKE_BIN:$PATH"

# Pin E2E_TMP so sourcing the library does not allocate its own directory.
export E2E_TMP="$TEST_TMP/e2e"
mkdir -p "$E2E_TMP/bin"

if [ ! -f "$LIB" ]; then
  printf 'not ok - %s exists\n' "$LIB" >&2
  exit 1
fi
if [ ! -f "$ORCHESTRATOR" ]; then
  printf 'not ok - %s exists\n' "$ORCHESTRATOR" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$LIB"

# ---------------------------------------------------------------- require_cmd

require_cmd_present_ok() {
  require_cmd sh bash
}

require_cmd_missing_fails() {
  local out status
  out=$(
    bash -c "source '$LIB'; require_cmd no-such-tool-e2e-xyz" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'no-such-tool-e2e-xyz' || return 1
}

check "require_cmd succeeds for present commands" require_cmd_present_ok
check "require_cmd exits non-zero naming the missing tool" require_cmd_missing_fails

# -------------------------------------------------------------------- wait_for

wait_for_true_ok() {
  wait_for 0 true
}

wait_for_false_times_out() {
  ! wait_for 0 false
}

check "wait_for returns 0 when the command succeeds" wait_for_true_ok
check "wait_for returns 1 when the deadline passes" wait_for_false_times_out

# ------------------------------------------------------------ e2e_cluster_name

cluster_name_reuse() {
  local name
  name=$(E2E_REUSE=1 e2e_cluster_name)
  [ "$name" = "drycc-quickwit-e2e-dev" ]
}

cluster_name_fresh() {
  local name
  name=$(E2E_REUSE=0 e2e_cluster_name)
  case "$name" in
    drycc-quickwit-e2e-[0-9]*-[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

check "e2e_cluster_name prints the fixed dev name when E2E_REUSE=1" cluster_name_reuse
check "e2e_cluster_name prints drycc-quickwit-e2e-<pid>-<epoch> otherwise" cluster_name_fresh

# --------------------------------------------------------------------- cleanup

# cleanup must delete exactly one kind cluster, by name, and remove only
# $E2E_TMP. A decoy outside $E2E_TMP must survive.
cleanup_deletes_named_cluster_and_tmp_only() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-delete"
  mkdir -p "$dir/sub"
  local kc="$dir/kubeconfig"
  touch "$kc"
  local decoy="$TEST_TMP/decoy"
  mkdir -p "$decoy"
  touch "$decoy/keep"

  (
    CLUSTER=drycc-quickwit-e2e-4242-1700000000
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_TMP_OWNED=1
    RUN_CREATED_CLUSTER=1
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # Exactly one kind invocation, `delete cluster` with the explicit name.
  [ "$(wc -l < "$KIND_LOG")" -eq 1 ] || return 1
  grep -q '^kind delete cluster --name drycc-quickwit-e2e-4242-1700000000 --kubeconfig '"$dir""/kubeconfig\$" "$KIND_LOG" || return 1
  # Never the blanket multi-cluster form.
  grep -q 'delete clusters' "$KIND_LOG" && return 1
  grep -q -- '--all' "$KIND_LOG" && return 1
  # Only $E2E_TMP (including the kubeconfig inside it) was removed.
  [ ! -e "$dir" ] || return 1
  [ -e "$decoy/keep" ] || return 1
}

# A cluster this run did not create is never deleted, however it was named.
cleanup_never_deletes_a_foreign_cluster() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-foreign-cluster"
  mkdir -p "$dir"
  # A kubeconfig the run found on disk must survive an unowned cleanup.
  : > "$dir/kubeconfig"
  (
    CLUSTER=someone-elses-cluster
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    E2E_TMP_OWNED=0
    RUN_CREATED_CLUSTER=0
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )
  [ ! -s "$KIND_LOG" ] || return 1
  [ -f "$dir/kubeconfig" ] || return 1
}

# An externally supplied E2E_TMP belongs to the caller: only a directory the
# harness created (E2E_TMP_OWNED=1) is ever removed recursively.
cleanup_never_removes_a_foreign_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-foreign-tmp"
  mkdir -p "$dir"
  touch "$dir/user-file"

  (
    CLUSTER=""
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_TMP_OWNED=0
    RUN_CREATED_CLUSTER=0
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  [ -f "$dir/user-file" ] || return 1
}

cleanup_keeps_cluster_and_tmp_when_e2e_keep() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-keep"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-quickwit-e2e-keep
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_TMP_OWNED=1
    RUN_CREATED_CLUSTER=1
    E2E_REUSE=0
    E2E_KEEP=1
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ -d "$dir" ]
}

cleanup_reuse_keeps_cluster_deletes_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-reuse"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-quickwit-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-quickwit-e2e/kubeconfig-drycc-quickwit-e2e-dev"
    E2E_TMP="$dir"
    E2E_TMP_OWNED=1
    RUN_CREATED_CLUSTER=0
    E2E_REUSE=1
    E2E_KEEP=0
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ ! -e "$dir" ]
}

# cleanup must never delete an inherited KUBECONFIG: only a kubeconfig the
# harness created under $E2E_TMP may be removed.
cleanup_preserves_inherited_kubeconfig() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-inherited-tmp"
  local inherited_dir="$TEST_TMP/inherited"
  mkdir -p "$dir" "$inherited_dir"
  local kc="$inherited_dir/kubeconfig"
  printf 'inherited user kubeconfig\n' > "$kc"

  (
    CLUSTER=drycc-quickwit-e2e-inherited
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_TMP_OWNED=1
    RUN_CREATED_CLUSTER=1
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The inherited file survives with its content; only $E2E_TMP is removed.
  [ -f "$kc" ] || return 1
  grep -q 'inherited user kubeconfig' "$kc" || return 1
  [ ! -e "$dir" ] || return 1
  # The cluster deletion still targets exactly the named cluster.
  grep -q '^kind delete cluster --name drycc-quickwit-e2e-inherited ' "$KIND_LOG" || return 1
}

cleanup_stops_recorded_port_forwards() {
  sleep 300 &
  local pid=$!

  (
    CLUSTER=""
    E2E_TMP="$TEST_TMP/cleanup-forwards"
    mkdir -p "$E2E_TMP"
    E2E_PORT_FORWARD_PIDS=("$pid")
    cleanup
  )

  # The recorded background process must be gone; use the harness's own
  # liveness semantics so a mid-exit zombie cannot flake the assertion.
  ! child_alive "$pid" 2> /dev/null
}

check "cleanup deletes only its own cluster and owned \$E2E_TMP" \
  cleanup_deletes_named_cluster_and_tmp_only
check "cleanup never deletes a cluster this run did not create" \
  cleanup_never_deletes_a_foreign_cluster
check "cleanup never removes an externally supplied \$E2E_TMP" \
  cleanup_never_removes_a_foreign_tmp
check "cleanup keeps cluster and artifacts when E2E_KEEP=1" \
  cleanup_keeps_cluster_and_tmp_when_e2e_keep
check "cleanup keeps the cluster when E2E_REUSE=1" \
  cleanup_reuse_keeps_cluster_deletes_tmp
check "cleanup preserves an inherited KUBECONFIG outside \$E2E_TMP" \
  cleanup_preserves_inherited_kubeconfig
check "cleanup stops recorded port-forward PIDs" \
  cleanup_stops_recorded_port_forwards

# -------------------------------------------------- check_podman_prerequisites

podman_preflight_rootful_ok() {
  (
    export FAKE_PODMAN_ROOTLESS=false
    export FAKE_PODMAN_CGROUPS=v2
    check_podman_prerequisites
  )
}

podman_preflight_rootless_cgroup_v2_ok() {
  (
    export FAKE_PODMAN_ROOTLESS=true
    export FAKE_PODMAN_CGROUPS=v2
    check_podman_prerequisites
  )
}

podman_preflight_rootless_cgroup_v1_fails() {
  local out status
  out=$(
    export FAKE_PODMAN_ROOTLESS=true
    export FAKE_PODMAN_CGROUPS=v1
    check_podman_prerequisites 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'cgroup' || return 1
}

podman_preflight_unknown_cgroup_fails() {
  ! (
    export FAKE_PODMAN_ROOTLESS=true
    export FAKE_PODMAN_CGROUPS=unknown
    check_podman_prerequisites
  )
}

check "podman preflight accepts rootful podman on cgroup v2" \
  podman_preflight_rootful_ok
check "podman preflight accepts rootless podman on cgroup v2" \
  podman_preflight_rootless_cgroup_v2_ok
check "podman preflight rejects rootless podman on cgroup v1" \
  podman_preflight_rootless_cgroup_v1_fails
check "podman preflight rejects an unknown cgroup version" \
  podman_preflight_unknown_cgroup_fails

# ------------------------------------------------------------------ setup_kind

setup_kind_accepts_ci_versions_and_creates() {
  : > "$KIND_LOG"
  : > "$KUBECTL_LOG"
  local dir="$TEST_TMP/setup-create"
  mkdir -p "$dir"
  local out
  out=$(
    export CLUSTER=drycc-quickwit-e2e-7-1700000001
    export KUBECONFIG="$dir/kubeconfig"
    export E2E_TMP="$dir"
    export E2E_REUSE=0
    unset KIND_EXPERIMENTAL_PROVIDER
    setup_kind
  ) || return 1
  # Versions are recorded, never pinned.
  printf '%s' "$out" | grep -q 'kind=v0.33.0' || return 1
  printf '%s' "$out" | grep -q 'helm=v3.22.1' || return 1
  # The cluster is created with the explicit name, config, and kubeconfig;
  # the podman provider is selected when none is inherited.
  grep -q '^kind create cluster --name drycc-quickwit-e2e-7-1700000001 ' "$KIND_LOG" || return 1
  grep -q -- '--kubeconfig' "$KIND_LOG" || return 1
  grep -q 'kubectl wait --for=condition=Ready nodes --all' "$KUBECTL_LOG" || return 1
}

setup_kind_records_ownership_of_the_created_cluster() {
  (
    export CLUSTER=drycc-quickwit-e2e-owned
    export KUBECONFIG="$TEST_TMP/owned-kubeconfig"
    export E2E_TMP="$TEST_TMP/owned-tmp"
    mkdir -p "$E2E_TMP/bin"
    export E2E_REUSE=0
    export FAKE_KIND_CLUSTERS=
    setup_kind > /dev/null
    [ "$RUN_CREATED_CLUSTER" = "1" ] || return 1
  )
}

setup_kind_refuses_an_existing_fresh_name() {
  : > "$KIND_LOG"
  local out status
  out=$(
    export CLUSTER=drycc-quickwit-e2e-taken
    export KUBECONFIG="$TEST_TMP/taken-kubeconfig"
    export E2E_TMP="$TEST_TMP/taken-tmp"
    mkdir -p "$E2E_TMP/bin"
    export E2E_REUSE=0
    export FAKE_KIND_CLUSTERS=drycc-quickwit-e2e-taken
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'already exists' || return 1
  # A foreign cluster with that name is never touched.
  if grep -q 'create cluster' "$KIND_LOG"; then
    return 1
  fi
  if grep -q 'delete cluster' "$KIND_LOG"; then
    return 1
  fi
}

setup_kind_inherits_provider() {
  local dir="$TEST_TMP/setup-inherit"
  mkdir -p "$dir"
  local provider
  provider=$(
    CLUSTER=drycc-quickwit-e2e-inherit
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    E2E_REUSE=0
    KIND_EXPERIMENTAL_PROVIDER=docker
    setup_kind > /dev/null
    printf '%s' "$KIND_EXPERIMENTAL_PROVIDER"
  )
  [ "$provider" = "docker" ]
}

setup_kind_accepts_helm_v4() {
  local dir="$TEST_TMP/setup-helm4"
  mkdir -p "$dir"
  (
    CLUSTER=drycc-quickwit-e2e-helm4
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    E2E_REUSE=0
    FAKE_HELM_VERSION=v4.2.0+g0646808
    setup_kind > /dev/null
  )
}

setup_kind_rejects_helm_v2() {
  local out status
  local dir="$TEST_TMP/setup-helm2"
  mkdir -p "$dir"
  # Truncate the shared log: the assertion is that THIS run never creates.
  : > "$KIND_LOG"
  out=$(
    export CLUSTER=drycc-quickwit-e2e-helm2
    export KUBECONFIG="$dir/kubeconfig"
    export E2E_TMP="$dir"
    export E2E_REUSE=0
    export FAKE_HELM_VERSION=v2.17.0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -qi 'helm' || return 1
  # Rejection happens in preflight: no cluster is ever created.
  if grep -q 'create cluster' "$KIND_LOG"; then
    return 1
  fi
}

setup_kind_reuse_skips_create() {
  : > "$KIND_LOG"
  : > "$KUBECTL_LOG"
  local dir="$TEST_TMP/setup-reuse"
  mkdir -p "$dir"
  (
    CLUSTER=drycc-quickwit-e2e-dev
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    E2E_REUSE=1
    export FAKE_KIND_CLUSTERS=drycc-quickwit-e2e-dev
    setup_kind > /dev/null
  ) || return 1
  grep -q 'create cluster' "$KIND_LOG" && return 1
  grep -q 'kubectl wait --for=condition=Ready nodes --all' "$KUBECTL_LOG" || return 1
}

setup_kind_reuse_creates_when_absent() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/setup-reuse-absent"
  mkdir -p "$dir"
  (
    CLUSTER=drycc-quickwit-e2e-dev
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    E2E_REUSE=1
    export FAKE_KIND_CLUSTERS=
    setup_kind > /dev/null
  ) || return 1
  grep -q '^kind create cluster --name drycc-quickwit-e2e-dev' "$KIND_LOG" || return 1
}

setup_kind_fails_without_podman() {
  local restricted="$TEST_TMP/no-podman-bin"
  mkdir -p "$restricted"
  for tool in kind kubectl helm curl python3; do
    ln -sf "$FAKE_BIN/$tool" "$restricted/$tool"
  done
  local out status
  out=$(
    PATH="$restricted:/usr/bin:/bin"
    bash -c "source '$LIB'; CLUSTER=x E2E_TMP='$TEST_TMP/no-podman' E2E_REUSE=0 setup_kind" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman' || return 1
}

check "setup_kind records host versions, creates the cluster, waits nodes Ready" \
  setup_kind_accepts_ci_versions_and_creates
check "setup_kind marks a created cluster as run-owned" \
  setup_kind_records_ownership_of_the_created_cluster
check "setup_kind refuses an existing fresh name without touching it" \
  setup_kind_refuses_an_existing_fresh_name
check "setup_kind honors an inherited provider" setup_kind_inherits_provider
check "setup_kind accepts helm v4" setup_kind_accepts_helm_v4
check "setup_kind rejects helm v2 before any cluster creation" setup_kind_rejects_helm_v2
check "setup_kind reuses an existing E2E_REUSE cluster without creating" \
  setup_kind_reuse_skips_create
check "setup_kind creates the dev cluster when E2E_REUSE and it is absent" \
  setup_kind_reuse_creates_when_absent
check "setup_kind fails loudly when podman is missing" setup_kind_fails_without_podman

# --------------------------------------------------------- prepare_environment

prepare_environment_sets_up_kind() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/prepare"
  mkdir -p "$dir"
  (
    CLUSTER=drycc-quickwit-e2e-prepare
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    E2E_REUSE=0
    prepare_environment > /dev/null
  ) || return 1
  grep -q 'version' "$KIND_LOG" || return 1
  grep -q 'create cluster' "$KIND_LOG" || return 1
}

check "prepare_environment runs the kind setup" prepare_environment_sets_up_kind

# ------------------------------------------------------------ dump_diagnostics

dump_diagnostics_writes_files_and_tolerates_failures() {
  local dir="$TEST_TMP/diag"
  mkdir -p "$dir"
  # The kubeconfig guard means diagnostics only run for a real kubeconfig;
  # the tests create one the fake kubectl can then fail against.
  : > "$dir/kubeconfig"
  (
    export CLUSTER=drycc-quickwit-e2e-diag
    export KUBECONFIG="$dir/kubeconfig"
    export E2E_TMP="$dir"
    export FAKE_KUBECTL_FAIL=1
    dump_diagnostics
  ) || return 1
  [ -d "$dir/diagnostics" ] || return 1
  [ -f "$dir/diagnostics/nodes.txt" ] || return 1
}

check "dump_diagnostics writes bounded files and tolerates failing kubectl" \
  dump_diagnostics_writes_files_and_tolerates_failures

fail_dumps_and_exits_1() {
  local dir="$TEST_TMP/fail"
  mkdir -p "$dir"
  local out status
  out=$(
    CLUSTER=drycc-quickwit-e2e-fail
    KUBECONFIG="$dir/kubeconfig"
    E2E_TMP="$dir"
    fail "boom" 2>&1
  )
  status=$?
  [ "$status" -eq 1 ] || return 1
  printf '%s' "$out" | grep -q 'FAIL: boom' || return 1
  [ -d "$dir/diagnostics" ] || return 1
}

check "fail prints FAIL, dumps diagnostics, exits 1" fail_dumps_and_exits_1

# ------------------------------------------------------- orchestrator behavior

orchestrator_list_core() {
  local out
  out=$(PROFILE=core bash "$ORCHESTRATOR" --list) || return 1
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 6 ] || return 1
  [ "$(printf '%s\n' "$out")" = "install
template
ingest-search
fluent-bit
grafana
persistence" ]
}

orchestrator_list_extended() {
  local out
  out=$(PROFILE=extended bash "$ORCHESTRATOR" --list) || return 1
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 8 ] || return 1
  [ "$(printf '%s\n' "$out")" = "install
template
ingest-search
fluent-bit
grafana
persistence
retention
upgrade-idempotency" ]
}

orchestrator_list_never_touches_kind() {
  : > "$KIND_LOG"
  PROFILE=core bash "$ORCHESTRATOR" --list > /dev/null || return 1
  [ ! -s "$KIND_LOG" ]
}

orchestrator_unknown_scenario_exits_2() {
  local out status
  : > "$KIND_LOG"
  out=$(PROFILE=core bash "$ORCHESTRATOR" --only no-such-scenario 2>&1)
  status=$?
  [ "$status" -eq 2 ] || return 1
  printf '%s' "$out" | grep -qi 'usage' || return 1
  # Validation happens before any cluster work.
  [ ! -s "$KIND_LOG" ] || return 1
}

orchestrator_bogus_profile_exits_2() {
  local out status
  out=$(PROFILE=bogus bash "$ORCHESTRATOR" --list 2>&1)
  status=$?
  [ "$status" -eq 2 ] || return 1
  printf '%s' "$out" | grep -qi 'usage' || return 1
}

orchestrator_help_exits_0() {
  local out status
  out=$(bash "$ORCHESTRATOR" --help 2>&1)
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -qi 'usage' || return 1
}

check "orchestrator --list core prints the core scenario registry" \
  orchestrator_list_core
check "orchestrator --list extended appends the extended scenarios" \
  orchestrator_list_extended
check "orchestrator --list never touches kind" orchestrator_list_never_touches_kind
check "orchestrator --only with an unknown scenario exits 2 with usage" \
  orchestrator_unknown_scenario_exits_2
check "orchestrator rejects a bogus PROFILE with exit 2" \
  orchestrator_bogus_profile_exits_2
check "orchestrator --help prints usage and exits 0" orchestrator_help_exits_0

# ---------------------------------------------------- image preload (Task 2)

# REPO_ROOT is normally set by the orchestrator; the fixture tests source the
# library directly and pin it to this repo.
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
export REPO_ROOT

# Extend the fake podman with the invocations the preload helpers use: pull,
# tag, save (creating the archive), image exists, and exec crictl images.
cat > "$FAKE_BIN/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$PODMAN_LOG"
case "\$1" in
  info)
    case "\$3" in
      *Security.Rootless*) printf '%s\n' "\${FAKE_PODMAN_ROOTLESS:-false}" ;;
      *CgroupsVersion*|*CgroupVersion*) printf '%s\n' "\${FAKE_PODMAN_CGROUPS:-v2}" ;;
      *) exit 1 ;;
    esac ;;
  --version) printf 'podman version 5.8.1\n' ;;
  pull) [ "\${FAKE_PODMAN_PULL_FAIL:-0}" = "1" ] && exit 1 ;;
  image) [ "\${FAKE_PODMAN_HAS_IMAGE:-1}" = "1" ] || exit 1 ;;
  tag) ;;
  save)
    prev=""
    for a in "\$@"; do
      if [ "\$prev" = "-o" ]; then printf 'archive' > "\$a"; fi
      prev="\$a"
    done ;;
  exec) [ "\$3" = "crictl" ] && printf 'IMAGE  TAG  SIZE\ndocker.io/library/postgres  18  10MB\ndocker.io/rustfs/rustfs  1.0.7  15MB\nregistry.drycc.cc/drycc/quickwit  %s  20MB\nregistry.drycc.cc/drycc/python-dev  latest  5MB\n' "\$(cat "$TEST_TMP/last-qw-version" 2>/dev/null || printf e2e-test)" ;;
esac
case "\$*" in
  *"port-forward"*)
    # A real kubectl port-forward stays running until killed; emulate that
    # so the liveness checks see a stable child. FAKE_KUBECTL_PF_EXIT=1
    # emulates the bind-conflict exit.
    [ "\${FAKE_KUBECTL_PF_EXIT:-0}" = "1" ] && exit 1
    sleep 300
    ;;
esac
exit 0
EOF

kind_load_retry_gives_up_after_three_attempts() {
  : > "$KIND_LOG"
  if (
    export CLUSTER=drycc-quickwit-e2e-load
    export FAKE_KIND_LOAD_FAIL=1
    kind_load_retry "$E2E_TMP/nope.tar"
  ); then
    return 1
  fi
  [ "$(grep -c 'load image-archive' "$KIND_LOG")" -eq 3 ] || return 1
}

kind_load_retry_succeeds_first_try() {
  : > "$KIND_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-load
    printf 'archive' > "$E2E_TMP/ok.tar"
    kind_load_retry "$E2E_TMP/ok.tar"
  ) || return 1
  [ "$(grep -c 'load image-archive' "$KIND_LOG")" -eq 1 ] || return 1
}

kind_load_image_digest_pull_retags_and_loads() {
  : > "$KIND_LOG"
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-load
    kind_load_image "$POSTGRES_IMAGE"
  ) || return 1
  local tagged=${POSTGRES_IMAGE%%@*}
  # A digest-pinned reference is pulled (content verification) or falls back
  # to the local digest-pinned content, then re-tagged so the archive
  # carries the tag the manifests reference.
  grep -q "^podman pull $POSTGRES_IMAGE\$" "$PODMAN_LOG" || return 1
  grep -q "^podman tag $POSTGRES_IMAGE $tagged\$" "$PODMAN_LOG" || return 1
  grep -q "^podman save --format docker-archive -o .*$tagged" "$PODMAN_LOG" || return 1
  grep -q "^kind load image-archive .* --name drycc-quickwit-e2e-load\$" "$KIND_LOG" || return 1
}

kind_load_image_digest_pull_failure_uses_local_content() {
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-load
    export FAKE_PODMAN_PULL_FAIL=1
    export FAKE_PODMAN_HAS_IMAGE=1
    kind_load_image "$POSTGRES_IMAGE"
  ) || return 1
  # The fallback re-tags and saves the local digest-pinned content anyway.
  grep -q "^podman tag $POSTGRES_IMAGE ${POSTGRES_IMAGE%%@*}\$" "$PODMAN_LOG" || return 1
}

kind_load_image_digest_pull_failure_fails_without_local_content() {
  if (
    export CLUSTER=drycc-quickwit-e2e-load
    export FAKE_PODMAN_PULL_FAIL=1
    export FAKE_PODMAN_HAS_IMAGE=0
    kind_load_image "$POSTGRES_IMAGE"
  ); then
    return 1
  fi
}

kind_load_image_tag_only_exists_or_pull() {
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-load
    export FAKE_PODMAN_HAS_IMAGE=1
    kind_load_image "registry.drycc.cc/drycc/python-dev:latest"
  ) || return 1
  # The image exists locally: no pull, straight to save + load.
  if grep -q '^podman pull ' "$PODMAN_LOG"; then
    return 1
  fi
  grep -q '^podman image exists registry.drycc.cc/drycc/python-dev:latest$' "$PODMAN_LOG" || return 1
}

kind_load_image_tag_only_pulls_when_absent() {
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-load
    export FAKE_PODMAN_HAS_IMAGE=0
    kind_load_image "registry.drycc.cc/drycc/python-dev:latest"
  ) || return 1
  grep -q '^podman pull registry.drycc.cc/drycc/python-dev:latest$' "$PODMAN_LOG" || return 1
}

assert_preloaded_images_accepts_present_refs() {
  (
    export CLUSTER=drycc-quickwit-e2e-load
    assert_preloaded_images "docker.io/library/postgres:18"
  ) || return 1
}

assert_preloaded_images_fails_on_missing_ref() {
  local out status
  out=$(
    export CLUSTER=drycc-quickwit-e2e-load
    assert_preloaded_images "registry.drycc.cc/drycc/nope:1" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'nope' || return 1
}

check "kind_load_retry gives up after three load attempts" \
  kind_load_retry_gives_up_after_three_attempts
check "kind_load_retry succeeds on the first attempt" \
  kind_load_retry_succeeds_first_try
check "kind_load_image pulls digest refs, re-tags, saves, and loads" \
  kind_load_image_digest_pull_retags_and_loads
check "kind_load_image falls back to local digest content when the pull fails" \
  kind_load_image_digest_pull_failure_uses_local_content
check "kind_load_image fails when the pull fails and no local content exists" \
  kind_load_image_digest_pull_failure_fails_without_local_content
check "kind_load_image skips the pull for a locally present tag-only ref" \
  kind_load_image_tag_only_exists_or_pull
check "kind_load_image pulls an absent tag-only ref" \
  kind_load_image_tag_only_pulls_when_absent
check "assert_preloaded_images accepts refs present in crictl" \
  assert_preloaded_images_accepts_present_refs
check "assert_preloaded_images fails loudly on a missing ref" \
  assert_preloaded_images_fails_on_missing_ref

# -------------------------------------------- postgres fixture install (Task 2)

install_database_fixture_wires_the_full_path() {
  : > "$KUBECTL_LOG"
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-db
    install_database_fixture
  ) || return 1
  # The fixture image is preloaded by digest before any kubectl work.
  grep -q "^podman pull $POSTGRES_IMAGE\$" "$PODMAN_LOG" || return 1
  grep -q '^kubectl create namespace drycc-quickwit --dry-run=client' "$KUBECTL_LOG" || return 1
  # The manifest is rendered (image tag override) and applied via stdin.
  grep -q 'name: drycc-database' "$KUBECTL_STDIN_LOG" || return 1
  grep -q '^kubectl -n drycc-quickwit rollout status deployment/drycc-database --timeout=300s$' "$KUBECTL_LOG" || return 1
  # Bounded pg_isready wait against the fixture deployment.
  grep -q 'exec deploy/drycc-database -- pg_isready' "$KUBECTL_LOG" || return 1
  # Hygiene: the fixture secret value must never cross a command line.
  if grep -q 'e2e-database-password-0123456789' "$KUBECTL_LOG"; then
    return 1
  fi
  if grep -q 'e2e-database-password-0123456789' "$PODMAN_LOG"; then
    return 1
  fi
}

postgres_yaml_wires_the_chart_contract() {
  local yaml="$REPO_ROOT/_tests/postgres.yaml"
  [ -f "$yaml" ] || return 1
  # Fixed fixture credentials under the exact keys the chart helper reads.
  grep -q 'name: database-creds' "$yaml" || return 1
  grep -q 'user: e2e-quickwit' "$yaml" || return 1
  grep -q 'password: e2e-database-password-0123456789' "$yaml" || return 1
  # The container reads the same Secret keys, so served credentials can
  # never drift from chart consumption.
  grep -q 'name: POSTGRES_USER' "$yaml" || return 1
  grep -A4 'name: POSTGRES_USER' "$yaml" | grep -q 'name: database-creds' || return 1
  grep -A4 'name: POSTGRES_USER' "$yaml" | grep -q 'key: user' || return 1
  grep -q 'name: POSTGRES_PASSWORD' "$yaml" || return 1
  grep -A4 'name: POSTGRES_PASSWORD' "$yaml" | grep -q 'key: password' || return 1
  # The metastore database is created at first boot; the chart URL is
  # postgres://...@drycc-database:5432/quickwit.
  grep -q 'name: POSTGRES_DB' "$yaml" || return 1
  grep -A1 'name: POSTGRES_DB' "$yaml" | grep -q 'value: quickwit' || return 1
  # Tag-only postgres:18 reference (podman save rewrites digests), pinned in
  # the harness constant; IfNotPresent because the image is preloaded.
  grep -q 'image: docker.io/library/postgres:18$' "$yaml" || return 1
  grep -q 'imagePullPolicy: IfNotPresent' "$yaml" || return 1
  # Readiness via pg_isready against the fixture database.
  grep -q 'pg_isready' "$yaml" || return 1
  # Disposable storage: no PVC, no hostPath.
  grep -q 'emptyDir: {}' "$yaml" || return 1
  if grep -q 'persistentVolumeClaim\|hostPath' "$yaml"; then
    return 1
  fi
  # The metastore login is the fixture user only: no superuser grant.
  if grep -qi 'SUPERUSER' "$yaml"; then
    return 1
  fi
  # Namespace and Service contract.
  grep -q 'namespace: drycc-quickwit' "$yaml" || return 1
  grep -q 'name: drycc-database' "$yaml" || return 1
  grep -q 'port: 5432' "$yaml" || return 1
}

check "install_database_fixture preloads, applies, waits rollout and pg_isready" \
  install_database_fixture_wires_the_full_path
check "postgres.yaml wires the chart's database-creds contract" \
  postgres_yaml_wires_the_chart_contract

# -------------------------------------------- fixture image overrides (I3)

install_database_fixture_renders_the_override_image() {
  : > "$KUBECTL_STDIN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-db
    export POSTGRES_IMAGE=docker.io/example/pg:9@sha256:aaaa
    install_database_fixture
  ) || return 1
  # The override tag actually reaches the rendered Deployment, not just the
  # preload: the pod would otherwise pull a hardcoded default the node
  # cannot fetch.
  grep -q 'image: docker.io/example/pg:9$' "$KUBECTL_STDIN_LOG" || return 1
  if grep -q 'image: docker.io/library/postgres:18$' "$KUBECTL_STDIN_LOG"; then
    return 1
  fi
}

install_database_fixture_renders_the_default_image_by_default() {
  : > "$KUBECTL_STDIN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-db
    # The lib pins POSTGRES_IMAGE to the digest-pinned default; the rendered
    # tag part must be that default.
    install_database_fixture
  ) || return 1
  grep -q 'image: docker.io/library/postgres:18$' "$KUBECTL_STDIN_LOG" || return 1
}

install_storage_fixture_renders_the_override_image() {
  : > "$KUBECTL_STDIN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-store
    export RUSTFS_IMAGE=docker.io/example/rustfs:9@sha256:bbbb
    install_storage_fixture
  ) || return 1
  grep -q 'image: docker.io/example/rustfs:9$' "$KUBECTL_STDIN_LOG" || return 1
  if grep -q 'image: docker.io/rustfs/rustfs:1.0.7$' "$KUBECTL_STDIN_LOG"; then
    return 1
  fi
}

check "install_database_fixture renders the overridden image into the pod" \
  install_database_fixture_renders_the_override_image
check "install_database_fixture renders the default image by default" \
  install_database_fixture_renders_the_default_image_by_default
check "install_storage_fixture renders the overridden image into the pod" \
  install_storage_fixture_renders_the_override_image

# ------------------------------------------------- rustfs fixture (Task 3)

install_storage_fixture_wires_the_full_path() {
  : > "$KUBECTL_LOG"
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-store
    install_storage_fixture
  ) || return 1
  grep -q "^podman pull $RUSTFS_IMAGE\$" "$PODMAN_LOG" || return 1
  grep -q '^kubectl create namespace drycc-quickwit --dry-run=client' "$KUBECTL_LOG" || return 1
  # The manifest is rendered (image tag override) and applied via stdin.
  grep -q 'name: drycc-storage' "$KUBECTL_STDIN_LOG" || return 1
  grep -q '^kubectl -n drycc-quickwit rollout status deployment/drycc-storage --timeout=300s$' "$KUBECTL_LOG" || return 1
}

rustfs_yaml_wires_the_chart_contract() {
  local yaml="$REPO_ROOT/_tests/rustfs.yaml"
  [ -f "$yaml" ] || return 1
  # Fixed fixture credentials under the exact keys the chart helper reads.
  grep -q 'name: storage-creds' "$yaml" || return 1
  grep -q 'accesskey: e2e-access-key' "$yaml" || return 1
  grep -q 'secretkey: e2e-storage-secret-key-0123456789' "$yaml" || return 1
  # The container reads the same Secret keys, so served credentials can
  # never drift from chart consumption.
  grep -q 'name: RUSTFS_ACCESS_KEY' "$yaml" || return 1
  grep -A4 'name: RUSTFS_ACCESS_KEY' "$yaml" | grep -q 'name: storage-creds' || return 1
  grep -A4 'name: RUSTFS_ACCESS_KEY' "$yaml" | grep -q 'key: accesskey' || return 1
  grep -q 'name: RUSTFS_SECRET_KEY' "$yaml" || return 1
  grep -A4 'name: RUSTFS_SECRET_KEY' "$yaml" | grep -q 'key: secretkey' || return 1
  # The image log directory default is not writable for the fixture user.
  grep -A1 'name: RUSTFS_OBS_LOG_DIRECTORY' "$yaml" | grep -q 'value: ""' || return 1
  # Tag-only reference (podman save rewrites digests); pinned in the harness.
  grep -q 'image: docker.io/rustfs/rustfs:1.0.7$' "$yaml" || return 1
  grep -q 'imagePullPolicy: IfNotPresent' "$yaml" || return 1
  # Readiness probe on the S3 endpoint.
  grep -A2 'readinessProbe' "$yaml" | grep -q 'httpGet' || return 1
  grep -q 'path: /health/ready' "$yaml" || return 1
  # Disposable storage.
  grep -q 'emptyDir: {}' "$yaml" || return 1
  # Namespace and Service contract.
  grep -q 'namespace: drycc-quickwit' "$yaml" || return 1
  grep -q 'name: drycc-storage' "$yaml" || return 1
  grep -q 'port: 9000' "$yaml" || return 1
  # No bucket creation anywhere: init-quickwit creates the bucket, and the
  # install scenario asserts exactly that. Comment lines are excluded — the
  # guard targets manifest content, not prose.
  if grep -v '^[[:space:]]*#' "$yaml" | grep -qi 'mkdir\|rclone\|aws\|bucket'; then
    return 1
  fi
}

check "install_storage_fixture preloads, applies, waits rollout" \
  install_storage_fixture_wires_the_full_path
check "rustfs.yaml wires the chart's storage-creds contract without bucket creation" \
  rustfs_yaml_wires_the_chart_contract

# ------------------------------------------- chart install scenario (Task 4)

# Extend the fake kubectl with canned in-pod command output (health checks,
# template API, pg_tables count, bucket listing, printenv) and a live-image
# jsonpath for upgrade_chart.
cat > "$FAKE_BIN/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$KUBECTL_LOG"
[ "\${FAKE_KUBECTL_FAIL:-0}" = "1" ] && exit 1
# Patterns match the joined arguments: kubectl calls in this suite are
# namespaced (kubectl -n ns exec ...), so the subcommand is never the first
# argument.
case "\$*" in
  "version --client"*) printf 'Client Version: v1.36.1\n' ;;
  *"health/readyz"*) printf '%s\n' "\${FAKE_QW_HEALTH:-200}" ;;
  *"api/v1/templates/logs"*) printf '%s\n' "\${FAKE_QW_TEMPLATE_STATUS:-200}" ;;
  *"pg_tables"*) printf '%s\n' "\${FAKE_QW_TABLES:-7}" ;;
  *"rclone lsd storage:quickwit"*) [ "\${FAKE_QW_BUCKET:-1}" = "1" ] || exit 1 ;;
  *"rclone lsf storage:quickwit/indexes"*) printf '%s' "\${FAKE_QW_INDEXES_LISTING:-}" ;;
  *"rclone lsf storage:quickwit"*) printf '%s' "\${FAKE_QW_RCLONE_LSF:-}" ;;
  *"printenv POSTGRES_USER"*) printf 'e2e-quickwit\n' ;;
  *"jsonpath"*) printf '%s\n' "\${FAKE_QW_LIVE_IMAGE:-registry.drycc.cc/drycc/quickwit:e2e-existing}" ;;
esac
case "\$*" in
  *"delete pod"*)
    # The data-loss simulation: once the pods are deleted, the stateful
    # fake curl serves the shrunk hit set (see FAKE_LOSS_TRIGGER).
    [ -n "\${FAKE_LOSS_TRIGGER:-}" ] && : > "\$FAKE_LOSS_TRIGGER" ;;
esac
exit 0
EOF

# A fake make records the build invocation without building anything; it
# also records the VERSION= value so the fake crictl listing can include the
# exact image tag build_and_load just "built" (make runs before the crictl
# assertion inside build_and_load).
MAKE_LOG="$TEST_TMP/make.log"
cat > "$FAKE_BIN/make" << EOF
#!/usr/bin/env bash
printf 'make %s\n' "\$*" >> "$MAKE_LOG"
for a in "\$@"; do
  case "\$a" in
    VERSION=*) printf '%s' "\${a#VERSION=}" > "$TEST_TMP/last-qw-version" ;;
  esac
done
exit 0
EOF
chmod +x "$FAKE_BIN/kubectl" "$FAKE_BIN/make"

QW_TAG=e2e-0000000-1700000000

build_and_load_builds_and_preloads_four_images() {
  : > "$MAKE_LOG"
  : > "$PODMAN_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-build
    export VERSION=$QW_TAG
    export CODENAME=trixie
    build_and_load
  ) || return 1
  grep -q "^make -C $REPO_ROOT podman-build DRYCC_REGISTRY=registry.drycc.cc VERSION=$QW_TAG CODENAME=trixie\$" "$MAKE_LOG" || return 1
  # All four images are saved and loaded.
  local saves
  saves=$(grep -c '^podman save ' "$PODMAN_LOG")
  [ "$saves" -eq 4 ] || return 1
  grep -q "save .*registry.drycc.cc_drycc_quickwit_$QW_TAG" "$PODMAN_LOG" || return 1
  grep -q 'save .*registry.drycc.cc_drycc_python-dev_latest' "$PODMAN_LOG" || return 1
  grep -q 'save .*docker.io_rustfs_rustfs_1.0.7' "$PODMAN_LOG" || return 1
  grep -q 'save .*docker.io_library_postgres_18' "$PODMAN_LOG" || return 1
  # Every reference is asserted in the owned node's crictl store.
  grep -q '^podman exec drycc-quickwit-e2e-build-control-plane crictl images$' "$PODMAN_LOG" || return 1
}

build_and_load_default_version_tracks_the_commit() {
  : > "$MAKE_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-build
    unset VERSION
    export CODENAME=trixie
    build_and_load > /dev/null
  ) || return 1
  local sha
  sha=$(git -C "$REPO_ROOT" rev-parse --short HEAD)
  grep -q "VERSION=e2e-$sha-[0-9]* " "$MAKE_LOG" || return 1
}

build_and_load_requires_codename() {
  # CODENAME is injected by Woodpecker and never defaulted: a run without
  # it must fail loudly instead of building against an uncontrolled base.
  local out status
  out=$(
    export CLUSTER=drycc-quickwit-e2e-build
    unset CODENAME
    build_and_load 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'CODENAME' || return 1
}

install_chart_builds_dependency_then_upgrades() {
  : > "$HELM_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-install
    export VERSION=$QW_TAG
    install_chart
  ) || return 1
  local build_line upgrade_line
  build_line=$(grep -n 'dependency build' "$HELM_LOG" | cut -d: -f1)
  upgrade_line=$(grep -n 'upgrade --install quickwit' "$HELM_LOG" | cut -d: -f1)
  [ -n "$build_line" ] && [ -n "$upgrade_line" ] || return 1
  [ "$build_line" -lt "$upgrade_line" ] || return 1
  grep -q -- "--install quickwit $REPO_ROOT/charts/quickwit -n drycc-quickwit --create-namespace -f $REPO_ROOT/_tests/values.yaml --set imageTag=$QW_TAG --set imagePullPolicy=IfNotPresent\$" "$HELM_LOG" || return 1
  # No external-mode overrides ever reach the install command.
  if grep -q 'storageEndpoint\|databaseUrl' "$HELM_LOG"; then
    return 1
  fi
}

install_chart_requires_version() {
  local out status
  out=$(
    export CLUSTER=drycc-quickwit-e2e-install
    unset VERSION
    install_chart 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'VERSION' || return 1
}

wait_workloads_ready_rolls_all_five() {
  : > "$KUBECTL_LOG"
  (
    wait_workloads_ready
  ) || return 1
  local comp
  for comp in metastore control-plane janitor; do
    grep -q "rollout status deployment/drycc-quickwit-$comp --timeout=300s" "$KUBECTL_LOG" || return 1
  done
  for comp in indexer searcher; do
    grep -q "rollout status statefulset/drycc-quickwit-$comp --timeout=300s" "$KUBECTL_LOG" || return 1
  done
  [ "$(grep -c 'wait --for=condition=Ready pod -l component=drycc-quickwit-' "$KUBECTL_LOG")" -eq 5 ] || return 1
}

bucket_exists_accepts_a_listing() {
  (
    export FAKE_QW_BUCKET=1
    bucket_exists
  ) || return 1
}

bucket_exists_fails_when_absent() {
  : > "$KUBECTL_LOG"
  local status
  out=$(
    export FAKE_QW_BUCKET=0
    bucket_exists 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  # The check ran: the rclone listing invocation is on record.
  grep -q 'rclone lsd storage:quickwit' "$KUBECTL_LOG" || return 1
}

metastore_tables_exist_accepts_tables() {
  (
    export FAKE_QW_TABLES=7
    metastore_tables_exist
  ) || return 1
}

metastore_tables_exist_rejects_empty_schema() {
  : > "$KUBECTL_LOG"
  local status
  (
    export FAKE_QW_TABLES=0
    metastore_tables_exist
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  # The check ran: the pg_tables count query is on record.
  grep -q 'pg_tables' "$KUBECTL_LOG" || return 1
}

readyz_ok_accepts_200_rejects_500() {
  (
    export FAKE_QW_HEALTH=200
    readyz_ok indexer
  ) || return 1
  : > "$KUBECTL_LOG"
  if (
    export FAKE_QW_HEALTH=500
    readyz_ok indexer
  ); then
    return 1
  fi
  grep -q 'health/readyz' "$KUBECTL_LOG" || return 1
}

template_api_ok_accepts_200_rejects_404() {
  (
    export FAKE_QW_TEMPLATE_STATUS=200
    template_api_ok
  ) || return 1
  : > "$KUBECTL_LOG"
  if (
    export FAKE_QW_TEMPLATE_STATUS=404
    template_api_ok
  ); then
    return 1
  fi
  grep -q 'api/v1/templates/logs' "$KUBECTL_LOG" || return 1
}

values_yaml_keeps_the_default_modes() {
  local yaml="$REPO_ROOT/_tests/values.yaml"
  [ -f "$yaml" ] || return 1
  # The chart's default on-cluster modes are the production path: the
  # fixtures provide the Services/Secrets, no external overrides exist.
  # Comment lines are excluded — the guard targets actual keys, not prose.
  if grep -v '^[[:space:]]*#' "$yaml" \
    | grep -q 'databaseUrl\|storageEndpoint\|storageAccesskey\|storageSecretkey\|storageBucket'; then
    return 1
  fi
  # The documented tested shape: one replica per role, no persistence.
  grep -v '^[[:space:]]*#' "$yaml" | grep -q 'enabled: false' || return 1
}

ensure_base_install_reuses_an_existing_release() {
  : > "$HELM_LOG"
  : > "$KUBECTL_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-ensure
    export FAKE_HELM_STATUS=0
    ensure_base_install
  ) || return 1
  # Reuse path: status only, no dependency build, no upgrade.
  [ "$(grep -c 'dependency build' "$HELM_LOG")" -eq 0 ] || return 1
  grep -q 'rollout status deployment/drycc-quickwit-metastore' "$KUBECTL_LOG" || return 1
}

ensure_base_install_installs_when_absent() {
  : > "$HELM_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-ensure
    export FAKE_HELM_STATUS=1
    export VERSION=$QW_TAG
    export CODENAME=trixie
    ensure_base_install
  ) || return 1
  grep -q 'dependency build' "$HELM_LOG" || return 1
  grep -q -- '--install quickwit' "$HELM_LOG" || return 1
}

upgrade_chart_upgrades_without_install_using_version() {
  : > "$HELM_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-upgrade
    export VERSION=$QW_TAG
    upgrade_chart "$REPO_ROOT/_tests/values.yaml"
  ) || return 1
  grep -q "^helm upgrade quickwit $REPO_ROOT/charts/quickwit -n drycc-quickwit -f $REPO_ROOT/_tests/values.yaml --set imageTag=$QW_TAG --set imagePullPolicy=IfNotPresent\$" "$HELM_LOG" || return 1
  if grep -q -- '--install' "$HELM_LOG"; then
    return 1
  fi
}

upgrade_chart_derives_the_tag_from_the_live_deployment() {
  : > "$HELM_LOG"
  (
    export CLUSTER=drycc-quickwit-e2e-upgrade
    unset VERSION
    upgrade_chart "$REPO_ROOT/_tests/values.yaml"
  ) || return 1
  grep -q -- '--set imageTag=e2e-existing' "$HELM_LOG" || return 1
}

# Full fake-binary integration: the orchestrator runs --only install end to
# end without a real cluster and reports PASS.
orchestrator_install_scenario_runs_green_with_fakes() {
  local out status
  out=$(
    export PATH="$FAKE_BIN:$PATH"
    export PROFILE=core
    export E2E_ONLY=install
    export CLUSTER=drycc-quickwit-e2e-fake-install
    export CODENAME=trixie
    # cleanup removes this run's E2E_TMP; keep it away from the shared dir.
    export E2E_TMP="$TEST_TMP/orch-install-e2e"
    mkdir -p "$E2E_TMP/bin"
    bash "$ORCHESTRATOR" 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'PASS install' || return 1
  # The fake cluster lifecycle: exactly one create, one delete, by name.
  [ "$(grep -c '^kind create cluster' "$KIND_LOG")" -eq 1 ] || return 1
  [ "$(grep -c '^kind delete cluster' "$KIND_LOG")" -eq 1 ] || return 1
  # The install contract ran: five rollouts, bucket, tables, template.
  [ "$(grep -c 'rollout status deployment/drycc-quickwit-metastore' "$KUBECTL_LOG")" -ge 1 ] || return 1
  grep -q 'rclone lsd storage:quickwit' "$KUBECTL_LOG" || return 1
  grep -q 'pg_tables' "$KUBECTL_LOG" || return 1
  grep -q 'api/v1/templates/logs' "$KUBECTL_LOG" || return 1
  # Hygiene: no fixture secret value ever crossed a command line.
  if grep -q 'e2e-database-password-0123456789\|e2e-storage-secret-key-0123456789' \
    "$KUBECTL_LOG" "$HELM_LOG" "$PODMAN_LOG" "$MAKE_LOG"; then
    return 1
  fi
}

check "build_and_load builds via make and preloads four images" \
  build_and_load_builds_and_preloads_four_images
check "build_and_load defaults VERSION to e2e-<git sha>-<epoch>" \
  build_and_load_default_version_tracks_the_commit
check "build_and_load requires the injected CODENAME (no default)" \
  build_and_load_requires_codename
check "install_chart builds the dependency before upgrading with IfNotPresent" \
  install_chart_builds_dependency_then_upgrades
check "install_chart fails loudly without VERSION" install_chart_requires_version
check "wait_workloads_ready rolls out and waits all five workloads" \
  wait_workloads_ready_rolls_all_five
check "bucket_exists accepts a listing" bucket_exists_accepts_a_listing
check "bucket_exists fails when the bucket is absent" bucket_exists_fails_when_absent
check "metastore_tables_exist accepts a non-empty schema" \
  metastore_tables_exist_accepts_tables
check "metastore_tables_exist rejects an empty schema" \
  metastore_tables_exist_rejects_empty_schema
check "readyz_ok accepts 200 and rejects 500" readyz_ok_accepts_200_rejects_500
check "template_api_ok accepts 200 and rejects 404" template_api_ok_accepts_200_rejects_404
check "values.yaml keeps the chart's default modes" values_yaml_keeps_the_default_modes
check "ensure_base_install reuses an existing release" \
  ensure_base_install_reuses_an_existing_release
check "ensure_base_install installs when the release is absent" \
  ensure_base_install_installs_when_absent
check "upgrade_chart upgrades (never --install) with the kept imageTag" \
  upgrade_chart_upgrades_without_install_using_version
check "upgrade_chart derives the tag from the live deployment when VERSION is unset" \
  upgrade_chart_derives_the_tag_from_the_live_deployment
check "orchestrator --only install runs green end to end on fakes" \
  orchestrator_install_scenario_runs_green_with_fakes

# -------------------------------------- template/ingest scenarios (Task 5)

# A fake curl: writes FAKE_CURL_BODY to any -o target and prints the canned
# body to stdout when no -o is given; with both -o and -w it prints the
# canned status code instead (qw_ingest parses stdout as the code).
CURL_LOG="$TEST_TMP/curl.log"
cat > "$FAKE_BIN/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$CURL_LOG"
default_body='{"num_rejected_docs": 0, "num_ingested_docs": 0}'
has_o=0
prev=""
for a in "\$@"; do
  if [ "\$prev" = "-o" ]; then printf '%s' "\${FAKE_CURL_BODY:-\$default_body}" > "\$a"; has_o=1; fi
  prev="\$a"
done
if [ "\$has_o" = "1" ] && printf '%s\n' "\$*" | grep -q -- '-w'; then
  printf '%s' "\${FAKE_CURL_CODE:-200}"
elif [ "\$has_o" = "0" ]; then
  printf '%s' "\${FAKE_CURL_BODY:-}"
fi
exit \${FAKE_CURL_EXIT:-0}
EOF
chmod +x "$FAKE_BIN/curl"

port_forward_indexer_targets_the_service() {
  : > "$KUBECTL_LOG"
  (
    port_forward_indexer
  ) || return 1
  grep -q '^kubectl -n drycc-quickwit port-forward svc/drycc-quickwit-indexer 17280:7280$' "$KUBECTL_LOG" || return 1
}

port_forward_searcher_targets_the_service() {
  : > "$KUBECTL_LOG"
  (
    port_forward_searcher
  ) || return 1
  grep -q '^kubectl -n drycc-quickwit port-forward svc/drycc-quickwit-searcher 17281:7280$' "$KUBECTL_LOG" || return 1
}

port_forwards_record_pids_for_cleanup() {
  (
    port_forward_indexer
    port_forward_searcher
    [ "${#E2E_PORT_FORWARD_PIDS[@]}" -eq 2 ] || return 1
    stop_port_forwards
    [ "${#E2E_PORT_FORWARD_PIDS[@]}" -eq 0 ] || return 1
  )
}

qw_ingest_posts_to_the_indexer_with_commit_wait() {
  : > "$CURL_LOG"
  printf '{"log":"x"}\n' > "$E2E_TMP/docs.ndjson"
  (
    export FAKE_CURL_CODE=200
    qw_ingest "logs-e2e-test" "$E2E_TMP/docs.ndjson"
  ) || return 1
  grep -q -- '-X POST' "$CURL_LOG" || return 1
  grep -q 'Content-Type: application/json' "$CURL_LOG" || return 1
  grep -q -- "--data-binary @$E2E_TMP/docs.ndjson" "$CURL_LOG" || return 1
  grep -q 'http://127.0.0.1:17280/api/v1/logs-e2e-test/ingest?commit=force$' "$CURL_LOG" || return 1
}

qw_ingest_rejects_non_200() {
  : > "$CURL_LOG"
  local status
  out=$(
    export FAKE_CURL_CODE=500
    qw_ingest "logs-e2e-test" "$E2E_TMP/docs.ndjson" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  # The ingest ran and the helper names the rejected status.
  grep -q 'ingest?commit=force' "$CURL_LOG" || return 1
  printf '%s' "$out" | grep -q '500' || return 1
}

qw_search_posts_to_the_searcher() {
  : > "$CURL_LOG"
  local out
  out=$(
    export FAKE_CURL_BODY='{"num_hits":1}'
    qw_search "logs-e2e-test" "kubernetes.pod_name:abc"
  ) || return 1
  [ "$out" = '{"num_hits":1}' ] || return 1
  grep -q 'http://127.0.0.1:17281/api/v1/logs-e2e-test/search$' "$CURL_LOG" || return 1
  grep -q -- '-X POST' "$CURL_LOG" || return 1
  grep -q 'kubernetes.pod_name:abc' "$CURL_LOG" || return 1
}

qw_template_get_fetches_from_the_indexer() {
  : > "$CURL_LOG"
  local out
  out=$(
    export FAKE_CURL_BODY='{"template_id":"logs"}'
    qw_template_get
  ) || return 1
  [ "$out" = '{"template_id":"logs"}' ] || return 1
  grep -q 'http://127.0.0.1:17280/api/v1/templates/logs$' "$CURL_LOG" || return 1
  # A GET: no -X POST anywhere on the invocation.
  if grep -q -- '-X POST' "$CURL_LOG"; then
    return 1
  fi
}

quickwit_path_exists_requires_a_listing() {
  (
    export FAKE_QW_INDEXES_LISTING="indexes/abc/"
    quickwit_path_exists indexes
  ) || return 1
  if (
    export FAKE_QW_INDEXES_LISTING=""
    quickwit_path_exists indexes
  ); then
    return 1
  fi
}

assert_hits_match_accepts_an_exact_set() {
  local ndjson="$E2E_TMP/hits.ndjson"
  printf '{"log":"line 1 m","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  printf '{"log":"line 2 m","timestamp":101,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' >> "$ndjson"
  local hits='{"num_hits":2,"hits":[{"log":"line 1 m","kubernetes":{"pod_name":"quickwit-e2e-m"}},{"log":"line 2 m","kubernetes":{"pod_name":"quickwit-e2e-m"}}]}'
  assert_hits_match "$hits" "$ndjson" "quickwit-e2e-m"
}

assert_hits_match_rejects_wrong_counts() {
  local ndjson="$E2E_TMP/hits2.ndjson" out status
  printf '{"log":"line 1 m","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  local hits='{"num_hits":5,"hits":[{"log":"line 1 m","kubernetes":{"pod_name":"quickwit-e2e-m"}}]}'
  out=$(assert_hits_match "$hits" "$ndjson" "quickwit-e2e-m" 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'num_hits' || return 1
}

assert_hits_match_rejects_a_missing_marker() {
  local ndjson="$E2E_TMP/hits3.ndjson" out status
  printf '{"log":"line 1 m","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  local hits='{"num_hits":1,"hits":[{"log":"line 1 m","kubernetes":{"pod_name":"other-pod"}}]}'
  out=$(assert_hits_match "$hits" "$ndjson" "quickwit-e2e-m" 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'pod_name' || return 1
}

assert_hits_match_rejects_different_logs() {
  local ndjson="$E2E_TMP/hits4.ndjson" out status
  printf '{"log":"line 1 m","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  local hits='{"num_hits":1,"hits":[{"log":"tampered","kubernetes":{"pod_name":"quickwit-e2e-m"}}]}'
  out=$(assert_hits_match "$hits" "$ndjson" "quickwit-e2e-m" 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'log' || return 1
}

orchestrator_template_scenario_runs_green_with_fakes() {
  local out status
  out=$(
    export PATH="$FAKE_BIN:$PATH"
    export PROFILE=core
    export E2E_ONLY=template
    export CLUSTER=drycc-quickwit-e2e-fake-template
    export CODENAME=trixie
    export FAKE_CURL_BODY='{"version":"0.9","template_id":"logs","index_id_patterns":["logs-*"],"retention":{"period":"30 days","schedule":"daily"}}'
    # cleanup removes this run's E2E_TMP; keep it away from the shared dir.
    export E2E_TMP="$TEST_TMP/orch-template-e2e"
    mkdir -p "$E2E_TMP/bin"
    bash "$ORCHESTRATOR" 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'PASS template' || return 1
}

ingest_search_wires_the_searcher_path() {
  # Intentional literal: the grep matches the scenario's source text.
  # shellcheck disable=SC2016
  grep -q 'qw_search "$E2E_TEST_INDEX"' "$ORCHESTRATOR" || return 1
  grep -q 'port_forward_searcher' "$ORCHESTRATOR" || return 1
  grep -q 'assert_hits_match' "$ORCHESTRATOR" || return 1
  grep -q 'commit=force' "$SCRIPT_DIR/e2e_lib.sh" || return 1
}

template_scenario_uses_the_template_get() {
  grep -q 'qw_template_get' "$ORCHESTRATOR" || return 1
}

port_forward_reuses_a_live_role_forward() {
  : > "$KUBECTL_LOG"
  sleep 300 &
  local live=$!
  (
    export INDEXER_FORWARD_PID=$live
    port_forward_indexer
  )
  local status=$?
  kill "$live" 2> /dev/null
  [ "$status" -eq 0 ] || return 1
  # Reuse means no second kubectl port-forward was started.
  if grep -q 'port-forward' "$KUBECTL_LOG"; then
    return 1
  fi
}

port_forward_fails_when_the_new_child_exits() {
  local status=0
  (
    # The child dies immediately (bind conflict) and the port has no
    # listener: the health poll must fail fast on child liveness instead of
    # waiting out the deadline.
    export FAKE_KUBECTL_PF_EXIT=1
    export FAKE_CURL_CODE=000
    export INDEXER_FORWARD_PID=
    port_forward_indexer
  ) || status=$?
  [ "$status" -ne 0 ] || return 1
}

forward_healthy_rejects_a_killed_child() {
  # A killed (reaped) port-forward child must not count as alive even when
  # something answers the health port.
  sleep 300 &
  local child=$!
  kill "$child"
  wait "$child" 2> /dev/null
  local status=0
  (
    export FAKE_CURL_CODE=200
    forward_healthy "$child" "http://127.0.0.1:17280"
  ) || status=$?
  [ "$status" -ne 0 ] || return 1
}

check "port_forward_indexer forwards the indexer Service on 17280" \
  port_forward_indexer_targets_the_service
check "port_forward_indexer reuses a live role forward" \
  port_forward_reuses_a_live_role_forward
check "port_forward_indexer fails when the new child exits" \
  port_forward_fails_when_the_new_child_exits
check "forward_healthy rejects a killed child even with a 200 on the port" \
  forward_healthy_rejects_a_killed_child
check "port_forward_searcher forwards the searcher Service on 17281" \
  port_forward_searcher_targets_the_service
check "port forwards record their PIDs for stop_port_forwards" \
  port_forwards_record_pids_for_cleanup
check "qw_ingest POSTs the NDJSON file to the indexer with commit=wait" \
  qw_ingest_posts_to_the_indexer_with_commit_wait
check "qw_ingest rejects a non-200 ingest" qw_ingest_rejects_non_200
check "qw_search POSTs the query to the searcher Service" qw_search_posts_to_the_searcher
check "qw_template_get GETs the template from the indexer" \
  qw_template_get_fetches_from_the_indexer
check "quickwit_path_exists requires a non-empty listing" \
  quickwit_path_exists_requires_a_listing
check "assert_hits_match accepts an exact hit set" \
  assert_hits_match_accepts_an_exact_set
check "assert_hits_match rejects a wrong hit count" \
  assert_hits_match_rejects_wrong_counts
check "assert_hits_match rejects a missing marker pod" \
  assert_hits_match_rejects_a_missing_marker
check "assert_hits_match rejects different log values" \
  assert_hits_match_rejects_different_logs
check "orchestrator --only template runs green end to end on fakes" \
  orchestrator_template_scenario_runs_green_with_fakes
check "ingest-search wires the searcher path and hit assertions" \
  ingest_search_wires_the_searcher_path
check "template scenario uses qw_template_get" template_scenario_uses_the_template_get

# ------------------------------------------ persistence scenario (Task 6)

persistence_scenario_wires_the_replacement_contract() {
  # The replacement contract: delete by the app label covering all five
  # services, re-wait every workload, re-establish the forwards, compare the
  # hit sets exactly, and re-check the template.
  grep -q 'delete pod -l app=drycc-quickwit$' "$ORCHESTRATOR" || return 1
  grep -q 'wait_workloads_ready' "$ORCHESTRATOR" || return 1
  grep -q 'restart_port_forwards' "$ORCHESTRATOR" || return 1
  grep -q 'template_api_ok' "$ORCHESTRATOR" || return 1
  # Exact comparison before AND after the replacement (never just non-empty).
  [ "$(grep -c 'assert_hits_match' "$ORCHESTRATOR")" -ge 2 ] || return 1
  # Self-contained: an E2E_ONLY run ingests its own batch first.
  grep -q 'INGESTED_DOCS_FILE' "$ORCHESTRATOR" || return 1
  grep -q 'write_ingest_docs' "$ORCHESTRATOR" || return 1
  grep -q 'qw_ingest' "$ORCHESTRATOR" || return 1
}

check "persistence scenario wires the pod-replacement contract" \
  persistence_scenario_wires_the_replacement_contract

# ------------------------------------------------ retention scenario (Task 7)

qw_index_create_posts_the_config() {
  : > "$CURL_LOG"
  printf '{"version":"0.9"}' > "$E2E_TMP/idx.json"
  (
    export FAKE_CURL_CODE=200
    qw_index_create "logs-retention-test" "$E2E_TMP/idx.json"
  ) || return 1
  grep -q -- '-X POST' "$CURL_LOG" || return 1
  grep -q -- "--data-binary @$E2E_TMP/idx.json" "$CURL_LOG" || return 1
  grep -q 'http://127.0.0.1:17280/api/v1/indexes$' "$CURL_LOG" || return 1
}

qw_index_create_rejects_non_200() {
  : > "$CURL_LOG"
  local status out
  printf '{"version":"0.9"}' > "$E2E_TMP/idx.json"
  out=$(
    export FAKE_CURL_CODE=400
    qw_index_create "logs-retention-test" "$E2E_TMP/idx.json" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q '400' || return 1
  grep -q '/api/v1/indexes' "$CURL_LOG" || return 1
}

write_retention_index_config_pins_short_retention() {
  local file="$E2E_TMP/retention-cfg.json"
  write_retention_index_config "$file" "logs-retention-test"
  grep -q '"index_id": *"logs-retention-test"' "$file" || return 1
  grep -q '"index_uri": *"s3://quickwit/indexes/logs-retention-test"' "$file" || return 1
  grep -q '"period": *"1 minute"' "$file" || return 1
  grep -q '"timestamp_field": *"timestamp"' "$file" || return 1
  grep -q '"input_formats": *\["unix_timestamp"\]' "$file" || return 1
  # Retention prunes by timestamp range, which requires a fast field
  # (verified live: "timestamp field `timestamp` should be a fast field").
  grep -q '"stored": true, "fast": true' "$file" || return 1
  # 0.9 rejects indexing_settings.timestamp_field (verified live: unknown
  # field) — the timestamp field lives on the doc_mapping only.
  if grep -q 'indexing_settings' "$file"; then
    return 1
  fi
}


qw_index_uid_prints_the_uid() {
  local out
  out=$(
    export FAKE_CURL_BODY='{"index_id":"logs-retention-test","uid":"018f3a2b"}'
    qw_index_uid "logs-retention-test"
  )
  [ "$out" = "018f3a2b" ]
}


template_retention_period_prints_the_period() {
  local out
  out=$(
    export FAKE_CURL_BODY='{"template_id":"logs","retention":{"period":"30 days","schedule":"daily"}}'
    template_retention_period
  )
  [ "$out" = "30 days" ]
}


check "qw_index_create POSTs the config to the indexer" \
  qw_index_create_posts_the_config
check "qw_index_create rejects a non-200 create" qw_index_create_rejects_non_200
check "write_retention_index_config pins the 1-second retention" \
  write_retention_index_config_pins_short_retention
check "template_retention_period prints the retention period" \
  template_retention_period_prints_the_period

# ------------------------------------- fluent-bit/grafana scenarios (Task 7b)

# Extend the fake gzip by shelling out: qw_ingest_gzip gzips with real gzip.
# No fake needed for gzip itself.

qw_ingest_gzip_posts_the_gzipped_batch() {
  : > "$CURL_LOG"
  printf '{"log":"x"}\n' > "$E2E_TMP/fb.ndjson"
  (
    export FAKE_CURL_CODE=200
    qw_ingest_gzip "logs-e2e" "$E2E_TMP/fb.ndjson"
  ) || return 1
  grep -q 'Content-Encoding: gzip' "$CURL_LOG" || return 1
  grep -q 'Content-Type: application/json' "$CURL_LOG" || return 1
  grep -q -- '--data-binary @' "$CURL_LOG" || return 1
  grep -q 'http://127.0.0.1:17280/api/v1/logs-e2e/ingest?commit=force$' "$CURL_LOG" || return 1
}

qw_ingest_gzip_rejects_non_200() {
  : > "$CURL_LOG"
  local status out
  printf '{"log":"x"}\n' > "$E2E_TMP/fb.ndjson"
  out=$(
    export FAKE_CURL_CODE=503
    qw_ingest_gzip "logs-e2e" "$E2E_TMP/fb.ndjson" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q '503' || return 1
  grep -q 'ingest?commit=force' "$CURL_LOG" || return 1
}

write_fluentbit_docs_uses_the_production_shape() {
  local file="$E2E_TMP/fb-docs.ndjson"
  write_fluentbit_docs "$file" 3
  [ "$(wc -l < "$file")" -eq 3 ] || return 1
  # Production naming: the fluent-bit output index is logs-<namespace_name>.
  # The docs carry the run marker so assertions stay isolated across runs.
  E2E_MARKER_POD="$E2E_MARKER_POD" python3 - "$file" << 'PY'
import json, os, sys
docs = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
marker = os.environ["E2E_MARKER_POD"]
assert len(docs) == 3, docs
for doc in docs:
    assert doc["kubernetes"]["namespace_name"] == "e2e"
    assert doc["kubernetes"]["pod_name"] == marker
    assert doc["kubernetes"]["container_name"] == "e2e"
    assert isinstance(doc["timestamp"], int)
    assert doc["log"]
PY
}

qw_msearch_posts_to_the_searcher_es_endpoint() {
  : > "$CURL_LOG"
  printf '{"index":["logs-e2e"]}\n{"query":{}}\n' > "$E2E_TMP/msearch.ndjson"
  local out
  out=$(
    export FAKE_CURL_BODY='{"responses":[]}'
    qw_msearch "$E2E_TMP/msearch.ndjson"
  ) || return 1
  [ "$out" = '{"responses":[]}' ] || return 1
  grep -q 'http://127.0.0.1:17281/api/v1/_elastic/_msearch$' "$CURL_LOG" || return 1
  grep -q -- '--data-binary @' "$CURL_LOG" || return 1
}

write_msearch_request_uses_the_grafana_shape() {
  local file="$E2E_TMP/msearch-req.ndjson"
  write_msearch_request "$file" "logs-e2e" "kubernetes.pod_name:quickwit-e2e-m"
  # NDJSON header line carries the concrete index ids; body carries the
  # query_string query grafana sends.
  head -1 "$file" | python3 -c '
import json, sys
header = json.loads(sys.stdin.readline())
assert header["index"] == ["logs-e2e"], header
' || return 1
  sed -n 2p "$file" | python3 -c '
import json, sys
body = json.loads(sys.stdin.readline())
assert body["query"]["query_string"]["query"] == "kubernetes.pod_name:quickwit-e2e-m", body
assert body["size"] == 50, body
' || return 1
}

assert_msearch_hits_accepts_an_exact_response() {
  local ndjson="$E2E_TMP/ms-docs.ndjson"
  printf '{"log":"ms line 1","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  local resp='{"responses":[{"status":200,"hits":{"total":{"value":1},"hits":[{"_index":"logs-e2e","_source":{"log":"ms line 1","kubernetes":{"pod_name":"quickwit-e2e-m"}}}]}}]}'
  assert_msearch_hits "$resp" "$ndjson"
}

assert_msearch_hits_rejects_zero_total() {
  local ndjson="$E2E_TMP/ms-docs2.ndjson" out status
  printf '{"log":"ms line 1","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  local resp='{"responses":[{"status":200,"hits":{"total":{"value":0},"hits":[]}}]}'
  out=$(assert_msearch_hits "$resp" "$ndjson" 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'total' || return 1
}

assert_msearch_hits_rejects_different_logs() {
  local ndjson="$E2E_TMP/ms-docs3.ndjson" out status
  printf '{"log":"ms line 1","timestamp":100,"kubernetes":{"namespace_name":"e2e","pod_name":"quickwit-e2e-m"}}\n' > "$ndjson"
  local resp='{"responses":[{"status":200,"hits":{"total":{"value":1},"hits":[{"_source":{"log":"tampered","kubernetes":{"pod_name":"quickwit-e2e-m"}}}]}}]}'
  out=$(assert_msearch_hits "$resp" "$ndjson" 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'log' || return 1
}

fluent_bit_scenario_wires_the_write_contract() {
  grep -q 'qw_ingest_gzip "logs-e2e"' "$ORCHESTRATOR" || return 1
  grep -q 'write_fluentbit_docs' "$ORCHESTRATOR" || return 1
}

grafana_scenario_wires_the_read_contract() {
  grep -q 'write_msearch_request' "$ORCHESTRATOR" || return 1
  grep -q 'qw_msearch' "$ORCHESTRATOR" || return 1
  grep -q 'assert_msearch_hits' "$ORCHESTRATOR" || return 1
}

check "qw_ingest_gzip POSTs the gzipped NDJSON like the fluent-bit output" \
  qw_ingest_gzip_posts_the_gzipped_batch
check "qw_ingest_gzip rejects a non-200 ingest" qw_ingest_gzip_rejects_non_200
check "write_fluentbit_docs uses the production document shape" \
  write_fluentbit_docs_uses_the_production_shape
check "qw_msearch POSTs to the searcher ES endpoint" \
  qw_msearch_posts_to_the_searcher_es_endpoint
check "write_msearch_request uses the grafana NDJSON shape" \
  write_msearch_request_uses_the_grafana_shape
check "assert_msearch_hits accepts an exact ES response" \
  assert_msearch_hits_accepts_an_exact_response
check "assert_msearch_hits rejects a zero-total response" \
  assert_msearch_hits_rejects_zero_total
check "assert_msearch_hits rejects different logs" \
  assert_msearch_hits_rejects_different_logs
check "fluent-bit scenario wires the gzip write contract" \
  fluent_bit_scenario_wires_the_write_contract
check "grafana scenario wires the msearch read contract" \
  grafana_scenario_wires_the_read_contract

# ------------------------------------------ upgrade-idempotency (Task 8)

release_deployed_accepts_deployed_rejects_failed() {
  (
    export FAKE_HELM_STATUS=0
    export FAKE_HELM_STATUS_OUTPUT='STATUS: deployed'
    release_deployed
  ) || return 1
  if (
    export FAKE_HELM_STATUS=0
    export FAKE_HELM_STATUS_OUTPUT='STATUS: failed'
    release_deployed
  ); then
    return 1
  fi
}

assert_template_shape_accepts_the_chart_template() {
  assert_template_shape '{"version":"0.9","template_id":"logs","index_id_patterns":["logs-*"],"retention":{"period":"30 days","schedule":"daily"}}'
}

assert_template_shape_rejects_a_changed_retention() {
  local out status
  out=$(assert_template_shape '{"template_id":"logs","index_id_patterns":["logs-*"],"retention":{"period":"7 days"}}' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'retention period' || return 1
}

upgrade_idempotency_scenario_wires_the_contract() {
  grep -q 'ensure_base_install' "$ORCHESTRATOR" || return 1
  # Intentional literal: the grep matches the scenario's source text.
  # shellcheck disable=SC2016
  grep -q 'upgrade_chart "$REPO_ROOT/_tests/values.yaml"' "$ORCHESTRATOR" || return 1
  grep -q 'wait_workloads_ready' "$ORCHESTRATOR" || return 1
  grep -q 'release_deployed' "$ORCHESTRATOR" || return 1
  grep -q 'assert_template_shape' "$ORCHESTRATOR" || return 1
  grep -q 'assert_hits_match' "$ORCHESTRATOR" || return 1
}

check "release_deployed accepts deployed and rejects failed" \
  release_deployed_accepts_deployed_rejects_failed
check "assert_template_shape accepts the chart template" \
  assert_template_shape_accepts_the_chart_template
check "assert_template_shape rejects a changed retention" \
  assert_template_shape_rejects_a_changed_retention
check "upgrade-idempotency scenario wires the contract" \
  upgrade_idempotency_scenario_wires_the_contract

retention_listing_helpers_distinguish_outcomes() {
  local before="$E2E_TMP/i1-before"
  printf 'indexes/a/\nindexes/b/\n' | sort > "$before"
  # uploaded: the listing grew since the pre-create capture.
  (
    export FAKE_QW_INDEXES_LISTING="indexes/a/
indexes/b/
indexes/c/"
    retention_index_uploaded "$before"
  ) || return 1
  # uploaded: a failed observation is never a positive answer (status 2).
  local st=0
  (
    export FAKE_KUBECTL_FAIL=1
    retention_index_uploaded "$before"
  ) || st=$?
  [ "$st" -eq 2 ] || return 1
  # uploaded: identical listing means nothing new arrived (status 1).
  st=0
  (
    export FAKE_QW_INDEXES_LISTING="indexes/a/
indexes/b/"
    retention_index_uploaded "$before"
  ) || st=$?
  [ "$st" -eq 1 ] || return 1
  # weak_held: the listing is back to the pre-create set.
  (
    export FAKE_QW_INDEXES_LISTING="indexes/a/
indexes/b/"
    retention_weak_held "$before"
  ) || return 1
  # weak_held: a failed observation is never "held" (status 2).
  st=0
  (
    export FAKE_KUBECTL_FAIL=1
    retention_weak_held "$before"
  ) || st=$?
  [ "$st" -eq 2 ] || return 1
  # weak_held: a remaining extra index is not held (status 1).
  st=0
  (
    export FAKE_QW_INDEXES_LISTING="indexes/a/
indexes/b/
indexes/c/"
    retention_weak_held "$before"
  ) || st=$?
  [ "$st" -eq 1 ] || return 1
}

retention_split_marked_accepts_the_marked_state() {
  (
    export FAKE_CURL_BODY='{"splits":[{"split_state":"MarkedForDeletion","split_id":"01ABC"}]}'
    retention_split_marked "logs-retention-test"
  ) || return 1
}

retention_split_marked_rejects_published_splits() {
  local out status
  out=$(
    export FAKE_CURL_BODY='{"splits":[{"split_state":"Published","split_id":"01ABC"}]}'
    retention_split_marked "logs-retention-test" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'MarkedForDeletion' || return 1
}

retention_scenario_wires_the_marked_contract() {
  grep -q 'ensure_base_install' "$ORCHESTRATOR" || return 1
  grep -q 'write_retention_index_config' "$ORCHESTRATOR" || return 1
  grep -q 'qw_index_create' "$ORCHESTRATOR" || return 1
  grep -q 'rollout restart deployment/drycc-quickwit-janitor' "$ORCHESTRATOR" || return 1
  grep -q 'wait_for 180 retention_split_marked' "$ORCHESTRATOR" || return 1
  grep -q 'template_retention_period' "$ORCHESTRATOR" || return 1
}

check "retention_split_marked accepts the marked state" \
  retention_split_marked_accepts_the_marked_state
check "retention_split_marked rejects published splits" \
  retention_split_marked_rejects_published_splits
check "retention scenario wires the marked contract" \
  retention_scenario_wires_the_marked_contract

# ------------------------------------------ persistence behavior (I4/C1)

# A STATEFUL fake curl: /search calls synthesize hits from the query's own
# run marker, so orchestrator scenario runs can be driven end to end for any
# marker without knowing it in advance. FAKE_SEARCH_HITS shrinks the batch
# to simulate data loss after the pod replacement.
cat > "$FAKE_BIN/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$CURL_LOG"
default_body='{"num_rejected_docs": 0, "num_ingested_docs": 0}'
has_o=0
prev=""
for a in "\$@"; do
  if [ "\$prev" = "-o" ]; then printf '%s' "\${FAKE_CURL_BODY:-\$default_body}" > "\$a"; has_o=1; fi
  prev="\$a"
done
if printf '%s\n' "\$*" | grep -q '/splits'; then
  printf '%s' "{\\"splits\\":[{\\"split_state\\":\\"\${FAKE_QW_SPLIT_STATE:-MarkedForDeletion}\\"}]}"
  exit \${FAKE_CURL_EXIT:-0}
fi
if printf '%s\n' "\$*" | grep -q '_msearch'; then
  reqfile=\$(printf '%s\n' "\$*" | sed -n 's|.*--data-binary @\([^ ]*\).*|\1|p')
  marker=\$(sed -n '2s/.*pod_name:\\(quickwit-e2e-[0-9]*-[0-9]*\\).*/\\1/p' "\$reqfile")
  bare=\${marker#quickwit-e2e-}
  total=\${FAKE_SEARCH_HITS:-5}
  if [ -n "\${FAKE_LOSS_TRIGGER:-}" ] && [ -e "\$FAKE_LOSS_TRIGGER" ]; then
    total=\${FAKE_LOST_HITS:-2}
  fi
  out=\$(printf '{"responses":[{"status":200,"hits":{"total":{"value":%s},"hits":[' "\$total")
  i=1
  while [ "\$i" -le "\$total" ]; do
    [ "\$i" -gt 1 ] && out="\$out,"
    out="\$out\$(printf '{"_source":{"log":"e2e ingest line %s %s","kubernetes":{"pod_name":"%s"}}}' "\$i" "\$bare" "\$marker")"
    i=\$((i + 1))
  done
  out="\${out}]}}]}"
  printf '%s' "\$out"
  exit \${FAKE_CURL_EXIT:-0}
fi
if printf '%s\n' "\$*" | grep -q '/search'; then
  marker=\$(printf '%s\n' "\$*" | sed -n 's/.*pod_name:\\(quickwit-e2e-[0-9]*-[0-9]*\\).*/\\1/p')
  bare=\${marker#quickwit-e2e-}
  total=\${FAKE_SEARCH_HITS:-5}
  if [ -n "\${FAKE_LOSS_TRIGGER:-}" ] && [ -e "\$FAKE_LOSS_TRIGGER" ]; then
    total=\${FAKE_LOST_HITS:-2}
  fi
  out=\$(printf '{"num_hits":%s,"hits":[' "\$total")
  i=1
  while [ "\$i" -le "\$total" ]; do
    [ "\$i" -gt 1 ] && out="\$out,"
    out="\$out\$(printf '{"log":"e2e ingest line %s %s","kubernetes":{"pod_name":"%s"}}' "\$i" "\$bare" "\$marker")"
    i=\$((i + 1))
  done
  out="\${out}]}"
  printf '%s' "\$out"
  exit \${FAKE_CURL_EXIT:-0}
fi
if [ "\$has_o" = "1" ] && printf '%s\n' "\$*" | grep -q -- '-w'; then
  printf '%s' "\${FAKE_CURL_CODE:-200}"
elif [ "\$has_o" = "0" ]; then
  printf '%s' "\${FAKE_CURL_BODY:-}"
fi
exit \${FAKE_CURL_EXIT:-0}
EOF
chmod +x "$FAKE_BIN/curl"

orchestrator_ingest_search_then_grafana_runs_green_in_process() {
  # The C1 regression: both scenarios in ONE process share the marker, so a
  # grafana index reuse of ingest-search's index would double the hits and
  # fail this sequence.
  local out status
  out=$(
    export PATH="$FAKE_BIN:$PATH"
    export PROFILE=core
    export E2E_ONLY=ingest-search,grafana
    export CLUSTER=drycc-quickwit-e2e-fake-c1
    export E2E_TMP="$TEST_TMP/orch-c1-e2e"
    export FAKE_QW_INDEXES_LISTING="indexes/abc/"
    mkdir -p "$E2E_TMP/bin"
    bash "$ORCHESTRATOR" 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'PASS ingest-search' || return 1
  printf '%s' "$out" | grep -q 'PASS grafana' || return 1
}

orchestrator_persistence_runs_green_with_fakes() {
  : > "$KUBECTL_LOG"
  local out status
  out=$(
    export PATH="$FAKE_BIN:$PATH"
    export PROFILE=core
    export E2E_ONLY=persistence
    export CLUSTER=drycc-quickwit-e2e-fake-persist
    export E2E_TMP="$TEST_TMP/orch-persist-e2e"
    mkdir -p "$E2E_TMP/bin"
    bash "$ORCHESTRATOR" 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'PASS persistence' || return 1
  # The replacement contract ran: delete by the app label, rollouts waited,
  # forwards re-established.
  grep -q 'delete pod -l app=drycc-quickwit' "$KUBECTL_LOG" || return 1
  grep -q 'wait --for=condition=Ready pod -l component=drycc-quickwit-metastore' "$KUBECTL_LOG" || return 1
}

orchestrator_persistence_fails_on_data_loss() {
  local out status
  out=$(
    export PATH="$FAKE_BIN:$PATH"
    export PROFILE=core
    export E2E_ONLY=persistence
    export CLUSTER=drycc-quickwit-e2e-fake-loss
    export E2E_TMP="$TEST_TMP/orch-loss-e2e"
    mkdir -p "$E2E_TMP/bin"
    # The loss trigger appears exactly when the scenario deletes the pods:
    # the pre-replacement search sees the full batch, the post-replacement
    # search sees only 2 of 5 docs.
    export FAKE_LOSS_TRIGGER="$TEST_TMP/loss-trigger"
    rm -f "$FAKE_LOSS_TRIGGER"
    bash "$ORCHESTRATOR" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'hit set changed across the pod replacement' || return 1
}

check "orchestrator runs ingest-search then grafana green in one process" \
  orchestrator_ingest_search_then_grafana_runs_green_in_process
check "orchestrator persistence runs green with stateful fakes" \
  orchestrator_persistence_runs_green_with_fakes
check "orchestrator persistence fails when docs go missing" \
  orchestrator_persistence_fails_on_data_loss

# --------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]