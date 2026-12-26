# Quickwit Component E2E Design

**Date:** 2026-12-07
**Status:** Implemented

## 1. Purpose

Add a Quickwit-owned end-to-end suite that runs the real Quickwit image and
Helm chart against a disposable kind cluster with a pinned RustFS object-store
fixture and a pinned PostgreSQL fixture. It verifies the runtime contract no
current test covers: object-storage bootstrap in `init-quickwit`, the
five-service Quickwit cluster (metastore, indexer, searcher, control-plane,
janitor) forming on the chart's service topology, the `logs` index template
installed by the post-install hook Job, document ingest and search across
those services, and data persistence across full pod replacement with state
in PostgreSQL and S3.

## 2. Why this suite exists

The Quickwit repository has no tests beyond `shellcheck` on the entrypoint
script (`make test`), and the chart is published without any runtime
verification. Quickwit is the log search backbone of the platform: fluent-bit
ships container logs into the indexer, the searcher serves every log query.
Its failure modes are all runtime:

- `init-quickwit` must wait for object storage, create the bucket, and
  translate `DRYCC_STORAGE_*` into the rclone remote and `QW_S3_*` env before
  Quickwit starts; a chart or image regression breaks startup.
- The metastore needs the PostgreSQL `quickwit` database with a working login
  and schema migrations; the chart hardcodes
  `postgres://...@drycc-database:5432/quickwit` in its default mode.
- The `default_index_root_uri` wiring (`s3://quickwit/indexes`, path-style)
  is only exercised by a real S3-compatible store.
- The five workloads must form one cluster (`QW_PEER_SEEDS=drycc-quickwit`)
  and each role must become Ready against the ConfigMap-rendered
  `quickwit.yaml`.
- The hook Job must create (post-install) or update (post-upgrade) the `logs`
  index template through the indexer REST API.
- A quickwit pod restart must not lose data: splits live in S3, metadata in
  PostgreSQL. A regression to local-only state is invisible to static tests.

The Registry, Database, Passport, Gateway, Controller, and Storage suites each
proved exactly this class of defect; Quickwit has no equivalent.

## 3. Goals

- One command (`make test-e2e`) installs the Quickwit chart into a disposable
  kind cluster with pinned RustFS and PostgreSQL fixtures and runs the core
  scenarios.
- A PR-sized core profile; extended profile on main/tag/cron.
- Every assertion crosses a real boundary: the Quickwit REST API (ingest,
  search, templates), real Kubernetes object state, split objects inspected in
  RustFS through `kubectl exec ... rclone`, and metastore tables inspected in
  PostgreSQL through `kubectl exec ... psql`.
- Publication gated on the E2E result, mirroring the Registry/Passport
  pipelines.

## 4. Non-goals

- The Storage and Database components themselves — the suite uses single-node
  fixtures (RustFS for S3, upstream `postgres:18` for the metastore — the
  same PG major the Database component ships); those components own their own
  E2E suites.
- TLS on the REST/GRPC endpoints (in-cluster HTTP behind the platform proxy).
- Multi-replica HA, performance, or soak tests beyond one replica per role.
- The fluent-bit → quickwit shipping pipeline (fluent-bit owns its tests);
  ingest goes through the indexer REST API the same way fluent-bit's OTLP/ES
  output lands there.
- OTLP and Jaeger ingest endpoints (protobuf bodies need extra client
  tooling; the config enables them but no scenario depends on them).
- NetworkPolicy enforcement at runtime: kind's default CNI (kindnetd) does
  not enforce NetworkPolicy, so the suite cannot assert it. Install-time
  rendering of the policy is implicitly verified by `helm`; enforcement
  testing would need a policy-enforcing CNI and is a separate concern.

## 5. Anti-goals

- Mocks for S3, PostgreSQL, or the Quickwit REST API.
- A slow, flaky suite on every Quickwit PR.
- Printing `database-creds` or `storage-creds` secret values.
- Deleting clusters, namespaces, buckets, or databases the run did not create.

## 6. Constraints

- The quickwit image is built from the current commit
  (`make podman-build`, `IMAGE=$DRYCC_REGISTRY/$IMAGE_PREFIX/quickwit:$VERSION`
  per `versioning.mk`) and loaded into kind; the `python-dev:latest` init
  image and the two fixture images are preloaded. The kind node cannot reach
  Docker Hub.
