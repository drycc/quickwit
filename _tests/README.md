# Quickwit tests

## E2E harness (kind)

`quickwit-e2e.sh` is the component E2E orchestrator; `e2e_lib.sh` holds the
shared helpers, mirroring the Registry harness conventions. The core
scenario registry is `install`, `template`, `ingest-search`, `fluent-bit`,
`grafana`, and `persistence`; the extended profile adds `retention` and
`upgrade-idempotency`.

`install`: build and preload the images (the built quickwit image, the
`python-dev` init image, and both fixture images, every `repository:tag`
asserted with `crictl images` inside the run's own control-plane node),
install the PostgreSQL and RustFS fixtures and the chart in its default
on-cluster modes, then assert the install contract with bounded waits —
all five workloads (metastore/control-plane/janitor Deployments,
indexer/searcher StatefulSets) Ready, the `quickwit` bucket created by
`init-quickwit` (checked with `/opt/drycc/rclone/bin/rclone lsd
storage:quickwit` — `kubectl exec` sees the image ENV PATH, not
install-stack's), the metastore tables in PostgreSQL (the migrations ran),
every `/health/readyz` answering 200, and `GET /api/v1/templates/logs`
answering 200 — the hook Job's evidence (it is hook-deleted on success, so
the API is the only observable contract).

`template`: the chart-rendered `logs` template asserted as exact JSON
through the indexer forward — `template_id`, `index_id_patterns`
(`logs-*`), and the retention period from `logIndexRetention`.

`ingest-search`: an NDJSON batch into a `logs-*` index through the indexer
Service with `commit=force`, the same docs back through a searcher field
query (`assert_hits_match` compares `num_hits` and the exact log→pod pairs
both ways), and the split objects in RustFS
(`storage:quickwit/indexes`, non-empty listing).

`fluent-bit`: the production WRITE path. The fluent-bit chart's quickwit
output (`Name quickwit`, `Base_URL http://drycc-quickwit-indexer:7280`,
`Compress true`, `Index_Name logs-<namespace_name>`) ships the same gzip
NDJSON body this scenario posts into `logs-e2e` — `Content-Encoding: gzip`
with `commit=force`, then the batch is searched back through the quickwit
API. The fluent-bit component itself is not imported; this covers the
quickwit side of the shipping flow.

`grafana`: the production READ path. grafana queries the controller's
`/v2/quickwit/<workspace>/_elastic/_msearch`; the controller isolates the
workspace by rewriting the header indexes to the app's indexes and forwards
the same NDJSON to the searcher's ES-compatible endpoint. This scenario
ships a batch and serves that exact request — concrete index ids in the
header, `query_string` in the body — asserting the ES-shaped response
carries the batch back in `_source`. The controller component is not
imported; this covers the quickwit side of the query flow.

`persistence`: delete every quickwit pod (`-l app=drycc-quickwit`, all five
services), re-wait the rollouts plus bounded pod Ready waits, re-establish
the port-forwards, and assert the hit set is identical to the captured one
(metadata from PostgreSQL, splits from RustFS — no local-only state) and
the template still answers. Self-contained: an `E2E_ONLY` run ingests its
own batch first.

`retention` (extended): create a dedicated index with a 1-minute retention
and one doc, and bounded-wait (180s) for the janitor. The strong contract
requires the index metadata gone (404) AND the bucket's `indexes/` listing
back to the pre-create capture; the weaker contract (splits removed while
the index metadata lingers) is asserted when the strong one does not fire —
0.9.3 keeps the metadata, so the weak contract is the live one and the run
output records which contract held. The `logs` template retention must be
untouched either way. Self-contained via `ensure_base_install`.

`upgrade-idempotency` (extended): re-run `helm upgrade` with the same
values and the kept image tag — the hook Job takes its update branch
(template exists → 200 → `PUT`) — then assert the release is deployed, the
five workloads roll out, the template still exact-matches, and the batch
still searches in full. Self-contained via `ensure_base_install`.

### Build, preload, and chart install

`build_and_load` runs `make podman-build` with a unique per-run
`VERSION=e2e-<git short sha>-<epoch>` (overridable via the environment),
`DRYCC_REGISTRY=$DEV_REGISTRY`, and `CODENAME`. `CODENAME` selects the base
image tag and `DEV_REGISTRY` the registry the image is built into: both are
injected by Woodpecker (from_secret `codename`/`dev_registry`) and must be
exported in the caller's environment — the harness never defaults either,
so a run without the CI secrets fails loudly before building.
It preloads four images via `kind load image-archive`: the built
`$DEV_REGISTRY/drycc/quickwit:$VERSION`, `$DEV_REGISTRY/drycc/python-dev:latest`
(the netcat init containers), and the two fixture images.

`install_chart` runs `helm dependency build charts/quickwit` first (the
chart depends on `common ~1.1.6` from `oci://registry.drycc.dev/drycc/charts`;
the generated `Chart.lock` and `charts/*/charts/` are gitignored), then:

```bash
helm upgrade --install quickwit charts/quickwit \
  -n drycc-quickwit --create-namespace \
  -f _tests/values.yaml \
  --set imageRegistry=$DEV_REGISTRY \
  --set imageTag=$VERSION --set imagePullPolicy=IfNotPresent
```

`--set imageRegistry=$DEV_REGISTRY` renders the same image references the
harness preloaded, so every workload and init container resolves
namespace-locally. Images are preloaded, so the pull policy is
`IfNotPresent`, never `Always`. No `databaseUrl`/`storageEndpoint` overrides
are passed: the chart default on-cluster modes are the production path.

### Fixtures and the chart's default modes

The chart has two modes per dependency (`charts/quickwit/templates/_helpers.tpl`,
`quickwit.envs`): external overrides (`databaseUrl`, `storageEndpoint`) or
the default on-cluster wiring (`database.enabled`/`storage.enabled`). The
E2E exercises exactly the default path; `_tests/values.yaml` carries no
overrides, and the fixtures provide the Services and Secrets the chart
helper hardcodes:

- `_tests/postgres.yaml` in `drycc-quickwit`: `Service/drycc-database` on
  5432 and `Secret/database-creds` (keys `user`/`password`). The container
  reads `POSTGRES_USER`/`POSTGRES_PASSWORD` from the same Secret keys, and
  `POSTGRES_DB=quickwit` creates the metastore database at first boot, so
  the served credentials and database name can never drift from what the
  chart consumes. `pg_isready` readiness probe; disposable `emptyDir`.
- `_tests/rustfs.yaml` in `drycc-quickwit`: `Service/drycc-storage` on 9000
  and `Secret/storage-creds` (keys `accesskey`/`secretkey`), same
  `secretKeyRef` wiring, HTTP readiness on `/health/ready:9000`, disposable
  `emptyDir`. The `quickwit` bucket is NOT pre-created: `init-quickwit`
  creates it at startup and the install scenario asserts that.

Fixture images are pinned by digest in `e2e_lib.sh` (Registry/Database E2E
precedent): `RUSTFS_IMAGE`
`docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`
and `POSTGRES_IMAGE`
`docker.io/library/postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328`
(the manifest-list digest, so linux/amd64 and linux/arm64 both resolve;
PG18 is the major the Database component ships). The manifests reference
the tags only: `podman save` rewrites the manifest, so a digest-pinned
reference can never resolve from a preloaded archive. `kind_load_image`
pulls the digest-pinned reference (content verification) and re-tags before
saving; when the registry is unreachable but the exact digest content
already exists locally, it warns and proceeds with that content.

### Live-verified quickwit 0.9.3 semantics

- Ingest into a non-existent `logs-*` index AUTO-CREATES it from the
  template — no explicit index bootstrap is needed.
- The ingest endpoint rejects `commit=wait` ("Invalid query string");
  `commit=force` is accepted and answers after the commit, so the docs are
  searchable on return.
- The searcher serves the ES-compatible `POST /api/v1/_elastic/_msearch`
  with grafana-shaped requests; hits carry top-level `log`/`kubernetes.*`
  in quickwit search responses and `_source.*` in `_msearch` responses.
- The wildcard `logs-e2e-*` does not match the index id `logs-e2e` in
  msearch; the controller resolves concrete index ids in production, and
  the grafana scenario pins exactly that.
- Retention enforcement is observable as the janitor marking the expired
  split `MarkedForDeletion` (and removing the metastore record) via the
  splits API; the physical S3 object is removed only after
  `QW_SPLIT_DELETION_GRACE_PERIOD_SECS` (default 1920s = 32 minutes);
  the janitor's retention executor loads its index list at janitor STARTUP
  only, so the scenario restarts the janitor after creating the index;
  API-created indexes do NOT inherit `default_index_root_uri` — the
  retention index pins `index_uri` to `s3://quickwit/indexes/<id>`;
  the strict doc mapping silently rejects undeclared fields at HTTP 200;
  the retention schedule accepts a 6-field cron (`0 * * * * *`).
- The index config rejects `indexing_settings.timestamp_field`; the
  timestamp field lives on the doc mapping and must be `fast` for
  retention pruning.

### Prerequisites

- `podman`, `kind`, `kubectl`, `helm`, `python3`, and `curl` on `PATH`.
  The host kind is authoritative (Registry/Database convention): any valid
  version is used as-is and recorded, not pinned. Helm v3 and v4 both run
  the chart commands. Rootless podman requires cgroup v2 with user
  delegation; the preflight fails loudly on rootless cgroup v1. The harness
  always selects the podman provider (`KIND_EXPERIMENTAL_PROVIDER=podman`)
  unless one is inherited.
- The chart release and both fixtures install into the fixed namespace
  `drycc-quickwit` (the chart resolves `drycc-database` and `drycc-storage`
  namespace-locally). There is no namespace override.
- Concurrent kind clusters share the user's kernel keyring quota
  (`/proc/sys/kernel/keys/maxkeys`, 200 for non-root): a fresh install run
  alongside two other live kind nodes can exhaust it
  ("unable to create session key: disk quota exceeded"). Delete unused
  clusters before running.

### Running

```bash
make test-e2e             # PROFILE=core
make test-e2e-extended    # PROFILE=extended
_tests/quickwit-e2e.sh --list
_tests/quickwit-e2e.sh --only install
_tests/quickwit-e2e.sh --only template    # needs an installed (reused) cluster
_tests/quickwit-e2e.sh --only ingest-search
_tests/quickwit-e2e.sh --only fluent-bit
_tests/quickwit-e2e.sh --only grafana
_tests/quickwit-e2e.sh --only persistence
PROFILE=extended _tests/quickwit-e2e.sh --only retention             # self-contained
PROFILE=extended _tests/quickwit-e2e.sh --only upgrade-idempotency   # self-contained
```

Environment:

- `PROFILE=core|extended` — scenario profile (default `core`).
- `E2E_REUSE=1` — reuse the fixed `drycc-quickwit-e2e-dev` cluster; its
  kubeconfig lives under `~/.cache/drycc-quickwit-e2e/`.
- `E2E_KEEP=1` — keep the cluster and artifacts after the run.
- `E2E_ONLY=<scenario>` — run one scenario (hyphenated name).
- `VERSION` — quickwit image tag built and installed (default:
  `e2e-<git short sha>-<epoch>`, unique per run).
- `CODENAME` — base image codename passed to `make podman-build`.
  REQUIRED, no default: injected by Woodpecker (`from_secret: codename`);
  export it when running locally.
- `DEV_REGISTRY` — image registry the image is built into and the chart is
  installed from. REQUIRED, no default: injected by Woodpecker
  (`from_secret: dev_registry`); export it when running locally.
- `RUSTFS_IMAGE` / `POSTGRES_IMAGE` — fixture images preloaded into kind
  (defaults: the digest-pinned references above; a tag-only override uses
  the exists-or-pull preload path).

Each fresh run creates a unique `drycc-quickwit-e2e-<pid>-<epoch>` cluster.
`cleanup` deletes only that cluster (never a blanket `kind delete
clusters`) and removes only a kubeconfig the harness created under
`$E2E_TMP`; an inherited user `KUBECONFIG` outside `$E2E_TMP` is preserved.
On failure the harness dumps pods, events, per-workload logs, and the
failure artifacts under `$E2E_TMP/diagnostics` before exiting.

### Verification evidence

Full verification of both profiles on fresh disposable clusters (2026-12-07,
commit `e7552ee`, kind v0.33.0 / node v1.37.0, podman 5.8.1, helm v4.2.0,
kubectl v1.36.1): `bash _tests/test_e2e_lib.sh` → 112 passed 0 failed;
`PROFILE=core` → 6/6 PASS; `PROFILE=extended` → 8/8 PASS. The full evidence
record, the live-verified 0.9.3 semantics, and the host-quota observations
live in `docs/specs/2026-12-07-quickwit-e2e-design.md` §13.

### Harness unit tests

```bash
bash _tests/test_e2e_lib.sh
```

Runs with host bash only: fake `kind`/`kubectl`/`helm`/`podman`/`make`/
`curl` executables record their arguments and serve canned outputs, so no
cluster is created and no image is pulled. Covers the preflight and
version acceptance, cleanup surgery, the image preload helpers (digest
pull, re-tag, archive load, retry, local-content fallback), both fixture
manifests' contracts, the chart install/upgrade commands, the port-forwards
and REST helpers (gzip ingest, msearch, template, search), the hit-set and
ES-response assertions, the `install`/`template` scenario end-to-end on
fakes, and the static wiring of every scenario.
