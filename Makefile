# Master Makefile for Acadia Client (gRPC client for Raspberry Pi 5)
# Docker-based builds: the default (and only) build path is Docker.
#
# The client links the Acadia-HAL subproject (../Acadia-HAL) for the static HAL
# library and the shared generated protos. Both are resolved from the parent
# soccentric-acadia/ directory, which is mounted into the container at
# /workspace.  The Docker image is built automatically from docker/Dockerfile
# the first time it is needed (see the docker-image target).

.DEFAULT_GOAL := help

.PHONY: all build clean test version help
.PHONY: docker-build docker-configure docker-clean docker-shell docker-install docker-image docker-test
.PHONY: format fmt cppcheck setup-completion

# Build directories (separate to avoid CMake cache conflicts)
CROSS_BUILD_DIR := build/cross

# Parallel jobs (override with make JOBS=N)
JOBS := $(shell nproc)

# QEMU ARM64 emulation can't sustain as many parallel GCC processes as the
# host; cap Docker cross-builds to avoid cc1plus segfaults under heavy load.
DOCKER_JOBS := $(shell echo $$(( $(shell nproc) < 4 ? $(shell nproc) : 4 )))

# Distinct image name so it does not collide with Acadia-HAL's 'acadia' image.
DOCKER_IMAGE := acadia-client

# Mount the *parent* soccentric-acadia/ directory so both Acadia-Client and
# Acadia-HAL are visible inside the container (CMakeLists.txt references
# ../Acadia-HAL/...).
ACADIA_ROOT := $(shell dirname $(realpath $(CURDIR)))
DOCKER_SRC_DIR         := /workspace/Acadia-Client
DOCKER_CROSS_BUILD_DIR := $(DOCKER_SRC_DIR)/build/cross

BUILD_TYPE ?= Release

# Test names defined by Acacia-Client's tests/CMakeLists.txt.  The HAL
# subproject also registers its own tests, so filter to the client's set.
CLIENT_TEST_REGEX := serializer_tests|runner_tests|subsystem_tests|spool_tests

# Default target
all: build ## Docker-based default build

# =============================================================================
# Build & test (Docker — the default build path)
# =============================================================================

build: docker-build ## Build the project in Docker (alias for docker-build)
test: docker-test ## Run tests in Docker (ARM64 via QEMU)

# =============================================================================
# Docker lifecycle
# =============================================================================

# -t: allocate a pseudo-TTY so Ctrl-C (SIGINT) is forwarded to the container
# --init: use tini as PID 1 to properly propagate signals to child processes (e.g. ninja)
# ccache volume: persist compilation cache across docker runs
# Only ask for a TTY when there is one, so CI/basecamp runs work unattended.
DOCKER_TTY := $(shell [ -t 0 ] && echo -t)
DOCKER_RUN := docker run --rm $(DOCKER_TTY) --init --platform linux/arm64 -v $(ACADIA_ROOT):/workspace -v ccache-acadia-client:/home/builder/.ccache $(DOCKER_IMAGE) bash -c