- The chart installs in its DEFAULT mode: no `databaseUrl`, no
  `storageEndpoint`; `database.enabled: true` and `storage.enabled: true`.
  The helper hardcodes `DRYCC_DATABASE_URL=postgres://$(user):$(pass)@drycc-database:5432/quickwit`
  (from Secret `database-creds`, keys `user`/`password`),
  `DRYCC_STORAGE_BUCKET=quickwit`, `DRYCC_STORAGE_ENDPOINT=http://drycc-storage:9000`,
  access/secret keys from Secret `storage-creds`, and `PATH_STYLE=true`. The
  fixtures provide exactly those Services and Secrets — not the external
  overrides.
- All five workloads and the hook Job run an init container from
  `registry.drycc.dev/drycc/python-dev:latest` (`netcat`); that image must be
  preloaded and the pull policy must be `IfNotPresent`, never `Always`.
- `init-quickwit` retries the object-storage check only once (single 9s
  sleep), so the fixtures must be Ready before the chart installs; a crash
  loop is still recoverable via kubelet restarts, but the harness avoids
  relying on it.
- `kubectl exec` sees the image ENV PATH, not the `install-stack` PATH the
  entrypoint builds, so rclone/psql calls inside pods use absolute paths
  (`/opt/drycc/rclone/bin/rclone`) — Registry E2E precedent.
- The chart has no auth on the REST API; there is no credentials scenario.
- The suite runs on the shared `type: e2e` Woodpecker agent (podman, kind,
  kubectl, helm, python3, curl); the host kind/helm versions are used as-is
  and recorded, matching the Registry preflight convention.
- English only in tracked files.

## 7. Approaches considered

| Approach | What it covers | Trade-offs | Decision |
|---|---|---|---|
| **A. Component E2E with RustFS + PostgreSQL fixtures (bash harness)** | Real quickwit image, chart, five-service cluster, hook Job, ingest/search, S3+PG persistence | Two fixtures must be pinned and preloaded | **Chosen** |
| B. Python harness like the Database suite | Same coverage | Two harness styles across sibling repos; quickwit's shape (init script, S3 dependency, service topology) matches the Registry bash harness most closely | Rejected |
| C. Static render gate only | Chart shape | Cannot prove storage bootstrap, cluster formation, hook Job, ingest/search, or persistence | Rejected |

The bash harness follows the Registry suite (implemented 2026-12-06)
convention-for-convention: same `_tests/` layout, kind/podman preflight,
image preload, `ensure_base_install` for self-contained extended scenarios,
`E2E_REUSE`/`E2E_KEEP`/`E2E_ONLY` controls, diagnostics-on-fail, cleanup
surgery.

## 8. Design

### 8.1 Topology

- One kind cluster per run, `drycc-quickwit-e2e-<pid>-<epoch>`;
  `E2E_REUSE=1` keeps the fixed development cluster `drycc-quickwit-e2e-dev`.
- Single namespace `drycc-quickwit` holds both fixtures and the chart release.
  The name is fixed: the chart helper resolves `drycc-database` and
  `drycc-storage` namespace-locally.
- **RustFS fixture** (storage): digest-pinned upstream image (same pin as the
  Registry/Database suites), Secret `storage-creds` (`accesskey`/`secretkey`
  via `secretKeyRef` into the container env, so served credentials can never
  drift from chart consumption), ClusterIP Service `drycc-storage:9000`,
  disposable `emptyDir` data. The `quickwit` bucket is NOT pre-created:
  `init-quickwit` creates it at startup and the install scenario asserts that.
- **PostgreSQL fixture** (metastore): digest-pinned upstream `postgres:18`
  image (the PG major the Database component ships), Secret `database-creds`
  (`user`/`password`, fixed values) — the container reads
  `POSTGRES_USER`/`POSTGRES_PASSWORD` from the same Secret keys via
  `secretKeyRef`, and `POSTGRES_DB=quickwit` creates the database at first
  boot, so the metastore user owns the `quickwit` database and its
  migrations. ClusterIP Service `drycc-database:5432`, `pg_isready` readiness
  probe, disposable `emptyDir` data.

### 8.2 Harness layout

