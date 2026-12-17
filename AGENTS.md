# Drycc Quickwit — Agent Instructions

> Component of the Drycc Workflow platform. `../workflow/AGENTS.md` defines
> the platform-wide rules — Language, commit format, design and test
> discipline, the Controller API contract, CI-injected build variables
> (DEV_REGISTRY/CODENAME), and the integration architecture — and they
> apply in full here. This file adds only the rules specific to this
> repository; update it in the same commit that changes them.

## Project

A Debian-based image for running Quickwit, the log search engine, on a
Kubernetes cluster; the repository also ships the `charts/quickwit`
Helm chart.

## Build and Test

- `make build` / `make push` — build and push the container image
- `make test` (alias of `test-style`) — shellcheck the scripts
- `make test-e2e`, `make test-e2e-extended` — kind-based suites