# Host prerequisites. Never uses sudo: Docker must already be installed and
# the current user must be in the docker group. Everything else (buildx,
# emulation, toolchains) is fetched through Docker into $$HOME.
.PHONY: setup docker-install
setup: docker-install ## Prepare host: Docker access, buildx, emulation (no sudo)
	@docker buildx version >/dev/null 2>&1 || { \
		echo "Installing docker buildx plugin into $$HOME/.docker/cli-plugins..."; \
		mkdir -p "$$HOME/.docker/cli-plugins" && \
		c=$$(docker create docker/buildx-bin /buildx) && \
		docker cp "$$c:/buildx" "$$HOME/.docker/cli-plugins/docker-buildx" && \
		docker rm "$$c" >/dev/null; }
	@[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || docker run --privileged --rm tonistiigi/binfmt --install arm64
	@[ -d ../Acadia-HAL ] || { echo "Fetching soccentric-acadia/Acadia-HAL into ../Acadia-HAL..."; \
		if command -v git >/dev/null 2>&1; then git clone --depth 1 https://github.com/soccentric-acadia/Acadia-HAL.git ../Acadia-HAL; \
		else mkdir -p ../Acadia-HAL && { curl -fsSL https://github.com/soccentric-acadia/Acadia-HAL/archive/HEAD.tar.gz 2>/dev/null || \
		     wget -qO- https://github.com/soccentric-acadia/Acadia-HAL/archive/HEAD.tar.gz; } | tar xz --strip-components=1 -C ../Acadia-HAL; fi; }
	@echo "Host is ready."

docker-install: ## Verify Docker is installed and usable without sudo
	@command -v docker >/dev/null 2>&1 || { echo "ERROR: Docker is not installed. Ask an admin to install it and add $$(id -un) to the docker group."; exit 1; }
	@docker info >/dev/null 2>&1 || { echo "ERROR: cannot reach the Docker daemon as $$(id -un). Add this user to the docker group."; exit 1; }

docker-image: docker-install ## Build Docker image from docker/Dockerfile if it does not exist
	@if ! docker image inspect $(DOCKER_IMAGE) >/dev/null 2>&1; then \
		echo "Docker image $(DOCKER_IMAGE) not found - building it first..."; \
		$(MAKE) -C docker build; \
	else \
		echo "Docker image $(DOCKER_IMAGE) already exists."; \
	fi

docker-configure: docker-image ## Configure project with Docker/Ninja
	@echo "Configuring project with Docker/Ninja..."
	$(DOCKER_RUN) "mkdir -p $(DOCKER_CROSS_BUILD_DIR) && cd $(DOCKER_CROSS_BUILD_DIR) && cmake -GNinja -DCMAKE_BUILD_TYPE=$(BUILD_TYPE) -DBUILD_TESTS=ON $(DOCKER_SRC_DIR)"

docker-build: docker-image ## Build project with Docker/Ninja
	@echo "Building project with Docker/Ninja..."
	$(DOCKER_RUN) "if [ ! -f $(DOCKER_CROSS_BUILD_DIR)/build.ninja ]; then mkdir -p $(DOCKER_CROSS_BUILD_DIR) && cd $(DOCKER_CROSS_BUILD_DIR) && cmake -GNinja -DCMAKE_BUILD_TYPE=$(BUILD_TYPE) -DBUILD_TESTS=ON $(DOCKER_SRC_DIR); fi && cd $(DOCKER_CROSS_BUILD_DIR) && ninja -j$(DOCKER_JOBS)"

docker-test: docker-build ## Run Acadia-Client tests in Docker (ARM64 via QEMU)
	@echo "Running Acadia-Client tests in Docker (ARM64 via QEMU)..."
	$(DOCKER_RUN) "cd $(DOCKER_CROSS_BUILD_DIR) && ctest -R '$(CLIENT_TEST_REGEX)' --output-on-failure"

docker-clean: docker-image ## Clean Docker build artifacts
	@echo "Cleaning Docker build directory..."
	$(DOCKER_RUN) "rm -rf $(DOCKER_CROSS_BUILD_DIR)"

docker-shell: docker-image ## Start Docker shell for development
	@echo "Starting Docker shell for development..."
	docker run -it --rm --platform linux/arm64 -v $(ACADIA_ROOT):/workspace -v ccache-acadia-client:/home/builder/.ccache $(DOCKER_IMAGE) bash

# =============================================================================
# Housekeeping
# =============================================================================

clean: ## Remove build directory
	@echo "Cleaning build directory..."
	rm -rf build

version: ## Print the project version
	@echo "0.1.0"

# =============================================================================
# Code quality (run inside the Docker build container)
# =============================================================================

format: docker-image ## Format code with clang-format (in Docker)
	@echo "Running clang-format in Docker..."
	$(DOCKER_RUN) "if ! command -v clang-format >/dev/null 2>&1; then echo 'clang-format not installed - skipping'; exit 0; fi; cd $(DOCKER_SRC_DIR) && find src tests \( -name '*.cc' -o -name '*.cpp' -o -name '*.h' \) -print0 | xargs -0 -r clang-format -i"

fmt: format ## Alias for format

cppcheck: docker-image ## Run static analysis with cppcheck (in Docker)
	@echo "Running cppcheck in Docker..."
	$(DOCKER_RUN) "if ! command -v cppcheck >/dev/null 2>&1; then echo 'cppcheck not installed - skipping'; exit 0; fi; cd $(DOCKER_SRC_DIR) && cppcheck --std=c++17 --language=c++ --force --inline-suppr -q --suppress=missingIncludeSystem,missingInclude,unmatchedSuppression src tests"

# =============================================================================
# Misc
# =============================================================================

setup-completion:
	@echo "Setting up bash completion for make..."
	@if ! grep -q "source $(CURDIR)/make_completion.bash" ~/.bashrc; then \
		echo "source $(CURDIR)/make_completion.bash" >> ~/.bashrc; \
		echo "Added completion to ~/.bashrc. Restart your shell or run 'source ~/.bashrc' to activate."; \
	else \
		echo "Completion already set up in ~/.bashrc."; \
	fi

# =============================================================================
# Help
# =============================================================================

help: ## Show this help
	@printf '\n  \033[1m%s\033[0m\n' 'Acadia-Client'
	@printf '  Usage: make <target> [VAR=value ...]\n'
	@printf '\n'
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z0-9_.\/-]+:.*?## / { printf "    \033[36m%-24s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@printf '\n'