```text
_tests/
  quickwit-e2e.sh     # orchestrator: preflight, kind, fixtures, chart, scenarios, cleanup
  e2e_lib.sh          # helpers: waits, image preloads, port-forwards, diagnostics
  rustfs.yaml         # pinned RustFS Deployment + drycc-storage Service + storage-creds Secret
  postgres.yaml       # pinned postgres:18 Deployment + drycc-database Service + database-creds Secret
  values.yaml         # core chart values (documented defaults: 1 replica per role, persistence off)
  test_e2e_lib.sh     # fake-binary unit tests for the harness
  README.md           # prerequisites, profiles, failure artifacts
```

Bash orchestration; REST assertions use `curl` against port-forwards of the
indexer (ingest/templates) and searcher (search) Services — both declare port
7280, so service-forwards resolve. JSON is parsed with `python3` stdlib.

### 8.3 Scenario matrix

**Core profile (PR gate)** — `install → template → ingest-search →
persistence`

1. `install`
   - Start both fixtures, wait Ready; build and load the quickwit image;
     preload `python-dev:latest` and both fixture images; install the chart;
     wait for all five workloads (Deployment × metastore/control-plane/
     janitor, StatefulSet × indexer/searcher).
   - Assert the hook Job ran: `GET /api/v1/templates/logs` through the
     indexer forward answers 200 (the Job is hook-deleted on success, so the
     API is the evidence).
   - Assert the `quickwit` bucket was created by `init-quickwit`
     (`rclone lsd storage:quickwit` in a pod).
   - Assert metastore tables exist: `psql \dt` (or a `pg_tables` count) in
     the postgres pod proves the migrations ran against the fixture DB.
   - Assert each workload's `GET /health/readyz` answers 200 in-pod.
2. `template`
   - With the indexer forward: `GET /api/v1/templates/logs` returns the
     chart's rendered template — exact JSON assertions on `template_id`,
     `index_id_patterns` (`logs-*`), and the retention period from
     `.Values.logIndexRetention`.
3. `ingest-search`
   - `POST /api/v1/logs-e2e/ingest?commit=force` with a small NDJSON batch
     shaped to the template mapping (`log`, `timestamp`,
     `kubernetes.namespace_name`, `kubernetes.pod_name`, ...); the index
     auto-creates from the `logs` template (verified live; explicit index
     creation via the API is the documented fallback).
   - `POST /api/v1/logs-e2e/search` through the **searcher** forward with a
     field query; assert every ingested doc comes back with exact field
     values (ingest → indexer, search → searcher: the production path).
   - Assert split objects exist in RustFS under `quickwit/indexes/...`
     (`rclone lsf storage:quickwit/indexes`, non-empty listing).
4. `persistence`
   - Capture the search result set; delete ALL quickwit pods
     (`-l app=drycc-quickwit`); wait for rollouts plus bounded pod Ready
     re-waits; re-establish the forwards.
   - Assert the template still exists and search returns the same docs —
     metadata from PostgreSQL, splits from RustFS, no local-only state.

**Extended profile (main/tag/cron)** — appends `retention` and
`upgrade-idempotency`; both are self-contained on a fresh cluster
(`ensure_base_install`).

5. `retention`
   - The chart template's retention (30 days, daily) is unobservable in CI
     time. Create a dedicated S3-backed index via the REST API with a
     1-minute retention and an every-minute evaluation schedule
     (`0 * * * * *`, a 6-field cron the 0.9.3 parser accepts), ingest one
     schema-matching doc, and bounded-wait (180s) for the janitor's
     retention executor.
   - The observable 0.9.3 enforcement is the janitor marking the expired
     split `MarkedForDeletion` in the metastore (pinned via the splits
     API); the physical S3 object is removed only after
     `QW_SPLIT_DELETION_GRACE_PERIOD_SECS` (default 1920s = 32 minutes),
     which is beyond a CI bound. The `logs` template's retention must be
     untouched either way.
6. `upgrade-idempotency`
   - `helm upgrade` with the same values (kept `imageTag`), letting the hook
     Job take its update branch (template exists → 200 → `PUT`).
   - Assert the release is deployed, all five workloads stay Ready, the
     template still matches the values, and the ingested docs still search.

### 8.4 Assertion rules

- Assert REST API responses, real status conditions, RustFS object listings,
  and PostgreSQL catalog queries — never internal logs for pass/fail.
