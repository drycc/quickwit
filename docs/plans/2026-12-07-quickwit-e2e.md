# Quickwit Component E2E Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a Quickwit-owned kind E2E suite that installs the real chart against pinned RustFS and PostgreSQL fixtures and verifies storage bootstrap, cluster formation, the hook-Job index template, ingest/search across services, and persistence across pod replacement.

**Architecture:** Bash orchestrator + shared library mirroring the Registry harness (implemented 2026-12-06), a RustFS S3 fixture and an upstream `postgres:18` fixture standing in for the Storage/Database components, REST assertions through port-forwarded indexer/searcher Services, and fake-binary unit tests locking in preflight, cleanup, and credential-hygiene behavior.

**Tech Stack:** Bash, podman, kind, kubectl, Helm, RustFS, PostgreSQL 18, rclone (inside the quickwit image), curl + python3 (stdlib JSON), Woodpecker.

**Spec:** `docs/specs/2026-12-07-quickwit-e2e-design.md`

## Global Constraints

- Repository: `quickwit`. Build the quickwit image from the current commit: `make podman-build DRYCC_REGISTRY=$DEV_REGISTRY VERSION=e2e-$(git rev-parse --short HEAD)-$(date +%s) CODENAME=$CODENAME`. `DEV_REGISTRY` and `CODENAME` are injected by Woodpecker (`from_secret: dev_registry`/`codename`), required, and never defaulted; `versioning.mk` yields `$DEV_REGISTRY/drycc/quickwit:$VERSION`.
- The kind node cannot reach Docker Hub: preload the built quickwit image, `$DEV_REGISTRY/drycc/python-dev:latest` (netcat init containers), the RustFS image, and the postgres image.
- The host kind/helm are authoritative and recorded, never pinned (Registry convention). Helm v3 and v4 are accepted.
- Everything installs into the fixed namespace `drycc-quickwit`; `_tests` manifests hardcode it.
- **The chart installs in its default mode**: no `databaseUrl`, no `storageEndpoint`; `database.enabled: true` and `storage.enabled: true`. The chart resolves `postgres://$(user):$(pass)@drycc-database:5432/quickwit` from Secret `database-creds` (keys `user`/`password`), `DRYCC_STORAGE_BUCKET=quickwit`, `http://drycc-storage:9000`, and keys `accesskey`/`secretkey` from Secret `storage-creds`. The fixtures provide exactly those Services and Secrets — never the external overrides.
- The `quickwit` bucket is NOT pre-created by the fixture: `init-quickwit` creates it; the install scenario asserts that.
- RustFS image, digest-pinned (Registry/Database precedent): `docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`. The postgres image is `docker.io/library/postgres:18` pinned by digest at implementation time (verify the manifest covers linux/amd64 + linux/arm64); manifests reference the tag only (podman save rewrites digests).
- `imagePullPolicy=IfNotPresent` on every chart install/upgrade — images are preloaded, never `Always`.
- `kubectl exec` sees the image ENV PATH, not the `install-stack` PATH: rclone inside quickwit pods is called as `/opt/drycc/rclone/bin/rclone`.
- Never print `database-creds`/`storage-creds` values, PGPASSWORD, or connection URLs with embedded credentials.
- Bounded condition waits; no fixed sleeps; pass/fail from API responses, k8s object state, RustFS listings, and PostgreSQL catalog queries — never logs.
- Unique cluster (`drycc-quickwit-e2e-<pid>-<epoch>`, fixed `-dev` name on `E2E_REUSE=1`), image tag, and temp dir per run; cleanup deletes only this run's resources and preserves an inherited `KUBECONFIG` outside `$E2E_TMP`.
- Core profile = `install → template → ingest-search → persistence`; extended appends `retention → upgrade-idempotency`. English only in tracked files.

## Review Focus

