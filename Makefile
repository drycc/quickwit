SHELL := /bin/bash

# all monitor components share/use the following targets/exports
BUILD_TAG ?= git-$(shell git rev-parse --short HEAD)
DRYCC_REGISTRY ?= ${DEV_REGISTRY}
IMAGE_PREFIX ?= drycc
PLATFORM ?= linux/amd64,linux/arm64

include versioning.mk

SHELL_SCRIPTS = $(wildcard rootfs/usr/local/bin/* _tests/*.sh)
DEV_ENV_IMAGE := ${DEV_REGISTRY}/drycc/go-dev
DEV_ENV_CMD := podman run --rm -v ${CURDIR}:${CURDIR} -w ${CURDIR} ${DEV_ENV_IMAGE}


build: podman-build
push: podman-push
deploy: podman-build podman-push

check-podman:
	@if [ -z $$(which podman) ]; then \
		echo "Missing \`podman\` client which is required for development"; \
		exit 2; \
	fi

podman-build:
	podman build --build-arg CODENAME=${CODENAME} --build-arg DEV_REGISTRY=${DEV_REGISTRY} -t ${IMAGE} .
	podman tag ${IMAGE} ${MUTABLE_IMAGE}

podman-buildx:
	podman buildx build --build-arg CODENAME=${CODENAME} --build-arg DEV_REGISTRY=${DEV_REGISTRY} --platform ${PLATFORM} -t ${IMAGE} --push .

clean: check-podman
	podman rmi $(IMAGE)
	
test: test-style

test-style:
	${DEV_ENV_CMD} shellcheck $(SHELL_SCRIPTS)

test-e2e: _tests/quickwit-e2e.sh _tests/e2e_lib.sh
	PROFILE=core _tests/quickwit-e2e.sh

test-e2e-extended: _tests/quickwit-e2e.sh _tests/e2e_lib.sh
	PROFILE=extended _tests/quickwit-e2e.sh

.PHONY: build push podman-build clean deploy test test-style test-e2e test-e2e-extended

build-all:
	podman build -t ${DRYCC_REGISTRY}/${IMAGE_PREFIX}/quickwit:${VERSION}

push-all:
	podman push ${DRYCC_REGISTRY}/${IMAGE_PREFIX}/quickwit:${VERSION}