- Bounded condition waits; no fixed sleeps.
- Never print `database-creds` or `storage-creds` values.

### 8.5 Diagnostics and cleanup

- `E2E_KEEP=1` preserves the cluster; cleanup deletes only this run's
  cluster, fixtures, and temporary directory.
- On failure, dump Pods, Events, per-workload logs (all five services plus
  both fixtures), and the rendered values.

### 8.6 CI and local entry points

- New `.woodpecker/e2e-linux.yml` (`labels: type: e2e`): core
  (`e2e-smoke`) on `pull_request`/`push`/`tag`/`cron`; extended
  (`e2e-extended`) on `push`/`tag`/`cron`; `depends_on: test-linux`.
- `build-linux.yml` gains `e2e-linux` in `depends_on`, and `chart.yaml`
  declares `depends_on: [manifest, e2e-linux]`, so publication waits for the
  E2E, matching Registry.
- `Makefile`: `test-e2e` and `test-e2e-extended` targets.
- Local development uses `E2E_REUSE=1` and optionally `E2E_KEEP=1`.

## 9. Decisions made in this design

These are my calls, open to correction:

- **Bash harness following the Registry suite**, convention for convention —
  the newest same-shape precedent in the sibling repos.
- **Fixtures stand in for the dependencies** (RustFS ≙ Storage, upstream
  `postgres:18` ≙ Database) instead of installing those components' charts:
  keeps this suite independent of two other pipelines, the established
  precedent.
- **`POSTGRES_DB=quickwit` + `secretKeyRef` env wiring** so the fixture's
  served credentials and database name can never drift from what the chart
  consumes; fixed values in `database-creds`/`storage-creds` keep scenarios
  deterministic.
- **Service port-forwards** (indexer 17280, searcher 17281) instead of
  pod-forwards: unlike the registry's headless Service, quickwit's per-role
  Services declare port 7280, and routing through the Services exercises the
  production names (`drycc-quickwit-indexer`, `drycc-quickwit-searcher`).
- **The hook Job is asserted through its effect** (template exists via API)
  because `hook-delete-policy: before-hook-creation,hook-succeeded` deletes
  it on success.
- **Ingest uses `commit=force`** so search assertions need no commit-timeout
  sleep. (0.9.3 rejects `commit=wait` with "Invalid query string" — verified
  live; force answers after the commit.)
- Publication gated on the E2E.

## 10. Left to the builder

- Pin the exact `postgres:18` digest (verified against the upstream manifest
  for linux/amd64 + linux/arm64) and confirm the `pg_isready` probe form.
- Verify live against quickwit 0.9.3 and document in the harness comments:
  index auto-creation on ingest from the `logs` template (fallback: explicit
  index creation), the `commit=force` query parameter, the template/search API
  paths as served by the indexer/searcher roles, and the janitor's retention
  evaluation semantics. All verified live during implementation — see §13.
- Pin the search assertion to the template's `default_search_fields` or an
  explicit field query — whichever 0.9.3 serves most deterministically.
- Decide runner timeouts and artifact retention.
- Decide whether an OTLP ingest scenario is ever worth protobuf tooling.

## 11. Risks

- **Quickwit 0.9.3 API subtleties** (auto-create-on-ingest, `commit=force`):
  both verified in the `ingest-search` implementation itself; the explicit
  index-creation fallback removes the main deadlock risk.
- **Janitor timing**: the retention schedule default may make the `retention`
  scenario the slowest; it stays in the extended profile with a bounded wait.
- **Six workloads on one kind node** (5 quickwit + 2 fixtures): quickwit is a
  Rust binary, but the extended run needs more CPU/memory than core; extended
  stays off PRs.
- **Image build time** adds minutes to every run; preloading mitigates it.
- **kind version drift**: the host kind is authoritative and recorded, not
  pinned (Registry/Database convention).
- **Shared e2e agent capacity**: two fixtures plus a five-service cluster is
  heavier than the registry suite; keep extended off PRs.

## 12. Rollout

Delivered in this order, each step verified before the next:

1. Harness, both fixtures, chart install, and the `install` scenario.
2. `template`, then `ingest-search`.
3. `persistence`, completing the core profile:
   `install → template → ingest-search → persistence`.
4. Extended profile: `retention`, then `upgrade-idempotency`.
5. CI pipeline, publication gating, evidence record, and design status.