- **Data loss hidden by a 200:** the persistence scenario must compare the actual hit set (doc count + exact field values) captured before pod deletion against the post-restart search, not just an HTTP 200. Test: a fake curl whose post-restart response differs from the captured one must fail the scenario.
- **Stale or wrong search results:** ingest uses `commit=wait`; the search assertion pins `num_hits` and exact field values (log text marker, `kubernetes.pod_name`) from the ingested batch. Test: fake responses with a wrong hit count or missing marker fail.
- **Fixture pre-creating the bucket weakens the bootstrap contract:** `rustfs.yaml` must not create any bucket, and the install scenario must assert `storage:quickwit` was created by `init-quickwit` via in-pod rclone. Test: a static check on `rustfs.yaml` plus the install assertion.
- **Run deletes foreign resources:** cleanup deletes only this run's cluster and only a harness-owned `$E2E_TMP` kubeconfig; a blanket `kind delete clusters` must never appear. Test: fake-binary cleanup tests, including the inherited-KUBECONFIG case.
- **Credential leakage:** `database-creds`/`storage-creds` values and any credential-bearing URL are never echoed. Test: fake kubectl/psql/curl binaries that fail the test when a secret value appears in recorded output.
- **Tool version drift:** host kind/helm recorded as-is, helm v3/v4 accepted, v2 rejected, missing tools fail loudly. Test: fake `kind`/`helm` version outputs (kind v0.33.0, helm v3.22.1, helm v2.17.0).

---

### Task 1: Harness skeleton, preflight, and kind lifecycle

**Files:**
- Create: `_tests/quickwit-e2e.sh`, `_tests/e2e_lib.sh`, `_tests/test_e2e_lib.sh`

**Interfaces:**
- `QUICKWIT_NAMESPACE=drycc-quickwit`; `e2e_cluster_name` (`drycc-quickwit-e2e-dev` when `E2E_REUSE=1`, else `drycc-quickwit-e2e-$$-<epoch>`); `require_cmd`, `wait_for <timeout> <cmd...>`, `log`/`warn`/`fail` (fail dumps diagnostics first).
- `check_podman_prerequisites` (rootless needs cgroup v2), `setup_kind` (forces `KIND_EXPERIMENTAL_PROVIDER=podman` unless inherited; records kind/helm versions; accepts helm v3/v4, fails otherwise; reuses the `E2E_REUSE` cluster only when it exists; waits node Ready), `prepare_environment`, `dump_diagnostics` (nodes, namespace resources, events, logs of the five quickwit workloads + both fixtures — bounded, to `$E2E_TMP/diagnostics`).
- `cleanup` (EXIT trap): stops recorded port-forward PIDs; deletes only this run's cluster; removes only `$E2E_TMP`-owned kubeconfig and tmpdir; honors `E2E_KEEP=1`/`E2E_REUSE=1`.
- Orchestrator `_tests/quickwit-e2e.sh`: `PROFILE=core|extended` (default core), `--list` (core: `install template ingest-search persistence`; extended appends `retention upgrade-idempotency`), `--only <scenario>` (hyphens map to `scenario_<underscores>`), `--help`; ERR trap `dump_diagnostics; exit 1`; unknown scenario → usage + exit 2.

- [ ] **Step 1: Write the failing fake-binary tests** (fake `kind`/`kubectl`/`helm`/`podman` recording invocations): missing-tool failure; cluster naming (reuse vs unique); helm v3.22.1/v4 accepted + recorded, helm v2 rejected; cleanup preserves inherited `KUBECONFIG` outside `$E2E_TMP`, deletes only the run-owned one, never runs `kind delete clusters`; `--list` output for both profiles; unknown `--only` exits 2.
- [ ] **Step 2: Implement the library and orchestrator; run the tests green**

Run: `bash _tests/test_e2e_lib.sh` — expect all pass.

- [ ] **Step 3: Verify syntax and style**

Run: `bash -n _tests/*.sh && shellcheck _tests/*.sh` — expect clean (shellcheck via `podman run ... go-dev`, same as `make test-style`).

