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
cleanup_test_tmp() { rm -rf "$TEST_TMP"; }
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
esac
exit 0
EOF
cat > "$FAKE_BIN/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$KUBECTL_LOG"
[ "\${FAKE_KUBECTL_FAIL:-0}" = "1" ] && exit 1
case "\$1" in
  version) printf 'Client Version: v1.36.1\n' ;;
esac
exit 0
EOF
cat > "$FAKE_BIN/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$HELM_LOG"
case "\$1:\$2" in
  version:--short) printf '%s\n' "\${FAKE_HELM_VERSION:-v3.22.1+g0646808}" ;;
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
cat > "$FAKE_BIN/python3" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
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
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # Exactly one kind invocation, `delete cluster` with the explicit name.
  [ "$(wc -l < "$KIND_LOG")" -eq 1 ] || return 1
  grep -q '^kind delete cluster --name drycc-quickwit-e2e-4242-1700000000 --kubeconfig '"$dir"'/kubeconfig$' "$KIND_LOG" || return 1
  # Never the blanket multi-cluster form.
  grep -q 'delete clusters' "$KIND_LOG" && return 1
  grep -q -- '--all' "$KIND_LOG" && return 1
  # Only $E2E_TMP (including the kubeconfig inside it) was removed.
  [ ! -e "$dir" ] || return 1
  [ -e "$decoy/keep" ] || return 1
}

cleanup_keeps_cluster_and_tmp_when_e2e_keep() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-keep"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-quickwit-e2e-keep
    KUBECONFIG=""
    E2E_TMP="$dir"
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

  # The recorded background process must be gone; the unrecorded one survives.
  ! kill -0 "$pid" 2> /dev/null
}

check "cleanup deletes only the named cluster and \$E2E_TMP" \
  cleanup_deletes_named_cluster_and_tmp_only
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
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 4 ] || return 1
  [ "$(printf '%s\n' "$out")" = "install
template
ingest-search
persistence" ]
}

orchestrator_list_extended() {
  local out
  out=$(PROFILE=extended bash "$ORCHESTRATOR" --list) || return 1
  [ "$(printf '%s\n' "$out")" = "install
template
ingest-search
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

# --------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]