## 13. Verification evidence

Full verification of both profiles on fresh disposable clusters:

- **Date:** 2026-12-07
- **Commit:** `e7552ee` (branch `feat/quickwit-e2e`); core profile also
  covers the user-directed `fluent-bit`/`grafana` production flows
  (commit `5f6df68`, plan amendment `2ed97ae`)
- **Runner:** 16 CPUs, 63502136 kB RAM; rootless podman on cgroup v2
- **Tools:** kind v0.33.0 (node image `kindest/node:v1.37.0`), podman 5.8.1,
  kubectl client v1.36.1, helm v4.2.0+g0646806
- **Fixtures:** RustFS
  `docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d…` (Registry/Database
  precedent pin), PostgreSQL
  `docker.io/library/postgres:18@sha256:64c8b0d3…` (manifest-list digest,
  amd64+arm64; PG18 = the Database component's major)
- **Chart dependency:** `common` from `oci://registry.drycc.dev/drycc/charts`
- **Built image:** `registry.drycc.dev/drycc/quickwit:e2e-9f9944e-<epoch>`,
  loaded with the python-dev init image and both fixtures, asserted via
  `crictl images`

Commands (from the repository root):

```bash
bash _tests/test_e2e_lib.sh   # 112 passed, 0 failed (shellcheck clean)
CODENAME=trixie PROFILE=core _tests/quickwit-e2e.sh     # 6/6 PASS (fresh cluster)
CODENAME=trixie PROFILE=extended _tests/quickwit-e2e.sh # 8/8 PASS (fresh cluster)
```

Scenario results: `install`, `template`, `ingest-search`, `fluent-bit`,
`grafana`, `persistence` all PASS in both profiles; `retention` and
`upgrade-idempotency` PASS in the extended profile. Per-scenario durations
are not instrumented in the harness log lines; the one timing-sensitive
scenario is `retention`, which waits its full 180s bound (see below).

Live-verified 0.9.3 semantics recorded during implementation (also in
`_tests/README.md`):

- ingest auto-creates a `logs-*` index from the template;
- `commit=force` answers after the commit (`commit=wait` is rejected);
- the searcher serves ES-compatible `_elastic/_msearch` with grafana-shaped
  requests; quickwit search hits carry top-level `log`/`kubernetes.*`;
- the wildcard `logs-x-*` does not match the index id `logs-x` in msearch;
- retention enforcement is observable as the janitor marking the expired
  split `MarkedForDeletion` (and removing the metastore record) via the
  splits API; the physical S3 object is removed only after
  `QW_SPLIT_DELETION_GRACE_PERIOD_SECS` (default 1920s = 32 minutes);
  the janitor's retention executor loads its index list at janitor STARTUP
  only, so the scenario restarts the janitor after creating the index;
  API-created indexes do NOT inherit `default_index_root_uri` — the
  retention index pins `index_uri` to `s3://quickwit/indexes/<id>`;
  the strict doc mapping silently rejects undeclared fields at HTTP 200;
  the retention schedule accepts a 6-field cron (`0 * * * * *`);
- the index config rejects `indexing_settings.timestamp_field`; the
  timestamp field lives on the doc mapping and must be `fast`;
- `CODENAME` and `DEV_REGISTRY` are never defaulted in the harness: they are
  injected by Woodpecker (`from_secret: codename`/`dev_registry`) and must
  be exported by the caller. The harness derives the built and preloaded
  image references from `DEV_REGISTRY`, and the chart install/upgrade passes
  `--set imageRegistry=$DEV_REGISTRY` so the rendered references match the
  preloaded images.

Observations recorded during implementation:

- **Dev-loop clusters share the kernel keyring quota.** Rootless podman
  kind nodes each consume session keys against
  `/proc/sys/kernel/keys/maxkeys` (200 per non-root user); three live
  nodes plus a fresh install exhausted the quota
  ("unable to create session key: disk quota exceeded"). The harness
  preflight is unaffected; deleting unused dev clusters before a fresh run
  avoids it. Dedicated e2e agents are unaffected.
- **The harness cannot catch shell-quoting bugs.** The pod-level Ready wait
  initially quoted `pod -l component=…` into a single kubectl argument;
  every fake-binary test passed while the live run failed. Live runs are
  the net for argument-shape regressions.