- [ ] **Step 4: Live preflight smoke** — temporarily register a `smoke` scenario calling only `prepare_environment`; `PROFILE=core E2E_ONLY=smoke _tests/quickwit-e2e.sh` must create a cluster, record versions, and clean it up; then remove the smoke scenario.
- [ ] **Step 5: Commit**

`test(quickwit): add e2e harness skeleton`.

---

### Task 2: Image preload helpers and the PostgreSQL fixture

**Files:**
- Create: `_tests/postgres.yaml`
- Modify: `_tests/e2e_lib.sh`, `_tests/test_e2e_lib.sh`

**Interfaces:**
- `POSTGRES_IMAGE=docker.io/library/postgres:18@sha256:<pin>`; `PYTHON_DEV_IMAGE=$DEV_REGISTRY/drycc/python-dev:latest`, derived from the Woodpecker-injected `DEV_REGISTRY` (required, never defaulted).
- `kind_load_retry <archive>` (3 attempts), `kind_load_image <image>` (digest-pinned refs always pulled then re-tagged; tag-only refs exists-or-pull; `podman save --format docker-archive` + `kind load image-archive`), `assert_preloaded_images <repo:tag>...` (`podman exec <cluster>-control-plane crictl images`).
- `install_database_fixture`: `kind_load_image "$POSTGRES_IMAGE"` → ensure namespace → `kubectl apply -f _tests/postgres.yaml` → `kubectl -n drycc-quickwit rollout status deployment/drycc-database --timeout=300s` → `wait_database_ready` (bounded `pg_isready` exec loop).
- `_tests/postgres.yaml` (all in `drycc-quickwit`): Secret **`database-creds`** (`stringData` `user: e2e-quickwit`, `password: e2e-database-password-0123456789`); Deployment **`drycc-database`** (tag-only `postgres:18`, `POSTGRES_DB=quickwit`, `POSTGRES_USER`/`POSTGRES_PASSWORD` via `secretKeyRef` from `database-creds` keys `user`/`password`, `PGDATA=/var/lib/postgresql/data/pg`, emptyDir volume, `exec` readinessProbe `pg_isready -U e2e-quickwit -d quickwit`); Service **`drycc-database`** port 5432.

- [ ] **Step 1: Write the failing tests**: `kind_load_image` digest pull + re-tag + archive preload + retry; `assert_preloaded_images` failure on a missing ref; static checks on `postgres.yaml` (Secret keys `user`/`password`, `POSTGRES_DB=quickwit`, secretKeyRef wiring on both env keys, Service `drycc-database:5432`, no superuser grant); secret values never appear in fake-kubectl recorded output.
- [ ] **Step 2: Implement; run tests green** (`bash _tests/test_e2e_lib.sh`)
- [ ] **Step 3: Live fixture check** — on a reused cluster: `E2E_REUSE=1 PROFILE=core E2E_ONLY=smoke-db _tests/quickwit-e2e.sh` (temporary scenario: `setup_kind` + `install_database_fixture` + in-pod `psql -U "$POSTGRES_USER" -d quickwit -tAc "SELECT 1"` must print `1` and create/drop a scratch table); then remove the temporary scenario.
- [ ] **Step 4: Commit**

`test(quickwit): add postgres metastore fixture`.

---

### Task 3: RustFS storage fixture

**Files:**
- Create: `_tests/rustfs.yaml`
- Modify: `_tests/e2e_lib.sh` (`RUSTFS_IMAGE`, `install_storage_fixture`), `_tests/test_e2e_lib.sh`

**Interfaces:**
- `RUSTFS_IMAGE` = the digest-pinned `rustfs:1.0.7` from Global Constraints.
- `install_storage_fixture`: `kind_load_image "$RUSTFS_IMAGE"` → ensure namespace → apply → `rollout status deployment/drycc-storage --timeout=300s`.
- `_tests/rustfs.yaml`: same shape as the Registry fixture but namespace `drycc-quickwit` — Secret **`storage-creds`** (`accesskey: e2e-access-key`, `secretkey: e2e-storage-secret-key-0123456789`), Deployment **`drycc-storage`** (tag-only `rustfs:1.0.7`, `RUSTFS_ACCESS_KEY`/`RUSTFS_SECRET_KEY` secretKeyRef, `RUSTFS_OBS_LOG_DIRECTORY=""`, httpGet readiness `/health/ready:9000`, emptyDir), Service **`drycc-storage`** port 9000. **No bucket creation anywhere in the manifest.**

- [ ] **Step 1: Write the failing tests**: static checks on `rustfs.yaml` (Service/Secret names + keys, secretKeyRef wiring, readiness probe, emptyDir, `grep -L mkdir\|mb\|bucket` guard, namespace) and `install_storage_fixture` wiring via fake binaries.
- [ ] **Step 2: Implement; run tests green**
- [ ] **Step 3: Live fixture check** — temporary scenario on a reused cluster: fixture Ready + `kubectl exec deploy/drycc-storage -- sh -c 'ls /data'` shows an empty store (no pre-created bucket); then remove it.
- [ ] **Step 4: Commit**

`test(quickwit): add rustfs storage fixture`.

---

### Task 4: Chart install and the `install` scenario

**Files:**
- Create: `_tests/values.yaml`
- Modify: `_tests/e2e_lib.sh`, `_tests/quickwit-e2e.sh` (register `install`), `_tests/test_e2e_lib.sh`

**Interfaces:**
- `build_and_load`: exports `VERSION=${VERSION:-e2e-<short-sha>-<epoch>}`, requires the Woodpecker-injected `DEV_REGISTRY` and `CODENAME` (never defaulted), runs `make -C $REPO_ROOT podman-build DRYCC_REGISTRY=$DEV_REGISTRY VERSION=$VERSION CODENAME=$CODENAME`, then `kind_load_image` for `$DEV_REGISTRY/drycc/quickwit:$VERSION`, `$PYTHON_DEV_IMAGE`, `$RUSTFS_IMAGE`, `$POSTGRES_IMAGE`; `assert_preloaded_images` on all four.
- `install_chart`: `helm dependency build charts/quickwit` then `helm upgrade --install quickwit charts/quickwit -n drycc-quickwit --create-namespace -f _tests/values.yaml --set imageRegistry=$DEV_REGISTRY --set imageTag=$VERSION --set imagePullPolicy=IfNotPresent`.
- `wait_workloads_ready`: `rollout status` for deployments `drycc-quickwit-metastore|control-plane|janitor` and statefulsets `drycc-quickwit-indexer|searcher` (300s each), then a bounded `kubectl wait --for=condition=Ready pod -l component=<name>` per component.
- `quickwit_pod_exec <component> <cmd...>` (deploy/sts by component name); `bucket_exists` (`kubectl exec ... /opt/drycc/rclone/bin/rclone lsd storage:quickwit`); `metastore_tables_exist` (`kubectl exec deploy/drycc-database -- psql -U "$POSTGRES_USER" -d quickwit -tAc "SELECT count(*) FROM pg_tables WHERE schemaname='public'"` > 0; the postgres pod env carries `POSTGRES_USER` — read via `printenv` in-pod, never printed); `readyz_ok <component>` (in-pod `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7280/health/readyz` = 200); `template_api_ok` (`curl http://127.0.0.1:7280/api/v1/templates/logs` in the indexer pod = 200).
- `ensure_base_install` (release exists → reuse + `wait_workloads_ready`; else full path) and `upgrade_chart <values-file>` (keeps `imageTag` from `VERSION` or the live Deployment image; `--install` never passed) — produced here, consumed by Tasks 7–8.
- `_tests/values.yaml`: commented defaults — `imagePullPolicy` is set by `--set` only; one replica per role; `indexer.persistence.enabled: false`, `searcher.persistence.enabled: false`; **no** `databaseUrl`/`storageEndpoint` keys.

**`scenario_install` order:** `build_and_load` → `install_database_fixture` → `install_storage_fixture` → `install_chart` → `wait_workloads_ready` → assert bucket exists (created by `init-quickwit`) → assert metastore tables exist → assert `readyz_ok` × 5 → assert `template_api_ok` (hook Job evidence).

- [ ] **Step 1: Write the failing tests**: `install_chart` exact command shape (dependency build first, IfNotPresent, no storage/database overrides, fails without `VERSION`); `build_and_load` make invocation + 4 preloads + crictl assertion + git-sha+epoch default; static check: `values.yaml` lacks `databaseUrl`/`storageEndpoint`/`storage-bucket` keys; `metastore_tables_exist`/`bucket_exists`/`readyz_ok`/`template_api_ok` accept/reject canned outputs; secret values never in recorded output.
- [ ] **Step 2: Implement; run tests green**
- [ ] **Step 3: Live run** — `PROFILE=core E2E_ONLY=install _tests/quickwit-e2e.sh`; expect PASS (five workloads Ready, bucket + tables + template asserted). Confirm RED first on a scratch cluster by running with `E2E_KEEP=1` and stopping before install if a helper is broken (diagnostics must appear).
- [ ] **Step 4: Commit**

`test(quickwit): install quickwit chart against postgres and rustfs fixtures`.

---

### Task 5: `template` and `ingest-search` scenarios

**Files:**
- Modify: `_tests/e2e_lib.sh`, `_tests/quickwit-e2e.sh` (register `template`, `ingest-search`), `_tests/test_e2e_lib.sh`

**Interfaces:**
- `INDEXER_LOCAL_PORT=17280`, `SEARCHER_LOCAL_PORT=17281`; `port_forward_indexer`/`port_forward_searcher` (+ `stop_port_forwards`, `restart_port_forwards`) — service-forwards `svc/drycc-quickwit-indexer 17280:7280` and `svc/drycc-quickwit-searcher 17281:7280`, each bounded-waited until it answers.
- `qw_template_get` — `GET http://127.0.0.1:17280/api/v1/templates/logs`, JSON via python3 stdlib; `qw_ingest <index-id> <ndjson-file>` — `POST .../api/v1/<index-id>/ingest?commit=wait` with `Content-Type: application/json`, must return 200; `qw_search <index-id> <query>` — `POST http://127.0.0.1:17281/api/v1/<index-id>/search` body `{"query":<query>,"max_hits":50}`, prints hits JSON.
- `quickwit_path_exists <prefix>` — `kubectl exec deploy/drycc-quickwit-indexer -- /opt/drycc/rclone/bin/rclone lsf storage:quickwit/<prefix>`; non-empty listing = exists.
- Docs batch (NDJSON, one per line, unique per run via `$$-<epoch>` marker in `kubernetes.pod_name`): `log`, `timestamp` (unix seconds), `kubernetes.namespace_name=e2e`, `kubernetes.pod_name=<marker>`, `container_name=e2e`. Ingest index id: `logs-e2e-<marker>`.
- **Auto-create fallback (verify live, record in a comment):** if 0.9.3 rejects ingest into a non-existent index, first `POST /api/v1/indexes` with a config reusing the template's doc_mapping/`timestamp_field`; both paths end with the same assertions.
- `scenario_template`: `template_api_ok`-style GET through the forward; exact JSON assertions: `template_id == "logs"`, `index_id_patterns == ["logs-*"]`, `retention.period == "30 days"` (from the chart default).
- `scenario_ingest_search`: `port_forward_indexer` + `port_forward_searcher` → ingest (commit=wait) → search `kubernetes.pod_name:<marker>` through the **searcher** → assert `num_hits == <batch size>` and every hit's exact `log`/`kubernetes.pod_name` values → assert `quickwit_path_exists indexes/...` (non-empty split objects in RustFS).

- [ ] **Step 1: Write the failing tests**: forward helpers target the Services on the pinned ports and are stopped/restarted by PID; `qw_search`/`qw_template_get` accept exact JSON and reject wrong hits/missing marker/wrong retention (fake curl); ingest uses `commit=wait`; static wiring: `ingest-search` calls the searcher forward for search (not the indexer).
- [ ] **Step 2: Implement; run tests green**
- [ ] **Step 3: Live run** — `E2E_REUSE=1 PROFILE=core E2E_ONLY=template` then `E2E_ONLY=ingest-search`; expect PASS. Record live whether auto-create-on-ingest worked or the fallback path was needed (comment + note for the README).
- [ ] **Step 4: Commit**

`test(quickwit): verify index template and ingest search`.

---

### Task 6: `persistence` scenario

**Files:**
- Modify: `_tests/e2e_lib.sh`, `_tests/quickwit-e2e.sh` (register `persistence`), `_tests/test_e2e_lib.sh`

**Interfaces:**
- `scenario_persistence`: if this process has no ingested marker, run the ingest part of Task 5 first (self-contained on a reused cluster) → capture `num_hits` + sorted hit digests (`log`+`kubernetes.pod_name` lines) → `kubectl -n drycc-quickwit delete pod -l app=drycc-quickwit` (all five services) → `wait_workloads_ready` → `restart_port_forwards` → re-run the search → assert the hit set is **identical** (exact comparison, not just non-empty) → assert `template_api_ok` still 200.

- [ ] **Step 1: Write the failing tests**: captured-vs-returned hit comparison fails when the fake curl returns fewer/different hits after restart; passes on identical sets; static wiring: scenario deletes by `app=drycc-quickwit` label and re-establishes forwards.
- [ ] **Step 2: Implement; run tests green**
- [ ] **Step 3: Live run** — `E2E_REUSE=1 PROFILE=core E2E_ONLY=persistence`; expect PASS.
- [ ] **Step 4: Commit**

`test(quickwit): verify data persists across pod replacement`.

---

### Task 7: Extended `retention` scenario

**Files:**
- Modify: `_tests/e2e_lib.sh`, `_tests/quickwit-e2e.sh` (register `retention` on extended), `_tests/test_e2e_lib.sh`

**Interfaces:**
- `scenario_retention` (self-contained: `ensure_base_install` first): `POST /api/v1/indexes` (through the indexer forward) creating `logs-retention-<marker>` with a minimal strict doc_mapping (`log` text, `timestamp` datetime unix_timestamp, `timestamp_field: timestamp`) and `retention: {period: "1 second", schedule: "hourly"}` → ingest one doc with `commit=wait` → bounded poll (up to 180s, 10s interval) until `GET /api/v1/indexes/logs-retention-<marker>` answers 404 **and** `quickwit_path_exists indexes/...` goes empty (janitor removed the expired index/splits) → assert `GET /api/v1/templates/logs` still reports `period: "30 days"`. Record the observed janitor latency in a comment.
- If 0.9.3 deletion semantics differ (splits removed but the empty index lingers), assert the weaker contract that still proves retention: expired splits gone from RustFS + zero hits on a fresh search — record which contract ran.

- [ ] **Step 1: Write the failing tests**: index-create request body carries the short retention; the poll accepts 404/empty and keeps polling on 200/non-empty; template retention assertion rejects a changed period.
- [ ] **Step 2: Implement; run tests green**
- [ ] **Step 3: Live run** — `PROFILE=extended E2E_ONLY=retention` (fresh cluster ok via `ensure_base_install`); expect PASS within the bound; note the duration.
- [ ] **Step 4: Commit**

`test(quickwit): verify janitor retention`.

---

### Task 8: Extended `upgrade-idempotency` scenario

**Files:**
- Modify: `_tests/quickwit-e2e.sh` (register `upgrade-idempotency` on extended), `_tests/e2e_lib.sh`, `_tests/test_e2e_lib.sh`

**Interfaces:**
- `scenario_upgrade_idempotency` (self-contained: `ensure_base_install`; requires the Task 5 ingest helpers when no marker exists): ingest a batch → `upgrade_chart _tests/values.yaml` (same values, kept tag) → hook Job takes the PUT branch → `wait_workloads_ready` → assert helm release `deployed` (`helm status quickwit -n drycc-quickwit`), template still exact-matches the Task 5 assertions, search still returns the full hit set.

- [ ] **Step 1: Write the failing tests**: static wiring — scenario calls `upgrade_chart` with `_tests/values.yaml`, waits workloads, asserts template + hits; release-status check fails on `failed`/`pending-*`.
- [ ] **Step 2: Implement; run tests green**
- [ ] **Step 3: Live run** — `PROFILE=extended E2E_ONLY=upgrade-idempotency`; expect PASS.
- [ ] **Step 4: Commit**

`test(quickwit): verify helm upgrade idempotency`.

---

### Task 9: Makefile, README, and CI pipeline

**Files:**
- Modify: `Makefile` (`SHELL_SCRIPTS` gains `_tests/*.sh`; add `test-e2e`, `test-e2e-extended`; extend `.PHONY`)
- Create: `_tests/README.md`, `.woodpecker/e2e-linux.yml`
- Modify: `.woodpecker/build-linux.yml` (`depends_on` gains `e2e-linux`), `.woodpecker/chart.yaml` (`depends_on: [manifest, e2e-linux]`)

**Interfaces:**
- `test-e2e: PROFILE=core _tests/quickwit-e2e.sh`; `test-e2e-extended: PROFILE=extended _tests/quickwit-e2e.sh`.
- `.woodpecker/e2e-linux.yml`: `labels: type: e2e`; steps `e2e-smoke` (`PROFILE=core _tests/quickwit-e2e.sh`, events `pull_request`/`push`/`tag`/`cron`) and `e2e-extended` (`PROFILE=extended`, events `push`/`tag`/`cron`); `depends_on: test-linux`; `image: bash`, no publish credentials.
- README: prerequisites, profiles, `E2E_REUSE`/`E2E_KEEP`/`E2E_ONLY`, env vars (`VERSION`, `CODENAME`, `DEV_REGISTRY`, `RUSTFS_IMAGE`, `POSTGRES_IMAGE`), fixture contract (Services/Secrets), failure artifacts, the live-recorded auto-create-on-ingest note.

- [ ] **Step 1: Update the Makefile; `make test` still passes (shellcheck over `_tests/*.sh`)**
- [ ] **Step 2: Write the pipeline; validate YAML and resolve every `depends_on` name against the existing files**
- [ ] **Step 3: Write the README**
- [ ] **Step 4: Commit**

`ci(quickwit): gate publication on e2e`.

---

### Task 10: Full verification and status

**Files:**
- Modify: `docs/specs/2026-12-07-quickwit-e2e-design.md` (status + evidence)
- Modify: `_tests/README.md` (evidence record)

**Amendment (2026-12-07, user-directed):** the core profile also covers the two production flows quickwit serves — `fluent-bit` (the chart's quickwit output ships gzip NDJSON into `logs-<namespace>`) and `grafana` (grafana → controller `_elastic/_msearch` proxy with workspace index isolation → quickwit's ES-compatible `POST /api/v1/_elastic/_msearch`). Neither component is imported; the suite simulates quickwit's side of each flow. Tasks 5-6 live runs already verified these contracts before the amendment landed (commit 5f6df68).

- [ ] **Step 1: Run `PROFILE=core _tests/quickwit-e2e.sh` on a fresh cluster; all 6 scenarios PASS**
- [ ] **Step 2: Run `PROFILE=extended _tests/quickwit-e2e.sh`; all 8 scenarios PASS**
- [ ] **Step 3: Record evidence: date, commit, runner, tools (kind/helm/podman/kubectl), node image, fixture images, per-scenario durations, the live-recorded ingest/template semantics**
- [ ] **Step 4: Set the design status to `Implemented` only if both profiles pass; otherwise `Partially implemented` with the gaps**
- [ ] **Step 5: Commit**

`docs(quickwit): record e2e verification`.
